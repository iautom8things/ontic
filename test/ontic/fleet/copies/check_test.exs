defmodule Ontic.Fleet.Copies.CheckTest do
  # The check before a temporary machine ends. Both ends run here, over the real routes.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.platform.copy_check"

  import Ecto.Query, only: [from: 2]
  import Ontic.ToolsHelpers, only: [session!: 2]
  import Ontic.RuntimeCase, only: [eventually: 1]

  alias Ontic.{Agents, ExternalSessions, FleetStub, Instances, Ontology, Paths, Repo, TestEnv}
  alias Ontic.Fleet.Copies
  alias Ontic.Fleet.Copies.{Check, Kept, KeptFile, Pieces, Receipt, Room, Run}
  alias Ontic.Fleet.{Protocol, Served}
  alias Ontic.Harness.Antigravity

  @both [:work, :personal]
  @piece Pieces.bytes()
  @check __MODULE__.Check
  @kinds Keyword.fetch!(Application.compile_env(:ontic, Copies), :kinds)

  setup do
    Ontic.ToolsHelpers.clean_secrets(%{})
    Ontic.ToolsHelpers.seed!()
    FleetStub.use_stub!()
    root = Ontic.TestTmp.dir!("check")
    TestEnv.put(Paths, Keyword.put(Ontic.Env.fetch!(Paths), :state, Path.join(root, "state")))
    TestEnv.put(ExternalSessions, home: root)
    TestEnv.put(Antigravity, home: Path.join(root, ".gemini"))
    TestEnv.put(Room, free: fn -> 100_000_000_000 end)
    online!()
    link!(@both)
    start_supervised!({Task.Supervisor, name: __MODULE__.Tasks})
    TestEnv.put(Check, name: @check)
    start_supervised!({Check, name: @check, callers: [self()], tasks: __MODULE__.Tasks})
    {:ok, root: root}
  end

  defp link!(domains) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))

    entry = %{
      name: "annex",
      ssh_target: "me@annex",
      allowed_domains: domains,
      accepts_offload: true
    }

    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
    Ontic.Fleet.Store.update("annex", &%{&1 | allowed_domains: domains})
  end

  defp online! do
    FleetStub.online!("annex", %{"protocol_version" => Protocol.version()}, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      answer =
        as_temporary(fn ->
          path = conn.request_path <> "?" <> conn.query_string

          if(conn.method == "GET", do: :get, else: :post)
          |> Phoenix.ConnTest.build_conn(path, body)
          |> Map.put(:req_headers, conn.req_headers)
          |> Map.put(:host, "127.0.0.1")
          |> put_req_header("x-ontic-peer", "annex")
          |> OnticWeb.AgentEndpoint.call(OnticWeb.AgentEndpoint.init([]))
        end)

      Plug.Conn.send_resp(
        %{conn | resp_headers: answer.resp_headers},
        answer.status,
        answer.resp_body
      )
    end)
  end

  # Its own Ontic knows every kind, also where a test gives the other one an older Ontic.
  defp as_temporary(fun) do
    there = Ontic.Env.fetch!(Copies)
    TestEnv.put(Copies, kinds: @kinds)
    TestEnv.put(Instances.Config, domains: @both, lifetime: :temporary)
    Served.learn_keeps("annex", ["yes"])

    try do
      fun.()
    after
      TestEnv.put(Copies, there)
      TestEnv.put(Instances.Config, domains: @both, lifetime: :lasting)
    end
  end

  defp conversation!(ctx, text, attrs \\ %{}) do
    id = Ecto.UUID.generate()
    path = Path.join([ctx.root, ".claude/projects/-srv-birch", id <> ".jsonl"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
    pointer = %{"harness" => "claude", "home" => Path.join(ctx.root, ".claude"), "id" => id}
    at = DateTime.add(DateTime.utc_now(), -5, :hour)

    attrs =
      Map.merge(
        %{
          harness: :claude,
          domain: :work,
          harness_session_id: id,
          pointer: pointer,
          updated_at: at
        },
        attrs
      )

    session!(Agents.get("triage-pm"), Map.merge(%{status: :idle, turn: 0}, attrs))
    {"claude:" <> id, path}
  end

  defp lines(bytes, seed \\ 1) do
    :rand.seed(:exsss, {seed, 2, 3})
    (div(bytes * 3, 4) + 3) |> :rand.bytes() |> Base.encode64() |> binary_part(0, bytes)
  end

  defp status, do: as_temporary(&Check.status/0)

  # Both machines go on until nothing is left to do.
  defp settled(held \\ [], times \\ 12) do
    send(@check, :pass)
    assert eventually(fn -> :sys.get_state(@check).task == nil end)

    held =
      case Run.run("annex", held) do
        {:held, key, _why} -> [key | held]
        {:ok, _done_or_more} -> held
      end

    status = status()
    if status.state == :copying and times > 0, do: settled(held, times - 1), else: status
  end

  defp copy(key),
    do: "annex" |> KeptFile.stream!("transcript", key) |> Enum.join()

  test "says safe once all is there, and a new write ends that at once", ctx do
    assert %{state: :off} = status()
    text = lines(@piece + 1_000)
    {key, path} = conversation!(ctx, text)

    :ok = Check.start()
    assert %{state: :copying, left: %{files: 1, bytes: bytes}, waits_for: ["annex"]} = status()
    assert bytes == byte_size(text)
    assert %{state: :safe, lost: [], left: %{files: 0, records: 0}, read: read} = settled()
    assert read == %{done: bytes, bytes: bytes}
    # It said over the link which agents it has, in the domains of the link.
    assert %{"annex" => %{"agents" => agents, "projects" => _, "suites" => _}} = status().has
    assert "triage-pm" in agents
    assert copy(key) == text

    File.write!(path, "more", [:append])
    assert %{state: :copying, left: %{files: 1}} = status()
    :ok = Check.stop()
    assert %{state: :off} = status()
  end

  test "an older Ontic there never makes it safe, and an update does" do
    TestEnv.put(Copies, kinds: [Copies.TurnUse])

    {:ok, thread} =
      Ontic.Threads.create_standalone(%{title: "Order the paint", harness: "claude"}, by: :owner)

    :ok = Check.start()
    assert %{state: :copying, older: ["annex"], left: %{files: 0, records: left}} = settled([], 3)
    assert left > 0

    TestEnv.put(Copies, kinds: @kinds)
    assert %{state: :safe, older: [], left: %{records: 0}} = settled()
    assert %{body: body, domain: domain} = Repo.get_by!(Kept, kind: "thread", key: thread.id)
    assert domain == Ontic.Threads.domain(thread)
    assert body =~ "Order the paint"
  end

  @tag spec: "ontic.platform.temporary_machines_rest"
  test "while temporary machines are off, a run copies and checks nothing", ctx do
    conversation!(ctx, "a line")
    TestEnv.put(:temporary_machines, false)
    Run.run("annex", [])
    send(@check, :pass)
    assert :sys.get_state(@check).task == nil
    assert Repo.aggregate(Kept, :count) + Repo.aggregate(Receipt, :count) == 0
    refute File.exists?(Paths.copies_dir("annex"))

    TestEnv.put(:temporary_machines, true)
    Run.run("annex", [])
    assert Repo.aggregate(Kept, :count) > 0
  end

  test "what the other machine no longer has goes once more", ctx do
    texts = for n <- 1..3, do: lines(5_000, n)
    [{lost, _}, {damaged, _}, {kept, _}] = for text <- texts, do: conversation!(ctx, text)
    assert Run.run("annex", []) == {:ok, :done}
    assert Repo.aggregate(Receipt, :count) > 0

    # Its database went back, and a file there is damaged.
    Repo.delete_all(from k in Kept, where: k.key == ^lost)
    dir = Path.join([Paths.copies_dir("annex"), "transcript" | String.split(damaged, ":")])
    File.write!(Path.join(dir, "0.zst"), "rubbish")
    assert Run.run("annex", []) == {:ok, :done}
    assert KeptFile.list("annex", "transcript", lost) == nil

    :ok = Check.start()
    assert %{state: :safe} = settled()
    assert Enum.map([lost, damaged, kept], &copy/1) == texts
  end

  test "a change that kept the length is found, also in an early piece", ctx do
    text = lines(3 * @piece)
    {key, path} = conversation!(ctx, text)
    Run.run("annex", [])
    changed = "changed" <> binary_part(text, 7, byte_size(text) - 7)
    File.write!(path, changed)
    assert Run.run("annex", []) == {:ok, :done}
    assert copy(key) == text

    :ok = Check.start()
    assert %{state: :safe} = settled()
    assert copy(key) == text
    assert copy(key <> "#2") == changed
  end

  test "a page that was written without a word to Ontic is looked at too", ctx do
    path = Path.join(ctx.root, "plan.html")
    File.write!(path, "first")

    {:ok, node} =
      Ontology.create_node({:system, :fixture}, %{
        kind: "artifact",
        name: "plan",
        props: %{"path" => path},
        domain: :work
      })

    Run.run("annex", [])
    Repo.update_all(Receipt, set: [at: DateTime.add(DateTime.utc_now(), 60)])
    File.write!(path, "other")
    Run.run("annex", [])
    other = "artifact:#{node.id}:" <> Pieces.sha("other")
    assert KeptFile.list("annex", "artifact", other) == nil

    :ok = Check.start()
    assert %{state: :safe} = settled()
    assert KeptFile.list("annex", "artifact", other)
  end

  test "names what would be lost and why, and tells a file that is gone apart", ctx do
    {letter, _path} = conversation!(ctx, "private", %{domain: :personal})
    {often, path} = conversation!(ctx, "start")

    for n <- 1..5 do
      Run.run("annex", [])
      File.write!(path, String.duplicate("#{n}", 20 - n))
      Repo.update_all(Receipt, set: [at: ~U[2020-01-01 00:00:00.000000Z]])
    end

    {gone, path} = conversation!(ctx, "gone")
    File.rm!(path)
    outside = Path.join(ctx.root, ".claude/projects/-srv-nobody/#{Ecto.UUID.generate()}.jsonl")
    File.mkdir_p!(Path.dirname(outside))
    File.write!(outside, ~s({"cwd":"/srv/nobody"}\n))

    link!([:work])
    :ok = Check.start()
    status = settled()
    assert status.state == :would_lose
    assert Enum.map(status.gone, & &1.key) == [gone]
    lost = Map.new(status.lost, &{&1.key, &1})
    assert %{why: :uncovered, domain: :personal} = lost[letter]
    assert %{why: :failed, words: words} = lost[often]
    assert words =~ "changed too often"

    assert %{why: :unknown, place: "/srv/nobody"} =
             lost["claude:" <> Path.basename(outside, ".jsonl")]

    assert map_size(lost) == 3
  end

  test "right after a start it waits for the machine that has copies to speak", ctx do
    conversation!(ctx, "one")
    Run.run("annex", [])
    :ok = Check.start()
    Served.forget("annex")

    unheard = fn ->
      TestEnv.put(Instances.Config, domains: @both, lifetime: :temporary)
      Check.status()
    end

    assert %{state: :copying, lost: [], waits_for: ["annex"], left: %{files: 1}} = unheard.()
    Served.learn_keeps("annex", ["no"])
    assert %{state: :would_lose, lost: [%{why: :uncovered}], waits_for: []} = unheard.()
  end

  test "a copy whose file is gone here counts as lost when the other machine lost it", ctx do
    {key, path} = conversation!(ctx, "only there")
    Run.run("annex", [])
    File.rm!(path)
    :ok = Check.start()
    assert %{state: :safe, gone: []} = settled()

    :ok = Check.stop()
    Repo.delete_all(from k in Kept, where: k.key == ^key)
    :ok = Check.start()
    assert %{state: :would_lose, lost: [%{key: ^key, why: :lost_there}]} = settled()
  end
end
