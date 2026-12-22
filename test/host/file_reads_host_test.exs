defmodule Ontic.Host.FileReadsHostTest do
  # The two ways one file read stalled Ontic, with /healthz read over real
  # HTTP by curl, as bin/ontic-ship reads it.
  #
  # A vault read macOS holds: it goes through Ontic.Ops.Disk, so it answers
  # stalled on its deadline while another File read, the Handover tab's mount
  # and /healthz answer, and the artifact source in its folder fails at once
  # with why. On main, Ontic.Files read it through the file server, which
  # held every File call behind it.
  #
  # A read stuck in the file server itself: Ontic.Ops.FileServerWatch logs it
  # once, with the path, and /healthz names it until it answers.
  use OnticWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import Ontic.ToolsHelpers, only: [put_env: 2, seed!: 0]

  alias Ontic.{Files, Paths, RuntimeCase, StuckRead}
  alias Ontic.Ops.{FileServerWatch, Health}
  alias Ontic.Runtime.Gate.Normalize
  alias Ontic.Sources.Fetch

  @moduletag :host
  @timeout 200

  setup :register_and_log_in_owner

  setup do
    seed!()
    put_env(Health, timeout: @timeout)

    server =
      start_supervised!(
        {Bandit, plug: OnticWeb.AgentEndpoint, ip: :loopback, port: 0, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    {:ok, dir: Ontic.TestTmp.dir!("file-reads-host"), url: "http://127.0.0.1:#{port}/healthz"}
  end

  # curl runs through a port on an absolute path, never System.cmd, whose
  # executable lookup goes through the file server the second test jams.
  defp healthz(url) do
    started = System.monotonic_time(:millisecond)

    port =
      Port.open({:spawn_executable, "/usr/bin/curl"}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["-sS", "-m", "10", "-w", "\n%{http_code}", url]
      ])

    out = collect(port, "")
    [body, code] = String.split(out, ~r/\n(?=\d{3}$)/)
    {System.monotonic_time(:millisecond) - started, String.to_integer(code), Jason.decode!(body)}
  end

  defp collect(port, out) do
    receive do
      {^port, {:data, data}} -> collect(port, out <> data)
      {^port, {:exit_status, 0}} -> out
      {^port, {:exit_status, status}} -> flunk("curl exited #{status}: #{out}")
    after
      15_000 -> flunk("curl ran past 15 s: #{out}")
    end
  end

  # Whether a Disk reader sits in the open, where a FIFO with no writer holds
  # it, so what follows runs while it waits.
  defp reading? do
    Ontic.Ops.Disk.Tasks
    |> Task.Supervisor.children()
    |> Enum.any?(fn pid ->
      match?(
        {:current_stacktrace, [{:prim_file, call, 2, _} | _]} when call in [:open, :open_nif],
        Process.info(pid, :current_stacktrace)
      )
    end)
  end

  @tag spec: "ontic.platform.reads_never_stall"
  @tag spec: "ontic.platform.stalled_read_shown"
  test "a vault read macOS holds answers stalled on time while File, a page mount and /healthz answer",
       %{conn: conn, dir: dir, url: url} do
    notes = Path.join(Paths.vault_dir(), "notes-#{System.unique_integer([:positive])}")
    File.mkdir_p!(notes)
    File.write!(Path.join(notes, "poller.md"), "Zuri: poll every 45 seconds")
    other = Path.join(dir, "other.txt")
    File.write!(other, "answers")
    held = StuckRead.fifo!(notes, "held.md")

    page =
      Task.async(fn ->
        with_log(fn -> Files.page(%{path: held, name: "held.md", offset: nil}) end)
      end)

    assert RuntimeCase.eventually(&reading?/0)

    {:ok, view, _html} = live(conn, "/projects/triage?tab=handover")
    render_async(view, 2_000)
    assert has_element?(view, "#import-form")

    {elapsed, code, body} = healthz(url)
    assert elapsed < Health.deadline_ms(timeout: @timeout) + 1_000
    assert code == 200
    assert %{"status" => "ok", "pending_migrations" => "ok"} = body

    assert File.read!(other) == "answers"
    assert Task.yield(page, 0) == nil

    {{:error, {{:stalled, _ms}, message}}, log} = Task.await(page, 7_000)
    assert message =~ "Could not read held.md: no answer within 5\u00A0s"
    assert log =~ "reading #{held} had no answer within 5000 ms"

    # The artifact source in that folder fails at once, with the path and why.
    {fast, result} = :timer.tc(Fetch, :artifacts, [notes], :millisecond)
    assert fast < 1_000
    assert {:error, why} = result
    assert why =~ "Could not read #{notes}: no answer within 5\u00A0s"

    StuckRead.release!(held)
    assert {:ok, [%{text: "Zuri: poll every 45 seconds"}]} = Fetch.artifacts(notes)
  end

  @tag spec: "ontic.platform.file_server_watchdog"
  @tag spec: "ontic.platform.reads_never_stall"
  test "a read stuck in the file server logs one error with its path and degrades /healthz until it answers",
       %{dir: dir, url: url} do
    events = [[:ontic, :file_server, :stuck], [:ontic, :file_server, :answered]]
    handler = "file-server-watch-#{System.unique_integer([:positive])}"
    test = self()

    :telemetry.attach_many(
      handler,
      events,
      fn event, _m, meta, _c -> send(test, {event, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    jam = StuckRead.fifo!(dir, "jam")
    reader = spawn(fn -> File.read(jam) end)
    on_exit(fn -> Process.exit(reader, :kill) end)

    log =
      capture_log(fn ->
        start_supervised!({FileServerWatch, interval: 50, threshold: 300})
        assert_receive {[:ontic, :file_server, :stuck], %{serving: serving}}, 5_000
        assert serving == "read_file of #{jam}"

        {elapsed, code, body} = healthz(url)
        assert elapsed < Health.deadline_ms(timeout: @timeout) + 1_000
        assert code == 503
        assert body["failing"] == ["pending_migrations"]
        assert body["file_server"] =~ ~r/\Adegraded: stuck for \d+ s, serving read_file of /
        assert String.ends_with?(body["file_server"], jam)

        # The gate resolves a call's paths past the file server too.
        raw = %{"tool" => "Bash", "command" => "rm notes.md", "cwd" => dir}
        gate = Task.async(fn -> Normalize.call(raw, %{}) end)
        assert {:ok, %{paths: paths}} = Task.yield(gate, 1_000)
        assert Enum.any?(paths, &String.ends_with?(&1, "/notes.md"))

        # Past several intervals the episode still logs once.
        refute_receive {[:ontic, :file_server, :stuck], _}, 300

        StuckRead.unblock(jam)
        assert_receive {[:ontic, :file_server, :answered], %{}}, 5_000
        assert FileServerWatch.health_field() == "ok"
      end)

    assert [line] = log |> String.split("\n") |> Enum.filter(&(&1 =~ "[error]"))

    assert line =~
             "has not answered a File.stat in 300 ms. It is serving read_file of #{jam}, at "

    assert line =~ ":prim_file.read_file/1 < :file_server.handle_call/3"
  end
end
