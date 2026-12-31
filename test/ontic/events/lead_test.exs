defmodule Ontic.Events.LeadTest do
  # Which machine reads a login that is kept here (ontic.events.lead). This machine, homebox, has
  # no login. pine should read it, ridge stands by. Both only connect to here, for work alone.
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :tools
  @moduletag spec: "ontic.events.lead"

  import Ecto.Query, only: [from: 2]
  import Ontic.EventsStub, only: [event: 1, offer!: 1]
  import Ontic.LineStub
  import Ontic.ToolsHelpers

  alias Ontic.{Events, Watches}
  alias Ontic.Events.{Home, Lead, Match, Reader, Source}
  alias Ontic.Jobs.{EventLead, EventPoll, EventWake}

  setup do
    seeded = seed!()
    Process.put(:minute, %{DateTime.utc_now() | second: 0, microsecond: {0, 6}})
    put_env(Ontic.Instances.Config, name: "homebox")
    Ontic.TestEnv.put(Watches, ready: true)
    links!(["pine", "ridge"])
    offer!(fn _wanted, _cursor -> flunk("This machine has no login to read.") end)
    Ontic.TestEnv.put(:events_stub_accounts, %{work: [], personal: []})
    assert {:ok, _} = Home.take("pine", :work, offer())
    answers!("pine", &fine/2)
    args = %{"provider" => "harbor", "filter" => %{"resources" => ["release-ops"]}}
    assert {:ok, subscription} = Events.subscribe(session!(seeded.pm), args)
    assert :ok = Events.read(source().id)
    assert %{status: :active} = subscription = Repo.reload!(subscription)
    {:ok, subscription: subscription, pm: seeded.pm}
  end

  defp standby!(answer \\ &fine/2) do
    assert {:ok, _} = Home.take("ridge", :work, offer(%{"login" => "robin-2"}))
    answers!("ridge", answer)
  end

  defp offer(fields \\ %{}) do
    Map.merge(
      %{
        "provider" => "harbor",
        "workspace" => "northstar",
        "login" => "robin",
        "principal" => "U-robin",
        "cursor" => %{"at" => 1}
      },
      fields
    )
  end

  # A machine whose login works and that has nothing new.
  defp fine("events-check", %{"filter" => filter}), do: %{"filter" => filter}

  defp fine("events-ready", %{"probe" => probe?}),
    do: if(probe?, do: %{"ready" => true}, else: %{})

  defp fine("events-page", %{"cursor" => cursor}), do: page([], cursor)

  # One whose login needs a person.
  defp signed_out("events-ready", %{"probe" => true}),
    do: %{"signed_out" => "Harbor needs a sign-in."}

  defp signed_out("events-page", %{"cursor" => cursor}),
    do: Map.merge(page([], cursor), %{"error" => "Harbor needs a sign-in.", "sign_in" => true})

  defp signed_out(kind, params), do: fine(kind, params)

  defp page(keys, cursor) do
    rows =
      for key <- keys,
          do: %{
            "key" => key,
            "at" => "2026-12-29T09:00:00.000000Z",
            "kind" => "message.created",
            "resource" => "release-ops",
            "outside" => false
          }

    %{"events" => rows, "states" => [], "cursor" => cursor, "more" => false}
  end

  defp source, do: Repo.get_by!(Source, machine: "", workspace: "northstar")
  defp reader(name), do: Repo.get_by!(Reader, source_id: source().id, machine: name)
  defp moves, do: for(m <- Lead.moves(source().id), do: {m.from, m.to, m.reason})

  # The seconds after a full minute that lies ahead, so no question seems to be from before a start.
  # One minute for the whole test: a test that runs across a full minute would else jump by one.
  defp at(seconds), do: DateTime.add(Process.get(:minute), 60 + seconds)

  # Asks at each time from `from` to `to`, every 15 seconds.
  defp ask!(from, to), do: for(s <- from..to//15, do: Lead.check(source().id, at(s)))

  defp heard(subscription) do
    Repo.all(
      from m in Match,
        join: r in assoc(m, :record),
        where: m.subscription_id == ^subscription.id,
        order_by: r.key,
        select: r.key
    )
  end

  test "with one machine nobody asks, and no job is made", ctx do
    assert :ok = perform_job(EventPoll, %{source_id: source().id})
    assert all_enqueued(worker: EventLead) == []
    refute Lead.needed?(source().id)

    standby!()
    assert [_one] = all_enqueued(worker: EventLead)
    assert :ok = perform_job(EventLead, %{source_id: source().id})
    assert %{asked_at: %DateTime{}} = source()

    # With the last subscription the questions end too.
    {:ok, _} = Events.unsubscribe({:agent, ctx.pm.id}, ctx.subscription.id)
    refute Lead.needed?(source().id)
  end

  test "a machine that sleeps is replaced after a minute without an answer, and its events come once",
       ctx do
    standby!()
    ask!(0, 0)
    away!("pine")
    ask!(15, 45)
    assert %{reader: "pine"} = source()
    assert %{missed: 3, steady_since: nil} = reader("pine")

    ask!(60, 60)
    assert %{reader: "ridge", preferred: "pine"} = source()
    assert moves() == [{"pine", "ridge", :away}]

    answers!("ridge", fn
      "events-page", _ -> page(["meanwhile"], %{"at" => 2})
      kind, params -> fine(kind, params)
    end)

    assert :ok = Events.read(source().id)
    assert :ok = Events.read(source().id)
    assert_received {:asked, "ridge", "events-page", "work", %{"login" => "robin-2"}}
    assert heard(ctx.subscription) == ["meanwhile"]
    assert [_one] = all_enqueued(worker: EventWake)

    # It goes on sleeping, and nothing else changes.
    ask!(75, 300)
    assert length(moves()) == 1
  end

  test "an answer in between starts the count again" do
    standby!()
    ask!(0, 0)
    away!("pine")
    ask!(15, 45)
    answers!("pine", &fine/2)
    ask!(60, 60)
    away!("pine")
    ask!(75, 105)
    assert %{reader: "pine"} = source()
    assert moves() == []
  end

  test "after its own sleep or restart this machine counts anew" do
    standby!()
    ask!(0, 0)
    away!("pine")
    ask!(15, 45)
    # Asleep for five minutes, then three questions more.
    ask!(345, 375)
    assert %{missed: 3} = reader("pine")
    assert %{reader: "pine"} = source()

    # The last question was before this Ontic started.
    long_ago = DateTime.add(DateTime.utc_now(), -3_600)
    Repo.update_all(Reader, set: [missed: 3])
    Repo.update_all(Source, set: [asked_at: long_ago])
    Lead.check(source().id, DateTime.add(long_ago, 15))
    assert %{missed: 1} = reader("pine")
    assert moves() == []
  end

  test "when no machine answers it is this one's network, and nothing changes" do
    standby!()
    ask!(0, 0)
    away!("pine")
    away!("ridge")
    ask!(15, 300)
    assert %{reader: "pine"} = source()
    # The time in which nobody read is kept, once.
    assert moves() == [{"pine", nil, :away}]
    answers!("pine", &fine/2)
    ask!(315, 345)
    assert moves() == [{nil, "pine", :back}, {"pine", nil, :away}]
  end

  test "one that says its login is off is replaced like one that sleeps" do
    standby!()
    ask!(0, 0)
    off = "That login is not connected on pine."
    answers!("pine", fn _kind, _params -> {:error, off} end)
    ask!(15, 45)
    assert Lead.standing(reader("pine")) == {:unfit, off}
    assert %{reader: "pine"} = source()
    ask!(60, 60)
    assert %{reader: "ridge"} = source()
  end

  defp back(fields \\ %{}) do
    Map.merge(
      Map.take(offer(), ~w(provider workspace login)),
      Map.merge(%{"back" => true}, fields)
    )
  end

  test "a machine that takes its login back leaves it to the other one", ctx do
    standby!()
    assert {:ok, %{"stays" => true}} = Home.take("pine", :work, back())
    assert %{reader: "ridge", preferred: "ridge", home: ""} = source()
    assert [%{machine: "ridge"}] = Lead.readers(source().id)
    assert %{status: :active} = Repo.reload!(ctx.subscription)
    # Asked again, there is nothing of it here.
    assert {:ok, %{"gone" => true}} = Home.take("pine", :work, back())
  end

  test "the last one gets its login with all that is known, and the places here listen there",
       ctx do
    assert {:ok, %{"returns" => true}} = Home.take("pine", :work, back())

    answers!("pine", fn
      "events-offer", _ -> %{"login" => "robin"}
      kind, params -> fine(kind, params)
    end)

    id = source().id
    assert :ok = perform_job(EventPoll, %{source_id: id})
    assert_received {:asked, "pine", "events-offer", "work", %{"returns" => true} = offer}
    assert %{"cursor" => %{"at" => 1}, "wishes" => [%{"status" => "active"}]} = offer
    assert Lead.readers(id) == []
    there = Repo.get!(Source, Repo.reload!(ctx.subscription).source_id)
    assert %{machine: "pine", login: "robin on pine"} = there
    assert %{status: :active} = Repo.reload!(ctx.subscription)
    assert Events.told_here() == [there]

    # It can come here once more.
    assert {:ok, _} = Home.take("pine", :work, offer(%{"cursor" => %{"at" => 5}}))
    assert %{id: ^id, reader: "pine", home: "", given: false, cursor: %{"at" => 5}} = source()
    assert Repo.reload!(ctx.subscription).source_id == id
  end

  test "a login that is turned off there is off here too when no other machine has it", ctx do
    assert {:ok, %{"gone" => true}} = Home.take("pine", :work, back(%{"off" => true}))
    refute source().connected
    assert %{status: :starting} = Repo.reload!(ctx.subscription)
  end

  test "a machine that cannot read what is wanted does not take over, and is asked once a minute" do
    standby!(fn
      "events-ready", %{"probe" => true} -> %{"unfit" => "Harbor shows no channel release-ops."}
      kind, params -> fine(kind, params)
    end)

    ask!(0, 0)
    away!("pine")
    ask!(15, 120)
    assert %{reader: "pine"} = source()
    assert %{error: "Harbor shows no channel" <> _} = reader("ridge")

    wanted =
      for {:asked, "ridge", "events-ready", _, %{"probe" => true} = p} <- mailbox(),
          do: p["wanted"]

    assert wanted == [[%{"resources" => ["release-ops"]}], [%{"resources" => ["release-ops"]}]]
  end

  defp mailbox do
    receive do
      message -> [message | mailbox()]
    after
      0 -> []
    end
  end

  test "it reads again after ten minutes without a gap, and a short wake gives nothing back" do
    standby!()
    ask!(0, 0)
    away!("pine")
    ask!(15, 60)
    assert %{reader: "ridge"} = source()

    # Awake for a moment, then asleep again.
    answers!("pine", &fine/2)
    ask!(75, 105)
    away!("pine")
    ask!(120, 120)
    answers!("pine", &fine/2)
    ask!(135, 720)
    assert %{reader: "ridge"} = source()
    ask!(735, 735)
    assert %{reader: "pine"} = source()
    assert moves() == [{"ridge", "pine", :back}, {"pine", "ridge", :away}]
  end

  test "one that answers but cannot read gets nothing back" do
    standby!()
    ask!(0, 0)
    away!("pine")
    ask!(15, 60)
    answers!("pine", &signed_out/2)
    ask!(75, 1_500)
    assert %{reader: "ridge"} = source()
    assert %{signed_out: true, error: "Harbor needs a sign-in."} = reader("pine")

    # Signed in again, it still has to be steady.
    answers!("pine", &fine/2)
    ask!(1_515, 2_100)
    assert %{reader: "ridge"} = source()
    ask!(2_115, 2_160)
    assert %{reader: "pine"} = source()
  end

  test "a login that needs a sign-in is asked once more, then another machine reads", ctx do
    standby!()
    answers!("pine", &signed_out/2)
    assert :ok = Events.read(source().id)
    assert %{reader: "ridge", error: nil} = source()
    assert moves() == [{"pine", "ridge", :signed_out}]
    assert [_soon] = for(j <- all_enqueued(worker: EventPoll), do: j)
    assert %{status: :active} = Repo.reload!(ctx.subscription)

    # Both now: one sentence, and each was asked once.
    mailbox()
    answers!("ridge", &signed_out/2)
    why = "Harbor needs a sign-in on pine and ridge."
    assert {:error, ^why} = Events.read(source().id)
    assert {:error, ^why} = Events.read(source().id)
    assert %{error: ^why, reader: "ridge"} = source()
    assert [{"ridge", nil, :signed_out}, _first] = moves()
    assert for({:asked, "pine", kind, _, _} <- mailbox(), do: kind) == []

    # Somebody signs in on pine. The next question sees it, the next read goes there.
    answers!("pine", &fine/2)
    ask!(0, 0)
    assert :ok = Events.read(source().id)
    assert %{reader: "pine", error: nil} = source()
  end

  test "a sign-in that works again when asked once more moves nothing" do
    standby!()

    answers!("pine", fn
      "events-page", params -> signed_out("events-page", params)
      kind, params -> fine(kind, params)
    end)

    assert {:error, "Harbor needs a sign-in."} = Events.read(source().id)
    assert %{reader: "pine"} = source()
  end

  test "a pause the service asked for and its errors move nothing, whoever reads" do
    standby!()

    answers!("pine", fn
      "events-page", %{"cursor" => c} ->
        Map.merge(page([], c), %{"error" => "Harbor asked for a pause.", "wait" => 300})

      kind, params ->
        fine(kind, params)
    end)

    assert {:error, "Harbor asked" <> _} = Events.read(source().id)
    ask!(0, 300)
    assert %{reader: "pine", wait_until: until} = source()

    # The pause is the login's, so it stays when another machine reads.
    assert :ok = Lead.choose(source().id, "ridge")
    assert %{reader: "ridge", wait_until: ^until} = source()
    mailbox()
    assert :ok = Events.read(source().id)
    assert for({:asked, _, "events-page", _, _} <- mailbox(), do: :page) == []

    Repo.update_all(Source, set: [wait_until: nil])

    answers!("ridge", fn
      "events-page", _ -> {:error, "Harbor answered 500."}
      kind, params -> fine(kind, params)
    end)

    assert {:error, "Harbor answered 500."} = Events.read(source().id)
    ask!(315, 600)
    assert %{reader: "ridge"} = source()
  end

  test "the owner picks the machine that reads, when its login is ready, and it stays" do
    standby!()
    id = source().id
    assert {:error, "cabin does not have this login."} = Lead.choose(id, "cabin")
    away!("ridge")
    assert {:error, "ridge does not answer now."} = Lead.choose(id, "ridge")
    answers!("ridge", &signed_out/2)
    assert {:error, "Harbor needs a sign-in."} = Lead.choose(id, "ridge")
    assert %{reader: "pine", preferred: "pine"} = source()

    answers!("ridge", &fine/2)
    assert :ok = Lead.choose(id, "ridge")
    assert %{reader: "ridge", preferred: "ridge"} = source()
    assert moves() == [{"pine", "ridge", :owner}]
    ask!(0, 900)
    assert length(moves()) == 1
  end

  test "an answer that comes after the change is not saved, and its events come from the other one",
       ctx do
    standby!(fn
      "events-page", _ -> page(["one"], %{"at" => 3})
      kind, params -> fine(kind, params)
    end)

    id = source().id

    answers!("pine", fn
      "events-page", _ ->
        :ok = Lead.choose(id, "ridge")
        page(["one"], %{"at" => 9})

      kind, params ->
        fine(kind, params)
    end)

    assert :busy = Events.read(id)
    assert heard(ctx.subscription) == []
    assert %{reader: "ridge", cursor: %{"at" => 1}} = source()
    assert :ok = Events.read(id)
    assert heard(ctx.subscription) == ["one"]
    assert %{cursor: %{"at" => 3}} = source()
  end

  test "this machine's own login can stand by too, as the same person", ctx do
    Repo.delete_all(Source)
    Ontic.TestEnv.put(:events_stub_accounts, %{work: [%{workspace: "northstar", login: "home"}]})
    {:ok, own} = Events.connect("harbor", %{workspace: "northstar", login: "home"}, :work)
    assert {:ok, %{"login" => "home"}} = Home.take("pine", :work, offer())

    assert [{"", "home"}, {"pine", "robin"}] =
             for(r <- Lead.readers(own.id), do: {r.machine, r.login})

    session = session!(ctx.pm)
    {:ok, _} = Events.subscribe(session, %{"provider" => "harbor"})

    assert :ok = Lead.choose(own.id, "pine")
    Repo.update_all(Source, set: [cursor: %{"at" => 5, "next" => "a page of pine"}])
    test = self()

    offer!(fn _wanted, cursor ->
      send(test, {:from, cursor})
      {:ok, %{events: [event("here")], cursor: %{"at" => 6}, more?: false}}
    end)

    Ontic.TestEnv.put(:events_stub_principal, {:ok, "U-sam"})
    assert {:error, "Somebody else is signed in there."} = Lead.choose(own.id, "")
    Ontic.TestEnv.put(:events_stub_principal, {:ok, "U-robin"})
    assert :ok = Lead.choose(own.id, "")
    assert :ok = Events.read(own.id)
    # The mark for the next page belonged to the other login.
    assert_received {:from, %{"at" => 5} = cursor}
    refute Map.has_key?(cursor, "next")
  end

  describe "the machine with the login says" do
    setup do
      Ontic.TestEnv.put(:events_stub_accounts, %{
        work: [%{workspace: "northstar", login: "robin"}]
      })

      Repo.delete_all(Source)
      {:ok, source} = Events.connect("harbor", %{workspace: "northstar", login: "robin"}, :work)

      Repo.update_all(from(s in Source, where: s.id == ^source.id),
        set: [home: "pine", given: true]
      )

      :ok
    end

    defp asks(fields) do
      wanted = [
        %{"resources" => ["release-ops"]},
        %{"kinds" => ["message.created"], "resources" => ["sales"]}
      ]

      Map.merge(offer(), Map.merge(%{"probe" => true, "wanted" => wanted}, fields))
    end

    test "that it is there without asking its service, and more only when it is asked" do
      Ontic.TestEnv.put(:events_stub_principal, {:error, "not asked"})
      assert {:ok, answer} = Home.tell_ready("pine", :work, asks(%{"probe" => false}))
      assert answer == %{}
      assert {:ok, %{"signed_out" => "not asked"}} = Home.tell_ready("pine", :work, asks(%{}))
    end

    test "whether it is the same person and sees every place" do
      test = self()

      Ontic.TestEnv.put(:events_stub_check, fn filter ->
        send(test, {:check, filter})
        {:ok, filter}
      end)

      assert {:ok, %{"ready" => true}} = Home.tell_ready("pine", :work, asks(%{}))
      assert_received {:check, %{"resources" => ["release-ops", "sales"]}}

      Ontic.TestEnv.put(:events_stub_check, fn _filter ->
        {:error, "Harbor shows no channel sales."}
      end)

      assert {:ok, %{"unfit" => "Harbor shows no" <> _}} =
               Home.tell_ready("pine", :work, asks(%{}))

      Ontic.TestEnv.put(:events_stub_principal, {:ok, "U-sam"})

      assert {:ok, %{"signed_out" => "Somebody else" <> _}} =
               Home.tell_ready("pine", :work, asks(%{}))
    end

    test "nothing to a machine or a domain it was not given to" do
      not_here = {:error, "That login is not connected on homebox."}
      assert Home.tell_ready("ridge", :work, asks(%{})) == not_here
      assert Home.tell_ready("pine", :personal, asks(%{})) == not_here
      Ontic.TestEnv.put(Watches, ready: false)
      assert {:error, "homebox does not read" <> _} = Home.tell_ready("pine", :work, asks(%{}))
    end
  end
end
