defmodule Ontic.Harness.ProbeTest do
  # async: false -- the waits after failed starts are one :persistent_term for the whole node.
  use ExUnit.Case, async: false

  @moduletag :harness
  @moduletag spec: "ontic.harness.probe.req.no_leftovers"

  import Ontic.RuntimeCase, only: [eventually: 1]

  alias Ontic.Canary
  alias Ontic.Harness.Codex
  alias Ontic.Harness.Models.Refresh
  alias Ontic.Harness.Probe

  # A program the system holds back: it writes nothing and never exits by itself. Its
  # child stands for the rest of its process group.
  setup do
    dir = Ontic.TestTmp.dir!("probe")
    exe = Path.join(dir, "codex")
    pids = Path.join(dir, "pids")
    File.write!(pids, "")
    File.write!(exe, "#!/bin/sh\nsleep 600 &\necho $! $$ >> '#{pids}'\nwait\n")
    File.chmod!(exe, 0o755)
    on_exit(&Probe.retry/0)

    %{
      dir: dir,
      exe: exe,
      starts: fn -> pids |> File.read!() |> String.split("\n", trim: true) end
    }
  end

  defp alive(starts) do
    for start <- starts.(), pid <- String.split(start), alive?(pid), do: pid
  end

  defp alive?(pid),
    do: match?({_, 0}, System.cmd("/bin/kill", ["-0", pid], stderr_to_stdout: true))

  test "a probe whose caller is killed leaves nothing, ten rounds over", ctx do
    for round <- 1..10 do
      {caller, ref} = spawn_monitor(fn -> Refresh.hooks(ctx.exe, [], ctx.dir) end)
      assert eventually(fn -> length(ctx.starts.()) == round end)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^ref, :process, ^caller, :killed}
    end

    assert eventually(fn -> alive(ctx.starts) == [] end)
  end

  test "a schema that never finishes ends with its whole group", ctx do
    File.write!(ctx.exe, """
    #!/bin/sh
    if [ "$2" = generate-json-schema ]; then
      sleep 600 &
      echo $! $$ >> '#{ctx.dir}/pids'
      wait
    fi
    read -r _; echo '{"id":1,"result":{"userAgent":"codex/0.180.0 (test)"}}'
    """)

    assert %{version: "0.180.0", differences: [_unfinished]} =
             Codex.Canary.run(executable: ctx.exe, home: ctx.dir, timeout: 500)

    assert length(ctx.starts.()) == 1
    assert eventually(fn -> alive(ctx.starts) == [] end)
  end

  test "failed starts in a row make the background probes wait, longer each time", ctx do
    minute = 60_000_000
    ask = fn answer, now -> Probe.background(ctx.exe, fn -> answer end, &(&1 == :ok), now) end

    assert ask.(:failed, 0) == :failed
    assert ask.(:failed, minute) == :failed
    assert ask.(:ok, 5 * minute) == :waiting

    # 5, 10, 20, 40, then never more than 60 minutes.
    Enum.reduce([5, 10, 20, 40, 60, 60], minute, fn wait, failed ->
      assert ask.(:ok, failed + wait * minute - 1_000_000) == :waiting
      next = failed + wait * minute + 1_000_000
      assert ask.(:failed, next) == :failed
      next
    end)
  end

  test "the third protocol check in a row of a silent program waits and starts nothing", ctx do
    key = {Canary, :codex}
    before = :persistent_term.get(key, nil)
    on_exit(fn -> :persistent_term.put(key, before) end)
    :persistent_term.put(key, nil)

    # This one says nothing either and leaves when nobody talks to it, so no check waits to
    # end it. The last check has the one that has to be ended.
    held_back = File.read!(ctx.exe)
    File.write!(ctx.exe, "#!/bin/sh\necho $$ >> '#{ctx.dir}/pids'\nexec cat >/dev/null\n")

    # A day apart, so the last result is never fresh by its age.
    check = fn day ->
      now = DateTime.add(DateTime.utc_now(), day, :day)
      Canary.refresh(:codex, now, executable: ctx.exe, home: ctx.dir, timeout: 200)
    end

    assert %{status: :no_answer} = check.(0)
    assert %{status: :no_answer} = last = check.(2)
    assert check.(4) == :fresh
    assert length(ctx.starts.()) == 2
    assert Canary.latest(:codex) == last

    File.write!(ctx.exe, held_back)
    Probe.retry()
    assert %{status: :no_answer} = check.(4)
    assert length(ctx.starts.()) == 3
    assert eventually(fn -> alive(ctx.starts) == [] end)
  end

  test "an answer, a new program file and the owner's tap each end the wait", ctx do
    ask = fn answer, now -> Probe.background(ctx.exe, fn -> answer end, &(&1 == :ok), now) end

    fail = fn ->
      for now <- [0, 1_000_000], do: ask.(:failed, now)
      assert ask.(:ok, 2_000_000) == :waiting
    end

    fail.()
    assert ask.(:ok, 600_000_000) == :ok
    assert ask.(:failed, 601_000_000) == :failed
    assert ask.(:ok, 602_000_000) == :ok

    fail.()
    Probe.retry()
    assert ask.(:ok, 3_000_000) == :ok

    fail.()
    File.write!(ctx.exe, "#!/bin/sh\n")
    assert ask.(:ok, 3_000_000) == :ok
  end

  test "probes that fail side by side count once", ctx do
    test = self()

    probe = fn ->
      send(test, {:asking, self()})
      receive do: (:go -> :failed)
    end

    tasks =
      for _ <- 1..3,
          do: Task.async(fn -> Probe.background(ctx.exe, probe, &(&1 == :ok)) end)

    asking =
      for _ <- tasks do
        assert_receive {:asking, pid}
        pid
      end

    Enum.each(asking, &send(&1, :go))
    Task.await_many(tasks)

    assert Probe.background(ctx.exe, fn -> :ok end, &(&1 == :ok)) == :ok
  end

  test "what a session asks before it starts never waits", ctx do
    later = System.monotonic_time(:microsecond)

    for now <- [later - 1_000_000, later],
        do: Probe.background(ctx.exe, fn -> :failed end, fn _ -> false end, now)

    assert Refresh.account(ctx.exe, []) == {:error, :waiting}
    assert Canary.refresh(:codex, DateTime.utc_now(), executable: ctx.exe) == :fresh
    assert ctx.starts.() == []

    {caller, _ref} = spawn_monitor(fn -> Refresh.hooks(ctx.exe, [], ctx.dir) end)
    assert eventually(fn -> length(ctx.starts.()) == 1 end)
    Process.exit(caller, :kill)
    assert eventually(fn -> alive(ctx.starts) == [] end)
  end
end
