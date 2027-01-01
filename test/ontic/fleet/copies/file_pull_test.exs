defmodule Ontic.Fleet.Copies.FilePullTest do
  # The files of a temporary machine, from where they lie to the copies on the machine that
  # stays.
  # Both ends run here and answer through the real routes.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.platform.copy_transcripts"

  import Ecto.Query, only: [from: 2]
  import Ontic.ToolsHelpers, only: [session!: 2]

  alias Ontic.{Agents, ExternalSessions, FleetStub, Instances, Ontology, Paths, Repo, TestEnv}
  alias Ontic.Harness.Antigravity
  alias Ontic.Ontology.Node
  alias Ontic.Pending.Item
  alias Ontic.Sessions.Session
  alias Ontic.Fleet.Copies.{FilePull, Files, Inventory, Kept, KeptFile, Outside, OutsideDomain}
  alias Ontic.Fleet.Copies.{Pieces, Receipt, Room, Run}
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
    # No test looks where the programs of who runs it keep theirs.
    TestEnv.put(ExternalSessions, home: Path.join(root, "user"))
    TestEnv.put(Antigravity, home: Path.join(root, "user/.gemini"))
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

    FleetStub.online!("annex", %{"protocol_version" => Protocol.version()}, fn
      # What was used is no part of these tests: both ends are one install here.
      %{request_path: "/peer/v1/operator/usage/entries"} = conn ->
        who = %{machine: Instances.local!().id, domains: @both}
        Plug.Conn.send_resp(conn, 200, Jason.encode!(who))

      %{request_path: "/peer/v1/operator/copies/" <> act} = conn ->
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

  defp receipt(key),
    do:
      Repo.one(
        from r in Receipt,
          where: r.keeper == "annex" and r.key == ^key and r.kind != "session_file"
      )

  test "a transcript arrives whole, and one that grew goes on where it stopped", ctx do
    text = lines(2 * @piece + 1_000)
    {key, path} = transcript!(ctx.home, text)
    online!()

    assert {:ok, bytes} = FilePull.run("annex", key)
    assert bytes > 0
    assert pieces_asked() == [0, 1, 2]
    assert copy(key) == text
    list = KeptFile.list("annex", "transcript", key)
    assert %{harness: "claude", domain: :work, folder: "-srv-birch"} = list
    assert list.name == Path.basename(path)
    assert receipt(key).version == to_string(byte_size(text))
    assert receipt(key).sha256 == Pieces.sha(KeptFile.text(list))

    # Nothing new: no piece goes over the link.
    assert FilePull.run("annex", key) == {:ok, 0}
    assert pieces_asked() == []

    more = lines(@piece, 2)
    File.write!(path, more, [:append])
    assert {:ok, _bytes} = FilePull.run("annex", key)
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

    assert {:error, "annex is restarting or away."} = FilePull.run("annex", key)
    assert receipt(key) == nil
    assert KeptFile.list("annex", "transcript", key) == nil
    assert pieces_asked() == [0, 1, 2]

    Process.put(:broken, false)
    assert {:ok, _bytes} = FilePull.run("annex", key)
    assert pieces_asked() == [2]
    assert copy(key) == text
  end

  test "a piece that is missing or damaged here goes once more", ctx do
    text = lines(3 * @piece)
    {key, _path} = transcript!(ctx.home, text)
    online!()
    {:ok, _bytes} = FilePull.run("annex", key)
    pieces_asked()

    dir = Path.join([Paths.copies_dir("annex"), "transcript" | String.split(key, ":")])
    File.rm!(Path.join(dir, "1.zst"))
    assert_raise RuntimeError, ~r/piece 1 .* missing or damaged/, fn -> copy(key) end
    assert {:ok, _bytes} = FilePull.run("annex", key)
    assert pieces_asked() == [1]
    assert copy(key) == text
  end

  test "a piece that arrives damaged is not kept", ctx do
    {key, _path} = transcript!(ctx.home, lines(1_000))

    online!(fn
      "piece", _asked, answer -> %{answer | resp_body: KeptFile.pack("something else")}
      _act, _asked, answer -> answer
    end)

    assert {:error, "A piece of a file of annex arrived damaged."} =
             FilePull.run("annex", key)

    assert receipt(key) == nil
    refute KeptFile.piece?("annex", "transcript", key, 0)
  end

  test "a file that was changed gets a copy beside the first, which stays", ctx do
    text = lines(@piece + 1_000)
    {key, path} = transcript!(ctx.home, text)
    online!()
    {:ok, _bytes} = FilePull.run("annex", key)

    # A new end, a new beginning of the last whole piece, and two that are shorter.
    changed = [
      binary_part(text, 0, @piece) <> lines(2_000, 5),
      lines(@piece, 7) <> lines(2_100, 5),
      lines(900, 8),
      lines(500, 9)
    ]

    for {changed, n} <- Enum.with_index(changed, 2) do
      File.write!(path, changed)
      assert {:ok, _bytes} = FilePull.run("annex", key)
      assert copy("#{key}##{n}") == changed
      assert receipt(key).version == to_string(byte_size(changed))
    end

    # It goes on with the newest, and five are the most.
    File.write!(path, "more", [:append])
    assert {:ok, _bytes} = FilePull.run("annex", key)
    assert copy("#{key}#5") == lines(500, 9) <> "more"
    File.write!(path, "x")
    assert {:error, why} = FilePull.run("annex", key)
    assert why =~ "changed too often"
    assert copy(key) == text
    assert receipt(key).version == "504"
  end

  test "a conversation that is also personal does not go over a link for work", ctx do
    {key, _path} = transcript!(ctx.home, lines(1_000))
    link!(%{allowed_domains: [:work]})
    online!()
    assert {:ok, _bytes} = FilePull.run("annex", key)

    "claude:" <> id = key
    session!(ctx.home, id, %{domain: :personal})
    assert FilePull.run("annex", key) == {:error, :gone}
  end

  test "nothing is asked for a key that is none, without the offer, or of an older machine",
       ctx do
    {key, _path} = transcript!(ctx.home, lines(1_000))
    online!()

    for bad <- ["claude:../../etc/passwd", "gemini:abc", key <> "/x", nil],
        do: assert(FilePull.run("annex", bad) == {:error, :skipped})

    link!(%{accepts_offload: false})
    assert FilePull.run("annex", key) == {:error, :skipped}
    link!()
    Ontic.Fleet.Store.update("annex", &put_in(&1, [:snapshot, "protocol_version"], 14))
    assert FilePull.run("annex", key) == {:error, :skipped}
    refute_received {:asked, _act, _n}

    Ontic.Fleet.Store.update("annex", &put_in(&1, [:snapshot, "protocol_version"], 15))
    assert FilePull.run("annex", "claude:" <> Ecto.UUID.generate()) == {:error, :gone}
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

  describe "attachments and artifacts" do
    @describetag spec: "ontic.platform.copy_files"

    @thread "0193a000-0000-7000-8000-000000000001"

    defp attachment!(domain, text, ext \\ "pdf") do
      name = Pieces.sha(text) <> "." <> ext
      path = Path.join(Paths.attachments_dir(domain, @thread), name)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
      {"attachment:#{domain}:#{@thread}:#{name}", path}
    end

    defp artifact!(path, domain \\ :work) do
      {:ok, node} =
        Ontology.create_node({:system, :fixture}, %{
          kind: "artifact",
          name: path,
          props: %{"path" => path, "provider" => "file"},
          domain: domain
        })

      node
    end

    defp page!(ctx, name, text) do
      path = Path.join([Path.dirname(ctx.home), "work", name])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
      path
    end

    defp kept(kind) do
      for k <- Repo.all(from k in Kept, where: k.kind == ^kind, order_by: k.key),
          do: {k.key, "annex" |> KeptFile.stream!(kind, k.key) |> Enum.join()}
    end

    defp look_at(%Node{id: id}), do: receipt("artifact:#{id}").version

    test "each attachment goes once, in the domains of the link and up to 32 MiB" do
      link!(%{allowed_domains: [:work]})
      {report, path} = attachment!(:work, "a report")
      File.write!(path <> ".thumb.jpg", "small")
      attachment!(:personal, "a letter")
      {large, path} = attachment!(:work, "a film", "mov")
      {:ok, film} = :file.open(path, [:write, :raw])
      {:ok, _at} = :file.position(film, 32 * 1024 * 1024 + 1)
      :ok = :file.truncate(film)
      :ok = :file.close(film)
      online!()

      assert Run.run("annex", []) == {:ok, :done}
      assert kept("attachment") == [{report, "a report"}]
      assert pieces_asked() == [0]
      assert receipt(large).version == "large"

      {picture, _path} = attachment!(:work, "a picture", "png")
      assert Run.run("annex", []) == {:ok, :done}
      assert pieces_asked() == [0]
      assert kept("attachment") == Enum.sort([{report, "a report"}, {picture, "a picture"}])
    end

    test "each content of a page that was there at a look stays", ctx do
      path = page!(ctx, "plan.html", "<h1>First</h1>")
      node = artifact!(path)
      online!()
      assert Run.run("annex", []) == {:ok, :done}
      assert [{key, "<h1>First</h1>"}] = kept("artifact")
      assert key == "artifact:#{node.id}:" <> Pieces.sha("<h1>First</h1>")

      # As long as the first, and then the first again.
      for text <- ["<h1>Other</h1>", "<h1>First</h1>"] do
        File.write!(path, text)
        assert Run.run("annex", []) == {:ok, :done}
        assert look_at(node) == Pieces.sha(text)
      end

      assert ["<h1>First</h1>", "<h1>Other</h1>"] ==
               "artifact" |> kept() |> Enum.map(&elem(&1, 1)) |> Enum.sort()
    end

    test "says why an artifact is not copied", ctx do
      notes = [
        closed: page!(ctx, ".ssh/keys.html", "secret"),
        closed: page!(ctx, "data.bin", "no page"),
        large: page!(ctx, "large.md", String.duplicate("x", 32 * 1024 * 1024 + 1)),
        gone: Path.join(ctx.home, "never.html")
      ]

      nodes = for {why, path} <- notes, do: {why, artifact!(path)}
      personal = artifact!(page!(ctx, "letter.html", "private"), :personal)
      link!(%{allowed_domains: [:work]})
      online!()

      assert Run.run("annex", []) == {:ok, :done}
      assert kept("artifact") == []
      for {why, node} <- nodes, do: assert(look_at(node) == to_string(why))
      assert receipt("artifact:#{personal.id}") == nil
    end

    test "what a widget was drawn from goes once, with the domain of its session" do
      [work, personal] =
        for domain <- [:work, :personal],
            do: session!(Agents.get("triage-pm"), %{domain: domain, status: :idle, turn: 0})

      [part, letter, lost] =
        for id <- [work.id, personal.id, Ecto.UUID.generate()] do
          path = Path.join(Paths.part_inputs_dir(id), Pieces.sha(id) <> ".json")
          File.mkdir_p!(Path.dirname(path))
          File.write!(path, ~s({"html":"#{id}"}))
          "part:#{id}:#{Path.basename(path)}"
        end

      link!(%{allowed_domains: [:work]})
      online!()
      assert Run.run("annex", []) == {:ok, :done}
      assert kept("part") == [{part, ~s({"html":"#{work.id}"})}]
      pieces_asked()
      assert Run.run("annex", []) == {:ok, :done}
      assert pieces_asked() == []

      assert Files.find(letter, [:work]) == {:error, :closed}
      assert Files.find(lost, @both) == {:error, :unknown}
      items = Map.new(Inventory.all(), &{&1.key, &1})
      assert %{domain: :personal, stamp: _} = items[letter]
      assert %{why: :unknown} = items[lost]
    end

    test "an Ontic that names no kinds hears of transcripts alone" do
      attachment!(:work, "a report")
      none = %{key: nil, more: false}
      assert Files.next("annex", @both, [], ["transcript"]) == none
      assert %{key: "attachment:" <> _} = Files.next("annex", @both, [], Files.kinds())
    end
  end

  describe "what lies beside a conversation, and the other programs" do
    @describetag spec: "ontic.platform.copy_session_files"

    defp saved!("claude:" <> id, ctx, name, text) do
      path = Path.join([ctx.home, "projects/-srv-birch", id, name])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
      path
    end

    defp folder("claude:" <> _ = key),
      do: Repo.one(from r in Receipt, where: r.kind == "session_file" and r.key == ^key)

    test "the subagents and tool results of a conversation go with it", ctx do
      "claude:" <> id = key = old!(ctx, 1)
      names = ["subagents/agent-a1.jsonl", "subagents/workflows/wf_1/journal.jsonl"]
      [agent | _] = for name <- names, do: saved!(key, ctx, name, "#{name}\n")
      saved!(key, ctx, "tool-results/b2.txt", "much text")
      online!()

      assert Run.run("annex", []) == {:ok, :done}
      all = ["tool-results/b2.txt" | names] |> Enum.map(&"claude-file:#{id}:#{&1}") |> Enum.sort()
      assert "session_file" |> kept() |> Enum.map(&elem(&1, 0)) == all
      assert folder(key).version == "seen"

      # A subagent that went on, seen once the conversation did.
      File.write!(agent, "more\n", [:append])
      assert Run.run("annex", []) == {:ok, :done}
      assert length(pieces_asked()) == 4
      used!(key)
      assert Run.run("annex", []) == {:ok, :done}
      assert pieces_asked() == [0]
      text = "subagents/agent-a1.jsonl\nmore\n"
      assert {"claude-file:#{id}:subagents/agent-a1.jsonl", text} in kept("session_file")
    end

    test "nothing is followed out of the folder, and the look says so", ctx do
      "claude:" <> id = key = old!(ctx, 1)

      link =
        key |> saved!(ctx, "tool-results/a.txt", "fine") |> Path.dirname() |> Path.join("b.txt")

      outside = Path.join(ctx.home, "outside.txt")
      File.write!(outside, "not beside it")
      File.ln_s!(outside, link)
      online!()

      assert Run.run("annex", []) == {:ok, :done}
      assert [{_key, "fine"}] = kept("session_file")
      assert folder(key).version == "closed"

      for name <- ["tool-results/b.txt", "../#{id}.jsonl", "tool-results/../../x", "/etc/passwd"],
          do: refute(match?({:ok, _found}, Files.find("claude-file:#{id}:#{name}", @both)))

      assert {:error, :closed} = Files.find("claude-file:#{id}:tool-results/a.txt", [:personal])
    end

    test "Antigravity's transcript and Grok's go, and never a database", ctx do
      root = Path.dirname(ctx.home)

      files = [
        antigravity: "antigravity-cli/brain/ID/.system_generated/logs/transcript_full.jsonl",
        antigravity: "antigravity-cli/conversations/ID.db",
        grok: "sessions/%2Fsrv%2Fbirch/ID/updates.jsonl"
      ]

      [full, database, updates] =
        for {harness, name} <- files do
          id = Ecto.UUID.generate()
          home = Path.join(root, to_string(harness))
          path = Path.join(home, String.replace(name, "ID", id))
          File.mkdir_p!(Path.dirname(path))
          File.write!(path, "#{harness} #{id}")

          session!(Agents.get("triage-pm"), %{
            harness: harness,
            domain: :work,
            harness_session_id: id,
            pointer: %{"harness" => to_string(harness), "home" => home, "id" => id},
            status: :idle,
            turn: 0
          })

          "#{harness}:#{id}"
        end

      online!()
      assert Run.run("annex", []) == {:ok, :done}
      for key <- [full, updates], do: assert(copy(key) == String.replace(key, ":", " "))
      assert KeptFile.list("annex", "transcript", updates).harness == "grok"
      assert receipt(database).version == "gone"
    end
  end

  describe "conversations that no session names" do
    @describetag spec: "ontic.platform.copy_outside_conversations"

    setup ctx do
      home = Path.join(Path.dirname(ctx.home), "user")
      {:ok, home: Path.join(home, ".claude"), user: home}
    end

    # One run in a terminal, in the folder `cwd`.
    defp outside!(ctx, cwd, id \\ Ecto.UUID.generate()) do
      path = Path.join([ctx.home, "projects", "-srv-birch", id <> ".jsonl"])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, [Jason.encode!(%{type: "user", cwd: cwd}), "\n"])
      "claude:" <> id
    end

    defp ran_in!(cwd, domain),
      do: session!(Agents.get("triage-pm"), %{cwd: cwd, domain: domain, status: :idle, turn: 0})

    defp keys, do: "transcript" |> kept() |> Enum.map(&elem(&1, 0)) |> Enum.sort()

    defp an_hour_later do
      at = DateTime.add(DateTime.utc_now(), -2, :hour)
      Repo.update_all(Receipt, set: [at: at])
    end

    test "one goes when its folder tells the domain, with what lies beside it", ctx do
      ran_in!("/srv/birch", :work)
      key = outside!(ctx, "/srv/birch")
      saved!(key, ctx, "subagents/agent-a1.jsonl", "a subagent")
      online!()

      assert Run.run("annex", []) == {:ok, :done}
      assert keys() == [key]
      assert KeptFile.list("annex", "transcript", key).domain == :work
      assert [{_key, "a subagent"}] = kept("session_file")

      # Nothing says that it went on, so it is looked at once an hour.
      "claude:" <> id = key
      File.write!(Path.join([ctx.home, "projects/-srv-birch", id <> ".jsonl"]), "x", [:append])
      pieces_asked()
      Run.run("annex", [])
      assert pieces_asked() == []
      an_hour_later()
      Run.run("annex", [])
      assert pieces_asked() == [0]
    end

    test "one whose domain is not told stays here until the owner picks", ctx do
      ran_in!("/srv/both", :work)
      ran_in!("/srv/both", :personal)

      [both, alder, oak] =
        for cwd <- ["/srv/both", "/srv/alder", "/srv/alder/oak"], do: outside!(ctx, cwd)

      online!()

      assert Run.run("annex", []) == {:ok, :done}
      assert keys() == []
      for key <- [both, alder, oak], do: assert(receipt(key).version == "unknown")

      assert [
               %{place: "/srv/alder", harness: "claude", why: :folder, count: 1, bytes: bytes},
               %{place: "/srv/alder/oak", why: :folder},
               %{place: "/srv/both", why: :mixed}
             ] = Enum.sort_by(Outside.unknown(), & &1.place)

      assert bytes > 0

      # It counts for the folders in it too.
      :ok = OutsideDomain.pick!("/srv/alder", :personal)
      assert Run.run("annex", []) == {:ok, :done}
      assert keys() == Enum.sort([alder, oak])
      assert KeptFile.list("annex", "transcript", oak).domain == :personal
      assert [%{place: "/srv/both"}] = Outside.unknown()
    end

    test "one of a domain the link does not have stays here, and waits for the link", ctx do
      ran_in!("/srv/letters", :personal)
      key = outside!(ctx, "/srv/letters")
      link!(%{allowed_domains: [:work]})
      online!()
      assert Run.run("annex", []) == {:ok, :done}
      assert receipt(key).version == "closed"
      assert Outside.unknown() == []

      link!()
      an_hour_later()
      assert Run.run("annex", []) == {:ok, :done}
      assert keys() == [key]
    end

    test "a login of the other domain makes it unknown", ctx do
      ran_in!("/srv/birch", :work)
      key = outside!(ctx, "/srv/birch")
      "claude:" <> id = key
      path = Path.join([ctx.home, "projects/-srv-birch", id <> ".jsonl"])
      assert {"/srv/birch", {:ok, :work}} = OutsideDomain.of("claude", path, nil)
      assert {"/srv/birch", {:ok, :work}} = OutsideDomain.of("claude", path, :work)
      assert {"/srv/birch", {:unknown, :mixed}} = OutsideDomain.of("claude", path, :personal)
    end

    test "a subagent of Codex has the domain of the session that started it", ctx do
      [parent, child] = for _ <- 1..2, do: Ecto.UUID.generate()

      session!(Agents.get("triage-pm"), %{
        harness: :codex,
        domain: :personal,
        harness_session_id: parent,
        status: :idle,
        turn: 0
      })

      path =
        Path.join([
          ctx.user,
          ".codex/sessions/2026/12/31",
          "rollout-2026-12-31T10-00-00-#{child}.jsonl"
        ])

      File.mkdir_p!(Path.dirname(path))

      meta = %{
        id: child,
        cwd: "/srv/nowhere",
        source: %{subagent: %{thread_spawn: %{parent_thread_id: parent}}}
      }

      File.write!(path, Jason.encode!(%{type: "session_meta", payload: meta}))
      online!()
      assert Run.run("annex", []) == {:ok, :done}
      assert KeptFile.list("annex", "transcript", "codex:" <> child).domain == :personal
    end
  end
end
