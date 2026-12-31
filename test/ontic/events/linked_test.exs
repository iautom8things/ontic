defmodule Ontic.Events.LinkedTest do
  # Events for a place on another machine (ontic.events.linked). Both ends run here, over the
  # stream that annex's peer process reads from the real agent endpoint. In the one database the
  # source of the machine with the login has no machine, and the other end's names annex.
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :tools
  @endpoint OnticWeb.Endpoint

  import Ecto.Query, only: [from: 2]
  import Ontic.EventsStub, only: [event: 1, event: 2, install!: 1]
  import Ontic.RuntimeCase, only: [eventually: 1]
  import Ontic.ToolsHelpers
  import OnticWeb.ConnCase, only: [register_and_log_in_owner: 1]
  import Phoenix.ConnTest, only: [get: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{Events, FleetStreamAdapter, FleetStub, Instances, Threads, Watches}
  alias Ontic.Events.{Linked, Match, Outgoing, Source, Wish}
  alias Ontic.Fleet.{Line, Peer, Store}
  alias Ontic.Jobs.EventPoll
  alias Ontic.Threads.Away

  @wish %{"provider" => "harbor", "machine" => "annex"}

  setup do
    FleetStub.use_stub!()
    seeded = seed!()
    put_env(Ontic.Instances.Config, name: "homebox")
    Ontic.TestEnv.put(Watches, ready: true)
    entry!(%{})
    says([])
    {:ok, session: session!(seeded.pm), pm: seeded.pm}
  end

  defp entry!(fields) do
    entry = %{"name" => "annex", "ssh_target" => "me@annex", "allowed_domains" => ["work"]}
    File.mkdir_p!(Path.dirname(Instances.peers_path()))
    File.write!(Instances.peers_path(), Jason.encode!([Map.merge(entry, fields)]))
    File.chmod!(Instances.peers_path(), 0o600)
  end

  defp connect! do
    FleetStub.peer!("annex")

    Req.Test.stub(Ontic.Req, fn conn ->
      conn = Plug.Conn.put_req_header(conn, "x-ontic-peer", "annex")

      if conn.request_path == "/peer/v1/events" do
        {owner, gen} = conn.private.req_private.ontic_fleet
        endpoint(FleetStreamAdapter.wrap(conn, owner, gen))
      else
        endpoint(conn)
      end
    end)

    pid = start_supervised!({Peer, name: "annex", callers: [self()]})
    assert eventually(fn -> Line.open?("annex") end)
    pid
  end

  # A request of annex under one of its keys.
  defp call(key, method, path, params) do
    %{Phoenix.ConnTest.build_conn() | host: "127.0.0.1"}
    |> Plug.Conn.put_req_header("x-ontic-peer", "annex")
    |> Plug.Conn.put_req_header("authorization", "Bearer " <> key)
    |> Phoenix.ConnTest.dispatch(OnticWeb.AgentEndpoint, method, "/peer/v1" <> path, params)
  end

  defp endpoint(conn), do: OnticWeb.AgentEndpoint.call(conn, OnticWeb.AgentEndpoint.init([]))

  defp says(events),
    do: install!(fn _wanted, _cursor -> {:ok, %{events: events, cursor: %{}, more?: false}} end)

  defp here, do: Repo.get_by!(Source, machine: "", workspace: "northstar")
  defp there, do: Repo.get_by!(Source, machine: "annex")
  defp keys(rows), do: rows |> Enum.map(& &1.event["key"]) |> Enum.sort()
  defp waiting, do: Repo.all(from o in Outgoing, order_by: o.id)

  defp heard(subscription) do
    Repo.all(
      from m in Match,
        join: r in assoc(m, :record),
        where: m.subscription_id == ^subscription.id,
        order_by: r.key,
        select: r.key
    )
  end

  defp active!(session, filter \\ %{}) do
    assert {:ok, subscription} = Events.subscribe(session, Map.put(@wish, "filter", filter))
    assert :ok = Events.read(there().id)
    assert :ok = Events.read(here().id)
    assert :ok = Events.read(there().id)
    assert %{status: :active} = subscription = Repo.reload!(subscription)
    subscription
  end

  # What the other machine asks for, as it goes over the link.
  defp question(subscription, have \\ []) do
    %{
      "provider" => "harbor",
      "workspace" => "northstar",
      "login" => "robin",
      "wishes" => [
        %{
          "id" => subscription.wish_id,
          "filter" => Map.take(subscription.filter, ~w(kinds resources)),
          "text" => Map.has_key?(subscription.filter, "text_any")
        }
      ],
      "have" => have
    }
  end

  @tag spec: "ontic.events.linked"
  test "an event read there wakes the place here once, and nothing from before counts", ctx do
    connect!()
    says([event("old")])
    subscription = active!(ctx.session)
    assert heard(subscription) == []

    says([event("new"), event("old")])
    assert :ok = Events.read(here().id)
    assert keys(waiting()) == ["new"]

    assert :ok = Events.read(there().id)
    assert heard(subscription) == ["new"]
    assert [_one] = all_enqueued(worker: Ontic.Jobs.EventWake)

    # The next question says what is here, so it goes there.
    assert :ok = Events.read(there().id)
    assert waiting() == []
    assert heard(subscription) == ["new"]
  end

  @tag spec: "ontic.events.linked"
  test "an event in several places reaches a wish for any of them", ctx do
    connect!()
    subscription = active!(ctx.session, %{"resources" => ["filter:101"]})
    both = ["HARB", "filter:101"]
    says([event("in", resource: "HARB", places: both), event("out", resource: "HARB")])
    assert :ok = Events.read(here().id)
    assert :ok = Events.read(there().id)
    assert heard(subscription) == ["in"]
  end

  @tag spec: "ontic.events.linked"
  test "an answer that is lost, or came and was not noted, brings the event once", ctx do
    connect!()
    subscription = active!(ctx.session)
    says([event("one"), event("two")])
    Events.read(here().id)

    assert {:ok, %{"events" => [_, _] = rows}} =
             Linked.tell("annex", :work, question(subscription))

    assert {:ok, %{"events" => again}} = Linked.tell("annex", :work, question(subscription))
    assert Enum.sort(again) == Enum.sort(rows)
    assert :ok = Events.read(there().id)
    assert heard(subscription) == ["one", "two"]

    # As after a stop before the other machine heard that they are here.
    Repo.update_all(from(s in Source, where: s.id == ^there().id), set: [cursor: %{}])
    assert length(waiting()) == 2
    assert :ok = Events.read(there().id)
    assert heard(subscription) == ["one", "two"]
    assert :ok = Events.read(there().id)
    assert waiting() == []
  end

  @tag spec: "ontic.events.linked"
  test "a machine that slept gets all that happened, page after page", ctx do
    peer = connect!()
    subscription = active!(ctx.session)
    stop_supervised!({Peer, "annex"})
    refute Process.alive?(peer)
    assert eventually(fn -> not Line.open?("annex") end)

    says(for n <- 10..54, do: event("e#{n}"))
    Events.read(here().id)
    assert {:error, "annex is away. What happens there waits for it."} = Events.read(there().id)
    assert there().error =~ "annex is away"

    connect!()
    assert :ok = Events.read(there().id)
    assert length(heard(subscription)) == 45
    assert there().error == nil
    # One message, not one for each.
    assert [_one] = all_enqueued(worker: Ontic.Jobs.EventWake)
  end

  @tag spec: "ontic.events.linked"
  test "words, people and threads of the filter stay with the place", ctx do
    connect!()

    subscription =
      active!(ctx.session, %{
        "kinds" => ["message.created"],
        "subjects" => ["thread-1"],
        "actors" => ["Sam"],
        "text_any" => ["rollback"]
      })

    assert [wish] = Repo.all(Wish)
    assert wish.filter == %{"kinds" => ["message.created"]}
    assert %{machine: "annex", text: true} = wish
    refute wish.wish == subscription.id

    says([
      event("a", text: "Rollback now"),
      event("b", text: "All is well"),
      event("c", text: "rollback", actor: "Kim"),
      event("d", text: "rollback", subject: "thread-2"),
      event("e", text: "rollback", kind: "message.edited")
    ])

    Events.read(here().id)
    assert keys(waiting()) == ["a", "b", "c", "d"]
    Events.read(there().id)
    assert heard(subscription) == ["a"]
  end

  @tag spec: "ontic.events.linked"
  test "the text of an outside author goes along only when the place looks for words", ctx do
    connect!()
    subscription = active!(ctx.session)
    says([event("out", text: "from a visitor"), event("in", text: "from Sam", outside?: false)])
    Events.read(here().id)

    texts = fn text? ->
      question = put_in(question(subscription), ["wishes", Access.at(0), "text"], text?)
      {:ok, %{"events" => rows}} = Linked.tell("annex", :work, question)
      Map.new(rows, &{&1["key"], &1["text"]})
    end

    assert texts.(false) == %{"in" => "from Sam", "out" => nil}
    Repo.update_all(Wish, set: [text: true])
    assert texts.(true) == %{"in" => "from Sam", "out" => "from a visitor"}
  end

  @tag spec: "ontic.events.linked"
  test "the switch for outside text counts over the link, also for a wish that is known", ctx do
    connect!()
    subscription = active!(ctx.session)
    assert [%{text: false}] = Repo.all(Wish)

    :ok = Events.tell_outside_text(there().id, true)
    says([event("out", text: "from a visitor")])
    Events.read(here().id)
    Events.read(there().id)
    assert [%{text: true}] = Repo.all(Wish)
    assert heard(subscription) == ["out"]

    assert Repo.get_by!(Ontic.Events.Record, source_id: there().id, key: "out").text ==
             "from a visitor"

    :ok = Events.tell_outside_text(there().id, false)
    Events.read(there().id)
    assert [%{text: false}] = Repo.all(Wish)
  end

  @tag spec: "ontic.events.along"
  test "a wish that goes on from one heard there needs no silent start", ctx do
    connect!()
    subscription = active!(ctx.session)
    # The machine that the thread left asks under its own name.
    Repo.update_all(Wish, set: [machine: "studio"])

    assert {:ok, %{"ready" => [ready]}} = Linked.tell("annex", :work, question(subscription))
    assert ready == subscription.wish_id

    unknown = question(%{subscription | wish_id: Ecto.UUID.generate()})
    assert {:ok, %{"ready" => []}} = Linked.tell("annex", :work, unknown)
  end

  @tag spec: "ontic.events.along"
  test "one whose thread moved away asks once more before it ends", ctx do
    connect!()
    {:ok, project} = Ontic.Projects.create(:owner, %{name: "Release", domain: :work})
    {:ok, thread} = Threads.create(project, %{title: "Release"}, by: :owner)
    subscription = active!(session!(ctx.pm, %{thread_id: thread.id}))

    says([event("last")])
    :ok = Events.read(here().id)
    assert keys(waiting()) == ["last"]

    move = Ontic.Jobs.ThreadAway.id()
    {:ok, thread} = Away.leave(thread, %{move: move, instance: "studio", project: nil})
    {:ok, _pack} = Away.pack(thread, move)
    {:ok, _gone} = Away.gone(Threads.get(thread.id), move, move)
    assert %{status: :active} = Repo.reload!(subscription)

    Repo.delete_all(Oban.Job)
    assert :ok = perform_job(EventPoll, %{source_id: there().id})
    assert heard(subscription) == ["last"]
    assert %{status: :ended, end_reason: "moved_away"} = Repo.reload!(subscription)
    assert [%{status: :waiting}] = Repo.all(Ontic.Events.Delivery)

    # The new one goes on from this wish, so the other machine is told a minute later.
    source_id = there().id

    assert [%{state: "scheduled"}] =
             all_enqueued(worker: EventPoll, args: %{source_id: source_id})

    assert [_still_there] = Repo.all(Wish)
    assert :ok = perform_job(EventPoll, %{source_id: source_id})
    assert Repo.all(Wish) == []
  end

  @tag spec: "ontic.events.slack_direct"
  test "direct messages come over a link for the owner alone, while that login includes them",
       ctx do
    connect!()
    target = {:agent, ctx.session.agent_id}
    wish = Map.put(@wish, "filter", %{"resources" => ["@direct"]})
    assert {:error, "Include DMs is off" <> _} = Events.subscribe(target, :owner, wish)

    :ok = Events.include_direct(here().id, true)
    assert {:error, "An agent cannot" <> _} = Events.subscribe(ctx.session, wish)
    assert {:ok, subscription} = Events.subscribe(target, :owner, wish)
    Events.read(there().id)
    Events.read(here().id)
    Events.read(there().id)
    assert %{status: :active} = Repo.reload!(subscription)

    says([event("dm", resource: "D0SAM", direct?: true), event("not", resource: "D0SAM")])
    Events.read(here().id)
    assert keys(waiting()) == ["dm"]
    Events.read(there().id)
    assert heard(subscription) == ["dm"]

    says([event("late", resource: "D0SAM", direct?: true)])
    Events.read(here().id)
    assert "late" in keys(waiting())
    :ok = Events.include_direct(here().id, false)
    assert waiting() == []
    assert Repo.all(Wish) == []
    Events.read(there().id)
    assert %{status: :starting} = Repo.reload!(subscription)
    assert there().error =~ "Include DMs is off"
    assert heard(subscription) == ["dm"]
  end

  @tag spec: "ontic.web.shell.req.subscribe_sheet"
  test "the drawer on the page offers a login of a linked machine for an agent here", ctx do
    connect!()
    %{conn: conn} = register_and_log_in_owner(%{conn: Phoenix.ConnTest.build_conn()})
    {:ok, view, _html} = live(conn, "/watches")
    render_async(view)
    view |> element("#watches-subscribe") |> render_click()
    source = "annex/harbor/northstar/robin"
    view |> element("#subscribe-form") |> render_change(%{subscribe: %{source_id: source}})
    render_async(view)
    assert has_element?(view, "#subscribe-resources", "deploy-log")
    view |> element("#subscribe-agent-" <> ctx.pm.slug) |> render_click()
    assert has_element?(view, "#subscribe-headline", "wakes #{ctx.pm.name}, Work")

    params = %{source_id: source, more_resources: "release-ops"}
    view |> element("#subscribe-form") |> render_submit(%{subscribe: params})
    render_async(view)
    assert has_element?(view, "#watches-toast", "Subscribed #{ctx.pm.name} to release-ops")
    assert [%{source: %{machine: "annex", login: "robin on annex"}}] = Events.list()
  end

  @tag spec: ["ontic.web.shell.req.subscribe_sheet", "ontic.web.shell.req.linked_logins"]
  test "the drawer subscribes an agent of a linked machine to a login of that machine", ctx do
    connect!()
    assert eventually(fn -> match?(%{status: :online, snapshot: %{}}, Store.get("annex")) end)
    %{conn: conn} = register_and_log_in_owner(%{conn: Phoenix.ConnTest.build_conn()})
    {:ok, view, _html} = live(conn, "/watches")
    render_async(view)
    view |> element("#watches-subscribe") |> render_click()
    source = "annex/harbor/northstar/robin"
    view |> element("#subscribe-form") |> render_change(%{subscribe: %{source_id: source}})
    render_async(view)
    view |> element("#subscribe-agent-annex-" <> ctx.pm.slug) |> render_click()
    params = %{source_id: source, resources: ["deploy-log"]}
    view |> element("#subscribe-form") |> render_submit(%{subscribe: params})
    render_async(view)
    assert has_element?(view, "#watches-toast", "Subscribed #{ctx.pm.name}, on annex.")

    # The machine with the login has the agent too, so nothing of it goes over the link.
    assert [%{source: %{machine: ""}, target_id: id, filter: filter}] = Events.list()
    assert id == ctx.pm.id and filter == %{"resources" => ["deploy-log"]}
  end

  @tag spec: "ontic.events.crossing"
  test "work reaches a personal place over a link that serves both domains alone", ctx do
    connect!()
    {:ok, thread} = Ontic.Threads.create(env_project!(), %{title: "Garden"}, by: :owner)
    target = {:thread, thread.id}
    wish = Map.merge(@wish, %{"workspace" => "northstar", "crossing" => true})
    session = session!(ctx.pm, %{thread_id: thread.id})

    # This link is for work alone.
    assert {:error, "work reaches a personal place only" <> _} =
             Events.subscribe(target, :owner, wish)

    entry!(%{"allowed_domains" => ["work", "personal"]})
    assert {:error, "An agent cannot point" <> _} = Events.subscribe(session, wish)
    assert {:ok, subscription} = Events.subscribe(target, :owner, wish)
    for source <- [there(), here(), there()], do: Events.read(source.id)
    says([event("a")])
    Events.read(here().id)
    Events.read(there().id)
    assert heard(subscription) == ["a"]

    # The machine with the login looks at its own link too, and at this wish alone.
    entry!(%{})
    crossing = put_in(question(subscription), ["wishes", Access.at(0), "crossing"], true)
    other = %{"id" => Ecto.UUID.generate(), "filter" => %{}}
    asked = Map.update!(crossing, "wishes", &[other | &1])
    assert {:ok, %{"error" => "The link from" <> _}} = Linked.tell("annex", :work, asked)
    assert [%{wish: wish}] = Repo.all(Wish)
    assert wish == other["id"]

    Events.read(there().id)
    assert %{status: :ended, end_reason: "crossing_closed"} = Repo.reload!(subscription)
  end

  @tag spec: "ontic.events.linked"
  test "a subscription that was paused or ended gets nothing that waited", ctx do
    connect!()
    subscription = active!(ctx.session)
    target = {:agent, ctx.session.agent_id}
    says([event("waits")])
    Events.read(here().id)
    assert keys(waiting()) == ["waits"]

    assert {:ok, _paused} = Events.pause(target, subscription.id)
    assert {:ok, resumed} = Events.resume(target, subscription.id)
    refute resumed.wish_id == subscription.wish_id
    Events.read(there().id)
    assert waiting() == []
    assert %{status: :starting} = Repo.reload!(subscription)

    Events.read(here().id)
    Events.read(there().id)
    assert %{status: :active} = Repo.reload!(subscription)
    assert heard(subscription) == []

    # The last one that ends tells the other machine to stop.
    assert {:ok, _ended} = Events.unsubscribe(target, subscription.id)
    assert :ok = perform_job(EventPoll, %{source_id: there().id})
    assert Repo.all(Wish) == []
    refute Events.wanted?(here().id)
    assert perform_job(EventPoll, %{source_id: here().id}) == :ok
    refute_enqueued(worker: EventPoll, args: %{source_id: here().id})
  end

  @tag spec: "ontic.events.linked"
  test "a login turned off there says so here, and on again it starts silent", ctx do
    connect!()
    subscription = active!(ctx.session)
    :ok = Events.disconnect(here().id)
    assert {:error, "That login is not connected on " <> _} = Events.read(there().id)
    assert there().error =~ "not connected on homebox"

    says([event("meanwhile")])
    Events.read(there().id)
    assert %{status: :starting} = Repo.reload!(subscription)
    Events.read(here().id)
    Events.read(there().id)
    assert %{status: :active} = Repo.reload!(subscription)
    assert heard(subscription) == []

    # Between its last answer and the new start something can be lost, and the source says so.
    assert {since, until} = Events.gap(there())
    assert DateTime.after?(until, since)
    assert Events.gap(here()) == nil
    old = DateTime.add(until, -8, :day)
    assert Events.gap(%{there() | gap_since: old, gap_until: old}) == nil
  end

  @tag spec: "ontic.events.echoes"
  test "own posts are counted for the place here, unless its filter looks for more", ctx do
    connect!()
    all = active!(ctx.session)
    says([event("mine", echo?: true), event("two", echo?: true), event("news")])
    :ok = Events.read(here().id)
    :ok = Events.read(here().id)
    :ok = Events.read(there().id)
    assert heard(all) == ["news"]
    assert Repo.reload!(all).echoes == 2

    {:ok, %{id: id}} =
      Events.update({:agent, ctx.pm.id}, :owner, all.id, %{filter: %{"text_any" => ["slow"]}})

    for source <- [there(), here(), there()], do: Events.read(source.id)
    says([event("three", echo?: true)])
    for source <- [here(), there()], do: Events.read(source.id)
    assert Repo.get!(Ontic.Events.Subscription, id).echoes == 0
  end

  @tag spec: "ontic.events.linked"
  test "each event goes only to the wishes that were past their start", ctx do
    connect!()
    first = active!(ctx.session)
    says([event("one")])

    {:ok, second} =
      Events.subscribe(ctx.session, Map.put(@wish, "filter", %{"resources" => ["release-ops"]}))

    # The second is known there only after this, and its first read brings the event.
    Events.read(there().id)
    Events.read(here().id)
    Events.read(there().id)
    assert heard(first) == ["one"]
    assert heard(second) == []
    assert %{status: :active} = Repo.reload!(second)
  end

  @tag spec: "ontic.events.linked"
  test "nothing crosses to the other domain, and the link counts on both sides", ctx do
    connect!()
    assert {:error, "The link to annex is not for personal."} = Linked.logins("annex", :personal)

    subscription = active!(ctx.session)
    says([event("work")])
    Events.read(here().id)

    question = question(subscription)

    assert {:error, "That login is not connected" <> _} =
             Linked.tell("annex", :personal, question)

    assert %{"logins" => logins} = Linked.tell_logins(:personal)
    assert Enum.map(logins, & &1["workspace"]) == ["club", "home"]

    # The owner takes work off the link while the event waits.
    entry!(%{"allowed_domains" => ["personal"]})
    assert {:error, "The link to annex is not for work."} = Events.read(there().id)

    assert {422, _why} =
             Line.answer("annex", %{
               "kind" => "events-read",
               "domain" => "work",
               "params" => question
             })

    assert heard(subscription) == []
  end

  @tag spec: "ontic.events.linked"
  test "an older Ontic there is named in words, and so is a name that is wrong", ctx do
    test = self()

    start_supervised!(
      {Task,
       fn ->
         Process.put(:"$callers", [test])
         Line.open("annex", ["threads"])
         send(test, :streaming)
         receive do: (:close -> :ok)
       end},
      restart: :temporary
    )

    assert_receive :streaming

    assert {:error, "annex runs an Ontic that cannot tell other machines of events yet." <> _} =
             Events.subscribe(ctx.session, @wish)

    assert {:error, "This machine has no peer named nowhere." <> _} =
             Events.subscribe(ctx.session, %{@wish | "machine" => "nowhere"})
  end

  @tag spec: "ontic.events.linked"
  test "a machine that did not ask for two weeks loses what waited for it", ctx do
    connect!()
    active!(ctx.session)
    says([event("one")])
    Events.read(here().id)
    assert [_row] = waiting()

    old = DateTime.add(DateTime.utc_now(), -15, :day)
    Repo.update_all(Wish, set: [asked_at: old])
    Events.read(here().id)
    assert Repo.all(Wish) == [] and waiting() == []
    refute Events.wanted?(here().id)
  end

  @tag spec: "ontic.events.linked"
  test "an agent finds the login of the other machine and names it", ctx do
    connect!()
    context = Ontic.Tools.Context.for_session(ctx.session)
    assert {:ok, %{available: available}} = Ontic.Tools.call(context, "events.list", %{})

    assert %{machine: "annex", workspace: "northstar"} = Enum.find(available, & &1[:machine])

    assert {:ok, %{subscription: %{machine: "annex", login: "robin", status: :starting}}} =
             Ontic.Tools.call(
               context,
               "events.subscribe",
               Map.put(@wish, "kinds", "message.created")
             )
  end

  @tag spec: ["ontic.events.linked", "ontic.access.req.peer_agent_acts"]
  test "the routes ask for the right to ask, and start nothing" do
    FleetStub.write_key!("annex", "work-key", :agent_work)

    call = fn method, path, params -> call("work-key", method, "/agent" <> path, params) end

    entry!(%{"may_start_here" => false})

    assert %{"logins" => [%{"workspace" => "northstar"}]} =
             Phoenix.ConnTest.json_response(call.(:get, "/events", %{}), 200)

    login = %{"provider" => "harbor", "workspace" => "northstar", "login" => "robin"}
    check = Map.put(login, "filter", %{"kinds" => ["message.created"]})

    assert %{"filter" => %{}} =
             Phoenix.ConnTest.json_response(call.(:post, "/events/check", check), 200)

    # Words are no part of what goes over the link.
    words = Map.put(login, "filter", %{"text_any" => ["x"]})
    assert Phoenix.ConnTest.json_response(call.(:post, "/events/check", words), 422)

    read = Map.merge(login, %{"wishes" => [], "have" => []})

    assert %{"events" => []} =
             Phoenix.ConnTest.json_response(call.(:post, "/events/read", read), 200)

    entry!(%{"may_ask_here" => false})
    assert Phoenix.ConnTest.json_response(call.(:post, "/events/read", read), 422)
  end

  @tag spec: ["ontic.events.home", "ontic.access.req.peer_agent_acts"]
  test "over the routes a key reaches its own domain alone, whatever the question names" do
    entry!(%{"allowed_domains" => ["work", "personal"]})
    FleetStub.write_key!("annex", "work-key", :agent_work)
    FleetStub.write_key!("annex", "personal-key", :agent_personal)
    Repo.update_all(from(s in Source, where: s.machine == ""), set: [home: "annex", given: true])

    ask = fn key, workspace ->
      params = %{
        "provider" => "harbor",
        "workspace" => workspace,
        "login" => "robin",
        "domain" => "personal",
        "principal" => "U-robin",
        "wanted" => [%{}],
        "cursor" => %{}
      }

      call(key, :post, "/agent/events/page", params)
    end

    not_here = %{"error" => "That login is not connected on homebox."}
    assert %{"events" => []} = Phoenix.ConnTest.json_response(ask.("work-key", "northstar"), 200)
    assert Phoenix.ConnTest.json_response(ask.("work-key", "home"), 422) == not_here
    assert %{"events" => []} = Phoenix.ConnTest.json_response(ask.("personal-key", "home"), 200)
    assert Phoenix.ConnTest.json_response(ask.("personal-key", "northstar"), 422) == not_here

    # An offer lands in the domain of the key too.
    offer = %{
      "provider" => "harbor",
      "workspace" => "tidewater",
      "login" => "sam",
      "principal" => "U-sam",
      "cursor" => %{},
      "domain" => "personal"
    }

    assert %{"login" => "sam"} =
             Phoenix.ConnTest.json_response(
               call("work-key", :post, "/agent/events/offer", offer),
               200
             )

    assert %{domain: :work, reader: "annex"} = Repo.get_by!(Source, workspace: "tidewater")

    entry!(%{"may_ask_here" => false})
    assert Phoenix.ConnTest.json_response(ask.("work-key", "northstar"), 422)

    assert Phoenix.ConnTest.json_response(
             call("work-key", :post, "/agent/events/offer", offer),
             422
           )
  end

  @tag spec: "ontic.events.states"
  test "a project that another machine watches is refused on the routes, whatever name is sent" do
    Ontic.TestEnv.put(Events, providers: %{"sentry" => Ontic.Events.Sentry})
    Ontic.SentryStub.put!(issues: [])
    [account] = Ontic.Events.Sentry.accounts(:work)
    {:ok, source} = Events.connect("sentry", account, :work)
    FleetStub.write_key!("annex", "work-key", :agent_work)

    held_by = fn machine ->
      places = %{"1" => %{"machine" => machine, "home_gen" => 1}}
      Repo.update_all(from(s in Source, where: s.id == ^source.id), set: [places: places])
    end

    filter = %{"kinds" => ["issue.state"], "resources" => ["1/production"]}
    login = %{"provider" => "sentry", "workspace" => account.workspace, "login" => account.login}
    check = Map.merge(login, %{"filter" => filter, "home_gen" => 1, "machine" => "ridge"})
    check = Map.merge(check, %{"peer" => "ridge", "peer_name" => "ridge", "name" => "ridge"})
    wish = %{"id" => Ecto.UUID.generate(), "filter" => filter, "home_gen" => 1, "wish_gen" => 1}
    read = Map.merge(check, %{"wishes" => [wish], "have" => []})
    ask = &Phoenix.ConnTest.json_response(call("work-key", :post, &1, &2), &3)

    held_by.("ridge")
    refused = "ridge watches that project already."
    assert ask.("/agent/events/check", check, 422) == %{"error" => refused}
    assert %{"error" => ^refused, "events" => []} = ask.("/agent/events/read", read, 200)
    assert Repo.all(Wish) == []

    held_by.("annex")
    assert %{"filter" => ^filter} = ask.("/agent/events/check", check, 200)
    assert %{"error" => nil} = ask.("/agent/events/read", read, 200)
    assert [%{machine: "annex"}] = Repo.all(Wish)
  end

  @tag spec: "ontic.events.linked"
  test "the owner there subscribes an agent here, of a domain the link serves alone", ctx do
    connect!()

    wish = %{
      "provider" => "harbor",
      "workspace" => "northstar",
      "login" => "robin",
      "filter" => %{"text_any" => ["rollback"]}
    }

    call = &call("key-for-annex", :post, "/operator/threads/#{&1}/events", wish)

    agent = Ontic.Agents.get(ctx.session.agent_id)
    assert %{"status" => "starting"} = Phoenix.ConnTest.json_response(call.(agent.slug), 200)
    assert [subscription] = Events.of({:agent, agent.id})
    assert %{created_by_session_id: nil, source: %{machine: "annex"}} = subscription

    entry!(%{"allowed_domains" => ["personal"]})

    assert Phoenix.ConnTest.json_response(call.(agent.slug), 403)
    assert [_the_one] = Events.of({:agent, agent.id})
  end

  @tag spec: ["ontic.events.linked", "ontic.access.req.one_domain_link"]
  test "a caller that names a wrong domain gets nothing by it", ctx do
    entry!(%{"allowed_domains" => ["work", "personal"]})
    login = %{"provider" => "harbor", "workspace" => "northstar", "login" => "robin"}
    read = Map.merge(login, %{"wishes" => [%{"id" => Ecto.UUID.generate(), "filter" => %{}}]})

    # The link serves both, and still the login is of work alone.
    ask = &Line.answer("annex", %{"kind" => &1, "domain" => "personal", "params" => &2})
    assert {422, _why} = ask.("events-read", read)
    assert {422, _why} = ask.("events-check", Map.put(login, "filter", %{}))
    assert Repo.all(Wish) == []

    # On the routes the key says the domain, whatever the body claims.
    FleetStub.write_key!("annex", "personal-key", :agent_personal)
    FleetStub.peer!("annex")
    agent = Ontic.Agents.get(ctx.session.agent_id)

    call = &call(&1, :post, &2, &3)

    claims = Map.put(read, "domain", "work")

    assert Phoenix.ConnTest.json_response(
             call.("personal-key", "/agent/events/read", claims),
             422
           )

    assert Repo.all(Wish) == []

    # The owner's route takes the domain from the agent here, not from the request.
    connect!()
    wish = Map.merge(login, %{"domain" => "personal", "workspace" => "home"})
    path = "/operator/threads/#{agent.slug}/events"

    assert %{"error" => why} =
             Phoenix.ConnTest.json_response(call.("key-for-annex", path, wish), 422)

    assert why =~ "Name one login of annex: harbor / northstar / robin."
    assert Events.of({:agent, agent.id}) == []
  end

  @tag spec: ["ontic.events.linked", "ontic.events.update"]
  test "a changed filter is a new wish there, and what waited for the old one is not sent", ctx do
    connect!()
    subscription = active!(ctx.session)
    says([event("old")])
    Events.read(here().id)
    target = {:agent, ctx.session.agent_id}
    change = %{filter: %{"kinds" => ["message.edited"], "text_any" => ["rollback"]}}

    assert {:ok, %{status: :starting} = changed} =
             Events.update(target, :owner, subscription.id, change)

    Events.read(there().id)
    assert waiting() == []
    assert [%{wish: wish, filter: %{"kinds" => ["message.edited"]}, text: true}] = Repo.all(Wish)
    assert wish == changed.wish_id
    Events.read(here().id)
    says([event("new", kind: "message.edited", text: "rollback"), event("other")])
    Events.read(here().id)
    Events.read(there().id)
    assert heard(subscription) == ["new"]
  end
end
