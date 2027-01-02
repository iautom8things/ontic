Code.require_file("../workers/helpers.exs", __DIR__)

defmodule Ontic.Fleet.LineTest do
  # annex opens the connection, and this machine cannot. Both ends run here: annex's peer
  # process reads the event stream that the real agent endpoint writes, and sends its answers
  # back to it. Its entry is on for the end that answers and off for the end that asks.
  use Ontic.DataCase, async: true

  @moduletag :projects

  # A bw that never answers for the history of a ticket.
  defmodule HangingBw do
    @behaviour Ontic.Bw

    @impl Ontic.Bw
    def run(_args) do
      send(Ontic.Env.async_owner(), :reading)
      receive do: (:never -> {:ok, "[]"})
    end

    @impl Ontic.Bw
    def url(_board, _id), do: :bare
  end

  import Ecto.Query, only: [from: 2]
  import Ontic.RuntimeCase, only: [eventually: 1]

  alias Ontic.{
    ClaudeTranscript,
    FleetStreamAdapter,
    FleetStub,
    Instances,
    Messages,
    Repo,
    ToolsHelpers
  }

  alias Ontic.Fleet.{AgentRpc, Line, MachineNames, Outbox, Peer, Remote, Tickets}
  alias Ontic.Tools.Context
  alias Ontic.Tools.Workers, as: WorkerTools

  @asking %{name: "annex", ssh_target: nil, enabled: false, they_connect: true}
  @from %{agent: "coordinator", session_id: "6f1c1f0e-8a52-4b38-9d1a-0c2f1f7d9a11"}

  setup do
    FleetStub.use_stub!()
    # Seeded first: under another name the seeds rewrite this machine's one row, and every
    # test that makes a project waits for it.
    s = ToolsHelpers.seed!()
    ToolsHelpers.put_env(Ontic.Instances.Config, name: "homebox")
    FleetStub.peer!("annex")
    entry!(%{})
    %{s: s}
  end

  defp entry!(fields) do
    entry = %{"name" => "annex", "ssh_target" => "me@annex", "allowed_domains" => ["work"]}
    File.mkdir_p!(Path.dirname(Instances.peers_path()))
    File.write!(Instances.peers_path(), Jason.encode!([Map.merge(entry, fields)]))
    File.chmod!(Instances.peers_path(), 0o600)
  end

  defp connects!, do: entry!(%{"enabled" => false, "they_connect" => true, "ssh_target" => nil})

  # With `snapshot: false` nothing here reads annex's snapshot, as on a machine that annex
  # only connects to.
  defp connect!(opts \\ []) do
    test = self()

    Req.Test.stub(Ontic.Req, fn conn ->
      conn = Plug.Conn.put_req_header(conn, "x-ontic-peer", "annex")
      send(test, {:called, conn.method, conn.request_path})

      cond do
        conn.request_path == "/peer/v1/events" ->
          {owner, gen} = conn.private.req_private.ontic_fleet
          endpoint(FleetStreamAdapter.wrap(conn, owner, gen))

        conn.request_path == "/peer/v1/snapshot" and opts[:snapshot] == false ->
          Plug.Conn.send_resp(conn, 503, "")

        true ->
          endpoint(conn)
      end
    end)

    pid = start_supervised!({Peer, name: "annex", callers: [self()]})
    assert eventually(fn -> Line.open?("annex") end)
    pid
  end

  defp endpoint(conn), do: OnticWeb.AgentEndpoint.call(conn, OnticWeb.AgentEndpoint.init([]))

  defp ask(method, path, params \\ %{}, opts \\ []),
    do: AgentRpc.request(@asking, opts[:domain] || :work, method, path, params, @from, opts)

  # This process as a stream of annex that answers `kinds` when the test says so.
  defp stream!(kinds) do
    test = self()

    start_supervised!(
      {Task,
       fn ->
         Process.put(:"$callers", [test])
         Line.open("annex", kinds)
         send(test, :streaming)

         receive do
           {:line_question, text} -> send(test, {:asked, Jason.decode!(text)})
         end

         receive do: (:close -> :ok)
       end},
      restart: :temporary
    )

    assert_receive :streaming
  end

  @tag spec: "ontic.platform.open_line"
  test "threads and a session are read over the stream that the other machine opened", %{s: s} do
    pm = ToolsHelpers.session!(s.pm, status: :running, domain: :work)
    connect!()

    assert {:ok, %{"threads" => threads}} = ask(:get, "/threads", %{"limit" => 5})
    assert Enum.any?(threads, &(&1["session_id"] == pm.id))
    assert_received {:called, "POST", "/peer/v1/answers/" <> _}

    # The same words as on the route, and the same with only an open connection.
    assert {:error, missing} = ask(:get, "/sessions/" <> Ecto.UUID.generate())
    assert missing =~ "No session has the id"
    assert ask(:get, "/sessions/nope", %{}, open_only: true) == ask(:get, "/sessions/nope")
  end

  @tag spec: ["ontic.platform.open_line", "ontic.tools.operator_address"]
  test "a machine that only connects here names its Operator when a message gets there", %{s: s} do
    pm = ToolsHelpers.session!(s.pm, domain: :work)

    named = fn ->
      {:ok, %{instances: rows}} =
        pm |> Context.for_session() |> Ontic.Tools.call("status.instances", %{})

      Enum.find(rows, &(&1.name == "annex"))[:operator]
    end

    reconnect = fn ->
      stop_supervised!({Peer, "annex"})
      assert eventually(fn -> not Line.open?("annex") end)
      connect!(snapshot: false)
    end

    # Its Operator is personal and the link serves work, so it says nothing.
    connect!(snapshot: false)
    assert named.() == nil

    agent = Ontic.Agents.get("operator")
    ToolsHelpers.put_env(Instances.Config, name: "homebox", domains: [:work], seed_set: :work)
    {:ok, _} = Ontic.Agents.update(:owner, agent, %{profile: "work"}, agent.version)
    reconnect.()
    assert named.() == "annex/operator"

    # Agents here may not write there.
    entry!(%{"may_write_here" => false})
    reconnect.()
    assert named.() == nil
  end

  @tag spec: ["ontic.platform.open_line", "ontic.access.req.machine_names"]
  test "a machine that only connects here says which one it is, so that its name travels" do
    refute Map.has_key?(MachineNames.json(:work), "annex")

    connect!(snapshot: false)
    # Its stream counts as open a moment before it is set up. After an answer it is.
    assert {:ok, _} = ask(:get, "/threads")

    assert MachineNames.json(:work)["annex"] == Instances.local!().id
    assert MachineNames.json(:personal)["annex"] == nil
  end

  @tag spec: ["ontic.platform.open_line", "ontic.web.shell.req.linked_tickets"]
  test "the owner reads the tickets of a machine that only connects here" do
    ToolsHelpers.put_env(Ontic.Bw, impl: Ontic.CompatibilityBwStub)
    path = Path.join(Ontic.TestTmp.dir!("line-board"), "triage")
    board = %{path: path, slug: "triage", name: "triage", domain: :work}
    rows = for n <- 1..60, do: %{"id" => "tk-#{n}", "title" => "Case #{n}", "status" => "open"}
    Ontic.Bw.Store.put_for_test(board, rows)
    connect!()
    # Its stream counts as open a moment before it is set up. After an answer it is.
    assert {:ok, _} = ask(:get, "/threads")

    # This machine cannot open a connection there, so no route is called.
    Ontic.Fleet.Store.update("annex", &Map.merge(&1, %{enabled: false, they_connect: true}))
    assert [%{name: "annex", way: :line} = annex] = Tickets.machines()

    assert {:ok, %{rows: rows, total: 60, boards: [%{slug: "annex--triage"}]}} =
             Tickets.list(annex, :work, %{"limit" => 50})

    assert length(rows) == 50
    assert {:ok, %{ticket: %{"title" => "Case 7"}}} = Tickets.get(annex, "triage", "tk-7")
    refute_received {:called, "GET", "/peer/v1/operator/tickets" <> _}

    entry!(%{"may_ask_here" => false})
    assert Tickets.list(annex, :work, %{}) == {:refused, Instances.refusal("annex", :ask)}
    assert Line.question(:get, "/tickets", %{}) == nil
  end

  @tag spec: ["ontic.platform.open_line", "ontic.web.shell.req.palette_linked_messages"]
  test "the owner searches what was said on a machine that only connects here", %{s: s} do
    stamp = DateTime.to_iso8601(DateTime.utc_now())

    for {agent, domain, text} <- [
          {s.pm, :work, "The wombat poller backs off."},
          {s.chief, :personal, "The wombat sleeps at home."}
        ] do
      said = ClaudeTranscript.said("m-1", text, stamp)
      asked = ClaudeTranscript.prompt("Why so slow?", stamp)
      {id, pointer} = ClaudeTranscript.write!([asked, said])
      fields = %{harness: :claude, harness_session_id: id, pointer: pointer, domain: domain}
      ToolsHelpers.session!(agent, fields)
    end

    connect!()
    peer = Map.put(@asking, :allowed_domains, [:work])
    search = &Remote.search_messages(peer, "wombat", &1, reader: "page-1")

    # The link serves work, so nothing said at home comes along, whatever is asked for.
    assert {:ok, %{hits: [hit], left: 0, failed: 0, next: nil}} = search.(:all)
    assert %{instance: "annex", snippet: "The wombat poller" <> _, whole: true} = hit
    assert %{text: "The wombat poller backs off.", asked: "Why so slow?", opens?: false} = hit
    assert {:ok, %{hits: [%{path: path}]}} = search.(:work)
    assert path == hit.path
    refute_received {:called, "GET", "/peer/v1/messages"}

    # It has not said yet that it gives work alone, so it says so when it is asked.
    Ontic.Fleet.Served.forget("annex")
    both = %{peer | allowed_domains: [:personal, :work]}
    assert {:error, {:refused, why}} = Remote.search_messages(both, "wombat", :personal)
    assert why =~ "anything personal"

    entry!(%{"may_ask_here" => false})
    assert search.(:all) == {:error, {:refused, Instances.refusal("annex", :ask)}}
    assert Line.question(:get, "/messages", %{}) == nil
  end

  @tag spec: "ontic.web.shell.req.palette_linked_messages"
  test "a search waits for no machine that is away or too old for it" do
    peer = Map.put(@asking, :allowed_domains, [:work])
    assert Remote.search_messages(peer, "wombat", :all) == {:error, :offline}
    stream!(["threads"])
    assert Remote.search_messages(peer, "wombat", :all) == {:error, :updating}
  end

  @tag spec: ["ontic.platform.open_line", "ontic.workers.remote_callers"]
  test "workers.status and workers.read go over it, and a worker that the asking machine started always is",
       %{s: s} do
    worker! = fn ref, fields ->
      row = %{
        ticket_ref: ref,
        title: "Trim",
        project_id: s.pm.project_id,
        mode: :prompt,
        repo: "o/r"
      }

      Ontic.WorkersHelpers.insert_worker!(Map.merge(Map.put(row, :status, :failed), fields))
    end

    worker!.("adhoc-own", %{started_by_remote: %{"peer" => "annex", "domain" => "work"}})
    worker!.("adhoc-other", %{})
    connect!()

    assert {:ok, %{"ended" => %{"count" => 2}}} = ask(:get, "/workers/status")
    one = &ask(:get, "/workers/status", %{"ticket_ref" => &1})

    assert {:ok, %{"workers" => [%{"ticket" => "adhoc-other", "title" => "Trim"}]}} =
             one.("adhoc-other")

    output = &ask(:get, "/workers/read", %{"ticket_ref" => &1, "lines" => 5})
    assert {:ok, %{"ticket" => "adhoc-other", "tool_calls" => []}} = output.("adhoc-other")
    assert output.("adhoc-none") == {:error, "adhoc-none has no worker."}
    assert ask(:get, "/workers/read") == {:error, "ticket_ref is required."}

    refute_received {:called, "GET", "/peer/v1/agent/workers/" <> _}
    assert Line.question(:get, "/workers/status", %{"start_id" => Ecto.UUID.generate()}) == nil

    entry!(%{"may_ask_here" => false, "may_write_here" => true})
    assert {:ok, %{"workers" => [%{"ticket" => "adhoc-own"}]}} = one.("adhoc-own")
    assert {:ok, %{"ticket" => "adhoc-own"}} = output.("adhoc-own")
    assert one.("adhoc-other") == {:error, Instances.refusal("annex", :ask)}
    assert output.("adhoc-other") == {:error, Instances.refusal("annex", :ask)}
    assert ask(:get, "/workers/status") == {:error, Instances.refusal("annex", :ask)}

    # A link that may do nothing here hears of no worker at all.
    entry!(%{"may_call_here" => false})
    params = %{"ticket_ref" => "adhoc-own"}

    for kind <- ["worker-status", "worker-read"] do
      question = %{"kind" => kind, "domain" => "work", "params" => params}
      assert {422, body} = Line.answer("annex", question)
      assert Jason.decode!(body)["error"] == Instances.refusal("annex", :ask)
    end
  end

  @tag spec: ["ontic.platform.open_line", "ontic.tools.remote_workers"]
  test "a machine that is too old for a read of its workers is named as the one to update",
       %{s: s} do
    ctx = s.pm |> ToolsHelpers.session!(domain: :work) |> Context.for_session()
    connects!()
    stream!(["threads", "worker-sessions"])

    for tool <- ["workers.status", "workers.read"] do
      args = %{"instance" => "annex", "ticket_ref" => "adhoc-own"}
      assert {:error, why} = WorkerTools.call(tool, args, ctx)
      assert why =~ "annex runs an Ontic that cannot answer over the connection it opened."
      assert why =~ "Update it there."
    end

    refute_received {:asked, _}
  end

  @tag spec: "ontic.platform.open_line"
  test "a start, a stop and a message are never asked over it" do
    pid = connect!()

    for path <- ["/workers/start", "/workers/stop", "/workers/message", "/messages/deliver"] do
      assert Line.question(:post, path, %{}) == nil
      assert {:error, why} = ask(:post, path, %{"ticket_ref" => "bw-1"})
      assert why =~ "This machine cannot open a connection to annex"
      assert {:error, :outdated} = ask(:post, path, %{}, open_only: true)
    end

    # Nor does the machine that answers take one that is written there by hand.
    for kind <- ~w(start stop message workers) do
      question = %{"kind" => kind, "domain" => "work", "params" => %{}}
      assert {422, body} = Line.answer("annex", question)
      assert body =~ "homebox does not answer that to annex."
    end

    assert Process.alive?(pid)
    refute_received {:called, "POST", _}
  end

  @tag spec: "ontic.platform.open_line"
  test "the machine that answers checks the link, the domain and whether agents may ask", %{s: s} do
    home = ToolsHelpers.session!(s.chief, domain: :personal)

    ask =
      &Line.answer("annex", %{"kind" => "session", "domain" => &1, "params" => %{"id" => home.id}})

    # A link for work reads nothing personal, whatever the question says.
    assert {422, body} = ask.("work")
    assert body =~ "No session has the id"
    refute body =~ "turns"
    assert {422, body} = ask.("personal")
    assert body =~ "homebox does not let annex see anything personal."

    entry!(%{"may_ask_here" => false})
    assert {422, body} = ask.("work")
    assert Jason.decode!(body)["error"] == Instances.refusal("annex", :ask)

    # As the route does, a refused list names the PMs that may still be written to.
    entry!(%{"may_ask_here" => false, "may_write_here" => true})
    refused = %{"kind" => "threads", "domain" => "work", "params" => %{}}
    assert {422, body} = Line.answer("annex", refused)
    assert body =~ "You can write to these PMs (leads) there: homebox/"
    entry!(%{"may_ask_here" => false, "may_write_here" => false})
    assert {422, body} = Line.answer("annex", refused)
    assert Jason.decode!(body)["error"] == Instances.refusal("annex", :ask)

    # Only the answer for asking counts, not the one for the whole link.
    entry!(%{"may_call_here" => false, "may_ask_here" => true})
    threads = %{"kind" => "threads", "domain" => "work", "params" => %{}}
    assert {200, _} = Line.answer("annex", threads)

    entry!(%{"enabled" => false})
    assert {422, _} = Line.answer("annex", threads)
    assert {422, _} = Line.answer("cedar", threads)
  end

  @tag spec: "ontic.platform.open_line"
  test "with no stream, an older reader or one that goes away nobody waits" do
    assert {:error, :offline} = ask(:get, "/threads", %{}, open_only: true)
    assert {:error, why} = ask(:get, "/threads")
    assert why =~ "annex is not connected now"

    stream!([])
    assert {:error, :outdated} = ask(:get, "/threads", %{}, open_only: true)
    assert {:error, why} = ask(:get, "/threads")
    assert why =~ "Update it there."

    # The newest stream is asked. It ends in the middle.
    test = self()

    stream =
      spawn(fn ->
        Process.put(:"$callers", [test])
        Line.open("annex", ["threads"])
        send(test, :newest)
        receive do: ({:line_question, _} -> :gone)
      end)

    assert_receive :newest
    assert {:error, :offline} = ask(:get, "/threads", %{}, open_only: true, receive_ms: 5_000)
    refute Process.alive?(stream)
  end

  @tag spec: "ontic.platform.open_line"
  test "a late answer and one of another machine reach nobody" do
    stream!(["threads"])
    asker = Task.async(fn -> ask(:get, "/threads", %{}, open_only: true, receive_ms: 300) end)
    assert_receive {:asked, %{"id" => id, "kind" => "threads", "domain" => "work"}}
    assert Line.take("cedar", id, 200, %{"threads" => []}) == :gone
    assert Task.await(asker) == {:error, :late}
    assert Line.take("annex", id, 200, %{"threads" => []}) == :gone
  end

  @tag spec: "ontic.platform.open_line"
  test "a process that asked hears nothing more of the stream afterwards" do
    test = self()

    for wait <- [5_000, 0] do
      stream =
        spawn_link(fn ->
          Process.put(:"$callers", [test])
          Line.open("annex", ["threads"])

          receive do
            {:line_question, text} ->
              Line.take("annex", Jason.decode!(text)["id"], 200, %{"threads" => []})
          end

          receive do: (:close -> :ok)
        end)

      assert eventually(fn -> Line.open?("annex") end)
      ask(:get, "/threads", %{}, open_only: true, receive_ms: wait)
      assert Process.info(self(), :monitors) == {:monitors, []}
      ref = Process.monitor(stream)
      send(stream, {:line_question, ~s({"id":"none"})})
      send(stream, :close)
      assert_receive {:DOWN, ^ref, :process, ^stream, :normal}
      refute_received _anything
    end
  end

  @tag spec: "ontic.platform.open_line"
  test "one question too many is refused at once, and a read that hangs gives its place back" do
    path = Path.join(Ontic.TestTmp.dir!("line-hangs"), "triage")
    ToolsHelpers.put_env(Ontic.Bw, impl: HangingBw, boards: [{path, :work}])
    board = %{path: path, slug: "triage", name: "triage", domain: :work}
    row = %{"id" => "tk-1", "title" => "Case 1", "status" => "open"}
    Ontic.Bw.Store.put_for_test(board, [row])
    fleet = Ontic.Env.get(Ontic.Fleet, [])
    Ontic.TestEnv.put(Ontic.Fleet, Keyword.put(fleet, :answer_ms, 1_500))
    pid = connect!()

    question = {"ticket_history", %{"board" => "triage", "id" => "tk-1"}}
    read = fn -> Line.ask("annex", :work, question, 10_000) end
    hanging = for _ <- 1..8, do: Task.async(read)
    for _ <- 1..8, do: assert_receive(:reading, 2_000)

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:ok, 422, %{"error" => busy}} = read.()
      assert busy == "homebox answers too many questions at once. Ask again in a moment."
    end)

    for answer <- Task.await_many(hanging, 10_000) do
      assert {:ok, 422, %{"error" => "homebox could not read that in time."}} = answer
    end

    assert eventually(fn -> :sys.get_state(pid).answers == [] end)
    assert {:ok, %{"threads" => _}} = ask(:get, "/threads", %{"limit" => 1})

    # A connection that ends takes its reads with it.
    asker = Task.async(read)
    assert_receive :reading, 2_000
    assert [reader] = :sys.get_state(pid).answers
    {:links, links} = Process.info(reader, :links)
    refs = for one <- links -- [pid], do: Process.monitor(one)
    assert refs != []
    Peer.retry("annex")
    for ref <- refs, do: assert_receive({:DOWN, ^ref, :process, _, :killed}, 1_000)
    Task.shutdown(asker, :brutal_kill)
  end

  @tag spec: ["ontic.platform.open_line", "ontic.tools.remote_messages"]
  test "a message to a machine that only connects here waits for its fetch, with no try", %{s: s} do
    ctx = s.pm |> ToolsHelpers.session!(domain: :work) |> Context.for_session()
    entry!(%{"enabled" => false})
    assert {:error, why} = Messages.send(ctx, "annex/env-pm", "Hello", "messages.send")
    assert why =~ "connection to annex is switched off"
    assert why =~ "Ask Owner to switch it on in Settings, Instances, then send it again."
    assert {:error, _} = AgentRpc.peer("annex")

    connects!()
    assert {:ok, %{message_id: id}} = Messages.send(ctx, "annex/env-pm", "Hello", "messages.send")
    assert Outbox.push("annex") == nil
    row = Repo.one!(from o in Outbox, where: o.message_id == ^id)
    assert {row.status, row.attempts, row.last_error} == {:queued, 0, nil}
    assert [%{"message_id" => ^id}] = Outbox.pending_for("annex")
  end

  @tag spec: ["ontic.platform.open_line", "ontic.tools.remote_workers"]
  test "so does a message to its worker, and the answer says it waits", %{s: s} do
    ctx = s.pm |> ToolsHelpers.session!(domain: :work) |> Context.for_session()
    connects!()
    args = %{"instance" => "annex", "ticket_ref" => "work-1", "text" => "Rebase it"}

    assert {:ok, %{delivery: "queued", message_id: id}} =
             WorkerTools.call("workers.message", args, ctx)

    assert [%{"message_id" => ^id, "to" => "work-1"}] = Outbox.pending_for("annex")
  end

  @tag spec: "ontic.platform.fleet_peer"
  test "a peer that is switched off while it is online is not online any more" do
    FleetStub.online!("annex", FleetStub.snapshot())
    assert %{status: :online} = Ontic.Fleet.Store.get("annex")
    Ontic.Fleet.Store.update("annex", &Map.merge(&1, %{enabled: false, they_connect: true}))
    :ok = stop_supervised({Peer, "annex"})
    assert %{status: :offline} = Ontic.Fleet.Store.get("annex")
  end

  @tag spec: ["ontic.platform.open_line", "ontic.platform.peer_registry"]
  test "such a machine counts as on, and as online while its stream is open" do
    status = fn -> Enum.find(Instances.peer_statuses(), &(&1.name == "annex")) end
    Ontic.Fleet.Store.update("annex", &Map.merge(&1, %{enabled: false, they_connect: true}))
    assert %{enabled: true, status: :offline} = status.()
    stream!([])
    assert %{enabled: true, status: :online} = status.()

    connects!()
    assert {:ok, %{peers: [peer], refused: []}} = Instances.read_peers()
    assert %{enabled: false, they_connect: true, may_ask_here: true, ssh_target: nil} = peer
    assert Instances.may_start_here?("annex") and Instances.may_write_here?("annex")
    entry!(%{"they_connect" => true})
    assert {:ok, %{peers: [%{enabled: true, they_connect: false}]}} = Instances.read_peers()
  end
end
