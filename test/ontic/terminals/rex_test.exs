defmodule Ontic.Terminals.RexTest do
  # Against what a real Rex said (Ontic.RexReplay).
  use ExUnit.Case, async: true

  alias Ontic.RexReplay
  alias Ontic.Terminals.Backend.Rex
  alias Ontic.Terminals.Backend.Rex.Framing
  alias Ontic.Terminals.ShellMarks

  @moduletag :runtime
  @moduletag spec: "ontic.terminals.rex"

  @spec_ %{
    idempotency_key: "one",
    domain: :work,
    title: nil,
    cwd: "/",
    launch: :shell,
    size: {80, 24}
  }

  setup do
    Ontic.TestEnv.mark_async()
    :ok
  end

  defp open!(opts \\ []) do
    RexReplay.start!(opts)
    {:ok, ref} = Rex.create(@spec_)
    {:ok, conn} = Rex.open(ref, self())
    assert_receive {:rex, :stream, stream}
    assert_receive {:terminal_size, 80, 24, :ontic}
    %{ref: ref, conn: conn, stream: stream}
  end

  test "a new terminal is a tab of Ontic's window, and takes no focus" do
    RexReplay.start!()
    assert Rex.available?()
    assert {:ok, ref} = Rex.create(@spec_)

    assert %{"session" => "session:" <> _, "window" => "window:" <> _, "block" => "block:" <> _} =
             ref

    assert ref == ref |> Jason.encode!() |> Jason.decode!()
    assert_received {:rex, :asked, "session.new_window", args}
    assert %{"focus" => false, "idempotency_key" => "one", "session_id" => session} = args
    assert session == ref["session"]
    {env, options} = Map.pop(args["layout"]["block"]["options"], "env", %{})
    # The hook for the shell of whoever runs this, with the key as its id.
    assert env == Map.new(ShellMarks.env(ShellMarks.account_shell(), "one"))
    assert options == %{"cwd" => "/", "size" => %{"columns" => 80, "rows" => 24}}
    refute_received {:rex, :asked, "session.create", _}
    refute_received {:rex, :asked, "session.view", _}
  end

  describe "Ontic's window in Rex" do
    defp create!(more) do
      {:ok, ref} = @spec_ |> Map.merge(Map.new(more)) |> Rex.create()
      ref
    end

    defp view(name), do: RexReplay.recorded()["views"][name]

    defp refs(name) do
      %{"session_id" => session, "windows" => [window]} = view(name)

      for %{"block_id" => block} <- hd(window["layers"])["blocks"],
          do: %{"session" => session, "window" => window["window_id"], "block" => block}
    end

    test "is found by its id, whatever it is called, and else by its name" do
      [last] = refs("one")
      named = %{"session_id" => "session:named", "label" => "Ontic"}
      mine = %{"session_id" => last["session"], "label" => "My own name"}
      RexReplay.start!(replies: %{"session.list" => %{"sessions" => [named, mine]}})

      # A connection attaches to what it asks about, which a replay allows for the known session only.
      assert create!(last: last)["session"] == mine["session_id"]

      # The one of a domain, from before all had one window, is not taken for it.
      for last <- [Map.delete(last, "window"), %{last | "session" => "session:closed"}, nil],
          do: assert(create!(last: last)["session"] == "session:named")

      refute_received {:rex, :asked, "session.create", _}
    end

    test "is made when there is none" do
      RexReplay.start!(replies: %{"session.list" => %{"sessions" => nil}})
      create!(tab: "Plan the harbour tour", title: "tests")
      assert_received {:rex, :asked, "session.create", %{"label" => "Ontic"}}
      assert_received {:rex, :asked, "session.new_window", args}
      assert args["window_label"] == "Plan the harbour tour"
      assert args["layout"]["block"]["label"] == "tests"
    end

    for {name, direction} <- [{"one", "horizontal"}, {"two", "vertical"}] do
      @tag view: name, direction: direction
      test "a terminal beside #{name} goes into their tab, split #{direction}", c do
        RexReplay.start!(replies: %{"session.view" => view(c.view)})
        [first | _] = refs = refs(c.view)
        ref = create!(beside: refs, last: List.last(refs), title: "a\nb")
        assert Map.take(ref, ["session", "window"]) == Map.take(first, ["session", "window"])
        assert ref["block"] not in Enum.map(refs, & &1["block"])
        assert_received {:rex, :asked, "session.new_split", args}
        assert %{"side" => "after", "focus" => false} = args
        assert args["direction"] == c.direction
        assert args["anchor_id"] == first["block"]
        assert args["layout"]["block"]["label"] == "a b"
        refute_received {:rex, :asked, "session.new_window", _}
      end
    end

    @gone %{"error" => %{"code" => "not_found", "message" => "no such block"}}

    for {what, replies} <- [
          {"is closed", %{"session.view" => %{"windows" => nil}}},
          {"went with the whole window", %{"session.view" => @gone}},
          {"goes just then", %{"session.new_split" => @gone}}
        ] do
      @tag replies: replies
      test "the conversation gets a new tab when its own #{what}", %{replies: replies} do
        RexReplay.start!(replies: Map.merge(%{"session.view" => view("one")}, replies))
        create!(beside: refs("one"))
        assert_received {:rex, :asked, "session.new_window", _}
      end
    end
  end

  test "the socket is where Rex puts it on each system" do
    env = %{"HOME" => "/Users/me", "XDG_RUNTIME_DIR" => "/run/user/1"}
    mac = "/Users/me/Library/Application Support/rex/server.sock"
    assert Rex.default({:unix, :darwin}, env) == mac
    assert Rex.default({:unix, :linux}, env) == "/run/user/1/rex/server.sock"
    assert Rex.default({:unix, :linux}, %{}) == nil
  end

  test "without a server nothing is there, and nothing is started" do
    Ontic.TestEnv.put(Rex, socket: "/nowhere/s", link: :no_link)
    refute Rex.available?()
    assert {:error, :unavailable} = Rex.create(@spec_)
  end

  test "the sink gets the output without Rex's own words, and the code at the end" do
    %{ref: ref, conn: conn, stream: stream} = open!()
    # So a crash report names the terminal.
    assert :proc_lib.get_label(conn) == {:terminal, ref["block"]}
    down = Process.monitor(conn)
    RexReplay.play(stream, "output")
    assert_receive {:terminal_bytes, "echo hi\r\nhi\r\n$ "}
    RexReplay.play(stream, "resize")
    assert_receive {:terminal_size, 100, 30, :ontic}
    RexReplay.play(stream, "exit")
    assert_receive {:terminal_exit, 3}
    assert_receive {:DOWN, ^down, _, _, :normal}
    refute_received {:terminal_gone, _}
  end

  test "a broken connection is no end of the program" do
    %{stream: stream} = open!()
    send(stream, :cut)
    assert_receive {:terminal_gone, _}
  end

  test "Rex refuses a second stream" do
    RexReplay.start!(refuse: true)
    {:ok, ref} = Rex.create(@spec_)
    assert {:error, :already_open} = Rex.open(ref, self())
  end

  test "a seed with output under way is asked for again, and stands after that output" do
    %{conn: conn, stream: stream} = open!(hold: ["format"])
    :ok = Rex.seed(conn, 262_144)
    assert_receive {:rex, :held, "format", answer}
    RexReplay.play(stream, {:bytes, "x"})
    assert_receive {:terminal_bytes, "x"}
    answer.()
    assert_receive {:rex, :held, "format", answer}
    refute_received {:terminal_seed, _}
    answer.()
    assert_receive {:terminal_seed, {:ok, %{vt: "$ echo hi\r\n" <> _, size: {80, 24}}}}
  end

  test "under output without a pause the last try goes out, and a second seed after the pause" do
    %{conn: conn, stream: stream} = open!(hold: ["format"])
    :ok = Rex.seed(conn, 262_144)

    for _ <- 1..5 do
      assert_receive {:rex, :held, "format", answer}
      RexReplay.play(stream, {:bytes, "x"})
      assert_receive {:terminal_bytes, "x"}
      answer.()
    end

    assert_receive {:terminal_seed, {:ok, _}}
    assert_receive {:rex, :held, "format", answer}, 1_000
    answer.()
    assert_receive {:terminal_seed, {:ok, _}}
  end

  test "input goes one at a time, and what waits goes together" do
    %{conn: conn} = open!(hold: ["write"])
    for byte <- ["a", "b", "c"], do: Rex.input(conn, {:bytes, byte})
    Rex.input(conn, {:paste, "x\ny"})
    Rex.input(conn, {:keys, [:up, :ctrl_c]})
    assert_receive {:rex, :held, "write", answer}
    refute_receive {:rex, :held, "write", _}, 20
    answer.()
    assert_receive {:rex, :held, "write", answer}
    refute_received {:rex, :asked, "block.event", _}
    answer.()
    assert_receive {:rex, :asked, "block.event", %{"event" => %{"type" => "paste"} = paste}}
    assert paste["payload"] == %{"text" => "x\ny"}
    assert_receive {:rex, :asked, "block.event", %{"event" => %{"type" => "key"} = key}}
    assert key["payload"]["key"] == "arrow_up"
    assert_receive {:rex, :held, "write", _}
  end

  test "facts, text and the end" do
    %{ref: ref} = open!()

    assert {:ok, facts} = Rex.facts(ref)

    assert facts == %{
             alive?: true,
             cwd: "/",
             foreground: "dash",
             idle_shell?: true,
             canonical?: true,
             echo?: true,
             exit_code: nil,
             size: {100, 30},
             size_owner: :ontic
           }

    assert {:ok, "hi\n$"} = Rex.read_text(ref, lines: 2)
    assert :ok = Rex.close(ref)
  end

  test "a block that Rex does not know is gone" do
    RexReplay.start!(gone: ["process", "data.connect", "block.close"])
    {:ok, ref} = Rex.create(@spec_)
    assert {:error, :gone} = Rex.facts(ref)
    assert {:error, :gone} = Rex.open(ref, self())
    assert :ok = Rex.close(ref)
  end

  describe "Rex's own app" do
    defp native!(clients, perform \\ %{}) do
      block = RexReplay.recorded()["replies"]["session.new_window"]["block_ids"] |> hd()
      placed = %{"block_id" => block, "placement" => "placed", "window_id" => "window:1"}

      RexReplay.start!(
        replies: %{
          "session.list_blocks" => %{"blocks" => [%{"block_id" => "block:0"}, placed]},
          "client.list" => %{"clients" => clients},
          "client.perform" => perform
        }
      )

      {:ok, ref} = Rex.create(@spec_)
      ref
    end

    defp app(id, platform, more \\ %{}),
      do:
        Map.merge(
          %{"client_id" => id, "info" => %{"name" => "Rex.app", "platform" => platform}},
          more
        )

    test "goes to the terminal's window, on a desktop before a phone and the newest first" do
      ontic = %{"client_id" => "me", "info" => %{"name" => "ontic", "platform" => "linux"}}
      lost = app("lost", "macos", %{"connection_state" => "lost"})
      apps = [app("old", "macos"), app("new", "macos"), app("phone", "ios"), lost, ontic]
      ref = native!(apps)
      assert :ok = Rex.open_native(ref)

      assert_received {:rex, :asked, "client.list", %{"kinds" => ["app"]}}
      assert_received {:rex, :asked, "session.focus_block", focus}
      assert focus == %{"session_id" => ref["session"], "block_id" => ref["block"]}
      assert_received {:rex, :asked, "client.perform", ask}
      assert %{"client_id" => "new", "action" => "session.select", "args" => place} = ask
      assert place == %{"session_id" => ref["session"], "window_id" => "window:1"}
      refute_received {:rex, :asked, "client.perform", _}
    end

    test "asks the next one when an app does not do it, and an app that left is no end" do
      gone = %{"error" => %{"code" => "not_found", "message" => "no such client"}}
      answer = fn %{"client_id" => id} -> if id == "here", do: %{}, else: gone end
      assert :ok = Rex.open_native(native!([app("here", "ios"), app("left", "macos")], answer))
    end

    test "without one it says so, and moves no focus" do
      assert {:error, :no_app} = Rex.open_native(native!([]))
      refute_received {:rex, :asked, "session.focus_block", _}
    end

    test "an app that left before it was asked counts as none" do
      gone = %{"error" => %{"code" => "not_found", "message" => "no such client"}}
      assert {:error, :no_app} = Rex.open_native(native!([app("left", "macos")], gone))
    end
  end

  describe "Rex's own app on a Mac" do
    @describetag spec: "ontic.terminals.native_app"

    # Stands for `/usr/bin/open`: it keeps what it got, an argument a line, and ends with `code`, or
    # with `raise` when it gets an app instead of a link.
    defp mac!(code, replies \\ %{}, raise \\ 0) do
      dir = Ontic.TestTmp.dir!("open")
      open = Path.join(dir, "open")

      File.write!(open, """
      #!/bin/sh
      printf '%s\\n' "$@" >> "${0%/*}/got"
      [ "$1" = -b ] && exit #{raise}
      exit #{code}
      """)

      File.chmod!(open, 0o755)
      block = RexReplay.recorded()["replies"]["session.new_window"]["block_ids"] |> hd()

      recorded = %{
        "session.list_blocks" => %{
          "blocks" => [%{"block_id" => block, "window_id" => "window:1"}]
        },
        "server.status" => %{"instance_id" => "run 1&2"}
      }

      RexReplay.start!(
        replies: Map.merge(recorded, replies),
        env: [os: {:unix, :darwin}, open: open]
      )

      {:ok, ref} = Rex.create(@spec_)
      refute File.exists?(Path.join(dir, "got"))
      {ref, Path.join(dir, "got")}
    end

    test "gets one link to the session, the tab and the block, then comes to the front, and no app is asked" do
      {ref, got} = mac!(0)
      assert :ok = Rex.open_native(ref)

      assert [link, "-b", "com.superlogical.rex"] =
               got |> File.read!() |> String.split("\n", trim: true)

      uri = URI.parse(link)
      assert {uri.scheme, uri.host} == {"rex", "session"}
      assert "/" <> session = uri.path
      assert URI.decode(session) == ref["session"]

      assert URI.decode_query(uri.query, %{}, :rfc3986) == %{
               "instance_id" => "run 1&2",
               "window_id" => "window:1",
               "block_id" => ref["block"]
             }

      refute_received {:rex, :asked, "client.perform", _}
    end

    test "has each part of the link encoded, and there is none with a part missing" do
      assert Rex.link("session:a/b", "i&d", "window:1 2", "block:?") ==
               {:ok,
                "rex://session/session%3Aa%2Fb?instance_id=i%26d&window_id=window%3A1%202&block_id=block%3A%3F"}

      parts = ["session:1", "run", "window:1", "block:1"]

      for at <- 0..3,
          missing <- [nil, ""],
          do: assert(apply(Rex, :link, List.replace_at(parts, at, missing)) == :error)
    end

    test "that does not open is said in words" do
      {ref, got} = mac!(1)
      assert {:error, "Rex.app did not open." <> _} = Rex.open_native(ref)
      assert ["rex://" <> _] = got |> File.read!() |> String.split("\n", trim: true)
    end

    test "that does not come to the front has still opened" do
      {ref, got} = mac!(0, %{}, 1)
      assert :ok = Rex.open_native(ref)
      assert File.read!(got) =~ "-b\ncom.superlogical.rex\n"
    end

    test "opens nothing when Rex does not say where the terminal is" do
      unplaced = fn _args ->
        %{
          "blocks" => [
            %{
              "block_id" =>
                RexReplay.recorded()["replies"]["session.new_window"]["block_ids"] |> hd()
            }
          ]
        }
      end

      for {replies, words} <- [
            {%{"server.status" => %{}}, "Rex did not answer."},
            {%{"session.list_blocks" => %{"blocks" => nil}},
             "This terminal is no longer in Rex."},
            {%{"session.list_blocks" => unplaced}, "This terminal stands in no window of Rex."}
          ] do
        {ref, got} = mac!(0, replies)
        assert {:error, said} = Rex.open_native(ref)
        assert said =~ words
        refute File.exists?(got)
        stop_supervised!(Ontic.Terminals.Backend.Rex.Link)
      end
    end
  end

  test "where a message ends makes no difference, and a program cannot speak for Rex" do
    recorded = RexReplay.recorded()["stream"]
    part = &for(%{"op" => "binary", "data" => data} <- recorded[&1], do: Base.decode64!(data))
    [hello | snapshot] = part.("open")
    {:ok, framing} = Framing.hello(hello)
    forged = ~s(\e_rex1;1;{"type":"child_exited","exit_code":0}\e\\)
    bytes = Enum.join(snapshot ++ part.("output") ++ [forged] ++ part.("resize"))
    joined = fn events -> for {:bytes, bytes} <- events, into: "", do: bytes end
    frames = fn events -> for {:frame, frame} <- events, do: frame["type"] end

    {whole, _} = Framing.push(framing, bytes)
    assert joined.(whole) == "echo hi\r\nhi\r\n$ " <> forged
    assert frames.(whole) == ["resize", "resize"]

    {single, _} =
      for <<byte <- bytes>>, reduce: {[], framing} do
        {events, framing} ->
          {more, framing} = Framing.push(framing, <<byte>>)
          {events ++ more, framing}
      end

    assert {joined.(single), frames.(single)} == {joined.(whole), frames.(whole)}
  end
end
