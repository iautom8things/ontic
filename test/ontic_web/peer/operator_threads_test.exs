Code.require_file("../../ontic/workers/helpers.exs", __DIR__)

defmodule OnticWeb.Peer.OperatorThreadsTest do
  # The owner's threads opened from another of their machines (FC3c), on the
  # fake harness: only the operator key reads or acts, a page holds at
  # most `limit` entries before its cursor, the stream sends the newest
  # page then each change, and a send, a stop, a permission pick and an
  # end act here as the owner on the sending machine.
  use OnticWeb.ConnCase, async: true, group: :logins

  @moduletag :web_threads

  import Ecto.Query, only: [from: 2]

  import Ontic.RuntimeCase,
    only: [
      await_event: 2,
      await_status: 2,
      env_pm!: 0,
      env_slug: 0,
      eventually: 1
    ]

  import Ontic.ToolsHelpers, only: [session!: 2]
  import Phoenix.LiveViewTest, only: [has_element?: 2, has_element?: 3, live: 2, render_hook: 3]

  alias Ontic.{Agents, FakeHarness, FleetStreamAdapter, FleetStub, Projects, Repo, Runtime}
  alias Ontic.Fleet.{Links, Manager}
  alias Ontic.Harness.Models.Catalog
  alias Ontic.Ledger.Change
  alias Ontic.Threads.Move
  alias Ontic.Usage.Entries
  alias Ontic.Workers.{Commitment, Worker}
  alias OnticWeb.ThreadLive.Remote, as: RemoteThread

  alias OnticWeb.ThreadLive.{
    RemoteActivity,
    RemoteFact,
    RemoteHolds,
    RemoteTabs,
    RemoteUsage,
    SentCalls
  }

  alias OnticWeb.ThreadLive.Thread

  @threads "/peer/v1/operator/threads/"

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    seeded = Ontic.ToolsHelpers.seed!()
    fake = FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)

    FleetStub.use_stub!()
    FleetStub.write_key!("homebox", "operator-key")
    FleetStub.link!("homebox")
    FleetStub.write_key!("homebox", "work-key", :agent_work)
    FleetStub.write_key!("homebox", "personal-key", :agent_personal)
    %{s: seeded, log: fake.log}
  end

  defp call(key, method, path, params \\ %{}, headers \\ []) do
    headers
    |> Enum.reduce(build_conn(), fn {name, value}, conn -> put_req_header(conn, name, value) end)
    |> put_req_header("x-ontic-peer", "homebox")
    |> put_req_header("authorization", "Bearer " <> key)
    |> dispatch(OnticWeb.AgentEndpoint, method, path, params)
  end

  defp owner_conn, do: log_in_user(build_conn(), Ontic.AccountsFixtures.owner_fixture())

  defp start!(agent) do
    {:ok, id} = Runtime.start_session(agent, [])
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    id
  end

  # The stream's chunks reach the test as {:fleet_stream, 1, chunk}.
  defp open_stream(slug, hung_up? \\ fn -> false end, query \\ "limit=50") do
    test = self()

    Task.async(fn ->
      build_conn(:get, "/peer/v1/operator/threads/#{slug}/stream?#{query}")
      |> put_req_header("x-ontic-peer", "homebox")
      |> put_req_header("authorization", "Bearer operator-key")
      |> FleetStreamAdapter.wrap(test, 1, hung_up?)
      |> OnticWeb.AgentEndpoint.call(OnticWeb.AgentEndpoint.init([]))
    end)
  end

  @tag spec: "ontic.web.threads.req.remote_thread_api"
  test "an open stream ends at once when its link loses something, and goes on when not" do
    ends = [
      unlinked: fn -> Links.remove("homebox") end,
      off: fn -> Links.switch_off("homebox") end,
      key: fn -> FleetStub.write_key!("homebox", "another-key") end,
      domains: fn -> FleetStub.link!("homebox", [:work]) end
    ]

    for {what, change} <- ends do
      FleetStub.write_key!("homebox", "operator-key")
      FleetStub.link!("homebox")
      stream = open_stream("triage-pm")
      await_sse("page", "")

      Manager.check_now()
      send(stream.pid, :thread_heartbeat)
      assert_receive {:fleet_stream, 1, ": heartbeat\n\n"}, 5_000

      change.()
      Manager.check_now()
      assert {:ok, %Plug.Conn{}} = Task.yield(stream, 5_000), "#{what} left it open"
    end
  end

  @tag spec: "ontic.web.threads.req.remote_thread_api"
  test "the heartbeat finds a link that was changed by hand" do
    stream = open_stream("triage-pm")
    await_sse("page", "")
    FleetStub.write_key!("homebox", "another-key")
    send(stream.pid, :thread_heartbeat)
    assert {:ok, %Plug.Conn{}} = Task.yield(stream, 5_000)
  end

  @tag spec: "ontic.web.threads.req.remote_thread_api"
  test "a stream for one domain ends at the heartbeat once its thread is of the other one" do
    slug = "harbour-#{System.unique_integer([:positive])}"
    {:ok, project} = Projects.create(:owner, %{name: slug, slug: slug, domain: :work})

    {:ok, _created} =
      Agents.create(:owner, %{
        slug: slug <> "-pm",
        name: "Harbour PM",
        kind: :chat,
        project_id: project.id,
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :ask
      })

    FleetStub.link!("homebox", [:work])
    stream = open_stream(slug <> "-pm")
    await_sse("page", "")
    send(stream.pid, :thread_heartbeat)
    assert_receive {:fleet_stream, 1, ": heartbeat\n\n"}, 5_000

    {:ok, _moved} = Projects.update(:owner, project, %{domain: :personal})
    send(stream.pid, :thread_heartbeat)
    assert {:ok, %Plug.Conn{}} = Task.yield(stream, 5_000)
  end

  # Reads the stream's events until one of `name` holds `text`.
  defp await_sse(name, text) do
    receive do
      {:fleet_stream, 1, chunk} ->
        {events, _rest} = Ontic.Fleet.Remote.parse_events(chunk)

        found =
          Enum.find(events, fn {event, data} ->
            event == name and String.contains?(Jason.encode!(data), text)
          end)

        if found, do: elem(found, 1), else: await_sse(name, text)
    after
      5_000 -> flunk("no #{name} event with #{text}")
    end
  end

  @tag spec: "ontic.web.shell.req.stamps"
  test "the end of a turn reads in the reader's zone and hours, else on this machine's clock", %{
    s: s
  } do
    at = ~U[2026-01-15 12:02:30.000000Z]
    ended = %{status: :ended, end_reason: :crashed, started_at: at, ended_at: at}
    session!(s.pm, Map.put(ended, :harness, :claude))

    read = fn headers ->
      conn = call("operator-key", :get, @threads <> "triage-pm", %{}, headers)
      json_response(conn, 200)["ended"]["title"]
    end

    assert read.([{"x-ontic-zone", "America/New_York"}, {"x-ontic-clock", "12"}]) =~
             "at 7:02\u00A0AM"

    # One process answers the requests of a connection, so none keeps the clock of the one before.
    own = read.([])
    Ontic.Stamp.configure(%{})
    assert own =~ Ontic.Stamp.clock(at)

    assert read.([{"x-ontic-zone", "Europe/Paris"}, {"x-ontic-clock", "24"}]) =~ "at 13:02"
    assert read.([{"x-ontic-zone", "Nowhere/Else"}, {"x-ontic-clock", "x"}]) == own
  end

  @tag spec: "ontic.web.threads.req.linked_states"
  test "a session that only started says whether a message waits for its first turn", %{s: s} do
    id = start!(s.pm)

    read = fn ->
      json_response(call("operator-key", :get, "/peer/v1/operator/threads/triage-pm"), 200)
    end

    assert %{"status" => "starting", "begins" => false} = read.()

    {:ok, _row} = Ontic.Runtime.Inbox.put(id, %{message_id: "o", by: :owner, text: "Hi"})
    assert %{"status" => "starting", "begins" => true} = read.()
  end

  # Every entry the stream sends up to one that holds `text`.
  defp entries_until(text, seen \\ []) do
    %{"entries" => entries} = await_sse("entries", "")
    seen = seen ++ entries

    if Enum.any?(entries, &String.contains?(&1["text"] || "", text)),
      do: seen,
      else: entries_until(text, seen)
  end

  defp ids(page), do: Enum.map(page["entries"], & &1["id"])

  @tag spec: "ontic.web.threads.req.remote_thread_api"
  test "an agent's peer key gets 403 on every thread route, and an unknown thread answers 404" do
    for key <- ~w(work-key personal-key),
        {method, path} <- [
          {:get, "/peer/v1/operator/threads/triage-pm"},
          {:get, "/peer/v1/operator/threads/triage-pm/stream"},
          {:get, "/peer/v1/operator/threads/triage-pm/activity"},
          {:get, "/peer/v1/operator/threads/triage-pm/calls/c-1"},
          {:post, "/peer/v1/operator/threads/triage-pm/files"},
          {:get, "/peer/v1/operator/files/work-1"},
          {:post, "/peer/v1/operator/threads/triage-pm/send"},
          {:post, "/peer/v1/operator/threads/triage-pm/cancel"},
          {:post, "/peer/v1/operator/threads/triage-pm/stop"},
          {:post, "/peer/v1/operator/threads/triage-pm/permission"},
          {:post, "/peer/v1/operator/threads/triage-pm/switch"},
          {:post, "/peer/v1/operator/threads/triage-pm/end"},
          {:get, "/peer/v1/operator/rows"},
          {:post, "/peer/v1/operator/rows/triage-pm/pin"}
        ] do
      assert call(key, method, path, %{"text" => "hi", "message_id" => "m-1"}).status == 403
    end

    assert Runtime.lookup({:chat, Agents.get("triage-pm").id}) == nil
    assert call("operator-key", :get, "/peer/v1/operator/threads/no-such-agent").status == 404
  end

  @tag spec: "ontic.web.threads.req.thread_usage"
  test "a link reads what a thread and a worker used, only of a domain it serves", %{s: s} do
    top = session!(s.pm, %{domain: :work})
    worker = session!(s.pm, %{kind: :worker, ticket_ref: "app-1", domain: :work})
    for s <- [top, worker], do: Entries.add!(s, %{"cost_usd" => 1.5}, DateTime.utc_now())

    answer = fn path, params ->
      "operator-key" |> call(:get, path, params) |> json_response(200)
    end

    path = @threads <> s.pm.slug <> "/usage"

    assert %{"usage" => %{"period" => "24h", "lines" => [line]}} =
             answer.(path, %{"period" => "24h"})

    assert %{"usd" => 1.5, "member" => "own"} = line

    path = "/peer/v1/operator/thread_usage"
    params = %{"keys" => "worker:app-1,worker:app-2", "period" => "all"}
    assert %{"usage" => %{"worker:app-1" => _} = usage} = answer.(path, params)
    assert map_size(usage) == 1
    assert call("personal-key", :get, path, params).status == 403
  end

  @tag spec: "ontic.usage.pulls"
  test "a link reads what the work on a pull request used", %{s: s} do
    worker = session!(s.pm, %{kind: :worker, ticket_ref: "app-1", domain: :work})
    Entries.add!(worker, %{"cost_usd" => 1.5}, DateTime.utc_now())
    :ok = Ontic.Usage.WorkLinks.opened!(worker.id, "harbor/quay", 7, DateTime.utc_now())
    path = "/peer/v1/operator/pull_usage"
    params = %{"pulls" => "harbor/quay#7,harbor/quay#8,odd#x,#"}
    answer = "operator-key" |> call(:get, path, params) |> json_response(200)
    assert %{"usage" => [%{"repo" => "harbor/quay", "number" => 7, "usd" => 1.5}]} = answer
    assert call("personal-key", :get, path, params).status == 403
  end

  @tag spec: "ontic.web.threads.req.remote_activity"
  test "activity names a turn's calls without what they were asked, and a call answers both", %{
    s: s
  } do
    FakeHarness.put_env(FakeHarness,
      history: [
        %{
          message_id: "u-1",
          role: :user,
          text: "Check the disk",
          tools: [],
          at: ~U[2026-12-09 08:00:00Z]
        },
        %{
          message_id: "a-1",
          role: :assistant,
          text: "It is fine.",
          at: ~U[2026-12-09 08:00:05Z],
          tools: [
            %{
              call_id: "c-1",
              name: "Bash",
              input: %{"command" => "df -h /copies"},
              output: "300G free"
            }
          ]
        }
      ]
    )

    id = start!(s.pm)
    await_event(id, {:session_started, _})
    :ok = Runtime.end_session(id)
    await_status(id, :ended)

    path = "/peer/v1/operator/threads/triage-pm"
    grant!([:personal])
    assert call("operator-key", :get, path <> "/activity").status == 403
    assert call("operator-key", :get, path <> "/calls/c-1").status == 403
    assert call("operator-key", :get, path <> "/work/b-1", %{"kind" => "job"}).status == 403

    grant!([:work, :personal])
    turn = (call("operator-key", :get, path <> "/activity") |> json_response(200))["turn"]
    assert [%{"call_id" => "c-1", "status" => "completed"} = line] = turn["calls"]
    refute Map.has_key?(line, "input") or Map.has_key?(line, "output")

    # The line of the turn in the page opens that turn.
    page = call("operator-key", :get, path) |> json_response(200)
    assert "activity" in page["thread"]["takes"]
    assert %{"id" => run} = Enum.find(page["entries"], &(&1["type"] == "run"))
    assert run == turn["id"]
    again = call("operator-key", :get, path <> "/activity", %{"run" => run}) |> json_response(200)
    assert again["turn"] == turn

    asked = call("operator-key", :get, path <> "/calls/c-1") |> json_response(200)
    assert %{"input" => %{"command" => "df -h /copies"}, "output" => "300G free"} = asked
    assert call("operator-key", :get, path <> "/calls/c-9").status == 410

    gone = call("operator-key", :get, path <> "/work/a-9", %{"kind" => "agent"})
    assert json_response(gone, 200) == %{"state" => "gone"}

    none = call("operator-key", :get, path <> "/activity", %{"run" => "run-x"})
    empty = %{"workers" => [], "flows" => []}

    assert json_response(none, 200) ==
             %{
               "turn" => nil,
               "next" => nil,
               "helpers" => [],
               "started" => empty,
               "swarm" => nil
             }
  end

  @tag spec: "ontic.web.threads.req.remote_activity"
  test "activity names the running helpers a thread asked, by title and model alone", %{s: s} do
    asker = session!(s.pm, %{status: :idle})
    other = session!(Agents.get("helper"), %{status: :idle})

    # One owes its answer while its watcher runs.
    helper = fn attrs ->
      base = %{kind: :helper, parent_session_id: asker.id, status: :running}
      row = session!(Agents.get("helper"), Map.merge(base, attrs))
      watched = Ontic.Helpers.Watcher.key(row.id)
      {:ok, _} = Registry.register(Ontic.Runtime.Registry, watched, nil)
      row
    end

    first = helper.(%{title: "Check the rounding", inserted_at: ~U[2026-12-09 08:00:00.000000Z]})

    seat =
      helper.(%{council_topic: "Which ledger?", inserted_at: ~U[2026-12-09 08:01:00.000000Z]})

    helper.(%{parent_session_id: other.id, title: "Asked by another thread"})

    session!(Agents.get("helper"), %{
      kind: :helper,
      parent_session_id: asker.id,
      title: "It answered",
      status: :ended,
      end_reason: :finished
    })

    path = "/peer/v1/operator/threads/triage-pm/activity"
    grant!([:personal])
    assert call("operator-key", :get, path).status == 403

    grant!([:work, :personal])
    %{"helpers" => [newest, oldest]} = call("operator-key", :get, path) |> json_response(200)
    assert {newest["id"], newest["council"]} == {seat.id, "Which ledger?"}
    assert %{"title" => "Check the rounding", "state" => "running"} = oldest
    assert oldest["id"] == first.id

    assert Enum.sort(Map.keys(oldest)) ==
             ~w(council council_id harness id label since state title)
  end

  @tag spec: "ontic.web.threads.req.linked_started"
  test "activity names the workers and running flows of the thread, only of a domain the link serves",
       %{s: s} do
    grant!([:work, :personal])
    asker = session!(s.pm, %{status: :idle})

    worker = fn ref, session ->
      live = Ontic.WorkersHelpers.worker_session!(ref, %{project_id: s.triage.id})

      Ontic.WorkersHelpers.insert_worker!(%{
        ticket_ref: ref,
        board: "/tmp/board",
        repo: "/tmp/board",
        project_id: s.triage.id,
        started_by_agent_id: s.pm.id,
        started_by_session_id: session,
        status: :started,
        session_id: live.id
      })
    end

    worker.("bw-own", asker.id)
    worker.("bw-other", session!(Agents.get("helper"), %{status: :idle}).id)

    steps = [%{name: "reader", role: "reviewer", stage_index: 0, prompt: "Read the gauge"}]

    {:ok, run} =
      Ontic.Flows.start_run(%{
        title: "Read the gauges",
        mode: :sequential,
        domain: s.triage.domain,
        steps: steps,
        project_id: s.triage.id,
        parent_session_id: asker.id
      })

    path = "/peer/v1/operator/threads/triage-pm/activity"
    started = (call("operator-key", :get, path) |> json_response(200))["started"]
    assert started == %{"workers" => ["bw-own"], "flows" => [run.id]}

    thread = Thread.load("triage-pm")
    none = if s.triage.domain == :work, do: :personal, else: :work
    assert RemoteActivity.started(thread, none) == %{"workers" => [], "flows" => []}
  end

  @tag spec: "ontic.web.threads.req.linked_started"
  test "the stream names each helper the thread waits on, and takes it back when it ends",
       %{s: s} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})

    {:ok, %{session_id: helper}} =
      Ontic.Helpers.ask(Repo.get!(Ontic.Sessions.Session, id), %{
        brief: "!hang",
        harness: "claude"
      })

    open_stream("triage-pm")
    page = await_sse("page", "Triage PM")

    assert %{"works" => true, "waits" => [%{"id" => ^helper, "label" => "Claude" <> _}]} =
             page["live"]

    # A link for the other domain hears of no helper.
    none = if s.triage.domain == :work, do: :personal, else: :work
    assert RemoteActivity.waits(id, none) == []

    :ok = Runtime.end_session(helper)
    told = events_until(fn name, data -> name == "status" and data["live"]["waits"] == [] end)
    assert {"status", %{"status" => _}} = List.last(told)
  end

  @tag spec: "ontic.web.threads.req.linked_started"
  test "the stream waits on no helper once all of them are stopped at once", %{s: s} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    asker = Repo.get!(Ontic.Sessions.Session, id)

    for _ <- 1..2,
        do: {:ok, _} = Ontic.Helpers.ask(asker, %{brief: "!hang", harness: "claude"})

    open_stream("triage-pm")
    assert %{"waits" => [_, _]} = await_sse("page", "Triage PM")["live"]

    assert %{"stopped" => 2} = RemoteActivity.stop_started(id, "helper", nil)
    told = events_until(fn name, data -> name == "status" and data["live"]["waits"] == [] end)
    assert {"status", %{"status" => _}} = List.last(told)
  end

  @tag spec: "ontic.web.threads.req.linked_swarm"
  test "the stream sends the card of a swarm as it began, and again when it changes", %{s: s} do
    alias Ontic.Swarms.{Member, Post, Swarm}
    swarm = Repo.insert!(%Swarm{goal: "prices in francs", domain: s.triage.domain})

    [_lead, rates] =
      for {handle, role, type, target} <- [
            {"lead", :coordinator, :agent, s.pm.id},
            {"rates", :author, :worker, "pay-rates"}
          ] do
        Repo.insert!(%Member{
          swarm_id: swarm.id,
          handle: handle,
          role: role,
          target_type: type,
          target_id: target
        })
      end

    id = start!(s.pm)
    await_event(id, {:session_started, _})
    stream = open_stream("triage-pm")
    await_sse("page", "Triage PM")

    file = Path.join(Ontic.TestTmp.dir!("swarm-replay"), "swarm.jsonl")
    call = %{call_id: "c-swarm"}

    events = [
      Map.merge(call, %{event: "tool_started", name: "mcp__ontic__swarm.start", input: %{}}),
      Map.merge(call, %{
        event: "tool_updated",
        status: "completed",
        output: Jason.encode!(%{swarm: swarm.id, members: []})
      })
    ]

    File.write!(file, Enum.map_join(events, "\n", &Jason.encode!/1))
    :ok = Runtime.send_message(id, "m-swarm", "!replay #{file}\n!hang")

    card = fn text ->
      "entries"
      |> await_sse(text)
      |> Map.fetch!("entries")
      |> Enum.find_value(& &1["swarm"])
    end

    assert %{"goal" => "prices in francs", "members" => members} = card.("Started a swarm")
    assert [%{"handle" => "rates", "ref" => "pay-rates"}] = members

    Repo.insert!(%Post{
      swarm_id: swarm.id,
      n: 1,
      by: :member,
      member_id: rates.id,
      text: "At six."
    })

    Phoenix.PubSub.broadcast(Ontic.PubSub, "swarm:" <> swarm.id, {:swarm_changed, swarm.id})
    assert %{"newest" => %{"handle" => "rates", "text" => "At six."}} = card.("At six.")

    swarm |> Ecto.Changeset.change(status: :stopped) |> Repo.update!()
    :ok = Ontic.Swarms.delete(Ontic.Workers.owner(), swarm.id)
    assert %{"ids" => ids} = await_sse("dropped", swarm.id)
    assert ids == ["swarm-" <> swarm.id]
    FleetStreamAdapter.stop(stream)
  end

  for domains <- [[:work], [:work, :personal]] do
    @tag spec: "ontic.access.req.shared_project"
    test "the stream of a link for #{inspect(domains)} names a changed file without its folder",
         %{s: s} do
      FleetStub.link!("homebox", unquote(domains))
      id = start!(s.pm)
      await_event(id, {:session_started, _})
      stream = open_stream("triage-pm")
      await_sse("page", "Triage PM")

      input = %{file_path: "/srv/trees/harbor/plans/beds.md", content: "one\n"}

      events = [
        %{event: "tool_started", call_id: "c-beds", name: "Write", input: input},
        %{event: "tool_updated", call_id: "c-beds", status: "completed", output: "Written."}
      ]

      file = Path.join(Ontic.TestTmp.dir!("beds-replay"), "beds.jsonl")
      File.write!(file, Enum.map_join(events, "\n", &Jason.encode!/1))
      :ok = Runtime.send_message(id, "m-beds", "!replay #{file}\n!reply Done.")

      sent = "entries" |> await_sse(~s("files":["plans/beds.md"])) |> Jason.encode!()
      refute sent =~ "edited_paths"
      refute sent =~ "/srv/trees/harbor"
      FleetStreamAdapter.stop(stream)
    end
  end

  @tag spec: "ontic.web.threads.req.linked_since"
  test "the page says when they last saw the thread and what happened since", %{s: s} do
    visit = ~U[2026-12-09 08:00:00.000000Z]
    ended = %{status: :ended, end_reason: :idle, ended_at: visit}
    session!(s.pm, Map.put(ended, :last_visit_at, visit))

    session!(s.pm, %{
      kind: :worker,
      ticket_ref: "crane-3",
      status: :ended,
      end_reason: :finished,
      ended_at: DateTime.add(visit, 1, :hour)
    })

    grant!([s.triage.domain])
    path = "/peer/v1/operator/threads/triage-pm"
    page = call("operator-key", :get, path) |> json_response(200)
    assert page["last_visit"] == DateTime.to_iso8601(visit)
    assert %{"items" => items, "from" => from, "last" => %{"harness" => _}} = page["since"]
    assert from == page["last_visit"]
    # A line in words would name the agent, which a link may not know.
    assert Enum.sort(Map.keys(page["since"])) == ["from", "items", "last"]
    assert "Worker crane-3 finished." in Enum.map(items, & &1["text"])

    # The own page of the thread lists the same.
    own = Thread.since(Thread.load("triage-pm"), DateTime.utc_now(), nil).list

    assert Enum.map(items, & &1["text"]) ==
             Enum.map(OnticWeb.ThreadComponents.since_items(own), & &1.text)

    opened = Thread.load("triage-pm") |> RemoteThread.page(only: :personal, opened: true)
    page = RemoteThread.opened_json("page", elem(opened, 0))
    assert page["last_visit"] == visit
    refute is_map_key(page, "since")
  end

  @tag spec: "ontic.web.threads.req.linked_turn_line"
  test "the stream says whom a turn wrote to, and when that agent read it", %{s: s} do
    sender = start!(s.pm)
    receiver = start!(s.chief)
    await_event(sender, {:session_started, _})
    :ok = Runtime.send_message(receiver, "busy", "!approval Bash")

    assert %{event: {:approval_requested, %{request_id: busy}}} =
             await_event(receiver, {:approval_requested, _})

    open_stream("triage-pm")
    await_sse("page", "Triage PM")
    say = "!tool mcp__ontic__messages_send Chief of staff\n!approval Bash\n!tool_done Sent."
    :ok = Runtime.send_message(sender, "first", say)

    assert %{event: {:approval_requested, %{request_id: request}}} =
             await_event(sender, {:approval_requested, _})

    context = Ontic.Sessions.Session |> Repo.get!(sender) |> Ontic.Tools.Context.for_session()
    args = %{"to" => receiver, "text" => "Check the queue."}
    assert {:ok, %{message_id: _}} = Ontic.Tools.call(context, "messages_send", args)
    :ok = Runtime.answer_waiting(sender, request, :allow)

    sent = fn read? ->
      told =
        events_until(fn name, data ->
          name == "entries" and
            Enum.any?(data["entries"], fn entry ->
              match?([%{"read_at" => _}], entry["sent"]) and
                hd(entry["sent"])["read_at"] != nil == read?
            end)
        end)

      {"entries", %{"entries" => entries}} = List.last(told)
      Enum.find_value(entries, &(is_list(&1["sent"]) and &1["sent"] != [] and hd(&1["sent"])))
    end

    chief = s.chief.name
    assert %{"name" => ^chief, "session_id" => ^receiver, "tracked" => true} = sent.(false)

    :ok = Runtime.answer_waiting(receiver, busy, :allow)
    assert %{"session_id" => ^receiver} = sent.(true)
  end

  @tag spec: "ontic.web.threads.req.linked_turn_line"
  test "a link for one domain hears whom a turn wrote to in that one alone", %{s: s} do
    mine = s.triage.domain
    other = if mine == :work, do: :personal, else: :work
    scope = %{project_id: s.triage.id, domain: mine, status: :ended}
    [from, to] = for _ <- 1..2, do: session!(s.pm, scope)
    context = Ontic.Tools.Context.for_session(from)
    {:ok, %{message_id: mid}} = Ontic.Messages.send(context, to.id, "Check it.", "messages.send")

    call = %{call_id: "c-1", tool: "messages.send", status: :completed, sent_message_id: mid}
    run = %{id: "run-1", type: :run, at: DateTime.utc_now(), turn: 1, calls: [call]}
    sent = &hd(hd(SentCalls.for_link([run], [from.id], &1)).calls)

    for only <- [nil, mine] do
      assert %{target: name, recipient_id: id} = sent.(only)
      assert {name, is_binary(id)} == {s.pm.name, true}
    end

    assert %{target: "Another agent", recipient_id: nil, recipient_mark: nil} = sent.(other)
  end

  @tag spec: "ontic.web.threads.req.linked_turn_line"
  test "a link for one domain hears of no machine that another domain's agent is on", %{s: s} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    message = "msg-" <> Ecto.UUID.generate(version: 7)

    call = %{
      call_id: "c-1",
      name: "mcp__ontic__messages_send",
      input: %{"to" => "till-pm", "text" => "Open the till."},
      output: Jason.encode!(%{"message_id" => message})
    }

    told = %{message_id: "a-1", role: :assistant, text: "I told them.", tools: [call]}
    asked = %{message_id: "u-1", role: :user, text: "Tell the till", tools: []}
    at = &Map.put(&1, :at, ~U[2026-12-09 08:00:00Z])
    FakeHarness.put_env(FakeHarness, history: Enum.map([asked, told], at))

    Repo.insert!(%Ontic.Fleet.Outbox{
      message_id: message,
      sender_session_id: id,
      sender_name: s.pm.name,
      sender_domain: s.triage.domain,
      target_instance: "quayside",
      target_ref: "till-pm",
      target_name: "Till PM",
      via: "messages.send",
      status: :failed,
      last_error: "quayside takes no messages from here.",
      expires_at: DateTime.add(DateTime.utc_now(), 1, :hour)
    })

    sent = fn domains ->
      grant!(domains)
      body = call("operator-key", :get, "/peer/v1/operator/threads/triage-pm").resp_body
      %{"entries" => entries} = Jason.decode!(body)
      {body, Enum.find_value(entries, &(&1["sent"] not in [nil, []] and hd(&1["sent"])))}
    end

    assert {_body, %{"instance" => "quayside", "name" => "Till PM"}} = sent.([:work, :personal])

    {body, message} = sent.([s.triage.domain])
    assert %{"name" => "Another agent", "instance" => nil, "session_id" => nil} = message
    assert message["state"] == %{"kind" => "failed", "words" => nil}
    refute body =~ "quayside"
    refute body =~ "Till PM"
  end

  describe "what a thread started that still runs" do
    @describetag spec: "ontic.web.threads.req.stop_what_it_started"

    defp helper!(id) do
      {:ok, %{session_id: helper}} =
        Ontic.Helpers.ask(Repo.get!(Ontic.Sessions.Session, id), %{
          brief: "!hang",
          harness: "claude"
        })

      eventually(fn -> match?(%{turn: 1}, Runtime.info(helper)) end)
      helper
    end

    defp queued!(ref, project, session),
      do:
        Ontic.WorkersHelpers.insert_worker!(%{
          ticket_ref: ref,
          board: "/tmp/board",
          repo: "/tmp/board",
          project_id: project.id,
          started_by_session_id: session,
          status: :queued,
          queued_at: DateTime.utc_now()
        })

    defp ended?(id), do: Repo.get!(Ontic.Sessions.Session, id).status == :ended

    test "is named by Stop, and stopped from there, its helpers alone or all of it", %{s: s} do
      grant!([:work, :personal])
      id = start!(s.pm)
      await_event(id, {:session_started, _})
      :ok = Runtime.send_message(id, "m-hang", "!hang")
      [one, two] = for _ <- 1..2, do: helper!(id)
      queued!("bw-own", s.triage, id)
      stranger = start!(s.chief)
      await_event(stranger, {:session_started, _})
      other = helper!(stranger)
      path = @threads <> "triage-pm"

      assert %{"outcome" => "stopped", "started" => names} =
               call("operator-key", :post, path <> "/stop") |> json_response(200)

      assert length(names) == 3
      assert "the worker on bw-own" in names

      body = %{"kind" => "helper"}

      assert %{"stopped" => 2, "started" => []} =
               call("operator-key", :post, path <> "/act/stop_started", body)
               |> json_response(200)

      assert eventually(fn -> ended?(one) and ended?(two) end)

      assert %{"started" => ["the worker on bw-own"]} =
               call("operator-key", :post, path <> "/act/started") |> json_response(200)

      assert %{"stopped" => 1, "started" => []} =
               call("operator-key", :post, path <> "/act/stop_started") |> json_response(200)

      # What another thread started runs on.
      refute ended?(other)
      Runtime.end_session(other)
    end

    test "is neither named to a link nor stopped by it when it is of the other domain", %{s: s} do
      own = s.triage.domain
      grant!([own])
      id = start!(s.pm)
      await_event(id, {:session_started, _})

      {:ok, away} =
        Ontic.Projects.create(:owner, %{
          name: "Away",
          slug: "away",
          domain: if(own == :work, do: :personal, else: :work)
        })

      queued!("bw-own", s.triage, id)
      queued!("bw-away", away, id)
      path = @threads <> "triage-pm"

      assert %{"started" => ["the worker on bw-own"]} =
               call("operator-key", :post, path <> "/act/started") |> json_response(200)

      assert %{"stopped" => 1, "started" => []} =
               call("operator-key", :post, path <> "/act/stop_started") |> json_response(200)

      assert Ontic.Workers.get("bw-own").status == :dequeued
      assert Ontic.Workers.get("bw-away").status == :queued
    end

    @tag spec: "ontic.web.threads.req.linked_started"
    test "is counted for the header there, with what failed in the Ledger", %{s: s} do
      grant!([:work, :personal])
      id = start!(s.pm)
      await_event(id, {:session_started, _})
      stream = open_stream("triage-pm")
      await_sse("page", "Triage PM")

      assert %{"active" => 0, "waiting" => 0, "failed" => 0} = await_sse("counts", "active")

      own = s.triage.domain

      for domain <- [:work, :personal] do
        Repo.insert!(%Ontic.Workers.Promise{
          agent_id: s.pm.id,
          domain: domain,
          summary: "Tell the #{domain} crew",
          status: :blocked,
          wake_trigger: :manual
        })
      end

      send(stream.pid, :thread_counts)
      assert %{"failed" => 2} = await_sse("counts", ~s("failed":2))
      thread = Thread.load("triage-pm")
      assert %{"failed" => 1} = RemoteTabs.counts(thread, own)
      FleetStreamAdapter.stop(stream)
    end
  end

  @tag spec: "ontic.web.threads.req.linked_health"
  test "the stream says how the session does with its page, and again when that changes", %{s: s} do
    grant!([:work, :personal])
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    stream = open_stream("triage-pm")
    assert %{"health" => %{"saved" => saved}, "commands" => _} = await_sse("page", "Triage PM")

    server = %{name: "jira", status: :needs_auth, tools: nil, error: nil}
    :ok = Ontic.Runtime.Gate.Rows.put_mcp_status(id, %{servers: [server], updated_at: nil})
    send(stream.pid, {:session, id, {:mcp_status, %{}}})
    assert %{"health" => %{"running" => nil}} = await_sse("health", "needs_auth")

    {:ok, _saved} = Agents.update(:owner, s.pm, %{model: "haiku"}, s.pm.version)
    send(stream.pid, :thread_counts)
    assert %{"health" => %{"running" => ^saved}} = await_sse("health", ~s("running":#{saved}))
    FleetStreamAdapter.stop(stream)
  end

  @tag spec: "ontic.web.threads.req.linked_council"
  test "a council's card goes with the page, and again when a member answers", %{s: s} do
    grant!([:work, :personal])
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    parent = Repo.get!(Ontic.Sessions.Session, id)
    cid = Ecto.UUID.generate()

    seat =
      session!(Agents.get("helper"), %{
        kind: :helper,
        parent_session_id: id,
        project_id: parent.project_id,
        domain: parent.domain,
        council_id: cid,
        council_topic: "the retry plan",
        council_position: 1,
        council_outcome: :running,
        status: :running
      })

    council = %{
      call_id: "c-1",
      name: "mcp__ontic__helpers_council",
      input: %{"topic" => "the retry plan"},
      output: Jason.encode!(%{council_id: cid, topic: "the retry plan"})
    }

    FakeHarness.put_env(FakeHarness,
      history: [
        %{role: :user, message_id: "u-1", text: "Ask them.", at: nil, tools: []},
        %{role: :assistant, message_id: "a-1", text: "Asked.", at: nil, tools: [council]}
      ]
    )

    task = open_stream("triage-pm")
    page = await_sse("page", cid)
    assert %{"members" => [member]} = Enum.find(page["entries"], &(&1["type"] == "council"))
    assert %{"outcome" => "running", "label" => _} = member
    refute Map.has_key?(member, "pointer")

    Repo.update!(Ecto.Changeset.change(seat, council_outcome: :answered))
    Ontic.Helpers.announce_council(parent, cid)
    assert %{"entries" => [%{"id" => "council-" <> ^cid} = card]} = await_sse("entries", cid)
    assert [%{"outcome" => "answered"}] = card["members"]
    FleetStreamAdapter.stop(task)

    # An opened project's threads keep it, and so does a key that reads less.
    path = @threads <> "triage-pm/councils/"
    assert call("work-key", :get, path <> cid).status == 403
    assert call("operator-key", :get, path <> "x").status == 404
    assert %{"panes" => panes} = call("operator-key", :get, path <> cid) |> json_response(200)
    assert panes == %{}
  end

  describe "an ask to move a thread into a project" do
    @describetag spec: "ontic.web.threads.req.linked_move"

    # A plain thread on the login `profile` whose agent asked to move it, as its own page shows it.
    defp asked!(domain, profile) do
      u = System.unique_integer([:positive])

      {:ok, project} =
        Ontic.Projects.create(:owner, %{name: "Shed #{u}", slug: "shed-#{u}", domain: domain})

      {:ok, thread} = Ontic.Threads.create_standalone(%{profile: profile}, by: :owner)
      {:ok, item} = Move.propose(:owner, thread, project.slug, "This is about the shed.")
      history!([item])
      id = thread_session!(thread)
      %{project: project, thread: thread, item: item, id: id, path: @threads <> thread.id}
    end

    defp history!(items) do
      tools =
        for {item, n} <- Enum.with_index(items) do
          %{
            call_id: "c-#{n}",
            name: "mcp__ontic__thread_propose_project",
            input: %{"project" => "shed"},
            output: Jason.encode!(%{proposal_id: item.id, asked: "Asked the owner."})
          }
        end

      FakeHarness.put_env(FakeHarness,
        history: [
          %{
            message_id: "u-1",
            role: :user,
            text: "Plan the shed",
            tools: [],
            at: ~U[2026-12-09 08:00:00Z]
          },
          %{
            message_id: "a-1",
            role: :assistant,
            text: "I asked to move it.",
            at: ~U[2026-12-09 08:00:05Z],
            tools: tools
          }
        ]
      )
    end

    defp thread_session!(thread) do
      {:ok, id} = Runtime.start_session(Agents.get(thread.agent_id), thread_id: thread.id)
      Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
      await_event(id, {:session_started, _})
      id
    end

    defp move_card(path),
      do:
        call("operator-key", :get, path)
        |> json_response(200)
        |> Map.fetch!("entries")
        |> Enum.find(&(&1["id"] =~ "proposal-"))

    defp move(path, act, params), do: call("operator-key", :post, path <> "/act/" <> act, params)

    test "comes with its project and reason, and a yes from the other machine moves the thread" do
      grant!([:work, :personal])
      c = asked!(:personal, "personal")
      name = c.project.name

      assert %{
               "type" => "move",
               "status" => "pending",
               "reason" => "This is about the shed.",
               "project" => %{"name" => ^name, "domain" => "personal"},
               "refusal" => nil,
               "choices" => []
             } = move_card(c.path)

      stream = open_stream(c.thread.id)
      await_sse("page", "about the shed")

      # A login the card does not offer moves nothing.
      body = %{"item" => c.item.id, "pair" => "claude:work"}

      assert %{"move" => %{"status" => "pending", "notice" => "The logins" <> _}} =
               move(c.path, "accept_move", body) |> json_response(200)

      assert Ontic.Threads.get(c.thread.id).project_id == nil

      assert %{"move" => %{"status" => "moved"}} =
               move(c.path, "accept_move", %{"item" => c.item.id}) |> json_response(200)

      assert Ontic.Threads.get(c.thread.id).project_id == c.project.id
      assert %{"entries" => [%{"type" => "move"}]} = await_sse("entries", ~s("status":"moved"))

      # A page with the old card gets the card as it is, and nothing changes.
      assert %{"move" => %{"status" => "moved"}} =
               move(c.path, "decline_move", %{"item" => c.item.id}) |> json_response(200)

      assert "Attached to " <> _ = Ontic.Pending.get(c.item.id).receipt
      FleetStreamAdapter.stop(stream)
    end

    test "goes from an open linked page when it is answered on the thread's own machine" do
      grant!([:work, :personal])
      c = asked!(:personal, "personal")
      stream = open_stream(c.thread.id)
      await_sse("page", "about the shed")

      {:ok, _item} = Move.decline(c.item)
      assert %{"entries" => [%{"item" => item}]} = await_sse("entries", ~s("status":"stayed"))
      assert item == c.item.id
      FleetStreamAdapter.stop(stream)
    end

    test "comes on an open page as the agent asks, and the ask before it reads Replaced" do
      grant!([:work, :personal])
      c = asked!(:personal, "personal")
      stream = open_stream(c.thread.id)
      await_sse("page", "about the shed")

      {:ok, newer} = Move.propose(:owner, c.thread, c.project.slug, "The shed needs a roof.")
      out = Jason.encode!(%{proposal_id: newer.id})
      say = "!tool mcp__ontic__thread_propose_project shed\n!tool_done #{out}"
      :ok = Runtime.send_message(c.id, "m-ask", say)

      # The older card may go out before, with any other change of the thread.
      told = events_until(fn _name, data -> Jason.encode!(data) =~ "needs a roof" end)

      cards =
        for {"entries", %{"entries" => all}} <- told, %{"type" => "move"} = card <- all, do: card

      states = Map.new(cards, &{&1["item"], &1["status"]})
      assert states == %{c.item.id => "replaced", newer.id => "pending"}
      FleetStreamAdapter.stop(stream)
    end

    test "offers other logins when the thread's own is off, and takes one of them" do
      grant!([:work, :personal])
      c = asked!(:personal, "personal")
      {:ok, _} = Ontic.Domains.set_profile_disabled(:owner, {:claude, "personal"}, true)

      card = move_card(c.path)
      assert card["refusal"] =~ "Enable it on receiver in Settings"
      assert %{"harness" => "claude", "profile" => "personal"} = card["current"]
      assert [%{"harness" => harness, "profile" => profile} | _] = card["choices"]

      # Without a login the thread's own would run, which is off.
      assert %{"move" => %{"status" => "pending", "notice" => _}} =
               move(c.path, "accept_move", %{"item" => c.item.id}) |> json_response(200)

      body = %{"item" => c.item.id, "pair" => "#{harness}:#{profile}"}

      assert %{"move" => %{"status" => "moved"}} =
               move(c.path, "accept_move", body) |> json_response(200)

      assert %{profile: ^profile, project_id: id} = Ontic.Threads.get(c.thread.id)
      assert id == c.project.id
    end

    test "names no project of a domain the link does not serve, and takes no answer to it" do
      grant!([:personal])
      c = asked!(:work, "personal")

      assert %{"type" => "system", "text" => words} = card = move_card(c.path)
      assert words =~ "a project that receiver does not share"
      refute inspect(card) =~ c.project.name
      refute inspect(card) =~ "about the shed"

      for act <- ~w(accept_move decline_move) do
        assert %{"error" => "That ask is not here" <> _} =
                 move(c.path, act, %{"item" => c.item.id}) |> json_response(422)
      end

      assert Ontic.Pending.get(c.item.id).status == :open
    end

    test "is answered in its own thread alone" do
      grant!([:work, :personal])
      c = asked!(:personal, "personal")
      {:ok, other} = Ontic.Threads.create_standalone(%{profile: "personal"}, by: :owner)

      for item <- [c.item.id, "no-id", nil] do
        assert move(@threads <> other.id, "accept_move", %{"item" => item}).status == 422
      end

      assert Ontic.Pending.get(c.item.id).status == :open
    end
  end

  @tag spec: "ontic.web.threads.req.remote_files"
  test "a file sent ahead goes with the message that names it, and comes back by its id" do
    grant!([:work, :personal])
    path = "/peer/v1/operator/threads/triage-pm"

    sent =
      build_conn()
      |> put_req_header("x-ontic-peer", "homebox")
      |> put_req_header("authorization", "Bearer operator-key")
      |> put_req_header("content-type", "application/octet-stream")
      |> dispatch(OnticWeb.AgentEndpoint, :post, path <> "/files?name=copies.log", "copy 1 done")
      |> json_response(200)

    assert %{"id" => file, "name" => "copies.log", "mime" => "text/plain"} = sent
    refute Map.has_key?(sent, "path")

    # Only a file this thread took goes along, whatever id is named.
    other = String.replace(file, ~r/-[0-9a-f]{12}-/, "-000000000000-")
    body = %{"message_id" => "m-file", "attachments" => [sent, %{sent | "id" => other}]}

    assert %{"session_id" => id} =
             call("operator-key", :post, path <> "/send", body) |> json_response(200)

    assert is_binary(id)

    row = Repo.get_by!(Ontic.Runtime.Inbox.Row, message_id: "m-file")
    assert [%{id: ^file, path: stored}] = Ontic.Runtime.Inbox.Row.images(row.attachments)
    assert File.read!(stored) == "copy 1 done"

    assert call("operator-key", :get, "/peer/v1/operator/files/" <> file).resp_body ==
             "copy 1 done"

    assert call("operator-key", :get, "/peer/v1/operator/files/" <> other).status == 404
  end

  @tag spec: "ontic.web.threads.req.remote_thread_api"
  test "a page holds at most `limit` entries, newest last, and its cursor reads the ones before",
       %{s: s} do
    history =
      for turn <- 1..21 do
        at = DateTime.add(~U[2026-12-09 08:00:00Z], turn * 60)
        %{message_id: "u-#{turn}", role: :user, text: "Prompt #{turn}", tools: [], at: at}
      end

    FakeHarness.put_env(FakeHarness, history: history)
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    :ok = Runtime.end_session(id)
    await_status(id, :ended)

    path = "/peer/v1/operator/threads/triage-pm"
    first = call("operator-key", :get, path, %{"limit" => "5"}) |> json_response(200)

    assert ids(first) == for(n <- 17..21, do: "you-s-u-#{n}")

    # The route answers the page the reader builds.
    {page, _state, nil} = RemoteThread.page(Thread.load("triage-pm"), limit: 5)
    assert ids(page) == ids(first)
    assert %{"name" => "Triage PM", "kind" => "chat", "harness" => _} = first["thread"]
    assert first["thread"]["cwd"] == Repo.get!(Ontic.Sessions.Session, id).cwd
    assert is_binary(first["cursor"])

    second =
      call("operator-key", :get, path, %{"limit" => "5", "before" => first["cursor"]})
      |> json_response(200)

    assert ids(second) == for(n <- 12..16, do: "you-s-u-#{n}")

    third =
      call("operator-key", :get, path, %{"limit" => "5", "before" => second["cursor"]})
      |> json_response(200)

    assert ids(third) == for(n <- 7..11, do: "you-s-u-#{n}")

    # A limit past 200 reads 200 at most; a cursor it cannot read starts over.
    all = call("operator-key", :get, path, %{"limit" => "5000"}) |> json_response(200)
    assert length(all["entries"]) in 1..200
    junk = call("operator-key", :get, path, %{"before" => "not-a-cursor"}) |> json_response(200)
    assert List.last(ids(junk)) == "you-s-u-21"
  end

  @tag spec: "ontic.web.threads.req.remote_thread_api"
  test "the page of a running turn says when it began, and of an idle one says nothing", %{s: s} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    path = "/peer/v1/operator/threads/triage-pm"
    page = fn -> call("operator-key", :get, path) |> json_response(200) end
    assert page.()["turn_at"] == nil

    call("operator-key", :post, path <> "/send", %{
      "text" => "!reply Still at it\n!hang",
      "message_id" => "m-long"
    })

    await_event(id, {:message_done, _})
    assert "" <> _ = began = page.()["turn_at"]
    assert page.()["turn_at"] == began
  end

  @tag spec: "ontic.web.shell.req.diagnose_thread"
  test "a message that starts no session answers what broke" do
    {:ok, thread} = Ontic.Threads.create_standalone(%{title: "Fix the tunnel"}, by: :owner)
    Repo.update!(Ecto.Changeset.change(thread, folder: "/srv/trees/none"))

    assert %{"error" => "This thread's folder is not there." <> _, "broke" => "folder_gone"} =
             "operator-key"
             |> call(:post, "/peer/v1/operator/threads/#{thread.id}/send", %{
               "text" => "Dig on.",
               "message_id" => "m-broke"
             })
             |> json_response(422)
  end

  @tag spec: "ontic.web.threads.req.linked_plan"
  test "the stream says each step list and what the agent does during a run of calls, once",
       %{s: s} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    open_stream("triage-pm")
    assert %{"plan" => []} = await_sse("page", "Triage PM")

    todos = fn status -> [%{"content" => "Read the gauge", "status" => status}] end

    call = fn id, name, input ->
      [
        %{"event" => "tool_started", "name" => name, "input" => input, "call_id" => id},
        %{"event" => "tool_updated", "status" => "completed", "output" => "ok", "call_id" => id}
      ]
    end

    wait = [%{"sleep" => 50}]

    events =
      call.("c1", "TodoWrite", %{"todos" => todos.("in_progress")}) ++
        call.("c2", "Bash", %{"command" => "mix test"}) ++
        wait ++
        call.("c3", "TodoWrite", %{"todos" => todos.("in_progress")}) ++
        call.("c4", "TodoWrite", %{"todos" => todos.("completed")}) ++ wait

    file = Path.join(Ontic.TestTmp.dir!("linked-plan"), "turn.jsonl")
    File.write!(file, Enum.map_join(events, &(Jason.encode!(&1) <> "\n")))

    send = %{"text" => "!replay #{file}", "message_id" => "m-plan"}
    call("operator-key", :post, "/peer/v1/operator/threads/triage-pm/send", send)

    told = events_until(fn name, data -> name == "status" and data["status"] == "idle" end)
    plans = for {"plan", %{"plan" => plan}} <- told, do: Enum.map(plan, & &1["status"])
    assert plans == [["in_progress"], ["done"], []]

    lives = for {"status", %{"live" => live, "status" => "running"}} <- told, do: live["text"]
    assert Enum.any?(lives, &(&1 =~ "mix test" or &1 =~ "Running"))
    assert lives == Enum.dedup(lives)
  end

  # Has the thread's fake harness play `events`, then answer `reply`.
  defp replay!(mid, events, reply) do
    file = Path.join(Ontic.TestTmp.dir!("linked-replay"), "turn.jsonl")
    File.write!(file, Enum.map_join(events, &(Jason.encode!(&1) <> "\n")))
    send = %{"text" => "!replay #{file}\n!reply #{reply}", "message_id" => mid}
    call("operator-key", :post, "/peer/v1/operator/threads/triage-pm/send", send)
  end

  defp fact!(project, name) do
    node = %{kind: :decision, name: name, project_id: project.id}
    {:ok, node} = Ontic.Ontology.create_node(:owner, node)

    {:ok, %{fact: fact}} =
      Ontic.Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: "status",
        value: "Daily",
        project_id: project.id,
        valid_from: DateTime.utc_now()
      })

    fact
  end

  @tag spec: "ontic.web.threads.req.linked_evidence"
  test "a turn goes out with the facts it wrote and cited, only those the key may read", %{s: s} do
    {:ok, garden} =
      Ontic.Projects.create(:owner, %{name: "Garden", slug: "garden-facts", domain: :personal})

    wrote = fact!(s.triage, "Import plan")
    other = fact!(garden, "Garden plan")

    id = start!(s.pm)
    await_event(id, {:session_started, _})
    grant!([:work])
    stream = open_stream("triage-pm")
    await_sse("page", "Triage PM")

    writes =
      for {fact, n} <- [{wrote, 1}, {other, 2}],
          event <- [
            %{
              "event" => "tool_started",
              "call_id" => "w#{n}",
              "name" => "mcp__ontic__ontology_assert",
              "input" => %{"subject_name" => "Plan #{n}"}
            },
            %{
              "event" => "tool_updated",
              "call_id" => "w#{n}",
              "status" => "completed",
              "output" => Jason.encode!(%{fact: %{ref: fact.ref, value: "Daily"}})
            }
          ],
          do: event

    replay!("m-facts", writes ++ [%{"sleep" => 50}], "Daily [[#{wrote.ref}]]")
    told = events_until(&match?({"entries", %{"entries" => [%{"receipt" => _}]}}, {&1, &2}))

    assert %{"entries" => [%{"id" => run, "receipt" => %{"cited" => 1, "decisions" => 1}}]} =
             told |> List.last() |> elem(1)

    # The line counts what Activity lists.
    labels =
      for {"entries", %{"entries" => all}} <- told, %{"id" => ^run} = e <- all, do: e["label"]

    assert Enum.uniq(labels) == ["Evidence · 1 command · 1 fact"]

    # What wrote a fact is counted, and its words stay: they can name a fact of the other domain.
    lives = for {_name, %{"live" => %{"done" => _} = live}} <- told, do: live
    assert Enum.any?(lives, &(&1["done"] == 2))
    refute Enum.any?(lives, &is_map_key(&1, "last"))

    # From here on the turn is read from what the program stored.
    :ok = Runtime.end_session(id)
    await_status(id, :ended)
    FleetStreamAdapter.stop(stream)
    row = Repo.get_by!(Ontic.Sessions.Turn, session_id: id, seq: 1)

    tools =
      for {fact, n} <- [{wrote, 1}, {other, 2}] do
        %{
          call_id: "w#{n}",
          name: "mcp__ontic__ontology_assert",
          input: %{"subject_name" => "Plan #{n}"},
          output: Jason.encode!(%{fact: %{ref: fact.ref, value: "Daily"}})
        }
      end

    said = fn id, role, text, tools, at ->
      %{message_id: id, role: role, text: text, tools: tools, at: DateTime.to_iso8601(at)}
    end

    FakeHarness.put_env(FakeHarness,
      history: [
        said.("q", :user, "Write both", [], row.started_at),
        said.("a", :assistant, "Daily [[#{wrote.ref}]]", tools, row.ended_at)
      ]
    )

    path = "/peer/v1/operator/threads/triage-pm"
    activity = "operator-key" |> call(:get, path <> "/activity", %{"run" => run})
    json = json_response(activity, 200)["turn"]
    assert for(call <- json["calls"], do: call["call_id"]) == ["w1"]
    refute Jason.encode!(json) =~ "Garden"
    refute Jason.encode!(json) =~ other.ref

    turn = RemoteActivity.run(json, "studio")
    assert OnticWeb.ThreadLive.Entries.run_refs(turn) == [wrote.ref]
    assert turn.facts[wrote.ref].text == "Import plan: Daily"
    assert %{cited: 1, cited_refs: [ref], changed: 0} = turn.receipt
    assert ref == wrote.ref

    # The page read later marks the line the same.
    page = "operator-key" |> call(:get, path) |> json_response(200)
    assert line = Enum.find(page["entries"], &(&1["id"] == run))
    assert line["receipt"]["cited"] == 1
    assert line["label"] == "Evidence · 1 command · 1 fact"
    refute is_map_key(line, "turn")
  end

  @tag spec: ["ontic.web.threads.req.turn_provenance", "ontic.web.threads.req.linked_evidence"]
  test "a turn that cited a fact and ended on another model shows both", %{s: s} do
    fact = fact!(s.triage, "Import plan")
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    grant!([:work])
    usage = &%{"event" => "usage", "model" => &1}
    replay!("m-1", [usage.("claude-opus-5-5")], "One")
    assert eventually(fn -> match?(%{status: :idle, turn_seq: 1}, Runtime.info(id)) end)
    stream = open_stream("triage-pm")
    await_sse("page", "Triage PM")

    # A turn's line comes with its first call.
    calls = [
      %{
        "event" => "tool_started",
        "call_id" => "c1",
        "name" => "Bash",
        "input" => %{"command" => "mix test"}
      },
      %{"event" => "tool_updated", "call_id" => "c1", "status" => "completed", "output" => "ok"}
    ]

    ends = [%{"sleep" => 1_000}, usage.("claude-sonnet-5-6")]
    replay!("m-2", calls ++ ends, "Daily [[#{fact.ref}]]")
    turn = &Repo.get_by(Ontic.Sessions.Turn, session_id: id, seq: &1)
    assert eventually(fn -> turn.(2) end)

    # What the program stores by the time the turn ends.
    said = fn id, role, text, at ->
      %{message_id: id, role: role, text: text, tools: [], at: DateTime.to_iso8601(at)}
    end

    call = %{call_id: "c1", name: "Bash", input: %{"command" => "mix test"}, output: "ok"}
    began = turn.(2).started_at

    FakeHarness.put_env(FakeHarness,
      history: [
        said.("q1", :user, "First", turn.(1).started_at),
        said.("a1", :assistant, "One", turn.(1).ended_at),
        said.("q2", :user, "Second", began),
        %{
          said.("a2", :assistant, "Daily [[#{fact.ref}]]", DateTime.add(began, 1))
          | tools: [call]
        }
      ]
    )

    {"page", page} = List.last(events_until(&(&1 == "page" and is_map(&2))))
    line = "switch-turn-#{id}-2"

    told =
      for %{"type" => type} = row <- page["entries"], type != "run", do: row["text"] || row["id"]

    assert ["First", "One", ^line, "Second", "Daily" <> _] = told

    # The bookmark is on its row of that page, or comes for that very row.
    run = page["entries"] |> Enum.filter(&(&1["type"] == "run")) |> List.last()
    refute is_map_key(run, "turn")

    receipt =
      run["receipt"] ||
        with {"entries", %{"entries" => [row]}} <-
               List.last(events_until(&(&1 == "entries" and hd(&2["entries"])["receipt"] != nil))) do
          assert row["id"] == run["id"]
          row["receipt"]
        end

    assert receipt["cited"] == 1
    FleetStreamAdapter.stop(stream)

    # One that called nothing has its line when it cited a fact, and none when it did not.
    bare = &%{id: "run-b", type: :run, at: nil, head?: false, calls: [], turn_key: {id, &1}}

    lines = fn seq ->
      seq
      |> bare.()
      |> RemoteThread.json(nil)
      |> RemoteThread.with_facts(s.triage.domain)
      |> elem(0)
    end

    assert [%{"receipt" => %{cited: 1}}] = lines.(2)
    assert lines.(1) == []
  end

  @tag spec: "ontic.web.threads.req.linked_evidence"
  test "the stream counts the steps of a turn and names the last one", %{s: s} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    grant!([:work])
    stream = open_stream("triage-pm")
    await_sse("page", "Triage PM")

    replay!(
      "m-steps",
      [
        %{
          "event" => "tool_started",
          "call_id" => "c1",
          "name" => "Bash",
          "input" => %{"command" => "mix test"}
        },
        %{
          "event" => "tool_updated",
          "call_id" => "c1",
          "status" => "completed",
          "output" => "ok"
        },
        %{"sleep" => 50}
      ],
      "Done"
    )

    %{"live" => live} = await_sse("status", ~s("done":1))
    said = live["last"] |> RemoteActivity.step() |> Ontic.Activity.words()
    assert said == Ontic.Activity.words(Ontic.Activity.call("Bash", %{"command" => "mix test"}))
    assert byte_size(Jason.encode!(live["last"])) < 400
    FleetStreamAdapter.stop(stream)
  end

  @tag spec: "ontic.web.threads.req.linked_evidence"
  test "a line of what a turn thinks goes out once a second, and all of it when asked", %{s: s} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    grant!([:work])
    stream = open_stream("triage-pm")
    assert %{"thought" => nil} = await_sse("page", "Triage PM")
    long = String.duplicate("é", 150)

    thinks = &%{"event" => "thinking_delta", "message_id" => "h1", "text" => &1}
    lines = for n <- 1..30, step <- [thinks.("Line #{n}\n"), %{"sleep" => 10}], do: step
    replay!("m-think", lines ++ [thinks.(long), %{"sleep" => 1_500}], "Done")

    told = events_until(&match?({"thought", %{"thought" => %{"line" => "é" <> _}}}, {&1, &2}))
    lines = for {"thought", %{"thought" => %{"line" => line}}} <- told, do: line
    assert length(lines) in 2..4
    assert Enum.all?(lines, &(byte_size(&1) <= 200 and String.valid?(&1)))
    refute Enum.any?(told, fn {_name, data} -> Jason.encode!(data) =~ "Line 1\\nLine 2" end)

    path = "/peer/v1/operator/threads/triage-pm/work/thought"
    all = "operator-key" |> call(:get, path, %{"kind" => "thought"}) |> json_response(200)
    assert all["output"] =~ "Line 1\nLine 2"
    assert String.ends_with?(all["output"], long)

    events_until(&(&1 == "thought" and &2["thought"] == nil))
    gone = "operator-key" |> call(:get, path, %{"kind" => "thought"}) |> json_response(200)
    assert gone["state"] == "gone"
    FleetStreamAdapter.stop(stream)
  end

  # Every event the stream sends up to the first that last?/2 names, with it.
  defp events_until(last?, seen \\ []) do
    receive do
      {:fleet_stream, 1, chunk} ->
        {events, _rest} = Ontic.Fleet.Remote.parse_events(chunk)
        seen = seen ++ events

        if Enum.any?(events, fn {name, data} -> last?.(name, data) end),
          do: seen,
          else: events_until(last?, seen)
    after
      5_000 -> flunk("the stream stopped at #{inspect(List.last(seen))}")
    end
  end

  @tag spec: "ontic.web.threads.req.remote_thread_api"
  test "the stream sends the newest page, then a send's reply as it streams", %{s: s, log: log} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    stream = open_stream("triage-pm")

    assert %{"entries" => [], "thread" => %{"name" => "Triage PM"}, "session_id" => ^id} =
             await_sse("page", "Triage PM")

    answer =
      call("operator-key", :post, "/peer/v1/operator/threads/triage-pm/send", %{
        "text" => "!reply Hello from the peer",
        "message_id" => "m-peer-1"
      })
      |> json_response(200)

    assert %{"session_id" => ^id, "outcome" => "ok"} = answer
    assert %{"entries" => [%{"id" => "you-m-peer-1"}]} = await_sse("entries", "you-m-peer-1")
    assert await_sse("entries", "Hello from the peer")
    assert await_sse("status", "idle")
    assert Enum.any?(FakeHarness.prompts(log), &(&1["text"] =~ "Hello from the peer"))

    # A server that stops ends the stream in full.
    send(stream.pid, {:EXIT, self(), :shutdown})
    assert %Plug.Conn{status: 200, state: :chunked} = Task.await(stream)
  end

  @tag spec: "ontic.web.threads.req.linked_lines"
  test "the stream takes a dropped reply back, and says what the harness compacted", %{s: s} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    stream = open_stream("triage-pm")
    await_sse("page", "Triage PM")

    event = fn seq, event ->
      stamped = %{seq: seq, at: DateTime.utc_now(), event: event}
      Phoenix.PubSub.broadcast(Ontic.PubSub, Runtime.topic(id), {:session, id, {:event, stamped}})
    end

    event.(1_001, {:turn_started, %{turn: 1, by: :owner}})
    event.(1_002, {:text_delta, %{message_id: "try-1", text: "First try."}})
    assert %{"entries" => [%{"id" => "msg-try-1"} | _]} = await_sse("entries", "First try.")
    event.(1_003, {:message_dropped, %{message_id: "try-1"}})
    assert "msg-try-1" in await_sse("dropped", "try-1")["ids"]

    event.(1_004, {:compacted, %{message_id: "c-1", pre_tokens: 182_000, post_tokens: 24_000}})
    %{"entries" => entries} = await_sse("entries", "compact")

    assert %{"pre_tokens" => 182_000, "post_tokens" => 24_000} =
             Enum.find(entries, &(&1["type"] == "compact"))

    FleetStreamAdapter.stop(stream)
  end

  @tag spec: "ontic.web.threads.req.remote_thread_api"
  test "a stream whose reader hung up ends like any other", %{s: s} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    line = :atomics.new(1, [])
    stream = open_stream("triage-pm", fn -> :atomics.get(line, 1) == 1 end)
    await_sse("page", "Triage PM")
    :atomics.put(line, 1, 1)
    send(stream.pid, {:session, id, {:status, :running}})
    assert %Plug.Conn{status: 200, state: :chunked} = Task.await(stream)
  end

  @tag spec: "ontic.web.shell.req.restart_page"
  test "while Ontic stops a linked machine hears that it restarts, and nothing is started",
       %{s: s} do
    Ontic.TestEnv.mark_async()
    Ontic.TestEnv.put(:web_stopping, true)
    message = %{"text" => "Read this.", "message_id" => "m-stop"}
    url = "/peer/v1/operator/threads/triage-pm/send"

    # The machine that sent it keeps it on a 503 with no reason in it.
    assert %{status: 503, resp_body: "Ontic is restarting."} =
             call("operator-key", :post, url, message)

    assert call("another-key", :post, url, message).status in [401, 403]
    refute Repo.exists?(from x in Ontic.Sessions.Session, where: x.agent_id == ^s.pm.id)
  end

  @tag spec: "ontic.web.threads.req.remote_thread_api"
  test "a reply carries the facts it cites, only those the other machine's key may read", %{s: s} do
    refs =
      for {domain, name} <- [work: "Import plan", personal: "Garden plan"], into: %{} do
        {:ok, project} =
          Ontic.Projects.create(:owner, %{name: name, slug: "cited-#{domain}", domain: domain})

        {:ok, node} =
          Ontic.Ontology.create_node(:owner, %{
            kind: :decision,
            name: name,
            project_id: project.id
          })

        {:ok, %{fact: fact}} =
          Ontic.Ontology.assert(:owner, %{
            subject_id: node.id,
            predicate: "status",
            value: "Daily",
            project_id: project.id,
            valid_from: DateTime.utc_now()
          })

        {domain, fact.ref}
      end

    id = start!(s.pm)
    await_event(id, {:session_started, _})
    grant!([:work])
    stream = open_stream("triage-pm")
    await_sse("page", "Triage PM")

    call("operator-key", :post, "/peer/v1/operator/threads/triage-pm/send", %{
      "text" => "!reply Both [[#{refs.work}]] and [[#{refs.personal}]] hold",
      "message_id" => "m-cites"
    })

    %{"entries" => entries} = await_sse("entries", "Import plan: Daily")
    refute Jason.encode!(entries) =~ "Garden plan"
    await_sse("status", "idle")

    page = %{"type" => "agent", "text" => "[[#{refs.work}]] [[#{refs.personal}]]", "done" => true}

    read = fn focus ->
      {[entry], _known} = RemoteThread.with_facts([page], focus)
      Map.new(entry["facts"] || %{}, fn {ref, fact} -> {ref, fact["text"]} end)
    end

    assert read.(:work) == %{refs.work => "Import plan: Daily"}
    assert read.(:personal) == %{refs.personal => "Garden plan: Daily"}
    assert map_size(read.(:all)) == 2
    assert read.(:none) == %{}

    # One that a chip opens, and a fact of the other domain reads as one that is not there.
    ask = &call("operator-key", :get, "/peer/v1/operator/threads/triage-pm/facts/" <> &1)

    assert %{"statement" => "Import plan" <> _, "sources" => []} =
             json_response(ask.(refs.work), 200)

    hidden = ask.(refs.personal)
    assert hidden.status == 404
    assert hidden.resp_body == ask.("f-zzzzzzz").resp_body
    FleetStreamAdapter.stop(stream)
  end

  @tag spec: "ontic.web.threads.req.linked_facts"
  test "a fact over a link for work names no agent, conversation or file of the other domain",
       %{s: s} do
    %{agent: stranger} = env_pm!()
    project = Ontic.ToolsHelpers.env_project!()
    {:ok, thread} = Ontic.Threads.create(project, %{title: "Seed list"}, by: :owner)

    session =
      session!(stranger, %{thread_id: thread.id, project_id: project.id, domain: :personal})

    {:ok, node} =
      Ontic.Ontology.create_node(:owner, %{
        kind: :conversation,
        name: "Conversation #{session.id}",
        project_id: s.triage.id,
        props: %{"session_id" => session.id}
      })

    path = "file:///srv/notes/seeds.md"
    file = %{kind: :artifact, locator: %{path: "seeds.md"}, title: "Seeds", url: path}

    {:ok, %{fact: fact}} =
      Ontic.Ontology.assert({:agent, stranger.id, session.id, 1}, %{
        subject_id: node.id,
        predicate: "note",
        value: "Kept short",
        project_id: s.triage.id,
        sources: [file]
      })

    marked = Ecto.Changeset.change(fact, agent_changed: true)
    mark = fn _change -> {:ok, Repo.update!(marked)} end
    {:ok, _} = Ontic.Ledger.transact({:system, :fixture}, "Marked", mark)
    read = &(fact.ref |> RemoteFact.json(&1) |> Jason.encode!())

    whole = read.(:all)
    assert whole =~ "Seed list" and whole =~ stranger.name
    refute whole =~ path

    work = read.(:work)
    assert %{"changed_by" => nil, "statement" => "A conversation" <> _} = Jason.decode!(work)
    for hidden <- ["Seed list", stranger.name, session.id, path], do: refute(work =~ hidden)

    # Nor an agent of a third machine.
    {:ok, %{fact: third}} =
      Ontic.Ontology.assert({:remote_agent, "cellar", "harbor-pm", session.id, :work}, %{
        subject_id: node.id,
        predicate: "note",
        value: "Checked twice",
        project_id: s.triage.id
      })

    marked = Ecto.Changeset.change(third, agent_changed: true)
    mark = fn _change -> {:ok, Repo.update!(marked)} end
    {:ok, _} = Ontic.Ledger.transact({:system, :fixture}, "Marked", mark)
    assert %{changed_by: "harbor-pm on cellar"} = RemoteFact.json(third.ref, :all)
    assert %{changed_by: nil} = RemoteFact.json(third.ref, :work)
  end

  @tag spec: "ontic.web.threads.req.ticket_chips"
  test "a message goes out with the tickets it names on boards the link serves", %{s: s} do
    for {domain, id} <- [work: "wk-12x", personal: "ps-34y"] do
      path = Path.join(System.tmp_dir!(), "#{domain}-#{s.pm.id}")
      ticket = %{"id" => id, "title" => "Ticket for #{domain}", "status" => "open"}
      Ontic.Bw.Store.put_for_test(%{path: path, domain: domain}, [ticket])
    end

    page = %{"type" => "agent", "text" => "wk-12x, ps-34y and zz-56z", "done" => true}

    read = fn focus ->
      {[entry], _known} = RemoteThread.with_facts([page], focus)
      Map.new(entry["tickets"] || [], &{&1["id"], &1["title"]})
    end

    assert read.(:work) == %{"wk-12x" => "Ticket for work"}
    assert read.(:personal) == %{"ps-34y" => "Ticket for personal"}
    assert read.(:all) |> Map.keys() |> Enum.sort() == ["ps-34y", "wk-12x"]
    assert read.(:none) == %{}
  end

  @tag spec: "ontic.web.threads.req.entity_links"
  test "a message goes out with the names the link serves, and any other reads as unknown",
       %{s: s} do
    garden = Ontic.ToolsHelpers.env_project!()
    {:ok, work} = Ontic.Threads.create(s.triage, %{title: "Release notes"}, by: :owner)
    {:ok, personal} = Ontic.Threads.create(garden, %{title: "Seed list"}, by: :owner)

    text = "#{work.id} and #{personal.id} of triage-pm and #{garden.slug}"
    page = %{"type" => "agent", "text" => text, "done" => true}

    read = fn focus ->
      {[entry], _known} = RemoteThread.with_facts([page], focus)
      for %{"key" => key, "name" => name} <- entry["names"], into: %{}, do: {key, name}
    end

    works = %{work.id => "Release notes", "triage-pm" => s.pm.name}
    personals = %{personal.id => "Seed list", garden.slug => garden.name}

    assert read.(:work) == works
    assert read.(:personal) == personals
    assert read.(:all) == Map.merge(works, personals)
    assert read.(:none) == %{}

    # The sources of a turn go the same way.
    keys = for id <- [work.id, personal.id], do: {:uuid, id}
    assert [%{"name" => "Release notes"}] = OnticWeb.ThreadLive.RemoteNames.of(keys, :work)
    assert OnticWeb.ThreadLive.RemoteNames.of(keys, :none) == []
  end

  @tag spec: "ontic.web.threads.req.linked_refs"
  @tag spec: "ontic.access.req.shared_project"
  test "a message goes out with the cards and pull requests the link may see", %{s: s} do
    garden = Ontic.ToolsHelpers.env_project!()
    {:ok, garden} = Ontic.Projects.update(:owner, garden, %{repo_key: "larkspur/beds"})

    {:ok, %{agent: pm}} =
      Agents.create(:owner, %{
        slug: "beds-pm",
        name: "Beds PM",
        kind: :chat,
        harness: :claude,
        model: "opus",
        profile: "personal",
        permission: :ask,
        project_id: garden.id
      })

    ask = fn agent, project, topic ->
      row = %{
        agent_id: agent.id,
        session_id: session!(agent, %{project_id: project.id}).id,
        project_id: project.id,
        turn: 1
      }

      {:ok, hold} =
        Ontic.Holds.open_decision_ask(row, %{
          topic: topic,
          question: "Shall I?",
          options: [%{"label" => "Yes"}]
        })

      hold
    end

    work = ask.(s.pm, s.triage, "Refund amount")
    personal = ask.(pm, garden, "Seed list")

    Repo.insert!(%Ontic.PrWatcher.Watch{
      repo_slug: "larkspur/beds",
      pr_number: 7,
      domain: :personal,
      target_kind: :agent,
      target_ref: pm.id,
      status: :merged,
      details: %{"title" => "Dig the beds"},
      expires_at: DateTime.add(DateTime.utc_now(), 7, :day)
    })

    text = "#{work.ref}, #{personal.ref} and #7"
    page = %{"type" => "agent", "text" => text, "done" => true}

    read = fn focus ->
      {[entry], _known} = RemoteThread.with_facts([page], focus, %{repo: garden.repo_key})
      Map.new(entry["names"], &{&1["name"], {&1["state"], &1["thread"], &1["domain"]}})
    end

    works = %{"Refund amount" => {"waits for you", "triage-pm", :work}}

    personals = %{
      "Seed list" => {"waits for you", "beds-pm", :personal},
      "Dig the beds" => {"merged", nil, :personal}
    }

    assert read.(:work) == works
    assert read.(:personal) == personals
    assert read.(:all) == Map.merge(works, personals)
    assert read.(:none) == %{}
    assert RemoteHolds.opened_card(Thread.load("beds-pm"), personal.ref, :work) == nil

    # Once the owner opens the project to the link, they show as its thread does.
    {:ok, _} = Ontic.Projects.update_autonomy(:owner, garden, %{"linked_messages" => true})

    assert read.(:work) ==
             Map.merge(works, %{
               "Seed list" => {"waits for you", "beds-pm", nil},
               "Dig the beds" => {"merged", nil, nil}
             })

    assert %{"item" => %{}} =
             RemoteHolds.opened_card(Thread.load("beds-pm"), personal.ref, :work)

    names = [%{"kind" => :project, "name" => "Beds"}, %{"kind" => :card, "name" => "Seed list"}]
    entry = Map.merge(page, %{"id" => "a", "names" => names})
    assert %{"entries" => [told]} = RemoteThread.opened_json("entries", %{"entries" => [entry]})
    assert [%{"name" => "Seed list"}] = told["names"]
  end

  @tag spec: "ontic.web.shell.req.annotation_send"
  test "a drawing from the other machine arrives with its picture, and one that is none is left out",
       %{s: s} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    url = "/peer/v1/operator/threads/triage-pm/send"
    png = Base.encode64(Ontic.Parts.SnapStub.png())

    for {mid, png} <- [{"drawn", png}, {"junk", Base.encode64("no picture")}] do
      picture = %{"name" => "Usage snapshot.png", "png" => png}
      body = %{"text" => "Look at this", "message_id" => mid, "picture" => picture}
      assert %{"outcome" => _} = call("operator-key", :post, url, body) |> json_response(200)
    end

    rows = Map.new(Repo.all(Ontic.Runtime.Inbox.Row), &{&1.message_id, &1.attachments})
    assert %{"images" => [%{"name" => "Usage snapshot.png"}]} = rows["drawn"]
    refute match?(%{"images" => [_ | _]}, rows["junk"])
  end

  @tag spec: "ontic.web.threads.req.remote_thread_api"
  test "a Work-only operator cannot read or withdraw a Personal message" do
    %{agent: agent} = env_pm!()
    id = start!(agent)
    await_event(id, {:session_started, _})
    :ok = Runtime.send_message(id, "busy", "!approval Bash")
    await_event(id, {:approval_requested, _})
    :ok = Runtime.send_message(id, "pending", "Edit me")
    url = "/peer/v1/operator/threads/#{env_slug()}/cancel"
    params = %{"message_id" => "pending"}
    assert call("work-key", :post, url, params).status == 403

    grant!([:work])
    denied = call("operator-key", :post, url, params)
    assert denied.status == 403
    refute denied.resp_body =~ "Edit me"

    grant!([:personal])

    assert %{"outcome" => "cancelled", "text" => "Edit me"} =
             call("operator-key", :post, url, params) |> json_response(200)

    # Its answer can get lost, so the same tap again hears the same, inside the same domains.
    assert %{"outcome" => "cancelled", "text" => "Edit me"} =
             call("operator-key", :post, url, params) |> json_response(200)

    grant!([:work])
    refute call("operator-key", :post, url, params).resp_body =~ "Edit me"
    grant!([:personal])

    assert %{"outcome" => "gone"} =
             call("operator-key", :post, url, %{"message_id" => "never sent"})
             |> json_response(200)
  end

  @tag spec: [
         "ontic.web.threads.req.remote_thread_api",
         "ontic.web.shell.req.diagnose_run_free"
       ]
  test "a pick on the Operator from another machine moves its live session alone" do
    operator = Ontic.Operator.agent()
    url = "/peer/v1/operator/threads/#{operator.slug}/permission"
    before = Agents.current_version(operator)

    # Its next session starts running free, so with none live no pick can hold.
    for pick <- ~w(ask run_free) do
      assert %{"error" => "The Operator is not running. Send it a message first" <> _} =
               call("operator-key", :post, url, %{"permission" => pick}) |> json_response(422)
    end

    id = start!(operator)
    await_event(id, {:session_started, _})

    assert %{"permission" => "ask", "mode" => "ask"} =
             call("operator-key", :post, url, %{"permission" => "ask"}) |> json_response(200)

    assert %{mode: :ask} = Runtime.info(id)
    assert Agents.current_version(Ontic.Operator.agent()) == before
  end

  # A project of its own with a PM and one open ticket on its board.
  defp pm_project! do
    u = System.unique_integer([:positive])
    dir = Ontic.TestTmp.board!(Path.join(Ontic.TestTmp.dir!("linked-pm"), "cedar-#{u}"))

    {:ok, project} =
      Ontic.Projects.create(:owner, %{
        name: "Cedar #{u}",
        slug: "cedar-#{u}",
        domain: :personal,
        workdir: dir
      })

    {:ok, pm} = Ontic.Projects.Lead.ensure(:owner, project)
    {:ok, sha} = Ontic.Bw.Boards.head_sha(dir)
    {:ok, _} = Ontic.Bw.add_board_path(:owner, dir, :personal, watch_on_home: false)

    Ontic.Bw.Store.put_for_test(%{path: dir, domain: :personal, sha: sha}, [
      %{"id" => "ced-1", "title" => "Fix upload", "status" => "open"}
    ])

    {Repo.reload!(project), pm}
  end

  @tag spec: "ontic.web.threads.req.linked_owner_words"
  test "a PM takes the owner's start and hold from another machine as from its own page" do
    {project, pm} = pm_project!()
    grant!([:personal])
    send = &call(&1, :post, "/peer/v1/operator/threads/#{pm.slug}/send", &2)
    say = &(send.("operator-key", %{"text" => &2, "message_id" => &1}) |> json_response(200))
    rows = fn -> Repo.all(from c in Commitment, where: c.project_id == ^project.id) end
    stream = open_stream(pm.slug)
    await_sse("page", "")

    assert %{"outcome" => "ok", "receipt" => "Accepted ced-1." <> _} =
             say.("m-1", "start ced-1")

    # The bubble comes on the stream, which an older Ontic on the other side reads too.
    await_sse("entries", "start ced-1")

    assert %{"outcome" => "ok", "receipt" => "On hold." <> _} = say.("m-2", "hold ced-1")

    # An answer that got lost: the same message again is recorded once, also after another.
    assert %{"outcome" => "duplicate", "receipt" => "Accepted ced-1." <> _} =
             say.("m-1", "start ced-1")

    assert ["m-1", "m-2"] == rows.() |> Enum.sort_by(& &1.revision) |> Enum.map(& &1.request_id)

    # None of it is a message to the PM, so no session began.
    assert Runtime.lookup({:chat, pm.id}) == nil

    # An agent's words are not the owner's, and a question is a message.
    for {mid, more} <- [
          {"m-3", %{"text" => "start ced-1", "starter" => "Codex"}},
          {"m-4", %{"text" => "start ced-1?"}}
        ] do
      answer = send.("operator-key", Map.put(more, "message_id", mid)) |> json_response(200)
      assert is_binary(answer["session_id"])
      refute answer["receipt"]
    end

    assert length(rows.()) == 2
    FleetStreamAdapter.stop(stream)
  end

  @tag spec: "ontic.web.threads.req.linked_owner_words"
  test "a plain sentence that decides is saved from another machine too, once", %{s: s} do
    grant!([:personal, :work])
    {:ok, thread} = Ontic.Threads.create(s.triage, %{title: "Fix login"}, by: :owner)
    url = "/peer/v1/operator/threads/#{thread.id}/send"
    body = %{"text" => "We're going with passkeys.", "message_id" => "d-1"}

    assert %{"outcome" => "ok", "saved" => %{"value" => "We're going with passkeys."} = saved} =
             call("operator-key", :post, url, body) |> json_response(200)

    assert %{reason: "Recorded a project decision"} = Repo.get!(Change, saved["change"])

    again = call("operator-key", :post, url, body) |> json_response(200)
    assert again["outcome"] == "duplicate"
    refute again["saved"]

    for {mid, more} <- [{"d-2", %{"starter" => "Codex"}}, {"d-3", %{"text" => "Maybe passkeys."}}] do
      body = body |> Map.merge(more) |> Map.put("message_id", mid)
      refute (call("operator-key", :post, url, body) |> json_response(200))["saved"]
    end
  end

  @tag spec: [
         "ontic.web.threads.req.remote_thread_api",
         "ontic.web.threads.req.permission_toggle"
       ]
  test "peers see and save the permission of an idle registry Codex thread" do
    %{agent: agent} = env_pm!()

    {:ok, _} =
      Agents.update(
        :owner,
        agent,
        %{harness: :codex, model: "gpt-6.3-astra", permission: :ask},
        agent.version
      )

    Ontic.TestEnv.put(Ontic.Instances.Config, seed_set: :starter)
    Ontic.TestEnv.put(Runtime.Profiles, root: Ontic.TestTmp.dir!("peer-registry"))

    page =
      call("operator-key", :get, "/peer/v1/operator/threads/#{env_slug()}") |> json_response(200)

    assert page["thread"]["permission"] == "ask"

    assert %{"permission" => "run_free"} =
             call("operator-key", :post, "/peer/v1/operator/threads/#{env_slug()}/permission", %{
               "permission" => "run_free"
             })
             |> json_response(200)

    assert %{permission: :run_free} = Agents.current_version(Agents.get(env_slug()))
  end

  @tag spec: "ontic.web.threads.req.remote_thread_api"
  test "Run free from the other machine saves a version as the owner there and moves the live session" do
    %{agent: agent} = env_pm!()
    id = start!(agent)
    await_event(id, {:session_started, _})

    answer =
      call("operator-key", :post, "/peer/v1/operator/threads/#{env_slug()}/permission", %{
        "permission" => "run_free"
      })
      |> json_response(200)

    assert %{"permission" => "run_free", "mode" => "gate_answered"} = answer
    assert %{permission: :run_free} = Agents.current_version(Agents.get(env_slug()))
    assert %{mode: :gate_answered} = Runtime.info(id)

    assert Repo.exists?(
             from c in Change, where: c.actor_kind == :owner and c.actor_id == "peer:homebox"
           )

    assert call("operator-key", :post, "/peer/v1/operator/threads/#{env_slug()}/permission", %{
             "permission" => "everything"
           }).status == 422
  end

  @tag spec: [
         "ontic.web.threads.req.remote_thread_api",
         "ontic.web.threads.req.permission_toggle"
       ]
  test "a pick from the other machine moves a running worker and is kept on it", %{s: s} do
    worker = %Worker{
      ticket_ref: "bw-rf2",
      ticket_id: "bw-rf2",
      title: "Fix the tunnel",
      project_id: s.triage.id,
      board: "/tmp/board",
      repo: "/tmp/repo",
      queued_at: DateTime.utc_now(),
      status: :started
    }

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Start a worker", fn _change ->
        {:ok, Repo.insert!(worker)}
      end)

    {:ok, id} =
      Runtime.start_session(Agents.get("worker"),
        kind: :worker,
        ticket_ref: "bw-rf2",
        worktree: Ontic.TestTmp.dir!("worker")
      )

    for {pick, mode} <- [{"ask", :ask}, {"run_free", :gate_answered}] do
      assert %{"permission" => ^pick} =
               call("operator-key", :post, "/peer/v1/operator/threads/bw-rf2/permission", %{
                 "permission" => pick
               })
               |> json_response(200)

      assert %{mode: ^mode} = Runtime.info(id)
      assert to_string(Repo.get_by!(Worker, ticket_ref: "bw-rf2").permission) == pick

      page = call("operator-key", :get, "/peer/v1/operator/threads/bw-rf2") |> json_response(200)
      assert page["thread"]["permission"] == pick
    end
  end

  @tag spec: "ontic.web.threads.req.remote_thread_api"
  test "a model switch from the other machine saves there and waits for the running turn" do
    %{agent: agent} = env_pm!()
    id = start!(agent)
    await_event(id, {:session_started, _})
    :ok = Runtime.send_message(id, "busy", "!approval Bash")
    await_event(id, {:approval_requested, _})
    url = "/peer/v1/operator/threads/#{env_slug()}"
    before = Agents.current_version(Agents.get(env_slug()))

    %{"thread" => %{"switch" => switch, "switching" => nil}} =
      call("operator-key", :get, url) |> json_response(200)

    assert Enum.any?(switch["models"], &(&1["current"] and &1["value"] =~ before.model))
    %{"value" => value} = Enum.find(switch["models"], &(not &1["current"]))
    [_harness, _profile, model] = String.split(value, ":", parts: 3)

    assert %{"outcome" => "switched"} =
             call("operator-key", :post, url <> "/switch", %{"pick" => value})
             |> json_response(200)

    assert %{model: ^model} = Agents.current_version(Agents.get(env_slug()))
    assert %{status: :waiting, switching?: true} = Runtime.info(id)

    %{"thread" => %{"switching" => words}} =
      call("operator-key", :get, url) |> json_response(200)

    assert is_binary(words)

    assert Repo.exists?(
             from c in Change, where: c.actor_kind == :owner and c.actor_id == "peer:homebox"
           )

    # The pick the session runs on lets it go on.
    back = "#{before.harness}:#{before.profile}:#{before.model}"

    assert call("operator-key", :post, url <> "/switch", %{"pick" => back}).status == 200
    assert %{switching?: false} = Runtime.info(id)

    for params <- [%{}, %{"pick" => "claude:nowhere:no-model"}, %{"effort" => "enormous"}] do
      assert call("operator-key", :post, url <> "/switch", params).status == 422
    end

    grant!([:personal])
    outside = %{"pick" => "claude:work:#{before.model}"}

    assert %{"error" => "This link is for Personal only." <> _} =
             call("operator-key", :post, url <> "/switch", outside) |> json_response(422)
  end

  @tag spec: "ontic.web.threads.req.thread_acts"
  test "a linked machine renames, settles, snoozes and archives a thread, and its stream says so" do
    grant!([:personal, :work])
    {:ok, thread} = Ontic.Threads.create_standalone(%{title: "Fix the tunnel"})
    url = "/peer/v1/operator/threads/#{thread.id}"
    act = &call("operator-key", :post, "#{url}/act/#{&1}", &2)
    record = &(act.(&1, &2) |> json_response(200) |> Map.fetch!("record"))

    stream = open_stream(thread.id)
    await_sse("page", "Fix the tunnel")

    assert %{"title" => "Tunnel is back", "description" => nil} =
             record.("rename", %{"title" => "Tunnel is back"})

    await_sse("thread", "Tunnel is back")
    assert %{"settled_at" => "" <> _} = record.("settle", %{})
    assert %{"settled_at" => nil} = record.("unsettle", %{})

    until = DateTime.add(DateTime.utc_now(), 2, :hour)
    assert %{"snoozed_until" => at} = record.("snooze", %{"at" => DateTime.to_iso8601(until)})
    assert {:ok, ^until, 0} = DateTime.from_iso8601(at)
    assert %{"snoozed_until" => nil} = record.("wake", %{})

    past = until |> DateTime.add(-1, :day) |> DateTime.to_iso8601()

    assert %{"error" => "Pick a time still ahead" <> _} =
             json_response(act.("snooze", %{"at" => past}), 422)

    assert %{"archived_at" => "" <> _} = record.("archive", %{})
    assert %{"archived_at" => nil} = record.("unarchive", %{})

    # No words, as a route an older Ontic lacks, so the other page says so.
    assert json_response(act.("fly", %{}), 404) == %{}

    # An agent's own chat has no record to rename.
    assert call("operator-key", :post, "/peer/v1/operator/threads/triage-pm/act/rename").status ==
             422

    assert call("work-key", :post, url <> "/act/settle").status == 403
    FleetStreamAdapter.stop(stream)
  end

  @tag spec: "ontic.web.shell.req.diagnose_thread"
  test "a failure shown on a linked machine goes to the Operator here once" do
    grant!([:personal, :work])
    ask = &call("operator-key", :post, "/peer/v1/operator/threads/#{&1}/act/diagnose", &2)

    failure =
      Ontic.Diagnose.to_json(
        what: "Fix login's turn that ended early",
        error: "Claude exited mid-turn",
        at: ~U[2026-12-09 09:00:00Z],
        records: [{"session", Ecto.UUID.generate()}, {"end reason", "crashed"}],
        modules: ["Ontic.Runtime.Session"],
        there: "homebox"
      )

    for _tap <- 1..2,
        do: assert(json_response(ask.("operator", %{"failure" => failure}), 200)["outcome"])

    sent = from r in Ontic.Runtime.Inbox.Row, where: like(r.message_id, "diagnose-%")
    assert [_one] = Repo.all(sent)
    brief = failure |> Ontic.Diagnose.from_json() |> Ontic.Diagnose.brief()
    assert brief =~ "What failed: Fix login's turn that ended early"
    assert brief =~ "Error: Claude exited mid-turn"
    assert brief =~ "end reason crashed"

    assert ask.("operator", %{"failure" => "x"}).status == 422
    # Only the Operator takes one.
    assert ask.("triage-pm", %{"failure" => failure}).status == 404
  end

  @tag spec: "ontic.web.threads.req.thread_section"
  test "a linked machine settles and snoozes an agent's own chat, and its stream says so", %{s: s} do
    grant!([:personal, :work])
    url = "/peer/v1/operator/threads/#{s.pm.slug}"
    act = &call("operator-key", :post, "#{url}/act/#{&1}", &2)
    chat = &(act.(&1, &2) |> json_response(200) |> Map.fetch!("chat"))

    stream = open_stream(s.pm.slug)

    assert %{"thread" => %{"chat" => %{"settled_at" => nil, "snoozed_until" => nil}}} =
             await_sse("page", s.pm.slug)

    assert %{"settled_at" => "" <> at} = chat.("chat_settle", %{})
    await_sse("thread", at)
    assert %{"settled_at" => nil} = chat.("chat_unsettle", %{})

    until = DateTime.add(DateTime.utc_now(), 2, :hour)

    assert %{"snoozed_until" => "" <> _} =
             chat.("chat_snooze", %{"at" => DateTime.to_iso8601(until)})

    assert %{"snoozed_until" => nil} = chat.("chat_wake", %{})

    # It has no Archive, and a worker or a machine outside its domain settles nothing.
    assert act.("archive", %{}).status == 422
    assert act.("chat_archive", %{}).status == 404

    assert call("work-key", :post, "/peer/v1/operator/threads/chief-of-staff/act/chat_settle").status in [
             403,
             404
           ]

    FleetStreamAdapter.stop(stream)
  end

  @tag spec: "ontic.web.threads.req.thread_acts"
  test "a linked machine stops a turn for a waiting message, and takes one back" do
    grant!([:personal, :work])
    %{agent: agent} = env_pm!()
    id = start!(agent)
    await_event(id, {:session_started, _})
    :ok = Runtime.send_message(id, "busy", "!approval Bash")
    await_event(id, {:approval_requested, _})
    for n <- 1..3, do: :ok = Runtime.send_message(id, "wait-#{n}", "Then #{n}")

    url = "/peer/v1/operator/threads/#{env_slug()}/act/"

    assert %{"message_id" => "wait-3", "text" => "Then 3"} =
             call("operator-key", :post, url <> "take_back", %{"ref" => "r-1"})
             |> json_response(200)

    # Its answer got lost on the way. The same tap again takes no second message back.
    assert %{"message_id" => "wait-3", "text" => "Then 3"} =
             call("operator-key", :post, url <> "take_back", %{"ref" => "r-1"})
             |> json_response(200)

    assert %{"outcome" => "sent"} =
             call("operator-key", :post, url <> "send_now", %{"message_id" => "wait-2"})
             |> json_response(200)

    assert_receive {:session, ^id, {:owner_delivered, "wait-2"}}, 5_000
  end

  @tag spec: "ontic.web.threads.req.linked_commands"
  test "a linked machine saves a decision and a sentence, and takes back only those", %{s: s} do
    grant!([:personal, :work])
    {:ok, thread} = Ontic.Threads.create(s.triage, %{title: "Fix login"}, by: :owner)
    act = &call(&1, :post, "/peer/v1/operator/threads/#{thread.id}/act/#{&2}", &3)
    choice = %{"text" => "Login: Use passkeys", "message_id" => "m-1"}

    assert %{"value" => "Login: Use passkeys", "change" => change} =
             act.("operator-key", "decide", choice) |> json_response(200)

    assert %{actor_id: "owner", reason: "Recorded a project decision"} = Repo.get!(Change, change)

    assert %{"error" => "Decision not saved." <> _} =
             act.("operator-key", "decide", %{choice | "text" => ""}) |> json_response(422)

    said = %{"text" => "trap: The test inbox drops large files.", "message_id" => "m-2"}

    assert %{
             "words" => "Remembered as a trap",
             "value" => "The test inbox drops large files.",
             "change" => kept
           } = act.("operator-key", "remember", said) |> json_response(200)

    assert %{"words" => "Known already as a trap", "change" => nil} =
             act.("operator-key", "remember", said) |> json_response(200)

    # Make decision on a message says it was the menu, even before any turn ran.
    menu = %{"text" => "Port: 4858", "message_id" => "msg-1", "side" => "run", "at" => nil}
    assert %{"value" => "Port: 4858"} = act.("operator-key", "decide", menu) |> json_response(200)

    # A change that saved nothing for this project stays: another project made, and a
    # sentence kept there.
    {:ok, other} = Ontic.Projects.create(:owner, %{name: "Elsewhere", domain: s.triage.domain})

    made =
      Repo.one!(
        from r in "change_rows",
          where: r.table_name == "projects" and r.op == "INSERT",
          where: r.row_id == ^other.id,
          select: type(r.change_id, Ecto.UUID)
      )

    {:ok, %{change_id: elsewhere}} =
      Ontic.Memory.remember(:owner, %{text: "Logs rotate daily.", type: "rule", project: other})

    for stays <- [made, elsewhere, "nonsense"],
        do: assert(act.("operator-key", "undo_saved", %{"change" => stays}).status == 422)

    for saved <- [kept, change],
        do: assert(act.("operator-key", "undo_saved", %{"change" => saved}).status == 200)

    assert act.("work-key", "decide", choice).status == 403

    {:ok, alone} = Ontic.Threads.create_standalone(%{title: "Fix the tunnel"})

    assert call(
             "operator-key",
             :post,
             "/peer/v1/operator/threads/#{alone.id}/act/decide",
             choice
           ).status == 422
  end

  @tag spec: "ontic.web.threads.req.linked_commands"
  test "a side question from a linked machine answers on its stream and ends with Close", %{s: s} do
    grant!([:personal, :work])
    {:ok, thread} = Ontic.Threads.create(s.triage, %{title: "Fix login"}, by: :owner)
    url = "/peer/v1/operator/threads/#{thread.id}"
    stream = open_stream(thread.id)
    assert %{"side" => nil} = await_sse("page", "Fix login")
    # The thread's own page on this machine stays as it is.
    {:ok, here, _html} = live(owner_conn(), "/chat/#{thread.id}")

    assert %{"turns" => [%{"question" => "!reply Four tests."}]} =
             call("operator-key", :post, url <> "/act/side_ask", %{
               "question" => "!reply Four tests."
             })
             |> json_response(200)

    assert %{"status" => "ready", "turns" => [%{"answer" => "Four tests."}]} =
             await_sse("side", ~s("status":"ready"))

    assert call("operator-key", :post, url <> "/act/side_close").status == 200
    assert %{"turns" => []} = await_sse("side", "closed")
    assert has_element?(here, "#thread-title", "Fix login")
    refute has_element?(here, "#side-chat")
    FleetStreamAdapter.stop(stream)
  end

  @tag spec: "ontic.web.threads.req.turn_end_lines"
  test "a linked page hears that the owner stopped the turn, and that a switch ended the session" do
    grant!([:personal, :work])
    %{agent: agent} = env_pm!()
    id = start!(agent)
    await_event(id, {:session_started, _})
    stream = open_stream(env_slug())
    %{"thread" => %{"switch" => switch}} = await_sse("page", env_slug())
    url = "/peer/v1/operator/threads/#{env_slug()}"

    :ok = Runtime.send_message(id, "m-hang", "!hang")
    await_status(id, :running)
    assert call("operator-key", :post, url <> "/stop").status == 200
    assert %{"entries" => entries} = await_sse("entries", "You stopped the turn")
    assert %{"type" => "system"} = Enum.find(entries, &(&1["id"] == "sys-stop-1"))

    %{"value" => value} = Enum.find(switch["models"], &(not &1["current"]))
    assert call("operator-key", :post, url <> "/switch", %{"pick" => value}).status == 200
    assert %{"entries" => entries} = await_sse("entries", "when you switched")
    assert Enum.any?(entries, &(&1["id"] == "sys-end-" <> id))
    FleetStreamAdapter.stop(stream)
  end

  @tag spec: "ontic.web.threads.req.stop_redirects"
  test "a linked page hears of a stopped turn also when the next one is over before it looks" do
    grant!([:personal, :work])
    %{agent: agent} = env_pm!()
    id = start!(agent)
    await_event(id, {:session_started, _})
    stream = open_stream(env_slug())
    await_sse("page", env_slug())
    :ok = Runtime.send_message(id, "m-1", "!approval Bash")
    await_event(id, {:approval_requested, _})
    :ok = Runtime.send_message(id, "m-2", "Also check Jira")

    # The stream is busy while the stopped turn ends and the waiting message is answered. It
    # stops where it waits for news, since in a query it would hold the test's connection.
    assert eventually(fn ->
             :erlang.suspend_process(stream.pid)
             at = Process.info(stream.pid, [:current_function, :message_queue_len])

             match?(
               [current_function: {OnticWeb.Peer.OperatorController, _, _}, message_queue_len: 0],
               at
             ) or
               not :erlang.resume_process(stream.pid)
           end)

    :ok = Runtime.stop_turn(id)
    second = [session_id: id, seq: 2]

    assert eventually(fn ->
             match?(%{ended_at: %DateTime{}}, Ontic.Repo.get_by(Ontic.Sessions.Turn, second))
           end)

    :erlang.resume_process(stream.pid)

    assert %{"entries" => entries} = await_sse("entries", "You stopped the turn")
    assert Enum.any?(entries, &(&1["id"] == "sys-stop-1"))
    FleetStreamAdapter.stop(stream)
  end

  @tag spec: "ontic.web.threads.req.linked_messages"
  test "a linked page hears which entry a sent message became" do
    grant!([:personal, :work])
    %{agent: agent} = env_pm!()
    id = start!(agent)
    await_event(id, {:session_started, _})
    :ok = Runtime.send_message(id, "m-1", "!reply Four tests.")
    await_status(id, :idle)
    act = "/peer/v1/operator/threads/#{env_slug()}/act/message"
    at = DateTime.to_iso8601(DateTime.utc_now())

    # The program names the prompt by an id of its own.
    FakeHarness.put_env(FakeHarness,
      history: [
        %{role: :user, message_id: "u-1", text: "!reply Four tests.", at: at, tools: []},
        %{role: :assistant, message_id: "a-1", text: "Four tests.", at: at, tools: []}
      ]
    )

    assert %{"entry" => "you-s-u-1", "turn" => 1, "session" => ^id} =
             call("operator-key", :post, act, %{"message_id" => "m-1"}) |> json_response(200)

    assert call("operator-key", :post, act, %{"message_id" => "m-none"}).status == 422
  end

  @tag spec: "ontic.web.threads.req.linked_info"
  test "a linked machine gets a fresh session, moves a thread and picks its speed", %{s: s} do
    grant!([:personal, :work])
    %{agent: agent} = env_pm!()
    id = start!(agent)
    await_event(id, {:session_started, _})
    fresh = "/peer/v1/operator/threads/#{env_slug()}/act/fresh"
    assert call("operator-key", :post, fresh) |> json_response(200) == %{"outcome" => "fresh"}
    await_status(id, :ended)
    assert call("operator-key", :post, fresh) |> json_response(200) == %{"outcome" => "idle"}

    {:ok, thread} = Ontic.Threads.create_standalone(%{title: "Fix the tunnel"})
    url = "/peer/v1/operator/threads/#{thread.id}"
    act = &(call("operator-key", :post, "#{url}/act/#{&1}", &2) |> json_response(&3))

    assert %{"projects" => projects, "current" => nil} = act.("projects", %{}, 200)
    assert %{"name" => name} = Enum.find(projects, &(&1["id"] == s.triage.id))
    assert name == s.triage.name
    assert %{"record" => _} = act.("attach_project", %{"id" => s.triage.id}, 200)
    assert Repo.reload!(thread).project_id == s.triage.id
    assert %{"error" => _} = act.("attach_project", %{"id" => Ecto.UUID.generate()}, 422)
    assert %{"record" => _} = act.("attach_project", %{"id" => ""}, 200)
    assert Repo.reload!(thread).project_id == nil

    # A project of a domain that machine may not see is neither listed nor taken.
    grant!([Ontic.Threads.domain(thread)])

    hidden =
      Enum.find(Ontic.Projects.list(as: :owner), &(&1.domain != Ontic.Threads.domain(thread)))

    assert %{"projects" => projects} = act.("projects", %{}, 200)
    refute Enum.any?(projects, &(&1["id"] == hidden.id))
    assert %{"error" => _} = act.("attach_project", %{"id" => hidden.id}, 422)

    # Only a tier the model offers.
    assert call("operator-key", :post, url <> "/switch", %{"tier" => "warp"}).status == 422
    assert call("operator-key", :post, url <> "/switch", %{"tier" => ""}).status == 200
  end

  @tag spec: ["ontic.web.threads.req.daybreak", "ontic.web.threads.req.remote_thread"]
  test "a linked machine sees which models have Daybreak and turns it on for a thread here" do
    grant!([:personal, :work])

    Ontic.HostCatalog.put_for_test(%{profiles: %{codex: ["work"]}})

    :ok =
      Catalog.put_for_test(:codex, "work", [
        %{id: "gpt-6.3-astra"},
        %{id: "gpt-6-sol", daybreak: "daybreakBlue", older?: true}
      ])

    {:ok, thread} =
      Ontic.Threads.create_standalone(
        %{title: "Check the locks", harness: :codex, profile: "work", model: "gpt-6.3-astra"},
        by: :owner
      )

    url = "/peer/v1/operator/threads/#{thread.id}"
    switch = fn -> json_response(call("operator-key", :get, url), 200)["thread"]["switch"] end
    pick = &call("operator-key", :post, url <> "/switch", &1).status

    assert %{"daybreak" => nil, "models" => models, "logins" => logins} = switch.()
    marked = &for(%{"daybreak" => true} = row <- &1, do: row["label"])
    assert marked.(models) == ["GPT-6 Sol"]
    assert marked.(Enum.find(logins, & &1["own"])["models"]) == ["GPT-6 Sol"]
    assert pick.(%{"daybreak" => "on"}) == 422

    assert pick.(%{"pick" => "codex:work:gpt-6-sol"}) == 200
    assert %{"daybreak" => false} = switch.()
    assert pick.(%{"daybreak" => "on"}) == 200
    assert %{"daybreak" => true} = switch.()
    assert Repo.reload!(thread).access_program == "daybreakBlue"

    assert pick.(%{"pick" => "codex:work:gpt-6.3-astra"}) == 200
    assert %{"daybreak" => nil} = switch.()
    assert Repo.reload!(thread).access_program == nil
  end

  @tag spec: ["ontic.helpers.switch", "ontic.web.threads.req.helper_switch"]
  test "a linked machine picks what a helper here runs on, and the page says when it counts", %{
    s: s
  } do
    grant!([:personal, :work])
    Ontic.HostCatalog.put_for_test(%{profiles: %{codex: ["work", "personal"], claude: ["work"]}})

    :ok =
      Catalog.put_for_test(:codex, "work", [
        %{id: "gpt-6.3-astra", efforts: ["high"], tiers: [%{id: "fast", name: "Fast"}]},
        %{id: "gpt-6-sol", efforts: ["high"], daybreak: "daybreakBlue"}
      ])

    ctx = Ontic.ToolsHelpers.ctx(Repo.get!(Ontic.Sessions.Session, start!(s.pm)))

    {:ok, %{session_id: id}} =
      Ontic.Tools.call(ctx, "helpers.ask", %{
        "brief" => "!approval Bash",
        "harness" => "codex",
        "profile" => "work",
        "model" => "gpt-6.3-astra"
      })

    assert eventually(fn -> match?(%{status: :waiting}, Runtime.info(id)) end)
    url = "/peer/v1/operator/threads/#{id}"
    stream = open_stream(id)
    %{"thread" => %{"switch" => switch}} = await_sse("page", id)
    assert %{"tiers" => [], "others" => [], "logins" => [%{"own" => true}]} = switch
    pick = &call("operator-key", :post, url <> "/switch", &1).status

    for refused <- [
          %{"pick" => "claude:work:opus"},
          %{"pick" => "codex:personal:gpt-6-sol"},
          %{"tier" => "fast"},
          %{"daybreak" => "on"}
        ],
        do: assert(pick.(refused) == 422)

    assert pick.(%{"pick" => "codex:work:gpt-6-sol"}) == 200
    assert pick.(%{"daybreak" => "on"}) == 200

    assert %{"model" => "gpt-6.3-astra", "switch" => %{"daybreak" => true}} =
             await_sse("thread", ~s("switching":"GPT-6 Sol · Daybreak"))

    call("operator-key", :post, url <> "/stop")

    assert %{"switching" => nil, "helper_label" => "GPT-6 Sol"} =
             await_sse("thread", ~s("model":"gpt-6-sol"))

    assert %{model: "gpt-6-sol", access_program: "daybreakBlue"} =
             Repo.get!(Ontic.Sessions.Session, id)

    FleetStreamAdapter.stop(stream)
  end

  @tag spec: "ontic.web.threads.req.linked_panels"
  test "a session that does not end for a fresh one is an error, here and over the link" do
    grant!([:personal, :work])
    %{agent: agent} = env_pm!()
    id = start!(agent)
    await_event(id, {:session_started, _})
    conn = OnticWeb.ConnCase.log_in_user(build_conn(), Ontic.AccountsFixtures.owner_fixture())
    {:ok, view, _html} = live(conn, "/chat/#{env_slug()}")

    runtime = Ontic.Env.get(Runtime, [])
    FakeHarness.put_env(Runtime, Keyword.put(runtime, :call_timeout, 100))
    :sys.suspend(Runtime.whereis(id))
    fresh = "/peer/v1/operator/threads/#{env_slug()}/act/fresh"
    assert %{"error" => words} = call("operator-key", :post, fresh) |> json_response(422)
    assert words =~ "The session did not end"
    assert render_hook(view, "rotate_session", %{}) =~ words
    FakeHarness.put_env(Runtime, runtime)
    :sys.resume(Runtime.whereis(id))
  end

  @tag spec: "ontic.web.threads.req.place_button"
  test "the place menu of a linked page moves the thread here, inside the domains it may see" do
    grant!([:personal, :work])
    {:ok, thread} = Ontic.Threads.create_standalone(%{title: "Fix the tunnel"})
    url = "/peer/v1/operator/threads/#{thread.id}"
    act = &(call("operator-key", :post, "#{url}/act/#{&1}", &2) |> json_response(&3))
    domain = Ontic.Threads.domain(thread)
    other = if domain == :work, do: :personal, else: :work
    {:ok, green} = Ontic.Projects.create(:owner, %{name: "Green", domain: domain})
    {:ok, hidden} = Ontic.Projects.create(:owner, %{name: "Hidden", domain: other})

    assert "place" in (call("operator-key", :get, url) |> json_response(200))["thread"]["takes"]

    grant!([domain])
    assert %{"projects" => projects, "project" => nil, "own" => true} = act.("place", %{}, 200)
    assert Enum.any?(projects, &(&1["id"] == green.id))
    refute Enum.any?(projects, &(&1["id"] == hidden.id))
    assert %{"error" => _} = act.("place_go", %{"project" => hidden.id}, 422)

    assert %{"repo" => false, "folders" => []} =
             act.("place_folders", %{"project" => green.id}, 200)

    own = Ontic.Threads.Place.path(thread)
    File.mkdir_p!(own)
    File.write!(Path.join(own, "draft.md"), "x")
    folder = Ontic.TestTmp.dir!("linked-place")

    assert %{"notes" => ["1 file stays behind in the thread's own folder."]} =
             act.("place_left", %{"project" => green.id, "path" => folder}, 200)

    assert %{"error" => "There is no folder at /nowhere/x" <> _} =
             act.("place_go", %{"project" => green.id, "path" => "/nowhere/x"}, 422)

    stream = open_stream(thread.id)
    await_sse("page", thread.id)

    name = Path.basename(folder)

    assert %{"record" => %{"folder" => ^name}} =
             act.("place_go", %{"project" => green.id, "path" => folder}, 200)

    assert Repo.reload!(thread).folder == folder

    assert %{"project" => %{"name" => "Green"}} = await_sse("thread", "Green")
    assert Repo.reload!(thread).project_id == green.id
    FleetStreamAdapter.stop(stream)
  end

  @tag spec: "ontic.web.threads.req.thread_acts"
  test "a turn that hit its limit reads on the linked page, with the logins it may see and Retry" do
    grant!([:personal, :work])
    %{agent: agent} = env_pm!()
    id = start!(agent)
    await_event(id, {:session_started, _})
    stream = open_stream(env_slug())
    await_sse("page", env_slug())
    :ok = Runtime.send_message(id, "m-1", "Plan\n!quota 2026-12-25T14:00:00Z")

    assert %{"reason" => "quota", "retryable" => true, "title" => title} =
             await_sse("ended", "ended-" <> id)

    assert title =~ "hit its quota"
    url = "/peer/v1/operator/threads/#{env_slug()}"

    assert %{"ended" => %{"retryable" => true}} =
             call("operator-key", :get, url) |> json_response(200)

    assert %{"allowed" => [_ | _] = allowed} =
             call("operator-key", :post, url <> "/act/retry_list") |> json_response(200)

    assert Enum.any?(allowed, &(&1["domain"] == "work"))
    grant!([:personal])

    assert %{"allowed" => narrowed} =
             call("operator-key", :post, url <> "/act/retry_list") |> json_response(200)

    assert Enum.all?(narrowed, &(&1["domain"] == "personal"))

    outside = %{"pair" => "claude:work"}
    assert call("operator-key", :post, url <> "/act/retry", outside).status == 422

    [%{"harness" => harness, "profile" => profile} | _] = narrowed
    retry = %{"pair" => "#{harness}:#{profile}", "session_id" => id}

    # Home names the turn its card stands for, and that turn alone runs again.
    earlier = call("operator-key", :post, url <> "/act/retry", %{retry | "session_id" => "s-0"})
    assert json_response(earlier, 422)["error"] =~ "not stuck any more"

    assert %{"on" => _} =
             call("operator-key", :post, url <> "/act/retry", retry) |> json_response(200)

    again = call("operator-key", :post, url <> "/act/retry", retry)
    assert json_response(again, 422)["error"] =~ "not stuck any more"

    assert %{"retryable" => false, "next" => "Started again on" <> _} =
             await_sse("ended", "Started again")

    FleetStreamAdapter.stop(stream)
  end

  @tag spec: "ontic.web.threads.req.remote_thread_api"
  test "a session that answers late is no ended one, and its answer brings the page anew", %{s: s} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    :ok = Runtime.send_message(id, "m-late", "!reply It runs.\n!tool Bash k6 run load.js\n!hang")
    await_event(id, {:tool_started, _})
    runtime = Ontic.Env.get(Runtime, [])
    FakeHarness.put_env(Runtime, Keyword.put(runtime, :call_timeout, 100))
    :sys.suspend(Runtime.whereis(id))

    stream = open_stream("triage-pm")
    page = await_sse("page", "triage-pm")
    assert %{"late" => true, "status" => "running"} = page
    FakeHarness.put_env(Runtime, runtime)
    :sys.resume(Runtime.whereis(id))

    # The reading machine comes back for a fresh page when a stream ends, an older one too.
    refute Jason.encode!(page["entries"]) =~ "It runs."
    assert %Plug.Conn{status: 200, state: :chunked} = Task.await(stream)
    stream = open_stream("triage-pm")
    page = await_sse("page", "It runs.")
    assert %{"late" => false, "status" => "running"} = page
    FleetStreamAdapter.stop(stream)
  end

  @tag spec: "ontic.web.threads.req.remote_thread_api"
  test "a session that starts under an open stream and answers late says so there", %{s: s} do
    stream = open_stream("triage-pm")
    assert %{"late" => false} = await_sse("page", "triage-pm")
    runtime = Ontic.Env.get(Runtime, [])
    # No answer comes in no time.
    FakeHarness.put_env(Runtime, Keyword.put(runtime, :call_timeout, 0))
    id = start!(s.pm)
    assert %{"session_id" => ^id} = await_sse("status", ~s("late":true))
    FakeHarness.put_env(Runtime, runtime)
    assert %Plug.Conn{status: 200, state: :chunked} = Task.await(stream)
  end

  @tag spec: "ontic.web.threads.req.remote_thread_api"
  test "the stream follows a message queued behind a switched turn to the next session" do
    %{agent: agent} = env_pm!()
    id = start!(agent)
    await_event(id, {:session_started, _})
    :ok = Runtime.send_message(id, "busy", "!approval Bash")
    await_event(id, {:approval_requested, _})
    stream = open_stream(env_slug())
    %{"thread" => %{"switch" => switch}} = await_sse("page", env_slug())
    url = "/peer/v1/operator/threads/#{env_slug()}"
    body = %{"text" => "!reply From the next session", "message_id" => "behind"}
    call("operator-key", :post, url <> "/send", body)
    assert %{"entries" => [%{"queued" => true}]} = await_sse("entries", "you-behind")

    %{"value" => value} = Enum.find(switch["models"], &(not &1["current"]))
    call("operator-key", :post, url <> "/switch", %{"pick" => value})
    call("operator-key", :post, url <> "/stop")
    assert %{"entries" => entries} = await_sse("entries", "you-behind")
    [_harness, _profile, model] = String.split(value, ":", parts: 3)

    # The divider comes first, as the next read of the page has it.
    assert [%{"id" => "switch-" <> next, "type" => "switch", "model" => ^model} = divider | sent] =
             entries

    assert %{"harness" => "claude", "at" => "" <> _} = divider
    assert Map.has_key?(divider, "effort") and Map.has_key?(divider, "service_tier")
    assert next != id
    assert Enum.any?(sent, &(&1["id"] == "you-behind" and &1["queued"] == false))
    page = call("operator-key", :get, url) |> json_response(200)
    assert [^divider] = for(%{"type" => "switch"} = entry <- page["entries"], do: entry)

    # Later messages stream in from the new session as well.
    body = %{"text" => "!reply And one more", "message_id" => "later"}
    call("operator-key", :post, url <> "/send", body)
    assert await_sse("entries", "msg-")
    assert Runtime.lookup({:chat, agent.id}) != id

    FleetStreamAdapter.stop(stream)
  end

  @tag spec: "ontic.web.threads.req.turn_provenance"
  test "the stream sends its page again when another model answered the turn that ended" do
    %{agent: agent} = env_pm!()
    id = start!(agent)
    await_event(id, {:session_started, _})

    for n <- 1..2 do
      :ok = Runtime.send_message(id, "m-#{n}", "!reply Tide #{n}")
      assert eventually(fn -> match?(%{status: :idle, turn_seq: ^n}, Runtime.info(id)) end)
    end

    stream = open_stream(env_slug())
    await_sse("page", env_slug())

    for {model, n} <- [{"claude-opus-5-5", 1}, {"claude-sonnet-5-6", 2}] do
      Ontic.Sessions.Turn
      |> Ontic.Repo.get_by!(session_id: id, seq: n)
      |> Ecto.Changeset.change(usage: %{"model" => model, "model_confirmed" => true})
      |> Ontic.Repo.update!()
    end

    Phoenix.PubSub.broadcast(Ontic.PubSub, Runtime.topic(id), {:session, id, {:status, :idle}})
    # The fake program stores nothing, so a page would take the answers from the reader.
    refute_receive {:fleet_stream, 1, "event: page" <> _}, 500
    FleetStreamAdapter.stop(stream)
  end

  @tag spec: ["ontic.web.threads.req.switch_dividers", "ontic.runtime.session.req.recovery"]
  test "a session that wakes after a restart brings no divider, and a new switch still does" do
    %{agent: agent} = env_pm!()
    url = "/peer/v1/operator/threads/#{env_slug()}"
    say = &call("operator-key", :post, url <> "/send", %{"text" => &1, "message_id" => &2})
    first = start!(agent)
    :ok = Runtime.send_message(first, "first", "!reply Done")
    await_status(first, :idle)

    %{"thread" => %{"switch" => switch}} = call("operator-key", :get, url) |> json_response(200)
    %{"value" => value} = Enum.find(switch["models"], &(not &1["current"]))
    %{"value" => back} = Enum.find(switch["models"], & &1["current"])
    call("operator-key", :post, url <> "/switch", %{"pick" => value})
    assert eventually(fn -> Runtime.lookup({:chat, agent.id}) == nil end)
    say.("!reply On the pick", "second")
    assert eventually(fn -> Runtime.lookup({:chat, agent.id}) end)
    id = Runtime.lookup({:chat, agent.id})
    assert eventually(fn -> match?(%{status: :idle, turn_seq: 1}, Runtime.info(id)) end)

    # A restart leaves an idle session in the record and starts nothing.
    restart = fn ->
      pid = Runtime.whereis(id)
      :ok = DynamicSupervisor.terminate_child(Ontic.Runtime.SessionSupervisor, pid)
      row = Repo.get!(Ontic.Sessions.Session, id)

      stay = fn _row -> flunk("an idle session was started") end
      assert [{^id, :live}] = Ontic.Runtime.Recovery.run([row], stay)
      assert Runtime.lookup({:chat, agent.id}) == nil
    end

    restart.()
    stream = open_stream(env_slug())
    assert %{"session_id" => ^id} = await_sse("page", env_slug())

    # Once after the page was read, and once more on the same stream.
    for {text, mid} <- [{"Awake", "third"}, {"Awake again", "fourth"}] do
      say.("!reply #{text}", mid)
      entries = entries_until(text)
      assert Enum.any?(entries, &(&1["id"] == "you-" <> mid))
      refute Enum.any?(entries, &(&1["type"] == "switch"))

      assert Runtime.lookup({:chat, agent.id}) == id
      assert eventually(fn -> match?(%{status: :idle}, Runtime.info(id)) end)
      if mid == "third", do: restart.()
    end

    call("operator-key", :post, url <> "/switch", %{"pick" => back})
    assert eventually(fn -> Runtime.lookup({:chat, agent.id}) == nil end)
    say.("!reply Back", "fifth")
    assert %{"entries" => [%{"id" => "switch-" <> next} | _]} = await_sse("entries", "switch-")
    assert next not in [first, id]
    FleetStreamAdapter.stop(stream)
  end

  @tag spec: "ontic.web.threads.req.switch_dividers"
  test "a pick no session runs on yet is named until it is picked back or a session starts" do
    %{agent: agent} = env_pm!()
    id = start!(agent)
    url = "/peer/v1/operator/threads/#{env_slug()}"
    :ok = Runtime.send_message(id, "first", "!reply Done")
    await_status(id, :idle)
    read = fn -> call("operator-key", :get, url) |> json_response(200) end
    assert %{"next_switch" => nil, "switch" => switch} = read.()["thread"]
    stream = open_stream(env_slug())
    await_sse("page", env_slug())

    before = Agents.current_version(Agents.get(env_slug()))
    back = "#{before.harness}:#{before.profile}:#{before.model}"
    %{"value" => value} = Enum.find(switch["models"], &(not &1["current"]))
    [_harness, _profile, model] = String.split(value, ":", parts: 3)

    call("operator-key", :post, url <> "/switch", %{"pick" => value})
    assert %{"next_switch" => %{"model" => ^model}} = await_sse("thread", ~s("next_switch":{))
    eventually(fn -> assert Runtime.lookup({:chat, agent.id}) == nil end)
    assert %{"thread" => %{"next_switch" => next}, "status" => "ended"} = read.()
    assert %{"harness" => "claude", "model" => ^model, "effort" => _, "service_tier" => _} = next

    call("operator-key", :post, url <> "/switch", %{"pick" => back})
    assert %{"next_switch" => nil} = await_sse("thread", ~s("next_switch":null))
    assert read.()["thread"]["next_switch"] == nil

    call("operator-key", :post, url <> "/switch", %{"pick" => value})
    body = %{"text" => "!reply On the pick", "message_id" => "second"}
    call("operator-key", :post, url <> "/send", body)
    assert %{"entries" => [%{"type" => "switch"} | _]} = await_sse("entries", "switch-")
    assert await_sse("entries", "you-second")
    page = read.()
    assert page["thread"]["next_switch"] == nil
    ids = ids(page)
    at = Enum.find_index(ids, &String.starts_with?(&1, "switch-"))
    assert at < Enum.find_index(ids, &(&1 == "you-second"))
    FleetStreamAdapter.stop(stream)
  end

  defp grant!(domains) do
    Ontic.TestEnv.put(Ontic.Instances.Config, name: "receiver")
    path = Ontic.Instances.peers_path()

    File.write!(
      path,
      Jason.encode!([%{name: "homebox", ssh_target: "me@homebox", allowed_domains: domains}])
    )

    File.chmod!(path, 0o600)
  end

  @tag spec: "ontic.web.threads.req.remote_thread_usage"
  test "the stream carries the numbers of the thread's login after its page", %{s: s} do
    grant!([:work, :personal])
    %{harness: harness, profile: profile} = Agents.current_version(s.pm)
    file = Path.join(Ontic.TestTmp.dir!("agent-usage"), "out.json")
    row = %{"tool" => harness, "profile" => profile, "window" => "7d", "used_percent" => 33}
    File.write!(file, Jason.encode!([row]))
    bin = Path.expand("../../support/bin/agent-usage", __DIR__)
    Ontic.TestEnv.put(Ontic.Usage, bin: bin, env: [{"FAKE_AGENT_USAGE_OUT", file}])

    stream = open_stream("triage-pm")
    json = await_sse("usage", profile)
    FleetStreamAdapter.stop(stream)

    runs = %{harness: harness, profile: profile}

    assert [%{machine: "annex", windows: [%{used: 33}]}] =
             RemoteUsage.profiles(json, runs, "annex", :all)

    assert RemoteUsage.profiles(json, %{runs | profile: "else"}, "annex", :all) == []
  end

  @tag spec: "ontic.web.threads.req.remote_thread_api"
  test "the actual domain must match both the key and caller focus", %{s: s} do
    url = "/peer/v1/operator/threads"
    count = Repo.aggregate(Ontic.Threads.Thread, :count)
    grant!([:work, :personal])

    %{"choices" => [%{"domain" => domain} | _]} =
      call("operator-key", :get, url) |> json_response(200)

    other = if domain == "work", do: "personal", else: "work"
    assert call("operator-key", :post, url, %{"domains" => other}).status == 403
    grant!([other])
    assert call("operator-key", :post, url).status == 403
    grant!([if(s.triage.domain == :work, do: :personal, else: :work)])
    assert call("operator-key", :post, url, %{"project" => "triage"}).status == 403
    assert Repo.aggregate(Ontic.Threads.Thread, :count) == count
  end

  describe "who starts a thread over this route" do
    setup %{s: s} do
      grant!([:work, :personal])
      {:ok, lead} = Ontic.Threads.create(s.triage, %{title: "Lead"}, by: :owner)
      {:ok, _} = Ontic.Projects.update(:owner, s.triage, %{lead_thread_id: lead.id})
      %{lead: lead}
    end

    defp create!(params) do
      call("operator-key", :post, "/peer/v1/operator/threads", params)
      |> json_response(200)
      |> Map.fetch!("slug")
      |> Ontic.Threads.get()
    end

    defp row(thread, key_focus) do
      OnticWeb.Peer.ReadController.build_snapshot(DateTime.utc_now(), :all, key_focus)["agents"]
      |> Enum.find(&(&1["slug"] == thread.id))
    end

    defp said!(thread) do
      {:ok, thread} = Ontic.Threads.update(thread, %{title: "Said"}, by: :owner)
      thread
    end

    # Their New page on another machine calls this route as a program does.
    @tag spec: "ontic.runtime.session.req.thread_starter"
    test "a call that names no starter is the owner's own thread, never under the lead", c do
      for params <- [%{}, %{"starter" => " "}, %{"parent_thread_id" => c.lead.id}] do
        thread = params |> Map.put("project", "triage") |> create!() |> said!()

        assert {thread.started_by, thread.parent_thread_id, thread.starter_name} ==
                 {:owner, nil, nil}

        assert thread.owner_last_wrote_at != nil
        json = row(thread, :all)
        assert json["started_by"] == :owner
        assert json["owner_last_wrote_at"] == thread.owner_last_wrote_at
        refute Map.has_key?(json, "parent_thread_slug")
      end
    end

    @tag spec: "ontic.runtime.session.req.thread_starter"
    test "a call that names one starts an agent's thread, under its parent or the lead", c do
      named = %{"project" => "triage", "starter" => "Nightly bot"}
      orphan = named |> create!() |> said!()
      assert {orphan.started_by, orphan.starter_name} == {:agent, "Nightly bot"}
      assert orphan.parent_thread_id == nil and orphan.owner_last_wrote_at == nil
      assert row(orphan, :all)["parent_thread_slug"] == c.lead.id
      refute Map.has_key?(row(orphan, :all), "parent_started")

      child = named |> Map.put("parent_thread_id", orphan.id) |> create!() |> said!()
      assert child.parent_thread_id == orphan.id
      assert row(child, :all)["parent_thread_slug"] == orphan.id
      assert row(child, :all)["parent_started"] == true

      {:ok, garden} = Ontic.Projects.create(:owner, %{name: "Garden", domain: :personal})
      {:ok, _} = Ontic.Projects.Lead.ensure(:owner, garden)
      garden = Ontic.Projects.get(garden.id, as: :owner)
      {:ok, hidden} = Ontic.Threads.create(garden, %{title: "Roses"}, by: :owner)
      ask = Map.merge(named, %{"parent_thread_id" => hidden.id, "domains" => "work"})
      assert create!(ask).parent_thread_id == nil

      assert create!(%{named | "starter" => "x"} |> Map.put("parent_thread_id", "no")).parent_thread_id ==
               nil

      assert call("operator-key", :post, "/peer/v1/operator/threads", %{"starter" => 1}).status ==
               422
    end

    @tag spec: "ontic.access.req.peer_read_api"
    test "a thread names its helpers that work or wait, only those the link may see", c do
      asker = session!(c.s.pm, %{thread_id: c.lead.id, status: :idle, domain: :work})

      helper = fn title, attrs ->
        attrs = Map.merge(%{kind: :helper, parent_session_id: asker.id, title: title}, attrs)
        session!(Agents.get("helper"), attrs)
      end

      reads = helper.("Read the ledger", %{status: :running, domain: :work})
      hidden = helper.("Read the diary", %{status: :running, domain: :personal})
      helper.("Read the past", %{status: :ended, end_reason: :finished, domain: :work})

      assert Enum.map(row(c.lead, :all)["helpers"], & &1["id"]) == [reads.id, hidden.id]
      assert [%{"title" => "Read the ledger"} = named] = row(c.lead, :work)["helpers"]
      assert named["id"] == reads.id and named["presence"] in [:working, "working"]
      assert Enum.sort(Map.keys(named)) == ~w(council harness id label presence runs title)
    end

    @tag spec: "ontic.runtime.session.req.thread_tree"
    test "a machine learns nothing of a thread in a domain it may not see", c do
      {:ok, garden} = Ontic.Projects.create(:owner, %{name: "Garden", domain: :personal})
      {:ok, _} = Ontic.Projects.Lead.ensure(:owner, garden)
      garden = Ontic.Projects.get(garden.id, as: :owner)
      from_work = Ontic.Threads.Starter.agent("Secret plan", "thread:" <> c.lead.id)
      {:ok, rose} = Ontic.Threads.create(garden, %{title: "Roses"}, by: :owner, bind: from_work)
      {:ok, done} = Ontic.Threads.create(garden, %{title: "Tulips"}, by: :owner, bind: from_work)
      {:ok, _} = Ontic.Threads.settle(done)

      assert %{"parent_thread_slug" => slug, "starter_name" => "Secret plan"} = row(rose, :all)
      assert slug == c.lead.id
      parts = [0, 0, 0, 0, 0, 0, 0, 1]

      assert %{"completed_24h" => 1, "completed_3h" => ^parts, "completed_7d" => 1} =
               row(c.lead, :all)

      hidden = row(rose, :personal)
      for key <- ~w(parent_thread_slug starter_name opener), do: refute(Map.has_key?(hidden, key))

      for key <- ~w(completed_24h completed_3h),
          do: refute(Map.has_key?(row(c.lead, :work), key))

      # Without its parent's row it stands under a lead they may see. The name stays hidden.
      {:ok, _} = Ontic.Threads.settle(c.lead)
      shown = row(rose, :personal)
      assert shown["parent_thread_slug"] == Ontic.Projects.Lead.lead(garden).slug
      refute Map.has_key?(shown, "starter_name")
    end

    @tag spec: "ontic.access.req.peer_read_api"
    test "a reply is unread for the owner only where they started the thread or wrote in it", c do
      agents = Ontic.Threads.Starter.agent("Nightly bot", nil)
      make = &Ontic.Threads.create(c.s.triage, %{title: "Said"}, by: :owner, bind: &1)
      {:ok, mine} = make.(%{})
      {:ok, theirs} = make.(agents)

      [_, session] =
        for t <- [mine, theirs], do: Ontic.ToolsHelpers.session!(c.s.pm, %{thread_id: t.id})

      Repo.update_all(Ontic.Sessions.Turn, set: [ended_at: DateTime.utc_now()])
      assert row(mine, :all)["unread_reply"]
      refute row(theirs, :all)["unread_reply"]

      {:ok, _} = Ontic.Runtime.Inbox.put(session.id, %{message_id: "o", by: :owner, text: "Hi"})
      assert row(theirs, :all)["unread_reply"]

      for {stop, field} <- [{"turn_error", "failed"}, {"no_text", "no_answer"}, {"end_turn", nil}] do
        Repo.update_all(Ontic.Sessions.Turn, set: [stop_reason: stop])
        said = Map.take(row(mine, :all), ["failed", "no_answer"])
        assert said == if(field, do: %{field => true}, else: %{})
      end
    end

    @tag spec: ["ontic.access.req.peer_read_api", "ontic.web.shell.req.unread_dot"]
    test "a program's send into the owner's thread leaves no unread reply, their own does" do
      %{project: project} = env_pm!()
      {:ok, mine} = Ontic.Threads.create(project, %{title: "Mine"}, by: :owner)

      say = fn mid, extra ->
        body = Map.merge(%{"text" => "!reply Yes", "message_id" => mid}, extra)
        call("operator-key", :post, "/peer/v1/operator/threads/#{mine.id}/send", body)
      end

      ended = fn n ->
        turns =
          from t in Ontic.Sessions.Turn,
            join: s in Ontic.Sessions.Session,
            on: s.id == t.session_id and s.thread_id == ^mine.id,
            where: not is_nil(t.ended_at)

        Repo.aggregate(turns, :count) == n
      end

      assert say.("bot", %{"starter" => "Nightly bot"}).status == 200
      assert eventually(fn -> ended.(1) end)
      refute row(mine, :all)["unread_reply"]

      assert say.("owner", %{}).status == 200
      assert eventually(fn -> ended.(2) end)

      # The fake agent can answer before the send stamps their visit.
      asked = Repo.get_by!(Ontic.Runtime.Inbox.Row, message_id: "owner").inserted_at
      Repo.update_all(Ontic.Sessions.Session, set: [last_visit_at: asked])
      assert row(mine, :all)["unread_reply"]

      # The next send of a program takes nothing away.
      assert say.("bot-2", %{"starter" => "Nightly bot"}).status == 200
      assert eventually(fn -> ended.(3) end)
      assert row(mine, :all)["unread_reply"]
    end

    @tag spec: "ontic.web.threads.req.remote_thread_api"
    test "the owner's visit and words from another machine count here, a program's do not", c do
      %{agent: agent} = env_pm!()
      url = "/peer/v1/operator/threads/#{env_slug()}/send"
      id = start!(agent)
      visit = fn -> Repo.get!(Ontic.Sessions.Session, id).last_visit_at end

      say =
        &call(
          "operator-key",
          :post,
          url,
          Map.merge(%{"text" => "!reply Yes", "message_id" => &1}, &2)
        )

      assert say.("one", %{"starter" => "Nightly bot"}).status == 200
      await_status(id, :idle)
      assert visit.() == nil

      assert %{attachments: %{"starter" => "Nightly bot"}} =
               Repo.get_by!(Ontic.Runtime.Inbox.Row, session_id: id, message_id: "one")

      stream = open_stream(env_slug())
      await_sse("page", env_slug())
      assert eventually(visit)
      opened = visit.()
      assert say.("two", %{}).status == 200
      await_sse("status", "idle")
      assert eventually(fn -> visit.() != opened end)
      FleetStreamAdapter.stop(stream)
      assert c.lead
    end
  end

  # A window in the background follows the thread too, and an agent's turn ends there.
  @tag spec: "ontic.web.threads.req.remote_thread_api"
  test "a stream whose page says the visits itself marks nothing read, and gives it the time" do
    grant!([:personal, :work])
    %{agent: agent} = env_pm!()
    id = start!(agent)
    visit = fn -> Repo.get!(Ontic.Sessions.Session, id).last_visit_at end
    stream = open_stream(env_slug(), fn -> false end, "limit=50&visits=page")
    assert %{"at" => _} = await_sse("page", env_slug())

    path = "/peer/v1/operator/threads/#{env_slug()}"
    body = %{"text" => "!reply Yes", "message_id" => "one", "starter" => "Nightly bot"}
    assert call("operator-key", :post, path <> "/send", body).status == 200
    assert %{"at" => at} = await_sse("status", "idle")
    assert visit.() == nil

    assert call("operator-key", :post, path <> "/act/read", %{"at" => at}).status == 200
    assert DateTime.to_iso8601(visit.()) == at
    FleetStreamAdapter.stop(stream)
  end

  # Pin, unpin and Mark unread from another machine's sidebar.
  defp row_act(slug, act, body \\ %{}),
    do: call("operator-key", :post, "/peer/v1/operator/rows/#{slug}/#{act}", body)

  @tag spec: ["ontic.web.shell.req.linked_rows", "ontic.web.shell.req.thread_pins"]
  test "a worker is pinned from another machine, and its pin stands in the snapshot once it ended" do
    ref = "bw-pin#{System.unique_integer([:positive])}"
    session = Ontic.WorkersHelpers.worker_session!(ref, %{domain: :work})

    Ontic.WorkersHelpers.insert_worker!(%{
      ticket_ref: ref,
      title: "Nightly import",
      repo: "/tmp/x",
      domain: :work,
      status: :started,
      session_id: session.id
    })

    grant!([:personal, :work])

    row = fn ->
      snapshot = OnticWeb.Peer.ReadController.build_snapshot()
      Enum.find(snapshot["agents"], &(&1["slug"] == ref))
    end

    refute row.()["pinned"]
    assert json_response(row_act(ref, "pin"), 200)

    session
    |> Ecto.Changeset.change(
      status: :ended,
      end_reason: :finished,
      ended_at: DateTime.utc_now()
    )
    |> Repo.update!()

    assert %{"pinned" => true, "pinned_at" => at, "open" => true, "key" => "worker:" <> ^ref} =
             row.()

    # The peer that reads it lists it, with its time.
    peer = %{
      name: "here",
      enabled: true,
      status: :online,
      last_seen_at: at,
      snapshot: read_back()
    }

    assert %{pinned: true, pinned_at: ^at, open: true, ref: ^ref, pins?: true} = item(peer, ref)
    # One that a full snapshot left without its worker is still a worker's row.
    cut = put_in(peer, [:snapshot, "workers"], [])
    assert %{pinned: true, open: true, ref: ^ref} = item(cut, ref)
    # An older Ontic says no time and pins no worker.
    older = update_in(peer.snapshot, &Map.delete(&1, "protocol_version"))

    assert %{pins?: false} = item(older, ref)

    assert json_response(row_act(ref, "unpin"), 200)
    refute row.()

    assert json_response(row_act(ref, "pin", %{"at" => DateTime.to_iso8601(at)}), 200)
    assert row.()["pinned_at"] == at
    assert json_response(row_act(ref, "unread"), 404)
    grant!([:personal])
    assert json_response(row_act(ref, "unpin"), 403)
  end

  defp read_back,
    do: OnticWeb.Peer.ReadController.build_snapshot() |> Jason.encode!() |> Jason.decode!()

  defp item(peer, slug), do: Enum.find(Ontic.Fleet.Remote.agents([peer]), &(&1.slug == slug))

  @tag spec: "ontic.web.shell.req.linked_rows"
  test "a pin and an unread mark from another machine stand here and in the snapshot" do
    {:ok, thread} = Ontic.Threads.create_standalone(%{title: "Fix the tunnel"})
    session = %{thread_id: thread.id, kind: :chat}
    Ontic.ToolsHelpers.session!(Agents.get(thread.agent_id), session)
    grant!([:personal, :work])

    row = fn ->
      snapshot = OnticWeb.Peer.ReadController.build_snapshot()
      Enum.find(snapshot["agents"], &(&1["slug"] == thread.id))
    end

    assert json_response(row_act(thread.id, "pin"), 200)
    assert %{"pinned" => true} = pinned = row.()
    refute pinned["unread_reply"]
    assert json_response(row_act(thread.id, "unpin"), 200)
    refute row.()["pinned"]
    assert json_response(row_act(thread.id, "unread"), 200)
    assert %{"unread_reply" => true} = row.()

    # An agent's own chat takes them too.
    assert json_response(row_act("triage-pm", "pin"), 200)
    assert Agents.get("triage-pm").pinned_at
    assert json_response(row_act("triage-pm", "unpin"), 200)
    refute Agents.get("triage-pm").pinned_at
  end

  @tag spec: "ontic.web.shell.req.linked_rows"
  test "a row act on another domain's thread, an unknown one or a missing one is refused" do
    {:ok, thread} = Ontic.Threads.create_standalone(%{title: "Fix the tunnel"})
    grant!([:personal, :work])
    assert %{"error" => _} = json_response(row_act("nobody", "pin"), 404)
    assert json_response(row_act(thread.id, "fly"), 404) == %{}

    grant!([:work])
    assert row_act(thread.id, "pin").status == 403
    refute Repo.reload!(thread).pinned_at
  end

  @tag spec: "ontic.web.shell.req.linked_put_away"
  test "what is put away here goes to another machine by its domains, a page at a time" do
    alias OnticWeb.Peer.ReadController
    grant!([:personal, :work])
    {:ok, tunnel} = Ontic.Threads.create_standalone(%{title: "Fix the tunnel"})
    {:ok, cable} = Ontic.Threads.create_standalone(%{title: "Order the cable"})
    {:ok, _} = Ontic.Threads.settle(tunnel)
    {:ok, _} = Ontic.Threads.snooze(cable, DateTime.add(DateTime.utc_now(), 1, :hour))
    ask = fn query -> call("operator-key", :get, "/peer/v1/operator/rows" <> query) end

    assert %{"put_away" => %{"settled" => 1, "snoozed" => 1}} = ReadController.build_snapshot()
    assert %{"rows" => rows, "counts" => counts} = json_response(ask.(""), 200)
    assert counts == %{"settled" => 1, "snoozed" => 1}

    assert Map.new(rows, &{&1["name"], &1["tuck"]}) ==
             %{"Fix the tunnel" => "settled", "Order the cable" => "snoozed"}

    assert %{"rows" => [_one], "counts" => ^counts} = json_response(ask.("?count=1"), 200)

    # One project's alone, and the answer names it.
    slug = "larch-#{System.unique_integer([:positive])}"
    {:ok, larch} = Ontic.Projects.create(:owner, %{name: slug, slug: slug, domain: :work})
    {:ok, _lead} = Ontic.Projects.Lead.ensure(:owner, larch)
    larch = Ontic.Projects.get_by_slug(slug, as: :owner)
    {:ok, done} = Ontic.Threads.create(larch, %{title: "Fell the tree"})
    {:ok, _} = Ontic.Threads.settle(done)

    answer = json_response(ask.("?count=50&project=#{slug}&domain=work"), 200)
    assert %{"project" => ^slug, "rows" => [%{"name" => "Fell the tree"}]} = answer
    assert answer["counts"] == %{"settled" => 1, "snoozed" => 0}
    assert %{"rows" => []} = json_response(ask.("?project=#{slug}&domain=personal"), 200)
    refute Map.has_key?(json_response(ask.(""), 200), "project")

    # It says when it lists no more: at its limit of 500, with more put away.
    fields = Map.take(Ontic.Repo.reload!(done), Ontic.Threads.Thread.__schema__(:fields))
    rows = for _n <- 1..501, do: %{fields | id: Ecto.UUID.generate()}

    assert {501, _} = Ontic.Repo.insert_all(Ontic.Threads.Thread, rows)
    query = "?project=#{slug}&domain=work&count="
    assert %{"rows" => rows, "cut" => true} = json_response(ask.(query <> "550"), 200)
    assert length(rows) == 500
    assert %{"cut" => false, "counts" => counts} = json_response(ask.(query <> "50"), 200)
    assert counts["settled"] == 502
  end

  @tag spec: "ontic.web.shell.req.linked_put_away"
  test "a work-only link counts and lists no personal thread that is put away" do
    grant!([:work])
    later = DateTime.add(DateTime.utc_now(), 1, :hour)

    # The project's domain counts, not the login's, which is the same for all four.
    for domain <- [:work, :personal] do
      attrs = %{name: "#{domain} things", slug: "#{domain}-things", domain: domain}
      {:ok, project} = Ontic.Projects.create(:owner, attrs)
      {:ok, _lead} = Ontic.Projects.Lead.ensure(:owner, project)
      project = Ontic.Projects.get_by_slug(project.slug, as: :owner)
      attrs = %{harness: "claude", profile: "work"}
      {:ok, done} = Ontic.Threads.create(project, Map.put(attrs, :title, "#{domain} settled"))
      {:ok, later_on} = Ontic.Threads.create(project, Map.put(attrs, :title, "#{domain} snoozed"))
      {:ok, _} = Ontic.Threads.settle(done)
      {:ok, _} = Ontic.Threads.snooze(later_on, later)
    end

    # One of Ontic's own agents has no domain, so its chat is not shared either.
    {:ok, _} = Agents.settle(Agents.get("chief-of-staff"))
    one_each = %{"settled" => 1, "snoozed" => 1}
    answer = "operator-key" |> call(:get, "/peer/v1/operator/rows") |> json_response(200)
    assert answer["counts"] == one_each
    assert Enum.sort(Enum.map(answer["rows"], & &1["name"])) == ["work settled", "work snoozed"]

    # The snapshot's counts are the same, also when the machine asks for the other domain.
    for {query, counts} <- [
          {"", one_each},
          {"?domains=personal", %{"settled" => 0, "snoozed" => 0}}
        ] do
      snapshot = "operator-key" |> call(:get, "/peer/v1/snapshot" <> query) |> json_response(200)
      assert snapshot["put_away"] == counts
    end

    unplaced = OnticWeb.Peer.ReadController.build_snapshot(DateTime.utc_now(), :all, :none)
    assert unplaced["put_away"] == %{"settled" => 0, "snoozed" => 0}
  end
end
