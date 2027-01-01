defmodule Ontic.Fleet.LineRequestTest do
  # Both ends run here. "desk" is the machine that cannot connect, and "laptop" the one that
  # opens the connection to it. The peer process "desk" is laptop's: it reads the event stream
  # that the real agent endpoint writes and sends its answers back. The one called "laptop" is
  # desk's, and has only that stream to ask over.
  use OnticWeb.ConnCase, async: true

  @moduletag :projects
  @moduletag spec: "ontic.platform.line_requests"

  import ExUnit.CaptureLog
  import Ontic.RuntimeCase, only: [eventually: 1]
  import Phoenix.LiveViewTest

  alias Ontic.{FleetStreamAdapter, FleetStub, Instances, TestEnv, ToolsHelpers}
  alias Ontic.Fleet.FactSync.Exchange
  alias Ontic.Fleet.{Line, LineRequest, Manager, Peer, Remote, Served, Store}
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
          conn = endpoint(FleetStreamAdapter.wrap(conn, owner, gen))
          # Req reads the end of the stream from its own adapter.
          {FleetStreamAdapter, %{mod: mod, state: state}} = conn.adapter
          %{conn | adapter: {mod, state}}

        "/peer/v1/snapshot" ->
          Plug.Conn.send_resp(conn, 503, "")

        _answer ->
          endpoint(conn)
      end
    end)

    start_supervised!({Peer, name: "desk", callers: [self()]})
    assert eventually(fn -> Line.open?("laptop") end)
  end

  # Laptop's connection ends. Each of its processes ends by itself first, since a kill in the middle
  # of a query ends the database of the whole test on Postgres.
  defp hang_up! do
    desk = Peer.whereis("desk")
    :ok = :sys.suspend(desk)
    %{requests: requests, listener: listener} = :sys.get_state(desk)

    for {pid, kind} <- Map.to_list(requests) ++ [{listener, :stream}] do
      ref = Process.monitor(pid)
      if kind == :stream, do: send(pid, {:EXIT, self(), :shutdown})
      assert_receive {:DOWN, ^ref, :process, ^pid, _why}, 5_000
    end

    :ok = stop_supervised({Peer, "desk"})
  end

  defp follow! do
    assert eventually(fn -> match?(%{enabled: true, line: true}, Store.get("laptop")) end)
    start_supervised!({Peer, name: "laptop", callers: [self()]}, id: :over_the_line)
    assert eventually(fn -> match?(%{status: :online, snapshot: %{}}, Store.get("laptop")) end)
  end

  defp endpoint(conn), do: AgentEndpoint.call(conn, AgentEndpoint.init([]))

  # The same request as laptop gets it from a machine that can connect to it.
  defp direct(path) do
    conn =
      Plug.Test.conn(:get, "http://127.0.0.1" <> path)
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

  @tag spec: "ontic.web.shell.req.stamps"
  test "the reader's clock goes over the connection too", %{s: s} do
    ended = ~U[2026-01-15 12:02:30.000000Z]
    row = %{status: :ended, end_reason: :crashed, ended_at: ended, harness: :claude}
    ToolsHelpers.session!(s.pm, Map.put(row, :started_at, ended))
    connect!()
    follow!()
    Ontic.Stamp.configure(%{"zone" => "Asia/Tokyo", "clock" => "24"})
    assert {200, body} = over_line("/peer/v1/operator/threads/triage-pm")
    assert body =~ "mid-turn on Jan 15 2026 at 21:02" or body =~ "mid-turn on Jan 15 at 21:02"
  end

  @tag spec: "ontic.platform.copy_switches"
  test "each side says over the connection too whether it is temporary" do
    connect!()
    follow!()
    :ok = Served.learn_temporary("laptop", ["yes"])
    :ok = Served.learn_temporary("desk", ["yes"])
    assert {200, _body} = over_line("/peer/v1/operator/sessions")
    refute Served.temporary?("laptop")
    refute Served.temporary?("desk")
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
    # The next heartbeat is what finds that nobody reads any more.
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

  test "a read that hangs ends in words, for good, when the other machine stops waiting" do
    # The handler runs in the process that serves the read, and only that one hangs.
    hang = fn _event, _times, _meta, _config ->
      if Process.get(:hangs), do: receive(do: (:go_on -> :ok))
    end

    :ok = :telemetry.attach(self(), [:phoenix, :router_dispatch, :start], hang, nil)
    test = self()
    on_exit(fn -> :telemetry.detach(test) end)
    asked = asked("/peer/v1/operator/sessions", %{"wait_ms" => 200})
    req = held_req()

    {pid, ref} =
      spawn_monitor(fn ->
        Process.put(:"$callers", [test])
        Process.put(:hangs, true)
        LineRequest.run(req, "desk", asked)
      end)

    assert_receive {:piece, _sender, %{"n" => "0", "end" => "done"}, 504, body}, 5_000
    assert body =~ "here could not read that in time."
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
  end

  test "a file is read a piece at a time, each once the one before it arrived" do
    stored = Ontic.TestTmp.dir!("line-pieces") |> Path.join("shop.png")
    bytes = <<137, 80, 78, 71, 13, 10, 26, 10>> <> :crypto.strong_rand_bytes(600_000)
    File.write!(stored, bytes)
    {:ok, ref} = Ontic.Attachments.receive_file({:work, Ecto.UUID.generate()}, stored, "shop.png")
    asked = asked("/peer/v1/operator/files/#{ref.id}")
    req = held_req()
    task = Task.async(fn -> LineRequest.run(req, "desk", asked) end)

    assert pieces([]) == bytes
    assert Task.await(task) == :ok
  end

  defp pieces(got) do
    assert_receive {:piece, sender, asked, _status, piece}, 5_000
    assert byte_size(piece) <= 256 * 1024
    refute_receive {:piece, _sender, _asked, _status, _piece}, 50
    send(sender, :go_on)
    got = [got, piece]
    if asked["end"] == "done", do: IO.iodata_to_binary(got), else: pieces(got)
  end

  test "of a flood only so many run, and only so many are refused in words" do
    connect!()
    desk = Peer.whereis("desk")
    # Each answer hangs on its way, so none of them is over.
    test = self()
    Req.Test.stub(Ontic.Req, &hold(test, &1))

    events =
      for n <- 1..100, into: "" do
        asked = asked("/peer/v1/operator/events", %{"id" => "many-#{n}"})
        "event: request\ndata: #{Jason.encode!(asked)}\n\n"
      end

    send(desk, {:fleet_stream, :sys.get_state(desk).gen, events})
    state = :sys.get_state(desk)
    assert length(for {_pid, :read} <- state.requests, do: :read) == 16
    assert length(state.refusals) == 8
  end

  test "only what stays open counts as a stream" do
    for path <- ["/peer/v1/events", "/peer/v1/operator/threads/events/stream"],
        do: assert(LineRoutes.stream?(path), path)

    for path <- ["/peer/v1/operator/events", "/peer/v1/operator/threads/stream", "/no/stream"],
        do: refute(LineRoutes.stream?(path), path)
  end

  test "what breaks on the way is named in the log, and nothing of what it held" do
    # Any text will do, so it is a new id each time.
    held = Ecto.UUID.generate()
    asked = asked("/peer/v1/operator/sessions", %{"query" => "q=#{held}%ff"})
    log = capture_log(fn -> LineRequest.run(held_req(), "desk", asked) end)
    assert log =~ "Could not answer /peer/v1/operator/sessions over the line: Plug.Conn."
    refute log =~ held

    lost = {%KeyError{key: :name, term: held}, [{Peer, :serve, [%{}, held], []}]}
    state = %{name: "desk", gen: 1, online?: true, attempt: 0, buffer: held}
    shown = Peer.format_status(%{state: state, message: held, log: [held], reason: lost})
    refute inspect(shown) =~ held
    assert %{reason: {KeyError, [{Peer, :serve, 2, []}]}} = shown
  end

  # A request as it stands in the event.
  defp asked(path, fields \\ %{}) do
    asked = %{"id" => Ecto.UUID.generate(), "method" => "GET", "path" => path}
    Map.merge(Map.put(asked, "key", "one-key"), fields)
  end

  # Says each piece to this test, and lets it arrive when told to.
  defp held_req do
    test = self()
    Req.new(retry: false, base_url: "http://laptop", plug: &hold(test, &1))
  end

  defp hold(test, conn) do
    conn = Plug.Conn.fetch_query_params(conn)
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    packed? = Plug.Conn.get_req_header(conn, "x-ontic-packed") == ["gzip"]

    status =
      with [head] <- Plug.Conn.get_req_header(conn, "x-ontic-head"),
           do: head |> Base.decode64!() |> Jason.decode!() |> Map.fetch!("status")

    piece = if packed?, do: :zlib.gunzip(body), else: body
    send(test, {:piece, self(), conn.query_params, status, piece})
    receive do: (:go_on -> :ok), after: (2_000 -> :ok)
    Plug.Conn.send_resp(conn, 200, "")
  end

  describe "the page of a thread there" do
    setup :register_and_log_in_owner

    test "opens over it, and says in words what does not work this way yet", %{conn: conn} do
      connect!()
      follow!()
      {:ok, view, _html} = live(conn, "/instances/laptop/chat/triage-pm")
      assert eventually(fn -> has_element?(view, "#thread-header", "Triage PM") end)
      assert eventually(fn -> not has_element?(view, "#loading-history") end)
      refute has_element?(view, "#remote-offline, #history-failure, #remote-gone")

      # Nothing on it could be done from here, so it offers nothing and says where to write.
      assert has_element?(view, "#remote-reads-only", "Write in it on laptop.")
      view |> element("#thread-info") |> render_click()
      refute has_element?(view, "#composer, #thread-rename, #thread-more-permission-switch")
      refute has_element?(view, "#thread-rename-phone, #thread-definition-phone, #end-session")
      refute has_element?(view, "#thread-watch-pr, #session-info-own-servers")

      assert {:error, {:refused, words}} =
               Remote.thread_action("laptop", "triage-pm", :stop, %{})

      assert words =~ "laptop only connects to this machine"
    end
  end

  describe "the pages" do
    setup :register_and_log_in_owner

    test "offer no act on what a machine shows that is only read, and say where it is done", %{
      conn: conn
    } do
      for reads_only? <- [false, true] do
        annex!(reads_only?)
        {:ok, home, _html} = live(conn, "/")
        place = if reads_only?, do: "#waiting-there-annex ", else: ""
        object = place <> "[id^='object-peer-annex--']"
        assert eventually(fn -> has_element?(home, object) end)
        assert has_element?(home, "[id^='waiting-row-peer-annex--']") != reads_only?
        acts = "[id^='object-peer-annex--'] [phx-click=att_remote]:not([disabled])"
        assert has_element?(home, acts) != reads_only?

        assert has_element?(home, ".o-reads-only [id^='object-peer-annex--']") == reads_only?
        stuck = %{instance: "annex", ref: "bw-9", presence: :stuck}
        assert OnticWeb.RailTriage.for_row(stuck) == [] == reads_only?

        [agent | _] = Remote.agents()
        menu = OnticWeb.LinkedRows.menu(agent, false)
        assert is_map_key(menu, :tuck) != reads_only?

        if reads_only?,
          do: assert(menu.why == "annex only connects to this machine. Do that there.")

        assert "annex" in Remote.thread_machines(:all) != reads_only?
        assert Enum.all?(Remote.workers(), &(&1.shared? == reads_only?))
      end
    end
  end

  # As its peer process leaves it, once over a tunnel and once over its line.
  defp annex!(reads_only?) do
    can = if reads_only?, do: %{}, else: %{"row_acts" => true, "home_actions" => true}

    FleetStub.peer!("annex", %{
      enabled: not reads_only?,
      they_connect: reads_only?,
      line: reads_only?,
      status: :online,
      snapshot: Map.put(FleetStub.snapshot(), "capabilities", can)
    })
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
    # The stream is open a moment before the store says so.
    assert eventually(fn -> match?(%{enabled: true}, Store.get("laptop")) end)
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
      hang_up!()
      assert eventually(fn -> not Line.open?("laptop") end)
      assert %{status: :online, snapshot: %{}} = Store.get("laptop")
      connect!()
      assert eventually(fn -> :sys.get_state(Peer.whereis("laptop")).gen >= gen end)
      assert %{status: :online, snapshot: %{}} = Store.get("laptop")
    end

    # The time in which a line may come back is over.
    laptop = Peer.whereis("laptop")
    hang_up!()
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

  test "the line carries every read of the owner's pages, and nothing that changes something" do
    for %{verb: verb, path: "/peer/v1/" <> _ = path} <- Phoenix.Router.routes(AgentRouter) do
      closed? =
        verb != :get or path =~ ~r"^/peer/v1/(agent|outbox)/" or
          path =~ ~r"/(conversation|preview)$"

      method = verb |> to_string() |> String.upcase()
      assert LineRoutes.group(method, path) == if(closed?, do: nil, else: "reads"), path
    end

    for path <- ["/peer/v1/no_such_page", "/healthz", "/mcp"],
        do: refute(LineRoutes.group("GET", path))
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

  defp ask(path) do
    options = Ontic.Fleet.Transport.Line.req_options(%{name: "laptop"}, :rpc)

    case Req.get(
           [url: path, retry: false, auth: {:bearer, "one-key"}] ++
             options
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
