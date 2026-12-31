defmodule Ontic.EventsTest do
  # Subscriptions to events of other services (ontic.events), read from a made-up service:
  # the silent start, the filters, each match once, and nothing left when nobody subscribes.
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :tools

  import Ontic.RuntimeCase, only: [eventually: 2]
  import Ontic.EventsStub, only: [event: 1, event: 2, install!: 1]
  import Ontic.ToolsHelpers

  alias Ontic.{Attention, Events}
  alias Ontic.Events.{Delivery, Filter, Match, Record, Source, Subscription}
  alias Ontic.Jobs.{EventPoll, ReliabilitySweep}
  alias Ontic.{Threads, Watches}

  setup :clean_secrets

  setup do
    seeded = seed!()
    Ontic.TestEnv.put(Watches, ready: true)
    {:ok, thread} = Threads.create(seeded.triage, %{title: "Release"}, by: :owner)
    session = session!(seeded.pm, %{thread_id: thread.id})
    says([])
    {:ok, seeded: seeded, thread: thread, session: session, pm: session!(seeded.pm)}
  end

  # Every read answers these events, as an adapter with overlap does.
  defp says(events), do: install!(fn _wanted, _cursor -> page(events) end)
  defp page(events, more? \\ false), do: {:ok, %{events: events, cursor: %{}, more?: more?}}

  defp subscribe!(session, filter \\ %{}) do
    {:ok, subscription} = Events.subscribe(session, %{"provider" => "harbor", "filter" => filter})
    subscription
  end

  # A subscription that has had its silent start.
  defp active!(session, filter \\ %{}) do
    subscription = subscribe!(session, filter)
    :ok = Events.read(subscription.source_id)
    Repo.reload!(subscription)
  end

  defp heard(subscription) do
    Repo.all(
      from m in Match,
        join: r in assoc(m, :record),
        where: m.subscription_id == ^subscription.id,
        order_by: r.key,
        select: r.key
    )
  end

  defp jobs, do: all_enqueued(worker: EventPoll)

  @tag spec: "ontic.events.silent_start"
  test "nothing from before a subscription counts, also not what stood on a later page", ctx do
    first = active!(ctx.session)
    assert first.status == :active

    says([event("a")])
    :ok = Events.read(first.source_id)
    assert heard(first) == ["a"]

    # The second one starts while the source is read for the first.
    second = subscribe!(ctx.pm)
    assert second.source_id == first.source_id
    assert second.status == :starting

    install!(fn _wanted, cursor ->
      if cursor["page"] == 2,
        do: page([event("c")]),
        else: {:ok, %{events: [event("a"), event("b")], cursor: %{"page" => 2}, more?: true}}
    end)

    :ok = Events.read(first.source_id)
    assert heard(first) == ["a", "b", "c"]
    assert heard(second) == []

    says([event("c"), event("d")])
    :ok = Events.read(first.source_id)
    assert heard(second) == ["d"]
  end

  @tag spec: "ontic.events.once"
  test "an event read again matches no second time", ctx do
    subscription = active!(ctx.session)
    says([event("a"), event("a")])
    :ok = Events.read(subscription.source_id)
    :ok = Events.read(subscription.source_id)
    assert heard(subscription) == ["a"]
    assert Repo.aggregate(Record, :count) == 1

    [match] = Repo.all(Match)
    again = Map.take(match, [:subscription_id, :record_id, :inserted_at])
    again = Map.put(again, :id, Ecto.UUID.generate())
    assert {0, _} = Repo.insert_all(Match, [again], on_conflict: :nothing)
  end

  @tag spec: "ontic.events.filter"
  test "every field that is set must hold, and text_any finds a word in any letter case" do
    event = event("a", text: "Die STRASSE nach Ägypten, checkout-api")
    match = &Filter.match?(&1, event)

    assert match.(%{})
    assert match.(%{"kinds" => ["message.created"], "resources" => ["other", "release-ops"]})
    refute match.(%{"kinds" => ["message.created"], "resources" => ["other"]})
    assert match.(%{"text_any" => ["nothing", "ägypten"]})
    refute match.(%{"text_any" => ["checkout.api"]})
    refute Filter.match?(%{"text_any" => ["x"]}, Map.delete(event, :text))

    known = ~w(kinds text_any)
    assert {:ok, %{"kinds" => ["a", "b"]}} = Filter.new(%{"kinds" => ["b", "a", "b"]}, known)
    assert {:error, "This source has no filter" <> _} = Filter.new(%{"regex" => ["a"]}, known)
    assert {:error, _} = Filter.new(%{"kinds" => "a"}, known)
    assert {:error, _} = Filter.new(%{"kinds" => []}, known)
    assert {:error, _} = Filter.new(%{"text_any" => [" "]}, known)
  end

  @tag spec: "ontic.events.records"
  test "an event that nobody wanted keeps its key and time alone", ctx do
    subscription = active!(ctx.session, %{"text_any" => ["checkout"]})
    says([event("a"), event("b", text: "lunch?")])
    :ok = Events.read(subscription.source_id)
    assert heard(subscription) == ["a"]

    assert %{text: "checkout-api is slow", actor: "Sam", subject: "thread-1"} =
             Repo.get_by!(Record, key: "a")

    assert %{
             at: %DateTime{},
             text: nil,
             actor: nil,
             kind: nil,
             resource: nil,
             subject: nil,
             url: nil
           } =
             Repo.get_by!(Record, key: "b")
  end

  @tag spec: "ontic.events.records"
  test "what is kept is screened, then cut, and text that cannot be screened is left out", ctx do
    subscription = active!(ctx.session)
    use_secrets(impl: __MODULE__.Finds)
    long = String.duplicate("x", 1_490) <> " token-12345 " <> String.duplicate("é", 900)
    says([event("a", text: long), event("b", text: "unread"), event("c", actor: "token-12345")])
    :ok = Events.read(subscription.source_id)

    text = Repo.get_by!(Record, key: "a").text
    assert byte_size(text) <= 1_500
    assert String.valid?(text)
    refute text =~ "token"
    assert %{text: nil, actor: "Sam"} = Repo.get_by!(Record, key: "b")
    # The stub puts the key in the link, not the actor, so only the actor goes.
    assert %{actor: nil, url: "https:" <> _, subject: "thread-1"} = Repo.get_by!(Record, key: "c")
  end

  @tag spec: "ontic.events.records"
  test "each name with a secret is left out, also one the cut would halve", ctx do
    subscription = active!(ctx.session)
    use_secrets(impl: __MODULE__.Finds)
    halved = String.duplicate("x", 195) <> "token-12345"
    says([event("a", subject: "token-12345", resource: halved), event("b", actor: "unread")])
    :ok = Events.read(subscription.source_id)

    assert %{subject: nil, resource: nil, actor: "Sam"} = Repo.get_by!(Record, key: "a")
    assert %{actor: nil, subject: "thread-1"} = Repo.get_by!(Record, key: "b")
  end

  defmodule Finds do
    @behaviour Ontic.Secrets
    @impl true
    def screen(text, _opts) do
      case String.split(text, "token-12345", parts: 2) do
        [clean] -> if clean =~ "unread", do: {:error, "no verdict"}, else: :clean
        [before, _rest] -> {:found, [%{kind: "token", start: String.length(before), length: 11}]}
      end
    end
  end

  @tag spec: "ontic.events.one_read"
  test "two reads of one source never run at once, and one that dies leaves no lock", ctx do
    subscription = active!(ctx.session)
    test = self()

    install!(fn _wanted, _cursor ->
      send(test, {:reading, self()})
      receive(do: (:go -> page([event("a")])))
    end)

    {reader, ref} = spawn_reader(subscription.source_id)
    assert_receive {:reading, ^reader}, 2_000
    assert Events.read(subscription.source_id) == :busy
    refute_received {:reading, _second}

    Process.exit(reader, :kill)
    assert_receive {:DOWN, ^ref, :process, ^reader, :killed}, 2_000
    before = Repo.get!(Source, subscription.source_id)

    says([event("a")])
    # The lock goes when its server hears that the reader died.
    assert eventually(fn -> Events.read(subscription.source_id) == :ok end, 2_000)
    assert heard(subscription) == ["a"]
    assert Repo.reload!(before).version == before.version + 1
  end

  defp spawn_reader(id) do
    callers = [self() | Process.get(:"$callers", [])]

    spawn_monitor(fn ->
      Process.put(:"$callers", callers)
      Events.read(id)
    end)
  end

  @tag spec: "ontic.events.one_read"
  test "a read whose cursor was moved meanwhile saves nothing", ctx do
    subscription = active!(ctx.session)
    source = Repo.get!(Source, subscription.source_id)

    install!(fn _wanted, _cursor ->
      Repo.update_all(Source, set: [version: source.version + 5, cursor: %{"at" => "later"}])
      page([event("a")])
    end)

    assert Events.read(source.id) == :busy
    assert Repo.aggregate(Record, :count) == 0
    assert %{cursor: %{"at" => "later"}, error: nil} = Repo.reload!(source)
  end

  @tag spec: ["ontic.events.one_read", "ontic.events.source"]
  test "a read that fails keeps the cursor of the last page and says why", ctx do
    subscription = active!(ctx.session)

    install!(fn _wanted, cursor ->
      if cursor["page"] == 2,
        do: {:error, "Harbor did not answer."},
        else: {:ok, %{events: [event("a")], cursor: %{"page" => 2}, more?: true}}
    end)

    assert Events.read(subscription.source_id) == {:error, "Harbor did not answer."}
    source = Repo.get!(Source, subscription.source_id)
    assert %{cursor: %{"page" => 2}, error: "Harbor did not answer."} = source
    assert heard(subscription) == ["a"]

    says([])
    :ok = Events.read(source.id)
    assert Repo.reload!(source).error == nil
  end

  @tag spec: "ontic.events.failing_login"
  test "a login that fails 10 reads in a row is one row on Home until it works or is put away",
       ctx do
    %{source_id: id} = subscription = active!(ctx.session)

    rows = fn ->
      for %{kind: :failed_login} = row <- Attention.state(fleet: false).rows, do: row
    end

    fail = fn answer, times ->
      install!(fn _wanted, _cursor -> answer end)
      Repo.update_all(Source, set: [wait_until: nil])
      for _ <- 1..times, do: assert({:error, _} = Events.read(id))
    end

    broken = {:error, "Harbor needs a sign-in."}
    fail.(broken, 9)
    # A pause that the service asked for says nothing of the login.
    fail.({:wait, 600, "Too many requests."}, 1)
    assert rows.() == []

    fail.(broken, 1)
    since = Repo.get!(Source, id).failing_since
    assert [%{title: "Ontic cannot read Harbor (robin)", at: ^since} = row] = rows.()
    assert row.data.error == "Harbor needs a sign-in."

    # It goes to no other machine.
    snapshot = OnticWeb.Peer.ReadController.build_snapshot()
    refute inspect(snapshot["waiting"]) =~ "failed_login"

    assert {:ok, _} = Attention.ack(row)
    fail.(broken, 1)
    assert rows.() == []

    # It worked again, so what fails now is news.
    says([])
    assert Events.read(id) == :ok
    assert %{failed_reads: 0, failing_since: nil} = Repo.get!(Source, id)
    fail.(broken, 10)
    assert [_row] = rows.()

    {:ok, _ended} = Events.unsubscribe({:thread, ctx.thread.id}, subscription.id)
    assert rows.() == []
  end

  @tag spec: "ontic.events.source"
  test "the error of a source holds no secret", ctx do
    subscription = active!(ctx.session)
    use_secrets(impl: __MODULE__.Finds)
    install!(fn _wanted, _cursor -> {:error, "Refused token-12345."} end)
    assert {:error, "Refused " <> _ = why} = Events.read(subscription.source_id)
    refute why =~ "token-12345"
    assert Repo.get!(Source, subscription.source_id).error == why
  end

  @tag spec: "ontic.events.source"
  test "a service that asked for time is not asked before it is over", ctx do
    subscription = active!(ctx.session)
    install!(fn _wanted, _cursor -> {:wait, 600, "Too many requests."} end)
    assert Events.read(subscription.source_id) == {:error, "Too many requests."}

    install!(fn _wanted, _cursor -> flunk("asked too early") end)
    assert Events.read(subscription.source_id) == :ok
    assert Repo.get!(Source, subscription.source_id).error == "Too many requests."

    says([event("a")])
    Repo.update_all(Source, set: [wait_until: DateTime.add(DateTime.utc_now(), -1)])
    :ok = Events.read(subscription.source_id)
    assert heard(subscription) == ["a"]
    assert %{error: nil, wait_until: nil} = Repo.get!(Source, subscription.source_id)
  end

  @tag spec: "ontic.events.off"
  test "one job follows a source while somebody subscribes, and none after", ctx do
    assert jobs() == []
    first = subscribe!(ctx.session)
    second = subscribe!(ctx.pm)
    assert [%{args: %{"source_id" => id}}] = jobs()
    assert id == first.source_id

    assert %{success: 1} = Oban.drain_queue(queue: :watches)
    assert Repo.reload!(first).status == :active
    assert [%{state: "scheduled"}] = jobs()

    # A new wish is read at once, not at the next turn of the chain.
    {:ok, _ended} = Events.unsubscribe({:agent, ctx.pm.agent_id}, second.id)
    third = subscribe!(ctx.pm, %{"kinds" => ["message.created"]})
    assert [%{state: "available"}] = jobs()

    {:ok, _ended} = Events.unsubscribe({:agent, ctx.pm.agent_id}, third.id)
    {:ok, ended} = Events.unsubscribe({:thread, ctx.thread.id}, first.id)
    assert %{status: :ended, end_reason: "unsubscribed", ended_at: %DateTime{}} = ended
    assert jobs() == []

    # A job that was already running ends the chain.
    install!(fn _wanted, _cursor -> flunk("nobody wants this") end)
    assert :ok = EventPoll.perform(%Oban.Job{args: %{"source_id" => first.source_id}})
    assert jobs() == []
  end

  @tag spec: "ontic.events.off"
  test "reads that gave up start again with the sweep, and nothing else gets a job", ctx do
    %{source_id: id} = first = active!(ctx.session)
    now = DateTime.utc_now()
    assert [%{id: job}] = jobs()
    assert %{event_sources: []} = ReliabilitySweep.run(now)
    assert [%{id: ^job}] = jobs()

    # One that runs puts the next one on the queue itself.
    set = &Repo.update_all(from(j in Oban.Job, where: j.id == ^job), set: [state: &1])
    set.("executing")
    assert %{event_sources: []} = ReliabilitySweep.run(now)

    set.("discarded")
    assert jobs() == []
    assert %{event_sources: [^id]} = ReliabilitySweep.run(now)
    assert [%{state: "available", args: %{"source_id" => ^id}}] = jobs()
    assert %{event_sources: []} = ReliabilitySweep.run(now)

    {:ok, _ended} = Events.unsubscribe({:thread, ctx.thread.id}, first.id)
    assert %{event_sources: []} = ReliabilitySweep.run(now)
    assert jobs() == []
  end

  @tag spec: "ontic.events.subscribe"
  test "a wish names a source this place may hear, and the same wish is one subscription", ctx do
    subscription = subscribe!(ctx.session, %{"kinds" => ["message.created"]})
    assert %{target_type: :thread, target_id: id} = subscription
    assert id == ctx.thread.id
    assert subscribe!(ctx.session, %{"kinds" => ["message.created"]}).id == subscription.id

    assert %{workspace: "northstar", login: "robin", domain: :work} =
             Repo.get!(Source, subscription.source_id)

    ask = &Events.subscribe(ctx.session, &1)
    assert {:error, "There is no source" <> _} = ask.(%{"provider" => "slack"})
    assert {:error, why} = ask.(%{"provider" => "harbor", "workspace" => "home"})
    assert why =~ "northstar / robin"
    assert {:error, "You have no such" <> _} = Events.unsubscribe({:thread, id}, "nonsense")
    assert {:error, _} = Events.unsubscribe({:agent, ctx.pm.agent_id}, subscription.id)

    Ontic.TestEnv.put(Ontic.Events, [])
    assert ask.(%{"provider" => "harbor"}) == {:error, "This Ontic has no source of events yet."}
  end

  @tag spec: "ontic.events.connect"
  test "a login that is not connected takes no subscription, and one turned off hears nothing",
       ctx do
    subscription = active!(ctx.session)
    paused = active!(ctx.pm)
    {:ok, _} = Events.pause({:agent, ctx.pm.agent_id}, paused.id)
    says([event("a")])
    :ok = Events.read(subscription.source_id)
    assert heard(subscription) == ["a"]

    :ok = Events.disconnect(subscription.source_id)
    assert jobs() == []
    assert heard(subscription) == []
    assert %{status: :dropped} = Repo.one!(Delivery)
    says_nothing = fn _wanted, _cursor -> flunk("it is not connected") end
    Ontic.TestEnv.put(Ontic.EventsStub, says_nothing)
    :ok = Events.read(subscription.source_id)

    assert {:error, why} = Events.subscribe(ctx.session, %{"provider" => "harbor"})
    assert why =~ "Harbor is not connected to Ontic"
    assert [%{logins: [%{source_id: nil, workspace: "northstar"} | _]}] = Events.services()

    # On again it starts silent, and the one they paused stays paused.
    says([event("a"), event("b")])
    assert [_job] = jobs()
    :ok = Events.read(subscription.source_id)
    assert heard(subscription) == []
    assert %{status: :active} = Repo.reload!(subscription)
    assert %{status: :paused} = Repo.reload!(paused)
    says([event("c")])
    :ok = Events.read(subscription.source_id)
    assert heard(subscription) == ["c"]
  end

  @tag spec: "ontic.events.connect"
  test "a connected login stays on the list while its service does not name it", ctx do
    source = subscribe!(ctx.session).source_id
    personal = [%{workspace: "home", login: "robin"}]

    logins = fn accounts ->
      Ontic.TestEnv.put(:events_stub_accounts, %{work: accounts, personal: personal})
      [%{logins: logins}] = Events.services()
      Enum.filter(logins, &(&1.domain == :work))
    end

    assert [%{workspace: "northstar", source_id: ^source, error: "Sign in."}] =
             logins.([%{workspace: nil, login: "robin", error: "Sign in."}])

    assert [%{workspace: "northstar", source_id: ^source, error: "This login is" <> _}] =
             logins.([])

    assert [%{source_id: ^source, error: "This login is" <> _}, %{workspace: nil, source_id: nil}] =
             logins.([%{workspace: nil, login: "sam", error: "Sign in."}])
  end

  @tag spec: "ontic.events.ends"
  test "one whose thread moved to the other domain is paused with the reason, and can go on",
       ctx do
    subscription = active!(ctx.session)
    other = active!(ctx.pm)
    project = env_project!()

    # It moves while the service is read.
    install!(fn _wanted, _cursor ->
      ctx.thread |> Ecto.Changeset.change(project_id: project.id) |> Repo.update!()
      page([event("a")])
    end)

    :ok = Events.read(subscription.source_id)
    assert heard(subscription) == []
    assert heard(other) == ["a"]
    assert %{status: :paused, end_reason: "domain_changed"} = Repo.reload!(subscription)

    # Back in its domain it goes on once somebody resumes it, silently.
    place = {:thread, ctx.thread.id}
    assert {:error, "It stays paused" <> _} = Events.resume(place, subscription.id)
    assert Repo.reload!(subscription).status == :paused

    ctx.thread
    |> Repo.reload!()
    |> Ecto.Changeset.change(project_id: ctx.thread.project_id)
    |> Repo.update!()

    assert {:ok, %{status: :starting, end_reason: nil}} = Events.resume(place, subscription.id)
  end

  @tag spec: "ontic.events.ends"
  test "an archived thread's subscriptions end with that reason", ctx do
    subscription = active!(ctx.session)
    {:ok, _archived} = Threads.archive(ctx.thread)
    assert %{status: :ended, end_reason: "thread_archived"} = Repo.reload!(subscription)
    assert jobs() == []
    assert Repo.exists?(from s in Subscription, where: s.id == ^subscription.id)
  end

  @tag spec: ["ontic.events.pause", "ontic.events.off"]
  test "a paused subscription hears nothing, and nothing from the pause after it", ctx do
    paused = active!(ctx.session)
    other = active!(ctx.pm)
    place = {:thread, ctx.thread.id}

    # It is paused and resumed while the source is read: that read counts for nobody.
    install!(fn _wanted, _cursor ->
      {:ok, %{status: :paused}} = Events.pause(place, paused.id)
      {:ok, %{status: :starting}} = Events.resume(place, paused.id)
      page([event("a")])
    end)

    assert Events.read(paused.source_id) == :busy
    says([event("a")])
    :ok = Events.read(paused.source_id)
    assert {heard(paused), heard(other)} == {[], ["a"]}

    {:ok, _paused} = Events.pause(place, paused.id)
    says([event("b")])
    :ok = Events.read(paused.source_id)
    assert {heard(paused), heard(other)} == {[], ["a", "b"]}

    # The last one that listens takes the job and the events along, and the paused one stays.
    {:ok, _ended} = Events.unsubscribe({:agent, ctx.pm.agent_id}, other.id)
    assert jobs() == []
    assert Repo.aggregate(Record, :count) == 0
    assert subscribe!(ctx.session).id == paused.id
    assert Repo.reload!(paused).status == :paused

    {:ok, %{status: :starting}} = Events.resume(place, paused.id)
    assert [%{state: "available"}] = jobs()
    :ok = Events.read(paused.source_id)
    says([event("b"), event("c")])
    :ok = Events.read(paused.source_id)
    assert heard(paused) == ["c"]

    {:ok, _ended} = Events.unsubscribe(place, paused.id)
    assert Events.resume(place, paused.id) == {:error, "This subscription has ended."}
    assert Events.pause(place, paused.id) == {:error, "This subscription has ended."}
  end

  @tag spec: "ontic.events.update"
  test "a filter changed in place starts silent, and what waited under the old one is dropped",
       ctx do
    place = {:thread, ctx.thread.id}
    subscription = active!(ctx.session, %{"kinds" => ["message.created"], "actors" => ["Sam"]})
    says([event("old")])
    :ok = Events.read(subscription.source_id)
    assert [%{status: :waiting} = waited] = Repo.all(Events.Delivery)

    change = %{filter: %{"actors" => [], "resources" => ["incidents"]}}
    assert {:ok, changed} = Events.update(place, :owner, subscription.id, change)
    assert %{status: :starting, filter: filter, id: id} = changed
    assert filter == %{"kinds" => ["message.created"], "resources" => ["incidents"]}
    assert id == subscription.id and changed.wish_id != subscription.wish_id
    assert %{status: :dropped, reason: "its filter was changed"} = Repo.reload!(waited)

    says([event("before", resource: "incidents")])
    :ok = Events.read(subscription.source_id)
    says([event("after", resource: "incidents"), event("other")])
    :ok = Events.read(subscription.source_id)
    # What it heard before stays with it.
    assert heard(subscription) == ["after", "old"]
  end

  @tag spec: "ontic.events.update"
  test "a change that cannot be is refused, and one that changes nothing starts nothing", ctx do
    place = {:thread, ctx.thread.id}
    one = active!(ctx.session, %{"actors" => ["Sam"]})
    two = active!(ctx.session, %{"actors" => ["Kim"]})
    update = &Events.update(place, :owner, &1, &2)

    assert {:error, "This source has no filter" <> _} =
             update.(one.id, %{filter: %{"x" => ["y"]}})

    assert {:error, why} = update.(two.id, %{filter: %{"actors" => ["Sam"]}})
    assert why == "Your subscription #{one.id} has this filter already."

    assert {:error, "You have no such" <> _} =
             Events.update({:agent, ctx.pm.agent_id}, :owner, one.id, %{muted_until: nil})

    assert {:ok, %{status: :active}} = update.(one.id, %{filter: %{"actors" => ["Sam"]}})
    {:ok, _paused} = Events.pause(place, two.id)
    assert {:ok, %{status: :paused}} = update.(two.id, %{filter: %{"actors" => ["Ana"]}})
    {:ok, _ended} = Events.unsubscribe(place, one.id)
    assert {:error, "This subscription has ended."} = update.(one.id, %{muted_until: nil})
  end

  @tag spec: "ontic.events.update"
  test "a muted subscription tells nothing, also not later, and goes on without a new start",
       ctx do
    place = {:thread, ctx.thread.id}
    subscription = active!(ctx.session)
    says([event("a")])
    :ok = Events.read(subscription.source_id)

    later = DateTime.add(DateTime.utc_now(), 1, :hour)
    assert {:ok, muted} = Events.update(place, :owner, subscription.id, %{muted_until: later})
    assert Events.muted?(muted) and muted.status == :active
    assert [%{status: :dropped, reason: "muted"}] = Repo.all(Events.Delivery)

    says([event("a"), event("b")])
    :ok = Events.read(subscription.source_id)
    assert {:ok, _loud} = Events.update(place, :owner, subscription.id, %{muted_until: nil})
    says([event("a"), event("b"), event("c")])
    :ok = Events.read(subscription.source_id)
    assert heard(subscription) == ["a", "c"]
  end

  @tag spec: "ontic.events.update"
  test "a subscription ends at its time, once what it heard before is told", ctx do
    place = {:thread, ctx.thread.id}
    subscription = active!(ctx.session)
    later = DateTime.add(DateTime.utc_now(), 1, :hour)
    assert {:ok, _} = Events.update(place, :owner, subscription.id, %{expires_at: later})
    says([event("a")])
    :ok = Events.read(subscription.source_id)
    assert [%{status: :waiting} = waiting] = Repo.all(Events.Delivery)

    Repo.update_all(Subscription, set: [expires_at: DateTime.add(DateTime.utc_now(), -1)])
    says([event("a"), event("b")])
    :ok = Events.read(subscription.source_id)
    assert heard(subscription) == ["a"]
    assert Repo.reload!(subscription).status == :active

    waiting |> Ecto.Changeset.change(status: :woken) |> Repo.update!()
    :ok = Events.read(subscription.source_id)
    assert %{status: :ended, end_reason: "expired"} = Repo.reload!(subscription)
    assert jobs() == []
  end

  # A thread of a personal project, with its session.
  defp personal!(ctx) do
    {:ok, thread} = Threads.create(env_project!(), %{title: "Garden"}, by: :owner)
    assert Events.domain({:thread, thread.id}) == :personal
    {{:thread, thread.id}, session!(ctx.seeded.pm, %{thread_id: thread.id})}
  end

  @work %{"provider" => "harbor", "workspace" => "northstar"}

  @tag spec: "ontic.events.crossing"
  test "work wakes a personal place once the owner, warned, said so, and an agent never does",
       ctx do
    {target, session} = personal!(ctx)
    crossing = Map.put(@work, "crossing", true)

    # The owner without the warning, and an agent with and without it.
    assert {:error, "Name one workspace" <> _} = Events.subscribe(target, :owner, @work)
    assert {:error, _none} = Events.subscribe(session, @work)
    assert {:error, "An agent cannot point" <> _} = Events.subscribe(session, crossing)
    assert Events.list() == []

    assert {:ok, %{crossing: true} = subscription} = Events.subscribe(target, :owner, crossing)
    :ok = Events.read(subscription.source_id)
    says([event("a", text: "from outside"), event("b", text: "from Sam", outside?: false)])
    :ok = Events.read(subscription.source_id)
    assert heard(subscription) == ["a", "b"]

    Repo.update_all(Delivery, set: [due_at: DateTime.add(DateTime.utc_now(), -1)])
    [delivery] = Repo.all(Delivery)
    :ok = Events.Deliveries.deliver(delivery.id)
    assert [%{text: text, by: :peer} = row] = Repo.all(Ontic.Runtime.Inbox.Row)
    assert row.attachments["watch_domain"] == "work"
    assert text =~ "from Sam"
    # The switch for text of outside authors holds here too.
    refute text =~ "from outside"

    # Its agent may silence it, but not widen it.
    {:ok, _muted} = Events.update(target, session.id, subscription.id, %{muted_until: nil})
    wider = %{filter: %{"kinds" => ["message.created"]}}

    assert {:error, "It brings work" <> _} =
             Events.update(target, session.id, subscription.id, wider)

    assert {:ok, _} = Events.update(target, :owner, subscription.id, wider)
  end

  @tag spec: "ontic.events.crossing"
  test "personal never crosses to a work place, and a machine for work alone lets nothing cross",
       ctx do
    home = %{"provider" => "harbor", "workspace" => "home", "crossing" => true}
    target = {:thread, ctx.thread.id}
    assert {:error, "This place is not personal" <> _} = Events.subscribe(target, :owner, home)

    {target, _session} = personal!(ctx)
    crossing = Map.put(@work, "crossing", true)
    {:ok, subscription} = Events.subscribe(target, :owner, crossing)
    :ok = Events.read(subscription.source_id)

    put_env(Ontic.Instances.Config, domains: [:work])

    assert {:error, "work reaches a personal place only" <> _} =
             Events.subscribe(target, :owner, Map.put(crossing, "filter", %{"actors" => ["Sam"]}))

    says([event("a")])
    :ok = Events.read(subscription.source_id)
    assert heard(subscription) == []
    assert %{status: :ended, end_reason: "crossing_closed"} = Repo.reload!(subscription)
  end

  @tag spec: "ontic.events.pause"
  test "one whose thread moved to the other domain in the pause is not resumed there", ctx do
    paused = active!(ctx.session)
    {:ok, _paused} = Events.pause({:thread, ctx.thread.id}, paused.id)
    ctx.thread |> Ecto.Changeset.change(project_id: env_project!().id) |> Repo.update!()

    assert {:error, "It stays paused: this place moved" <> _} =
             Events.resume({:thread, ctx.thread.id}, paused.id)

    assert Repo.reload!(paused).status == :paused
  end

  @tag spec: "ontic.events.subscribe"
  test "the owner subscribes a place, in the domain of that place", ctx do
    place = {:thread, ctx.thread.id}
    {:ok, subscription} = Events.subscribe(place, :owner, %{"provider" => "harbor"})
    assert %{target_type: :thread, created_by_session_id: nil} = subscription
    assert subscribe!(ctx.session).id == subscription.id

    assert {:error, why} =
             Events.subscribe(place, :owner, %{"provider" => "harbor", "workspace" => "home"})

    assert why =~ "northstar"
  end

  @tag spec: "ontic.events.records"
  test "an author is from outside unless the adapter knows better", ctx do
    subscription = active!(ctx.session)
    says([event("a"), event("b", outside?: nil), event("c", outside?: false)])
    :ok = Events.read(subscription.source_id)

    assert for(key <- ~w(a b c), do: Repo.get_by!(Record, key: key).outside) == [
             true,
             true,
             false
           ]
  end

  @tag spec: "ontic.events.records"
  test "events are forgotten after a week, also when nothing new comes", ctx do
    subscription = active!(ctx.session)
    says([event("a")])
    :ok = Events.read(subscription.source_id)
    Repo.update_all(Delivery, set: [status: :woken])
    Repo.update_all(Record, set: [inserted_at: DateTime.add(DateTime.utc_now(), -8, :day)])
    says([])
    :ok = Events.read(subscription.source_id)
    assert Repo.aggregate(Record, :count) == 0
  end

  @tag spec: ["ontic.events.records", "ontic.events.off"]
  test "the events of a source go with its last subscription, also those of a running read",
       ctx do
    first = active!(ctx.session)
    second = active!(ctx.pm)
    says([event("a")])
    :ok = Events.read(first.source_id)

    {:ok, _ended} = Events.unsubscribe({:thread, ctx.thread.id}, first.id)
    assert heard(second) == ["a"]

    install!(fn _wanted, _cursor ->
      {:ok, _ended} = Events.unsubscribe({:agent, ctx.pm.agent_id}, second.id)
      page([event("b")])
    end)

    assert Events.read(first.source_id) == :busy
    assert Repo.aggregate(Record, :count) == 0
  end

  @tag spec: "ontic.events.changed"
  test "a page hears of a start, a match, an error and an end, and nothing of an empty read",
       ctx do
    Phoenix.PubSub.subscribe(Ontic.PubSub, Events.topic())
    %{id: id, source_id: source} = subscribe!(ctx.session)
    assert_received {:events_changed, ^source}
    :ok = Events.read(source)
    assert_received {:events_changed, ^source}

    :ok = Events.read(source)
    refute_received {:events_changed, _source}

    says([event("a"), event("b", at: ~U[2026-12-29 09:05:00.000000Z])])
    :ok = Events.read(source)
    assert_received {:events_changed, ^source}

    midnight = DateTime.add(DateTime.utc_now(), -1, :hour)

    assert %{^id => %{since: 2, last: %DateTime{}, delivery: %Delivery{}}} =
             Events.heard_of([id], midnight)

    assert %{^id => %{since: 0}} =
             Events.heard_of([id], DateTime.add(DateTime.utc_now(), 1, :hour))

    assert ["b", "a"] = for(%{match: m, turn: nil} <- Events.matches(id), do: m.record.key)

    install!(fn _wanted, _cursor -> {:error, "The sign-in has expired."} end)
    {:error, _why} = Events.read(source)
    assert_received {:events_changed, ^source}
    {:error, _why} = Events.read(source)
    refute_received {:events_changed, _source}

    other = subscribe!(ctx.pm)
    {:ok, _ended} = Events.unsubscribe({:thread, ctx.thread.id}, id)
    assert_received {:events_changed, ^source}
    assert [%{id: open}, %{id: ^id, status: :ended}] = Events.list()
    assert open == other.id
    assert Events.open_domains() == [:work]
  end
end
