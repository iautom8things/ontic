defmodule Ontic.Terminals.TmuxTest do
  # Without a tmux: what it wrote is in test/fixtures/tmux, recorded from version 3.4. The
  # backend with a real one is in test/host/tmux_terminals_host_test.exs.
  use ExUnit.Case, async: true

  alias Ontic.Terminals.Backend.Tmux
  alias Ontic.Terminals.Backend.Tmux.{Conn, Screen, Server, Stream}
  alias Ontic.Terminals.ShellMarks

  @moduletag :runtime

  @recorded "../../fixtures/tmux/control-3.4.txt" |> Path.expand(__DIR__) |> File.read!()

  defp events(data), do: "%0" |> Stream.new() |> Stream.feed(data) |> elem(0)

  # The answers to the two seeds of the recording, five each.
  defp seeds do
    replies = for {:reply, :ok, lines} <- events(@recorded), do: lines
    {Enum.slice(replies, 1, 5), Enum.slice(replies, 7, 5)}
  end

  @tag spec: "ontic.terminals.tmux"
  test "the stream gives output, sizes, answers and the end in their order" do
    events = events(@recorded)
    assert {:output, output} = Enum.find(events, &match?({:output, _}, &1))
    assert output == "\r\n\e[?1049h\e[?1000h\e[2;3Hfull\e[?25l\e[3"
    assert [_sent, {:size, 30, 5}, error, _closed, {:exit, ""}] = Enum.take(events, -5)
    assert error == {:reply, :error, ["parse error: unknown command: bogus"]}
  end

  @tag spec: "ontic.terminals.tmux"
  test "the stream may be cut anywhere" do
    whole = events(@recorded)

    for size <- [1, 7, 100] do
      {events, _stream} =
        @recorded
        |> :binary.bin_to_list()
        |> Enum.chunk_every(size)
        |> Enum.flat_map_reduce(Stream.new("%0"), &Stream.feed(&2, :binary.list_to_bin(&1)))

      assert joined(events) == joined(whole)
    end
  end

  defp joined(events) do
    events
    |> Enum.chunk_by(&output?/1)
    |> Enum.flat_map(fn
      [{:output, _} | _] = pieces -> [{:output, Enum.map_join(pieces, &elem(&1, 1))}]
      others -> others
    end)
  end

  defp output?(event), do: match?({:output, _}, event)

  @tag spec: "ontic.terminals.tmux"
  test "every byte survives, and lines of a screen are no notices" do
    escaped = for byte <- 0..255, into: "", do: escape(byte)

    assert events("%output %0 #{escaped}\n") == [
             output: :binary.list_to_bin(Enum.to_list(0..255))
           ]

    assert events("%output %9 x\n%output %0 a\n%pause %0\n%output %0 b\n") == [output: "ab"]

    fake = "%begin 1 5 1\n%output %0 x\n%end 1 4 1\n%exit\n%end 1 5 1\n"
    assert [{:reply, :ok, ["%output %0 x", "%end 1 4 1", "%exit"]}] = events(fake)
  end

  defp escape(byte) when byte < ?\s or byte == ?\\,
    do: "\\" <> (byte |> Integer.to_string(8) |> String.pad_leading(3, "0"))

  defp escape(byte), do: <<byte>>

  @tag spec: "ontic.terminals.tmux"
  test "a seed draws the scrollback, the colors of each line and the cursor" do
    {seed, _} = seeds()
    {:ok, %{vt: vt, size: {20, 4}}} = Screen.seed(seed, 10_000)

    assert vt ==
             "\e)0" <>
               Enum.join(
                 [
                   "one\e[1m\e[41m red\e[m\x0f",
                   # It starts with the color of the line before. Map order decides which is first.
                   "\e[41m\e[1mtwo\e[0m plain\e[m\x0f",
                   "a\\b     c é",
                   "12345678901234567890",
                   "1234567890",
                   "\x0elqk\x0f",
                   "\e[32mgreen\e[39m"
                 ],
                 "\r\n"
               ) <> "\e[4;6H"

    # The oldest lines go first, and the screen itself always stays.
    {:ok, %{vt: short}} = Screen.seed(seed, 1)
    assert "\e)012345678901234567890\r\n" <> _ = short
  end

  @tag spec: "ontic.terminals.tmux"
  test "a seed of a full-screen program keeps the screen below, the modes and a cut sequence" do
    {_, seed} = seeds()
    {:ok, %{vt: vt}} = Screen.seed(seed, 10_000)
    [below, above] = String.split(vt, "\e[?1049h")
    assert String.ends_with?(below, "\e[32mgreen\e[39m\r\n\e[4;1H")
    assert above == "\e[H\r\n  \e[32mfull\e[39m\r\n\r\n\e[?1000h\e[?25l\e[2;7H\e[3"
  end

  @tag spec: "ontic.terminals.tmux"
  test "a seed of a pane that is gone is an error" do
    blank = [String.duplicate("|", 21)]
    assert {:error, :gone} = Screen.seed([blank, [], [], [], []], 100)
  end

  @tag spec: "ontic.terminals.tmux"
  test "input is bytes in hex, and a paste holds no escape character" do
    assert Conn.input_commands({:bytes, "é\n"}, "%0") == [["send-keys -t %0 -H C3 A9 0A"]]
    assert length(Conn.input_commands({:bytes, String.duplicate("x", 2_500)}, "%0")) == 3
    assert Conn.input_commands({:bytes, ""}, "%0") == []

    assert [[set, "paste-buffer -d -p -b ontic -t %0"]] =
             Conn.input_commands({:paste, "a\"$b\e[201~\r\nc"}, "%0")

    assert set == ~S(set-buffer -b ontic "a\042\044b\133201\176\012c")
    assert Conn.input_commands({:keys, [:ctrl_c, :up]}, "%0") == [["send-keys -t %0 C-c Up"]]
  end

  @tag spec: "ontic.terminals.tmux"
  test "a folder's name is no format, and the size is set for this window alone" do
    spec = %{cwd: "/a/#(touch b)", launch: {:command, ["vim", "x y"]}, size: {90, 20}}
    args = Tmux.new_session_args("ontic_k", spec)
    assert "/a/##(touch b)" in args
    assert ["/usr/bin/env" | _] = Enum.drop_while(args, &(&1 != "/usr/bin/env"))
    assert ~w(-w -t =ontic_k: window-size manual) == Enum.take(args, -5)
  end

  @tag spec: "ontic.terminals.codes"
  test "the owner's shell starts with the hook, and with no shell before it" do
    spec = %{idempotency_key: "k", cwd: "/", launch: :shell, size: {90, 20}}
    args = Tmux.new_session_args("ontic_k", spec)

    if shell = ShellMarks.shell() do
      assert [_env, "-u", "TMUX" | rest] = Enum.drop_while(args, &(&1 != "/usr/bin/env"))
      assert [^shell, "-l", ";" | _] = Enum.drop(rest, 6)
      env = Map.new(Server.environment())
      for {name, value} <- ShellMarks.env(shell, "k", env), do: assert("#{name}=#{value}" in args)
    end
  end

  @tag spec: "ontic.terminals.tmux"
  test "a session tmux does not have is gone, though tmux answers" do
    assert {:error, :gone} = Tmux.read_state("||||||||||", "ontic_k")
    line = "ontic_k|%3|0|||80|24|77|/dev/pts/1|sh|/a|b \\$HOME\n"
    assert {:ok, state} = Tmux.read_state(line, "ontic_k")
    assert %{:pane => "%3", "pane_current_path" => "/a|b $HOME"} = state

    assert Server.reason("no server running on /tmp/x") == :gone
    assert Server.reason("can't find session: a") == :gone
    assert Server.reason("duplicate session: a\n") == "duplicate session: a"
  end

  @tag spec: "ontic.terminals.tmux"
  test "the exit code is a shell's, and the version must be 3.2" do
    assert Tmux.exit_code("3", "") == 3
    assert Tmux.exit_code("", "9") == 137
    assert Tmux.exit_code("", "") == nil

    for version <- ["tmux 3.2a", "tmux next-3.9", "tmux 4.0"],
        do: assert(Tmux.new_enough?(version))

    for version <- ["tmux 3.1c", "tmux master"], do: refute(Tmux.new_enough?(version))
  end

  @tag spec: "ontic.terminals.tmux_hidden_input"
  test "stty tells how a terminal takes input, on Linux and on macOS" do
    linux = "speed 38400 baud; line = 0;\nisig icanon iexten -echo echoe echok -echonl\n"
    macos = "lflags: -icanon isig iexten echo echoe -echok echoke\n\t-echonl echoctl\n"
    assert Tmux.read_input_mode(linux) == {true, false}
    assert Tmux.read_input_mode(macos) == {false, true}
    assert Tmux.read_input_mode("stty: no such device") == {:unknown, :unknown}
  end

  @tag spec: "ontic.terminals.tmux_apart"
  test "a server belongs to one installation, and its environment names nothing of Ontic's" do
    assert Server.name() =~ ~r/\Aontic-[0-9a-f]{12}\z/
    {"/usr/bin/env", ["-i" | args]} = Server.command(["ls"])
    assert ["-L", name, "-f", "/dev/null", "-u", "ls"] = Enum.take(args, -6)
    assert name == Server.name()
    for {variable, _value} <- Server.environment(), do: refute(variable =~ ~r/^(ONTIC|MIX|PG)/)
  end
end
