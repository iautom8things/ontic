defmodule Ontic.Fleet.Copies.TranscriptPullTest do
  # One transcript of a temporary machine, from its file to the copy on the machine that stays.
  # Both ends run here and answer through the real routes.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.platform.copy_transcripts"

  import Ecto.Query, only: [from: 2]
  import Ontic.ToolsHelpers, only: [session!: 2]

  alias Ontic.{Agents, FleetStub, Instances, Paths, Repo, TestEnv}
  alias Ontic.Fleet.Copies.{KeptFile, Pieces, Receipt, TranscriptPull}
  alias Ontic.Fleet.{Protocol, Served}

  @both [:work, :personal]
  @piece Pieces.bytes()

  setup do
    Ontic.ToolsHelpers.clean_secrets(%{})
    Ontic.ToolsHelpers.seed!()
    FleetStub.use_stub!()
    root = Ontic.TestTmp.dir!("copies")
    TestEnv.put(Paths, Keyword.put(Ontic.Env.fetch!(Paths), :state, Path.join(root, "state")))
    link!()
    {:ok, home: Path.join(root, "claude")}
  end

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
      "/peer/v1/operator/copies/transcripts/" <> act = conn.request_path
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

  test "the copy stays when what was copied before has changed", ctx do
    text = lines(@piece + 1_000)
    {key, path} = transcript!(ctx.home, text)
    online!()
    {:ok, _bytes} = TranscriptPull.run("annex", key)

    for changed <- [
          # shorter, a new end, and a new beginning of the last whole piece
          binary_part(text, 0, 500),
          binary_part(text, 0, @piece) <> lines(2_000, 5),
          lines(@piece, 7) <> binary_part(text, @piece, 1_000)
        ] do
      File.write!(path, changed)
      assert TranscriptPull.run("annex", key) == {:error, :changed}
      assert copy(key) == text
      assert receipt(key).version == to_string(byte_size(text))
    end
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
    Ontic.Fleet.Store.update("annex", &put_in(&1, [:snapshot, "protocol_version"], 12))
    assert TranscriptPull.run("annex", key) == {:error, :skipped}
    refute_received {:asked, _act, _n}

    Ontic.Fleet.Store.update("annex", &put_in(&1, [:snapshot, "protocol_version"], 13))
    assert TranscriptPull.run("annex", "claude:" <> Ecto.UUID.generate()) == {:error, :gone}
  end
end
