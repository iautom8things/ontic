defmodule Ontic.Host.TmuxTerminalsHostTest do
  # The tmux backend with a real tmux, where the host has one. The server is named after this
  # run's state folder, so it is never the owner's nor another Ontic's.
  use ExUnit.Case, async: false

  alias Ontic.Terminals.Backend
  alias Ontic.Terminals.Backend.Tmux
  alias Ontic.Terminals.Backend.Tmux.Server

  @moduletag :host
  @moduletag timeout: 60_000
  unless Tmux.available?(), do: @moduletag(skip: "no tmux 3.2 or newer")

  setup do
    on_exit(fn ->
      {:ok, socket} =
        with {:error, _} <- Server.run(["display-message", "-p", "\#{socket_path}"]),
             do: {:ok, ""}

      Server.run(["kill-server"])
      # tmux leaves it.
      if socket != "", do: File.rm(String.trim(socket))
    end)

    {:ok, cwd: Ontic.TestTmp.dir!("tmux #(touch ran) $HOME %h")}
  end

  defp create!(cwd, launch \\ {:command, ["/bin/sh"]}) do
    spec = %{
      idempotency_key: Ecto.UUID.generate(),
      domain: :work,
      title: nil,
      cwd: cwd,
      launch: launch,
      size: {80, 24}
    }

    {:ok, ref} = Tmux.create(spec)
    assert {:ok, ^ref} = Tmux.create(spec)
    ref
  end

  defp open!(ref) do
    {:ok, conn} = Tmux.open(ref, self())
    conn
  end

  defp type(conn, text), do: :ok = Tmux.input(conn, {:bytes, text})

  # What arrives until it holds "text".
  defp until(text, got \\ "") do
    if got =~ text do
      got
    else
      assert_receive {:terminal_bytes, bytes}, 5_000
      until(text, got <> bytes)
    end
  end

  defp seed(conn) do
    :ok = Tmux.seed(conn, 256 * 1024)
    seeded("")
  end

  defp seeded(before) do
    receive do
      {:terminal_bytes, bytes} -> seeded(before <> bytes)
      {:terminal_seed, {:ok, seed}} -> {before, seed}
    after
      5_000 -> flunk("no seed")
    end
  end

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("it did not happen")
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  @tag spec: "ontic.terminals.tmux"
  test "a terminal goes on without a sink, and a folder's name runs nothing", %{cwd: cwd} do
    ref = create!(cwd)
    conn = open!(ref)
    assert {:error, :already_open} = Tmux.open(ref, self())
    type(conn, "echo one-$((1+1)); pwd\n")
    until("one-2")
    GenServer.stop(conn)

    assert {:ok, %{alive?: true, cwd: ^cwd, size: {80, 24}}} = Tmux.facts(ref)
    refute File.exists?(Path.join(cwd, "ran"))
    {:ok, text} = Tmux.read_text(ref, lines: 5)
    assert text =~ "one-2\n"

    {_before, %{vt: vt, size: {80, 24}}} = ref |> open!() |> seed()
    assert vt =~ "one-2"
  end

  @tag spec: "ontic.terminals.tmux"
  test "the seed and the output around it make one whole", %{cwd: cwd} do
    conn = cwd |> create!() |> open!()
    type(conn, "seq 1 60000\n")
    until("\n500\r\n")
    {before, %{vt: vt}} = seed(conn)
    later = until("60000\r\n")

    rows = vt |> String.replace(~r/\e\[[\d;?]*[A-Za-z]|\e\)0/, "") |> String.split("\r\n")
    last = rows |> Enum.reject(&(String.trim(&1) == "")) |> List.last() |> String.trim()
    assert String.ends_with?(String.trim_trailing(before), last)

    # The next number follows, or the rest of this one.
    [first, second | _] = String.split(later, "\r\n", trim: true)
    next = &(&1 |> String.to_integer() |> Kernel.+(1) |> to_string())
    assert first == next.(last) or second == next.(last <> first)
  end

  @tag spec: "ontic.terminals.tmux"
  test "every byte arrives, and a paste is one paste", %{cwd: cwd} do
    conn = cwd |> create!() |> open!()
    type(conn, "stty raw -echo; printf '\\033[?2004hgo-%s' $((1+1)); cat -v\n")
    until("go-2")
    type(conn, :binary.list_to_bin(Enum.to_list(0..255)))
    assert until("M-^?") =~ "^@^A^B^C^D^E"
    type(conn, String.duplicate("x", 65_535) <> "Z")
    assert until("Z") =~ String.duplicate("x", 65_535)
    :ok = Tmux.input(conn, {:paste, "a \"$HOME\" #(x) \\ é\n\e[201~b;"})
    assert until("^[[201~") =~ "^[[200~a \"$HOME\" #(x) \\ M-CM-)^M[201~b;^[[201~"
    :ok = Tmux.input(conn, {:keys, [:up, :ctrl_c, :enter, :y, :space, :esc]})
    until("^[[A^C^My ^[")
  end

  @tag spec: "ontic.terminals.tmux_hidden_input"
  test "a hidden prompt and an idle shell show in the facts", %{cwd: cwd} do
    ref = create!(cwd, {:command, ["/bin/bash", "--norc", "--noprofile"]})
    conn = open!(ref)
    idle? = fn -> match?({:ok, %{idle_shell?: true, foreground: "bash"}}, Tmux.facts(ref)) end
    eventually(idle?)
    {:ok, facts} = Tmux.facts(ref)
    refute Backend.hidden_input?(facts)

    type(conn, "sh -c 'stty -echo; read secret; stty echo'\r")
    eventually(fn -> match?({:ok, %{canonical?: true, echo?: false}}, Tmux.facts(ref)) end)
    assert {:ok, %{idle_shell?: false} = facts} = Tmux.facts(ref)
    assert Backend.hidden_input?(facts)
    type(conn, "\r")
    eventually(idle?)
  end

  @tag spec: "ontic.terminals.tmux"
  test "the size changes, and the end comes with the last words and the code", %{cwd: cwd} do
    ref = create!(cwd)
    conn = open!(ref)
    :ok = Tmux.resize(conn, {100, 30}, :request)
    assert_receive {:terminal_size, 100, 30, :ontic}, 5_000
    type(conn, "echo last words; exit 5\n")
    assert until("\ec") =~ "last words"

    assert_receive {:terminal_exit, 5}, 5_000
    assert {:error, :gone} = Tmux.facts(ref)
    assert {:error, :gone} = Tmux.input(conn, {:bytes, "x"})
    assert :ok = Tmux.close(ref)
  end

  @tag spec: "ontic.terminals.tmux"
  test "a narrower screen keeps its top line while it has empty rows", %{cwd: cwd} do
    long = "To run a command as administrator (user root), use sudo <command>."
    print = "printf '#{long}\\nSee man sudo_root for details.\\n'; exec cat"
    ref = create!(cwd, {:command, ["/bin/sh", "-c", print]})
    conn = open!(ref)
    assert eventually(fn -> match?({_, %{vt: vt}} when is_binary(vt), seed(conn)) end)
    assert eventually(fn -> elem(seed(conn), 1).vt =~ "details" end)

    above = fn ->
      Server.run([
        "display-message",
        "-p",
        "-t",
        "=" <> ref["session"] <> ":",
        "\#{history_size}"
      ])
    end

    # Two sizes at once, as a window that is dragged, and the last one counts.
    :ok = Tmux.resize(conn, {60, 38}, :request)
    :ok = Tmux.resize(conn, {52, 38}, :request)
    {_before, seed} = seeded("")
    assert seed.size == {52, 38}
    assert {:ok, "0\n"} = above.()
    assert {:ok, %{size: {52, 38}}} = Tmux.facts(ref)
    refute_receive {:terminal_seed, _}, 300

    # Of a long line further down tmux keeps the rows above, and nobody begins again.
    print = "printf '#{long}\\nSee\\n#{String.duplicate("p", 130)}'; exec cat"
    other = create!(cwd, {:command, ["/bin/sh", "-c", print]})
    follower = open!(other)
    assert eventually(fn -> elem(seed(follower), 1).vt =~ "ppp" end)
    :ok = Tmux.resize(follower, {52, 38}, :request)
    refute_receive {:terminal_seed, _}, 300

    # A screen that is full has to let them go.
    type(conn, Enum.map_join(1..60, "\n", &"row #{&1}") <> "\n")
    until("row 60")
    {:ok, rows} = above.()
    assert rows != "0\n"
    :ok = Tmux.resize(conn, {48, 38}, :request)
    refute_receive {:terminal_seed, _}, 300
  end

  test "a program that ended unwatched keeps its code, and a close says so", %{cwd: cwd} do
    other = create!(cwd)
    ref = create!(cwd, {:command, ["/bin/sh", "-c", "echo bye; kill -9 $$"]})
    eventually(fn -> match?({:ok, %{alive?: false}}, Tmux.facts(ref)) end)
    open!(ref)
    assert until("\ec") =~ "bye"
    assert_receive {:terminal_exit, 137}, 5_000

    open!(other)
    assert :ok = Tmux.close(other)
    assert_receive {:terminal_exit, nil}, 5_000
    assert {:error, :gone} = Tmux.open(other, self())
  end

  @tag spec: "ontic.terminals.tmux"
  test "a server that dies leaves the terminal gone, not ended", %{cwd: cwd} do
    ref = create!(cwd)
    conn = open!(ref)
    type(conn, "echo ready\n")
    until("ready")
    {:ok, out} = Server.run(["display-message", "-p", "\#{pid} \#{socket_path}"])
    [pid, socket] = String.split(out)
    {_, 0} = System.cmd("kill", ["-9", pid])
    assert_receive {:terminal_gone, _why}, 5_000
    File.rm!(socket)
  end

  @tag spec: "ontic.terminals.tmux_apart"
  test "nothing of Ontic's own environment is in the terminal", %{cwd: cwd} do
    System.put_env("ONTIC_TEST_SECRET", "hunter2")
    on_exit(fn -> System.delete_env("ONTIC_TEST_SECRET") end)
    ref = create!(cwd, :shell)
    conn = open!(ref)
    type(conn, "env > seen; echo written-$((40+2))\r")
    until("written-42")
    seen = File.read!(Path.join(cwd, "seen"))
    for own <- ~w(ONTIC_ hunter2 MIX_ RELEASE_ TMUX), do: refute(seen =~ own)
    assert seen =~ "TERM=xterm-256color\n"
    assert seen =~ "COLORTERM=truecolor\n"
  end
end
