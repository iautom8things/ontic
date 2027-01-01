defmodule Ontic.Fleet.Copies.TranscriptPullTest do
  # The transcripts of a temporary machine, from their files to the copies on the machine that
  # stays.
  # Both ends run here and answer through the real routes.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.platform.copy_transcripts"

  import Ecto.Query, only: [from: 2]
  import Ontic.ToolsHelpers, only: [session!: 2]

  alias Ontic.{Agents, FleetStub, Instances, Paths, Repo, TestEnv}
  alias Ontic.Pending.Item
  alias Ontic.Sessions.Session
  alias Ontic.Fleet.Copies.{KeptFile, Pieces, Receipt, Room, Run, TranscriptPull}
  alias Ontic.Fleet.{Protocol, Served}

  @both [:work, :personal]
  @piece Pieces.bytes()
  @gb 1_000_000_000

  setup do
    Ontic.ToolsHelpers.clean_secrets(%{})
    Ontic.ToolsHelpers.seed!()
    FleetStub.use_stub!()
    root = Ontic.TestTmp.dir!("copies")
    TestEnv.put(Paths, Keyword.put(Ontic.Env.fetch!(Paths), :state, Path.join(root, "state")))
    free!(100)
    link!()
    {:ok, home: Path.join(root, "claude")}
  end

  defp free!(gb), do: TestEnv.put(Room, free: fn -> gb * @gb end)

  defp link!(entry \\ %{}) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))

    entry =
      Map.merge(
        %{name: "annex", ssh_target: "me@annex", allowed_domains: @both, accepts_offload: true},
        entry
      )

    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
  end

  defp transcript!(home, text, attrs \\ %{}) do
    id = Ecto.UUID.generate()
    path = Path.join([home, "projects", "-srv-birch", id <> ".jsonl"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
    session!(home, id, attrs)
    {"claude:" <> id, path}
  end

  defp session!(home, id, attrs) do
    pointer = %{"harness" => "claude", "home" => home, "id" => id}

    session!(
      Agents.get("triage-pm"),
      Map.merge(
        %{harness: :claude, domain: :work, harness_session_id: id, pointer: pointer, turn: 0},
        attrs
      )
    )
  end

  # Lines that do not pack to nothing, `bytes` long in all.
  defp lines(bytes, seed \\ 1) do
    :rand.seed(:exsss, {seed, 2, 3})
    (div(bytes * 3, 4) + 3) |> :rand.bytes() |> Base.encode64() |> binary_part(0, bytes)
  end

  defp online!(change \\ fn _act, _asked, answer -> answer end) do
    test = self()

    FleetStub.online!("annex", %{"protocol_version" => Protocol.version()}, fn conn ->
      "/peer/v1/operator/copies/" <> act = conn.request_path
      act = Path.basename(act)
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      asked = Jason.decode!(body)
      send(test, {:asked, act, asked["n"]})
      change.(act, asked, as_temporary(conn, body))
    end)
  end

  defp as_temporary(conn, body) do
    Served.learn_keeps("annex", ["yes"])
    TestEnv.put(Instances.Config, domains: @both, lifetime: :temporary)

    Phoenix.ConnTest.build_conn(:post, conn.request_path, body)
    |> Map.put(:req_headers, conn.req_headers)
    |> Map.put(:host, "127.0.0.1")
    |> put_req_header("x-ontic-peer", "annex")
    |> OnticWeb.AgentEndpoint.call(OnticWeb.AgentEndpoint.init([]))
    |> then(&Plug.Conn.send_resp(copy_headers(conn, &1), &1.status, &1.resp_body))
  after
    TestEnv.put(Instances.Config, domains: @both, lifetime: :lasting)
  end

  defp copy_headers(conn, answer), do: %{conn | resp_headers: answer.resp_headers}

  defp pieces_asked(seen \\ []) do
    receive do
      {:asked, "piece", n} -> pieces_asked([n | seen])
      {:asked, _act, _n} -> pieces_asked(seen)
    after
      0 -> Enum.reverse(seen)
    end
  end

  defp copy(key),
    do: "annex" |> KeptFile.stream!("transcript", key) |> Enum.into([]) |> IO.iodata_to_binary()

  defp receipt(key), do: Repo.one(from r in Receipt, where: r.keeper == "annex" and r.key == ^key)

  test "a transcript arrives whole, and one that grew goes on where it stopped", ctx do
    text = lines(2 * @piece + 1_000)
    {key, path} = transcript!(ctx.home, text)
    online!()

    assert {:ok, bytes} = TranscriptPull.run("annex", key)
    assert bytes > 0
    assert pieces_asked() == [0, 1, 2]
    assert copy(key) == text
    list = KeptFile.list("annex", "transcript", key)
    assert %{harness: "claude", domain: :work, folder: "-srv-birch"} = list
    assert list.name == Path.basename(path)
    assert receipt(key).version == to_string(byte_size(text))
    assert receipt(key).sha256 == Pieces.sha(KeptFile.text(list))

    # Nothing new: no piece goes over the link.
    assert TranscriptPull.run("annex", key) == {:ok, 0}
    assert pieces_asked() == []

    more = lines(@piece, 2)
    File.write!(path, more, [:append])
    assert {:ok, _bytes} = TranscriptPull.run("annex", key)
    assert pieces_asked() == [2, 3]
    assert copy(key) == text <> more
    assert receipt(key).version == to_string(byte_size(text <> more))
  end

  test "a run that breaks off goes on with what is missing, and sends no receipt before", ctx do
    text = lines(2 * @piece + 1_000)
    {key, _path} = transcript!(ctx.home, text)
    Process.put(:broken, true)

    online!(fn act, asked, answer ->
      if act == "piece" and asked["n"] == 2 and Process.get(:broken),
        do: %{answer | status: 503},
        else: answer
    end)

    assert {:error, "annex is restarting or away."} = TranscriptPull.run("annex", key)
    assert receipt(key) == nil
    assert KeptFile.list("annex", "transcript", key) == nil
    assert pieces_asked() == [0, 1, 2]

    Process.put(:broken, false)
    assert {:ok, _bytes} = TranscriptPull.run("annex", key)
    assert pieces_asked() == [2]
    assert copy(key) == text
  end

  test "a piece that is missing or damaged here goes once more", ctx do
    text = lines(3 * @piece)
    {key, _path} = transcript!(ctx.home, text)
    online!()
    {:ok, _bytes} = TranscriptPull.run("annex", key)
    pieces_asked()

    dir = Path.join([Paths.copies_dir("annex"), "transcript" | String.split(key, ":")])
    File.rm!(Path.join(dir, "1.zst"))
    assert_raise RuntimeError, ~r/piece 1 .* missing or damaged/, fn -> copy(key) end
    assert {:ok, _bytes} = TranscriptPull.run("annex", key)
    assert pieces_asked() == [1]
    assert copy(key) == text
  end

  test "a piece that arrives damaged is not kept", ctx do
    {key, _path} = transcript!(ctx.home, lines(1_000))

    online!(fn
      "piece", _asked, answer -> %{answer | resp_body: KeptFile.pack("something else")}
      _act, _asked, answer -> answer
    end)

    assert {:error, "A piece of a transcript of annex arrived damaged."} =
             TranscriptPull.run("annex", key)

    assert receipt(key) == nil
    refute KeptFile.piece?("annex", "transcript", key, 0)
  end

  test "a file that was changed gets a copy beside the first, which stays", ctx do
    text = lines(@piece + 1_000)
    {key, path} = transcript!(ctx.home, text)
    online!()
    {:ok, _bytes} = TranscriptPull.run("annex", key)

    # A new end, a new beginning of the last whole piece, and two that are shorter.
    changed = [
      binary_part(text, 0, @piece) <> lines(2_000, 5),
      lines(@piece, 7) <> lines(2_100, 5),
      lines(900, 8),
      lines(500, 9)
    ]

    for {changed, n} <- Enum.with_index(changed, 2) do
      File.write!(path, changed)
      assert {:ok, _bytes} = TranscriptPull.run("annex", key)
      assert copy("#{key}##{n}") == changed
      assert receipt(key).version == to_string(byte_size(changed))
    end

    # It goes on with the newest, and five are the most.
    File.write!(path, "more", [:append])
    assert {:ok, _bytes} = TranscriptPull.run("annex", key)
    assert copy("#{key}#5") == lines(500, 9) <> "more"
    File.write!(path, "x")
    assert {:error, why} = TranscriptPull.run("annex", key)
    assert why =~ "changed too often"
    assert copy(key) == text
    assert receipt(key).version == "504"
  end

  test "a conversation that is also personal does not go over a link for work", ctx do
    {key, _path} = transcript!(ctx.home, lines(1_000))
    link!(%{allowed_domains: [:work]})
    online!()
    assert {:ok, _bytes} = TranscriptPull.run("annex", key)

    "claude:" <> id = key
    session!(ctx.home, id, %{domain: :personal})
    assert TranscriptPull.run("annex", key) == {:error, :gone}
  end

  test "nothing is asked for a key that is none, without the offer, or of an older machine",
       ctx do
    {key, _path} = transcript!(ctx.home, lines(1_000))
    online!()

    for bad <- ["claude:../../etc/passwd", "grok:abc", key <> "/x", nil],
        do: assert(TranscriptPull.run("annex", bad) == {:error, :skipped})

    link!(%{accepts_offload: false})
    assert TranscriptPull.run("annex", key) == {:error, :skipped}
    link!()
    Ontic.Fleet.Store.update("annex", &put_in(&1, [:snapshot, "protocol_version"], 14))
    assert TranscriptPull.run("annex", key) == {:error, :skipped}
    refute_received {:asked, _act, _n}

    Ontic.Fleet.Store.update("annex", &put_in(&1, [:snapshot, "protocol_version"], 15))
    assert TranscriptPull.run("annex", "claude:" <> Ecto.UUID.generate()) == {:error, :gone}
  end

  describe "a run" do
    @describetag spec: "ontic.platform.copy_files_run"

    # A finished conversation that was used last some hours ago.
    defp old!(ctx, hours, attrs \\ %{}) do
      at = DateTime.add(DateTime.utc_now(), -hours, :hour)
      attrs = Map.merge(%{status: :idle, updated_at: at}, attrs)
      {key, _path} = transcript!(ctx.home, lines(1_000 + hours), attrs)
      key
    end

    defp used!("claude:" <> id, attrs \\ []) do
      attrs = Keyword.put_new(attrs, :updated_at, DateTime.utc_now())
      Repo.update_all(from(s in Session, where: s.harness_session_id == ^id), set: attrs)
    end

    defp looks(seen \\ []) do
      receive do
        {:look, key} -> looks([key | seen])
      after
        0 -> Enum.reverse(seen)
      end
    end

    defp watched!(change \\ fn _act, _asked, answer -> answer end) do
      test = self()

      online!(fn act, asked, answer ->
        if act == "look", do: send(test, {:look, asked["key"]})
        change.(act, asked, answer)
      end)
    end

    test "takes each conversation once, the one used last first, and again once it goes on",
         ctx do
      [second, third, first] = for hours <- [5, 9, 2], do: old!(ctx, hours)
      watched!()

      assert Run.run("annex", []) == {:ok, :done}
      assert looks() == [first, second, third]
      assert Run.run("annex", []) == {:ok, :done}
      assert looks() == []

      # A change of the session alone fetches nothing, a longer file does.
      used!(second)
      assert Run.run("annex", []) == {:ok, :done}
      assert looks() == []
      "claude:" <> id = third
      File.write!(Path.join([ctx.home, "projects/-srv-birch", id <> ".jsonl"]), "x", [:append])
      used!(third)
      assert Run.run("annex", []) == {:ok, :done}
      assert looks() == [third]
      assert copy(third) == lines(1_009) <> "x"
    end

    test "waits an hour with a conversation whose turn runs", ctx do
      key = old!(ctx, 1)
      watched!()
      Run.run("annex", [])
      looks()

      "claude:" <> id = key
      File.write!(Path.join([ctx.home, "projects/-srv-birch", id <> ".jsonl"]), "x", [:append])
      used!(key, status: :running)
      Run.run("annex", [])
      assert looks() == []

      at = DateTime.add(DateTime.utc_now(), -2, :hour)
      Repo.update_all(from(r in Receipt, where: r.key == ^key), set: [at: at])
      Run.run("annex", [])
      assert looks() == [key]
    end

    test "passes over a file that is gone, until its session changes", ctx do
      key = old!(ctx, 3)
      "claude:" <> id = key
      path = Path.join([ctx.home, "projects/-srv-birch", id <> ".jsonl"])
      text = File.read!(path)
      File.rm!(path)
      watched!()

      assert Run.run("annex", []) == {:ok, :done}
      assert receipt(key).version == "gone"
      File.write!(path, text)
      Run.run("annex", [])
      assert looks() == []
      used!(key)
      Run.run("annex", [])
      assert looks() == [key]

      # The receipt of a copy stays when the file goes later.
      File.rm!(path)
      used!(key)
      Run.run("annex", [])
      assert receipt(key).version == to_string(byte_size(text))
    end

    test "never names a conversation of a domain the link does not have", ctx do
      link!(%{allowed_domains: [:work]})
      old!(ctx, 1, %{domain: :personal})
      mixed = old!(ctx, 2)
      "claude:" <> id = mixed
      session!(ctx.home, id, %{domain: :personal})
      watched!()
      assert Run.run("annex", []) == {:ok, :done}
      assert looks() == []
      assert receipt(mixed) == nil
    end

    test "ends at one that cannot be copied, and the next takes the others", ctx do
      [broken, fine] = for hours <- [1, 2], do: old!(ctx, hours)

      watched!(fn act, asked, answer ->
        if act == "piece" and asked["key"] == broken, do: %{answer | status: 500}, else: answer
      end)

      assert {:held, ^broken, why} = Run.run("annex", [])
      assert is_binary(why)
      assert receipt(fine) == nil
      assert Run.run("annex", [broken]) == {:ok, :done}
      assert receipt(fine)
    end

    test "takes only records under 15 GB free, says so once, and goes on at 18 GB", ctx do
      key = old!(ctx, 1)
      test = self()

      online!(fn act, _asked, answer ->
        send(test, {:act, act})
        answer
      end)

      notices = fn ->
        from(i in Item, where: i.refs["about"] == "copies_paused", select: i.refs)
        |> Repo.all()
        |> Enum.map(& &1["over"])
      end

      for gb <- [14, 13, 17] do
        free!(gb)
        assert Run.run("annex", []) == {:ok, :done}
        assert_received {:act, "waiting"}
        refute_received {:act, "next"}
        assert notices.() == [nil]
      end

      free!(18)
      assert Run.run("annex", []) == {:ok, :done}
      assert receipt(key)
      assert notices.() == [true]

      free!(16)
      Run.run("annex", [])
      assert notices.() == [true]
    end
  end
end
