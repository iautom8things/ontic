defmodule Ontic.Events.AlongTest do
  # The subscriptions of a thread that moves to another machine (ontic.events.along).
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :tools

  import Ecto.Query, only: [from: 2]
  import Ontic.EventsStub, only: [event: 1, install!: 1]
  import Ontic.ToolsHelpers

  alias Ontic.{Events, FleetStub, Instances, Threads, Watches}
  alias Ontic.Events.{Deliveries, Delivery, Outgoing, Source, Subscription, Wish}
  alias Ontic.Fleet.Outbox
  alias Ontic.Jobs.ThreadAway
  alias Ontic.Threads.Away

  setup :clean_secrets

  setup do
    FleetStub.use_stub!()
    seeded = seed!()
    put_env(Ontic.Instances.Config, name: "homebox")
    Ontic.TestEnv.put(Watches, ready: true)
    peer!(["work"])
    says([])
    {:ok, thread} = Threads.create(seeded.triage, %{title: "Release"}, by: :owner)
    {:ok, thread: thread, session: session!(seeded.pm, %{thread_id: thread.id})}
  end

  defp peer!(domains) do
    entry = %{"name" => "annex", "ssh_target" => "me@annex", "allowed_domains" => domains}
    File.mkdir_p!(Path.dirname(Instances.peers_path()))
    File.write!(Instances.peers_path(), Jason.encode!([entry]))
    File.chmod!(Instances.peers_path(), 0o600)
  end

  defp says(events),
    do: install!(fn _wanted, _cursor -> {:ok, %{events: events, cursor: %{}, more?: false}} end)

  defp active!(by, filter \\ %{}) do
    args = %{"provider" => "harbor", "filter" => filter}

    {:ok, subscription} =
      case by do
        {:owner, target} -> Events.subscribe(target, :owner, args)
        session -> Events.subscribe(session, args)
      end

    :ok = Events.read(subscription.source_id)
    Repo.reload!(subscription)
  end

  defp pack!(thread) do
    move = ThreadAway.id()
    {:ok, thread} = Away.leave(thread, %{move: move, instance: "annex", project: nil})
    {:ok, pack} = Away.pack(thread, move)
    {Threads.get(thread.id), move, pack |> Jason.encode!() |> Jason.decode!()}
  end

  # The pack as annex would write it.
  defp from_annex(pack) do
    Map.update!(pack, "events", fn rows ->
      for row <- rows, do: %{row | "machine" => "annex", "id" => Ecto.UUID.generate()}
    end)
  end

  defp deliver_all! do
    Repo.update_all(Delivery, set: [due_at: DateTime.add(DateTime.utc_now(), -1)])
    for d <- Repo.all(Delivery), do: assert(:ok = Deliveries.deliver(d.id))
  end

  defp sent, do: Repo.all(from o in Outbox, where: o.target_instance == "annex", select: o.body)
  defp waiting, do: Repo.all(from o in Outgoing, select: o.event["key"])

  @tag spec: "ontic.events.along"
  test "a login of the machine it leaves hears on for the new thread, and nothing is lost", ctx do
    subscription = active!(ctx.session, %{"resources" => ["release-ops"], "text_any" => ["slow"]})
    {thread, move, pack} = pack!(ctx.thread)
    assert [%{"machine" => "homebox", "login" => "robin", "status" => "active"}] = pack["events"]

    says([event("before")])
    :ok = Events.read(subscription.source_id)
    assert [%{status: :waiting}] = Repo.all(Delivery)

    assert {:ok, _gone} = Away.gone(thread, move, move)
    assert %{status: :ended, end_reason: "moved_away"} = Repo.reload!(subscription)

    assert [%{machine: "annex", status: :active, text: true} = wish] = Repo.all(Wish)
    assert {wish.wish, wish.filter} == {subscription.wish_id, %{"resources" => ["release-ops"]}}

    says([event("after"), event("before")])
    :ok = Events.read(subscription.source_id)
    assert waiting() == ["after"]

    deliver_all!()
    assert [text] = sent()
    assert text =~ "https://harbor.test/before"
    assert [%{status: :woken}] = Repo.all(Delivery)

    # A step that runs twice changes nothing.
    assert {:ok, _gone} = Away.gone(Threads.get(thread.id), move, move)
    assert [_one] = Repo.all(Wish)
  end

  @tag spec: "ontic.events.along"
  test "what it heard is told also when nobody here listens to that login any more", ctx do
    :ok = Events.include_direct(Repo.get_by!(Source, workspace: "northstar").id, true)
    subscription = active!({:owner, {:thread, ctx.thread.id}}, %{"resources" => ["@direct"]})
    {thread, move, pack} = pack!(ctx.thread)
    assert [%{"made_by" => nil}] = pack["events"]

    says([event("dm") |> Map.put(:direct?, true)])
    :ok = Events.read(subscription.source_id)
    Repo.update_all(Source, set: [include_direct: false])

    # A link brings direct messages only while the switch here is on, so no wish stays.
    assert {:ok, _gone} = Away.gone(thread, move, move)
    assert Repo.all(Wish) == []
    deliver_all!()
    assert [text] = sent()
    assert text =~ "https://harbor.test/dm"
  end

  @tag spec: "ontic.events.along"
  test "a move that fails leaves the subscription as it was", ctx do
    subscription = active!(ctx.session)
    {thread, move, _pack} = pack!(ctx.thread)
    assert {:ok, _failed} = Away.failed(thread, move, "annex did not answer.")
    says([event("later")])
    :ok = Events.read(subscription.source_id)
    assert %{status: :active} = Repo.reload!(subscription)
    assert [%{status: :waiting}] = Repo.all(Delivery)
    assert Repo.all(Wish) == []
  end

  @tag spec: "ontic.events.along"
  test "it arrives with its maker, its times and its state, once", ctx do
    until = DateTime.add(DateTime.utc_now(), 3600)
    target = {:thread, ctx.thread.id}
    mine = active!({:owner, target}, %{"kinds" => ["message.created"]})
    {:ok, mine} = Events.update(target, :owner, mine.id, %{muted_until: until, expires_at: until})
    agents = active!(ctx.session)
    {:ok, _paused} = Events.pause(target, agents.id)
    {_thread, move, pack} = pack!(ctx.thread)
    pack = from_annex(pack)
    broken = [%{"provider" => "harbor"}, %{hd(pack["events"]) | "provider" => "unknown"}, "x"]
    pack = Map.update!(pack, "events", &(&1 ++ broken))
    {:ok, project} = Ontic.Projects.create(:owner, %{name: "Release", domain: :work})

    assert {:ok, new} = Away.arrive(move, pack, project, nil, "annex")
    assert {:ok, _same} = Away.arrive(move, pack, project, nil, "annex")

    came = Repo.all(from s in Subscription, where: s.target_id == ^new.id, preload: :source)
    assert [one, two] = Enum.sort_by(came, & &1.status)
    assert {one.status, one.created_by_session_id, one.wish_id} == {:active, nil, mine.wish_id}
    assert {one.muted_until, one.expires_at, one.filter} == {until, until, mine.filter}
    assert {two.status, two.created_by_session_id} == {:paused, ctx.session.id}
    assert %{machine: "annex", login: "robin on annex", connected: true} = one.source

    assert Enum.map(pack["events"] |> Enum.take(2), & &1["id"]) |> Enum.sort() ==
             Enum.sort([one.id, two.id])

    assert_enqueued(worker: Ontic.Jobs.EventPoll, args: %{source_id: one.source_id})
  end

  @tag spec: "ontic.events.along"
  test "on the machine with the login it reads that login itself, and pauses in the other domain",
       ctx do
    subscription = active!(ctx.session)
    {_thread, move, pack} = pack!(ctx.thread)
    {:ok, work} = Ontic.Projects.create(:owner, %{name: "Release", domain: :work})
    {:ok, home} = Ontic.Projects.create(:owner, %{name: "Garden", domain: :personal})

    assert {:ok, new} = Away.arrive(move, pack, work, nil, "annex")
    assert [%{status: :active} = came] = Events.of({:thread, new.id})
    # The old one has this id here.
    assert came.id != subscription.id
    assert came.source_id == subscription.source_id

    assert {:ok, other} = Away.arrive(ThreadAway.id(), pack, home, nil, "annex")
    assert [%{status: :paused, end_reason: "domain_changed"}] = Events.of({:thread, other.id})
  end
end
