defmodule Ontic.Fleet.LineRequestTest do
  # Both ends run here. "desk" is the machine that cannot connect, and "laptop" the one that
  # opens the connection to it. The peer process "desk" is laptop's: it reads the event stream
  # that the real agent endpoint writes and sends its answers back. The one called "laptop" is
  # desk's, and has only that stream to ask over.
  use OnticWeb.ConnCase, async: true

  @moduletag :projects
  @moduletag spec: "ontic.platform.line_requests"

  import Ontic.RuntimeCase, only: [eventually: 1]
  import Phoenix.LiveViewTest

  import ExUnit.CaptureLog, only: [capture_log: 1]

  alias Ontic.{FleetStreamAdapter, FleetStub, Instances, TestEnv, ToolsHelpers}
  alias Ontic.Fleet.FactSync.Exchange
  alias Ontic.Fleet.{Line, LineRequest, Manager, Once, Peer, Remote, Store}
  alias Ontic.Fleet.Once.Answers
  alias Ontic.Repo
  alias Ontic.Threads.Thread
  alias OnticWeb.{AgentEndpoint, AgentRouter}
  alias OnticWeb.Peer.LineRoutes

  setup do
    FleetStub.use_stub!()
    s = ToolsHelpers.seed!()
    TestEnv.put(Instances.Config, name: "here")
    link!(["work", "personal"])
    FleetStub.peer!("desk")
    FleetStub.peer!("laptop", %{enabled: false, they_connect: true, ssh_target: nil})
    for name <- ["desk", "laptop"], do: FleetStub.write_key!(name, "one-key")
    %{s: s}
  end

  # What laptop's link to desk allows.
  defp link!(domains, fields \\ %{}) do
    desk = %{"name" => "desk", "ssh_target" => "me@desk", "allowed_domains" => domains}

    laptop = %{
      "name" => "laptop",
      "enabled" => false,
      "they_connect" => true,
      "allowed_domains" => ["work", "personal"]
    }

    File.mkdir_p!(Path.dirname(Instances.peers_path()))
    File.write!(Instances.peers_path(), Jason.encode!([Map.merge(desk, fields), laptop]))
    File.chmod!(Instances.peers_path(), 0o600)
  end

  # Laptop's calls to desk arrive at desk's endpoint. Its own snapshot of desk plays no part.
  defp connect! do
    test = self()

    Req.Test.stub(Ontic.Req, fn conn ->
      conn = put_req_header(conn, "x-ontic-peer", "laptop")
      send(test, {:called, conn.request_path})

      case conn.request_path do
        "/peer/v1/events" ->
          {owner, gen} = conn.private.req_private.ontic_fleet
          endpoint(FleetStreamAdapter.wrap(conn, owner, gen))

        "/peer/v1/snapshot" ->
          Plug.Conn.send_resp(conn, 503, "")

        _answer ->
          endpoint(conn)
      end
    end)

    start_supervised!({Peer, name: "desk", callers: [self()]})
    assert eventually(fn -> Line.open?("laptop") end)
  end

  defp follow! do
    assert eventually(fn -> match?(%{enabled: true, line: true}, Store.get("laptop")) end)
    start_supervised!({Peer, name: "laptop", callers: [self()]}, id: :over_the_line)
    assert eventually(fn -> match?(%{status: :online, snapshot: %{}}, Store.get("laptop")) end)
  end

  defp endpoint(conn), do: AgentEndpoint.call(conn, AgentEndpoint.init([]))

  # The same request as laptop gets it from a machine that can connect to it.
  defp direct(path, body \\ nil) do
    method = if body, do: :post, else: :get

    conn =
      Plug.Test.conn(method, "http://127.0.0.1" <> path, body && Jason.encode!(body))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-ontic-peer", "desk")
      |> put_req_header("authorization", "Bearer one-key")
      |> endpoint()

    {conn.status, conn.resp_body}
  end

  defp over_line(path, opts \\ []) do
    {:ok, req} = Peer.rpc("laptop")

    case Req.get(req, [url: path] ++ opts) do
      {:ok, response} -> {response.status, response.body}
      {:error, error} -> error
    end
  end

  test "desk reads laptop's snapshot over the connection that laptop opened, and hears of changes" do
    connect!()
    follow!()
    assert %{"instance" => "here", "agents" => agents} = Store.get("laptop").snapshot
    assert Enum.any?(agents, &(&1["slug"] == "triage-pm"))

    before = Store.get("laptop").last_seen_at
    Phoenix.PubSub.broadcast(Ontic.PubSub, Ontic.Attention.topic(), {:attention, :changed})
    assert eventually(fn -> Store.get("laptop").last_seen_at != before end)
  end

  test "each read answers as on a direct link, for a link with both domains and for one", %{s: s} do
    for {slug, domain} <- [{"work-line", :work}, {"home-line", :personal}] do
      {:ok, project} = Ontic.Projects.create(:owner, %{name: slug, slug: slug, domain: domain})
      {:ok, _} = Ontic.Threads.create(project, %{title: slug, harness: "claude"}, by: :owner)
    end

    ToolsHelpers.session!(s.pm, status: :ended, domain: :work)
    connect!()
    follow!()

    for domains <- [["work", "personal"], ["work"]] do
      link!(domains)

      answers =
        for path <- [
              "/peer/v1/operator/threads/triage-pm",
              "/peer/v1/operator/threads/nobody",
              "/peer/v1/projects/work-line",
              "/peer/v1/projects/home-line",
              "/peer/v1/operator/sessions",
              "/peer/v1/artifacts?limit=5"
            ],
            into: %{} do
          assert {path, over_line(path)} == {path, direct(path)}
          {path, elem(over_line(path), 0)}
        end

      hidden = answers["/peer/v1/projects/home-line"]
      assert if(domains == ["work"], do: hidden in [403, 404], else: hidden == 200)
    end
  end

  test "a picture goes into its file here, whole and as a direct link gives it" do
    connect!()
    follow!()
    bytes = <<137, 80, 78, 71, 13, 10, 26, 10>> <> :crypto.strong_rand_bytes(700_000)
    stored = Ontic.TestTmp.dir!("line-picture") |> Path.join("shop.png")
    File.write!(stored, bytes)
    {:ok, ref} = Ontic.Attachments.receive_file({:work, Ecto.UUID.generate()}, stored, "shop.png")
    into = stored <> ".here"
    assert {:ok, path, "image/png"} = Remote.get_file("laptop", ref.id, false, into)
    assert File.read!(path) == bytes

    assert {:error, _why} =
             Remote.get_file("laptop", "work-" <> Ecto.UUID.generate(), false, into)
  end

  test "a live thread comes piece by piece, and ends there once nobody reads it here" do
    # The next piece finds nobody. On a quiet thread that is its heartbeat.
    TestEnv.put(Ontic.Fleet, Keyword.put(Ontic.Env.fetch!(Ontic.Fleet), :heartbeat_ms, 50))
    connect!()
    follow!()
    {:ok, _ref, reader} = Remote.stream_thread("laptop", "triage-pm")
    assert_receive {:remote_thread, ref, {:data, "event: page" <> _}}, 5_000
    streams = fn -> for {_pid, :stream} <- requests(), do: :stream end
    # The thread, and the events that desk follows.
    assert length(streams.()) == 2

    Process.unlink(reader)
    Process.exit(reader, :kill)
    Phoenix.PubSub.broadcast(Ontic.PubSub, "none", ref)
    assert eventually(fn -> streams.() == [:stream] end)
  end

  defp requests, do: :sys.get_state(Peer.whereis("desk")).requests

  describe "the page of a thread there" do
    setup :register_and_log_in_owner

    test "opens over it, and says in words what does not work this way yet", %{conn: conn} do
      connect!()
      follow!()
      {:ok, view, _html} = live(conn, "/instances/laptop/chat/triage-pm")
      assert eventually(fn -> has_element?(view, "#thread-header", "Triage PM") end)
      assert eventually(fn -> not has_element?(view, "#loading-history") end)
      refute has_element?(view, "#remote-offline, #history-failure, #remote-gone")

      {status, words} = ask("/peer/v1/operator/threads/triage-pm/files", method: :post, body: "x")
      assert {status, words =~ "laptop only connects to this machine"} == {422, true}
    end
  end

  test "with May connect here off nothing gets in, and it works again once it is on" do
    link!(["work", "personal"], %{"may_call_here" => false})
    connect!()
    assert Line.answers?("laptop", "threads")
    refute Line.answers?("laptop", "reads")
    assert %{enabled: false} = Store.get("laptop")

    link!(["work", "personal"])
    Peer.retry("desk")
    follow!()

    # Turned off while the connection is open, the next request already gets the wrong key's no.
    link!(["work", "personal"], %{"may_call_here" => false})
    assert {401, body} = over_line("/peer/v1/operator/threads/triage-pm")
    assert body =~ "wrong peer key"
  end

  test "a machine that is connected already is read as soon as its link is written here" do
    connect!()
    assert %{enabled: true} = Store.get("laptop")
    # As the entry stands right after the owner saved it.
    Store.put(%{Store.get("laptop") | enabled: false, line: false})
    sup = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
    Manager.sync(sup)
    assert %{enabled: true, line: true} = Store.get("laptop")
    assert is_pid(Peer.whereis("laptop"))
    assert eventually(fn -> match?(%{status: :online, snapshot: %{}}, Store.get("laptop")) end)
  end

  test "a dropped connection reads as away, and nothing is sent a second time" do
    asked = line!(["reads"])
    task = Task.async(fn -> ask("/peer/v1/operator/threads/triage-pm") end)
    assert %{"path" => "/peer/v1/operator/threads/triage-pm"} = asked.()
    stop_supervised!(:line)
    assert %Req.TransportError{reason: :closed} = Task.await(task)

    asked = line!(["reads"])
    refute_receive {:asked, _again}, 100
    assert is_function(asked)
  end

  @tag spec: "ontic.tools.remote_messages"
  test "laptop goes on fetching its messages and syncing its facts from its own side", %{s: s} do
    connect!()
    follow!()

    {:ok, %{message_id: id}} =
      s.pm
      |> ToolsHelpers.session!()
      |> Ontic.Tools.Context.for_session()
      |> Ontic.Messages.send("laptop/env-pm", "Is the poller green?", "messages.send")

    pending = "/peer/v1/outbox/pending"
    conn = Plug.Test.conn(:get, "http://127.0.0.1" <> pending)

    conn =
      conn
      |> put_req_header("x-ontic-peer", "laptop")
      |> put_req_header("authorization", "Bearer one-key")
      |> endpoint()

    assert %{"messages" => [%{"message_id" => ^id}]} = json_response(conn, 200)

    takes = put_in(Store.get("laptop").snapshot, ["capabilities", "fact_sync"], true)
    Store.update("laptop", &%{&1 | snapshot: takes})
    assert {:error, :skipped} = Exchange.run("laptop")
  end

  test "a line that comes back soon changes nothing, and one that stays away keeps its threads" do
    connect!()
    follow!()

    for gen <- 2..3 do
      :ok = stop_supervised({Peer, "desk"})
      assert eventually(fn -> not Line.open?("laptop") end)
      assert %{status: :online, snapshot: %{}} = Store.get("laptop")
      connect!()
      assert eventually(fn -> :sys.get_state(Peer.whereis("laptop")).gen >= gen end)
      assert %{status: :online, snapshot: %{}} = Store.get("laptop")
    end

    # The time in which a line may come back is over.
    laptop = Peer.whereis("laptop")
    :ok = stop_supervised({Peer, "desk"})
    assert eventually(fn -> :sys.get_state(laptop).grace != nil end)
    send(laptop, :grace_over)
    assert eventually(fn -> Store.get("laptop").status == :offline end)
    assert Enum.any?(Remote.agents(), &(&1.slug == "triage-pm" and &1.down))
  end

  test "an answer with a piece missing fails, and pieces of another machine count for nothing" do
    asked = line!(["reads"])
    task = Task.async(fn -> ask("/peer/v1/operator/sessions") end)
    %{"id" => id} = asked.()

    head =
      %{status: 200, headers: [["content-type", "text/plain"]]}
      |> Jason.encode!()
      |> Base.encode64()

    assert piece("desk", id, "n=0", "stolen", head) == 404
    assert piece("laptop", id, "n=0", "one ", head) == 200
    assert piece("laptop", id, "n=1&end=done", "two") == 200
    assert {200, "one two"} = Task.await(task)
    assert piece("laptop", id, "n=2", "late") == 404

    task = Task.async(fn -> ask("/peer/v1/operator/sessions") end)
    %{"id" => id} = asked.()
    assert piece("laptop", id, "n=0", "one ", head) == 200
    assert piece("laptop", id, "n=2&end=done", "three") == 200
    assert %Req.TransportError{reason: :closed} = Task.await(task)
  end

  test "an older Ontic is asked nothing, and a route that no list names stays here" do
    line!(["threads"])
    assert {422, body} = ask("/peer/v1/operator/threads/triage-pm")
    assert body =~ "laptop needs a newer Ontic"

    for path <- ["/peer/v1/outbox/pending", "/ops/ping", "/peer/v1/agent/threads", "/mcp"] do
      assert {422, body} = ask(path)
      assert body =~ "only connects to this machine"
    end

    refute_received {:asked, _text}

    Manager.line_opened("laptop", ["reads"])
    assert %{enabled: true} = Store.get("laptop")
    Manager.line_opened("laptop", ["threads"])
    assert %{enabled: false, snapshot: nil, status: :offline} = Store.get("laptop")
  end

  test "the line carries the reads and acts of the owner's pages, and nothing else" do
    files = ~r"/(files|uploads|moves/.*|backfill/.*)$"

    for %{verb: verb, path: "/peer/v1/" <> _ = path} <- Phoenix.Router.routes(AgentRouter) do
      group =
        cond do
          verb == :get and path =~ ~r"^/peer/v1/(agent|outbox)/|/(conversation|preview)$" -> nil
          verb == :get -> "reads"
          path =~ ~r"^/peer/v1/operator/" and not (path =~ files) -> "acts"
          true -> nil
        end

      method = verb |> to_string() |> String.upcase()
      assert LineRoutes.group(method, path) == group, path
    end

    for path <- ["/peer/v1/no_such_page", "/healthz", "/mcp"],
        do: refute(LineRoutes.group("GET", path) || LineRoutes.group("POST", path))
  end

  describe "an act of the owner" do
    test "is done there once, and says what a direct link says", %{s: s} do
      connect!()
      follow!()
      threads = Repo.aggregate(Thread, :count)
      assert {:ok, path} = Remote.start_agent_thread("laptop", s.pm.slug)
      assert Repo.aggregate(Thread, :count) == threads + 1
      assert Repo.get(Thread, Path.basename(path))

      {status, body} = act("/peer/v1/operator/agents/nobody/threads", %{})
      assert {status, body} == direct("/peer/v1/operator/agents/nobody/threads", %{})
      assert status == 404

      link!(["work", "personal"], %{"may_call_here" => false})
      assert {status, _why} = act("/peer/v1/operator/agents/triage-pm/threads", %{})
      assert status == 401
      assert Repo.aggregate(Thread, :count) == threads + 1
    end

    test "whose answer got lost is asked for again, and never done twice", %{s: s} do
      threads = Repo.aggregate(Thread, :count)
      asked = line!(["reads", "acts"])
      path = "/peer/v1/operator/agents/#{s.pm.slug}/threads"
      task = Task.async(fn -> act(path, %{}) end)
      first = asked.()
      # It is done there, and the line drops before the answer is out.
      test = self()

      {pid, ref} =
        spawn_monitor(fn ->
          Process.put(:"$callers", [test])
          LineRequest.run(nobody(), "desk", first)
        end)

      assert_receive {:DOWN, ^ref, :process, ^pid, _why}, 5_000
      assert Repo.aggregate(Thread, :count) == threads + 1
      stop_supervised!(:line)

      asked = line!(["reads", "acts"])
      again = asked.()
      assert again == first
      req = Req.new(retry: false, plug: &answer_to(test, &1))
      :ok = LineRequest.run(req, "desk", again)
      assert_receive {:piece, head, body}
      assert %{"status" => 200} = head |> Base.decode64!() |> Jason.decode!()
      assert %{"slug" => id} = Jason.decode!(body)
      assert Repo.get(Thread, id)
      assert Repo.aggregate(Thread, :count) == threads + 1

      assert piece("laptop", first["id"], "n=0&end=done", body, head) == 200
      assert {200, _same} = Task.await(task)

      # The database knows that it was asked, and nothing of what it answered.
      assert [%{answer: nil} = row] = Repo.all(Once)
      refute inspect(row, limit: :infinity) =~ id

      # What was in memory is gone after a restart.
      send(Answers, {:drop, {"desk", "private:" <> first["id"]}})
      :ok = LineRequest.run(req, "desk", again)
      assert_receive {:piece, head, body}
      assert %{"status" => 409} = head |> Base.decode64!() |> Jason.decode!()
      assert body =~ "This may have been done. Look before you try again."
      assert Repo.aggregate(Thread, :count) == threads + 1
    end

    test "stands in no log when something breaks on the way" do
      # Any text will do, so it is a new id each time.
      sent = Ecto.UUID.generate()
      body = ~s({"code": "#{sent}", "broken)
      path = "/peer/v1/operator/agents/triage-pm/threads"
      asked = %{"id" => Ecto.UUID.generate(), "method" => "POST", "path" => path, "body" => body}

      asked =
        Map.merge(asked, %{
          "key" => "one-key",
          "headers" => [["content-type", "application/json"]]
        })

      test = self()
      req = Req.new(retry: false, plug: &answer_to(test, &1))

      log = capture_log(fn -> :ok = LineRequest.run(req, "desk", asked) end)
      assert log =~ "Could not answer #{path} over the line: Plug.Parsers.ParseError"
      refute log =~ sent

      lost = {%KeyError{key: :code, term: sent}, [{Peer, :serve, [%{}, sent], []}]}
      state = %{name: "desk", gen: 1, online?: true, attempt: 0, buffer: sent, key: sent}
      shown = Peer.format_status(%{state: state, message: sent, log: [sent], reason: lost})
      refute inspect(shown) =~ sent
      assert %{reason: {KeyError, [{Peer, :serve, 2, []}]}} = shown

      # Nobody is there to keep it, so the caller hears nothing of it.
      assert Answers.keep(:nobody_there, :key, sent) == :ok
    end

    test "leaves its id for a day and its answer for a short time, up to a size" do
      Once.private("desk", "one", fn -> {:ok, %{}} end)
      Once.run("desk", "two", fn -> {:ok, %{}} end)
      two_days = DateTime.add(DateTime.utc_now(), -2, :day)
      Repo.update_all(Once, set: [inserted_at: two_days])
      Once.private("desk", "three", fn -> {:ok, %{}} end)
      assert Enum.sort(for row <- Repo.all(Once), do: row.request) == ["private:three", "two"]

      answers = start_supervised!({Answers, name: :small_answers, most: 200, ms: 50})
      Answers.keep(answers, :small, {:ok, "code"})
      Answers.keep(answers, :large, {:ok, String.duplicate("x", 200)})
      assert Answers.get(answers, :small) == {:ok, "code"}
      assert Answers.get(answers, :large) == nil
      assert eventually(fn -> Answers.get(answers, :small) == nil end)
      assert %{bytes: 0} = :sys.get_state(answers)
    end

    test "goes to no machine that is away, and to none that does not know it" do
      path = "/peer/v1/operator/agents/triage-pm/threads"
      assert %Req.TransportError{reason: :econnrefused} = act(path, %{})
      line!(["reads"])
      assert {422, why} = act(path, %{})
      assert why =~ "laptop needs a newer Ontic for that."
    end
  end

  defp act(path, body), do: ask(path, method: :post, json: body)

  defp nobody, do: Req.new(retry: false, plug: &Plug.Conn.send_resp(&1, 404, ""))

  defp answer_to(test, conn) do
    [head] = get_req_header(conn, "x-ontic-head")
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    packed? = get_req_header(conn, "x-ontic-packed") == ["gzip"]
    send(test, {:piece, head, if(packed?, do: :zlib.gunzip(body), else: body)})
    Plug.Conn.send_resp(conn, 200, "")
  end

  # This process's stand-in for laptop's stream: it answers `groups` and says what it was asked.
  defp line!(groups) do
    test = self()

    start_supervised!(
      {Task,
       fn ->
         Process.put(:"$callers", [test])
         Line.open("laptop", groups)
         send(test, :streaming)
         pass_on(test)
       end},
      id: :line,
      restart: :temporary
    )

    assert_receive :streaming

    fn ->
      assert_receive {:asked, text}, 2_000
      Jason.decode!(text)
    end
  end

  defp pass_on(test) do
    receive do: ({:line_request, text} -> send(test, {:asked, text}))
    pass_on(test)
  end

  defp ask(path, more \\ []) do
    options = Ontic.Fleet.Transport.Line.req_options(%{name: "laptop"}, :rpc)

    case Req.request(
           [url: path, retry: false, auth: {:bearer, "one-key"}] ++
             options ++ more
         ) do
      {:ok, response} -> {response.status, to_string_body(response.body)}
      {:error, error} -> error
    end
  end

  defp to_string_body(%{} = body), do: Jason.encode!(body)
  defp to_string_body(body), do: body

  defp piece(from, id, query, body, head \\ nil) do
    conn =
      Plug.Test.conn(:post, "http://127.0.0.1/peer/v1/line/#{id}?#{query}", body)
      |> put_req_header("content-type", "application/octet-stream")
      |> put_req_header("x-ontic-peer", from)
      |> put_req_header("authorization", "Bearer one-key")

    conn = if head, do: put_req_header(conn, "x-ontic-head", head), else: conn
    endpoint(conn).status
  end
end
