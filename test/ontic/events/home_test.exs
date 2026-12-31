defmodule Ontic.Events.HomeTest do
  # A login that another machine keeps (ontic.events.home). This machine is homebox. The other
  # one, annex, is a process that answers over its open stream, so each test looks at one end.
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :tools
  @moduletag spec: "ontic.events.home"

  import Ecto.Query, only: [from: 2]
  import Ontic.EventsStub, only: [event: 1, event: 2, install!: 1, offer!: 1]
  import Ontic.RuntimeCase, only: [eventually: 1]
  import Ontic.ToolsHelpers

  alias Ontic.{Events, Instances, Threads, Watches}

  alias Ontic.Events.{
    Along,
    Home,
    Linked,
    Match,
    Outgoing,
    Reader,
    Record,
    Source,
    Subscription,
    Wish
  }

  alias Ontic.Fleet.Line
  alias Ontic.Jobs.{EventPoll, EventWake}

  setup do
    seeded = seed!()
    put_env(Ontic.Instances.Config, name: "homebox")
    Ontic.TestEnv.put(Watches, ready: true)
    links!([%{}])
    {:ok, session: session!(seeded.pm), pm: seeded.pm}
  end

  # The links of this machine, for work alone and made by the other side.
  defp links!(entries) do
    # In a folder of its own, since other tests write the shared file at the same time.
    paths = Ontic.Env.fetch!(Ontic.Paths)
    config = Ontic.TestTmp.dir!("links")
    put_env(Ontic.Paths, Keyword.put(paths, :config, config))

    entry = %{
      "name" => "annex",
      "they_connect" => true,
      "enabled" => false,
      "allowed_domains" => ["work"]
    }

    File.mkdir_p!(Path.dirname(Instances.peers_path()))
    File.write!(Instances.peers_path(), Jason.encode!(Enum.map(entries, &Map.merge(entry, &1))))
    File.chmod!(Instances.peers_path(), 0o600)
  end

  # Answers as the machine `name` what `answer` makes of the kind and the parameters of each question.
  defp answers!(name \\ "annex", answer) do
    test = self()

    pid =
      start_supervised!(
        {Task,
         fn ->
           Ontic.Env.adopt_callers([test])
           :ok = Line.open(name, Line.kinds())
           loop(name, test, answer)
         end},
        id: {:line, name}
      )

    assert eventually(fn -> Line.open?(name) end)
    pid
  end

  defp loop(name, test, answer) do
    receive do
      {:line_question, text} ->
        %{"id" => id, "kind" => kind, "params" => params, "domain" => domain} =
          Jason.decode!(text)

        send(test, {:asked, name, kind, domain, params})

        case answer.(kind, params) do
          :nothing -> :ok
          {:error, why} -> Line.take(name, id, 422, %{"error" => why})
          answer -> Line.take(name, id, 200, answer |> Jason.encode!() |> Jason.decode!())
        end

        loop(name, test, answer)
    end
  end

  defp says(events, cursor \\ %{"at" => 1}),
    do:
      install!(fn _wanted, _cursor -> {:ok, %{events: events, cursor: cursor, more?: false}} end)

  defp mine, do: Repo.get_by!(Source, machine: "", workspace: "northstar")
  defp there, do: Repo.get_by!(Source, machine: "annex", connected: true)
  defp jobs(id), do: for(j <- all_enqueued(worker: EventPoll), j.args["source_id"] == id, do: j)

  defp heard(subscription) do
    Repo.all(
      from m in Match,
        join: r in assoc(m, :record),
        where: m.subscription_id == ^subscription.id,
        order_by: r.key,
        select: r.key
    )
  end

  # A subscription here to the login here, past its silent start.
  defp active!(session, filter \\ %{}) do
    {:ok, subscription} = Events.subscribe(session, %{"provider" => "harbor", "filter" => filter})
    assert :ok = Events.read(subscription.source_id)
    assert %{status: :active} = subscription = Repo.reload!(subscription)
    subscription
  end

  defp taken(_kind, _params), do: %{"login" => "robin"}

  defp give! do
    pid = answers!(&taken/2)
    assert :ok = Home.give(mine().id, "annex")
    assert_received {:asked, "annex", "events-offer", "work", offer}
    stop_supervised!({:line, "annex"})
    refute Process.alive?(pid)
    offer
  end

  defp offer(fields \\ %{}) do
    Map.merge(
      %{
        "provider" => "harbor",
        "workspace" => "northstar",
        "login" => "robin",
        "principal" => "U-robin",
        "cursor" => %{"at" => 7},
        "direct" => false,
        "keys" => [["old", "2026-12-29T09:00:00.000000Z"]],
        "wishes" => [],
        "waiting" => []
      },
      fields
    )
  end

  defp question(fields \\ %{}) do
    Map.merge(
      %{
        "provider" => "harbor",
        "workspace" => "northstar",
        "login" => "robin",
        "as" => "robin",
        "principal" => "U-robin",
        "wanted" => [%{"resources" => ["release-ops"]}],
        "cursor" => %{"at" => 7},
        "text" => false
      },
      fields
    )
  end

  defp page(fields \\ %{}) do
    Map.merge(
      %{"events" => [], "states" => [], "cursor" => %{"at" => 8}, "more" => false},
      fields
    )
  end

  defp row(key, fields \\ %{}) do
    Map.merge(
      %{
        "key" => key,
        "at" => "2026-12-29T09:00:00.000000Z",
        "kind" => "message.created",
        "resource" => "release-ops",
        "subject" => "thread-1",
        "outside" => false,
        "text" => "checkout-api is slow"
      },
      fields
    )
  end

  describe "a login that nobody gave away" do
    test "is read here by its own clock, with no question over the link", ctx do
      says([event("old")])
      answers!(&taken/2)
      subscription = active!(ctx.session)
      says([event("new"), event("old")])

      assert :ok = perform_job(EventPoll, %{source_id: mine().id})
      assert heard(subscription) == ["new"]
      assert [_next] = jobs(mine().id)
      assert %{home: "", given: false, reader: "", cursor: %{"at" => 1}} = mine()
      assert Repo.all(Reader) == []
      refute_received {:asked, _, _, _, _}
    end
  end

  describe "the machine with the login" do
    test "gives it away with its cursor, and the places here go on there with nothing told twice",
         ctx do
      says([event("old")])

      subscription =
        active!(ctx.session, %{"text_any" => ["slow"], "kinds" => ["message.created"]})

      says([event("new"), event("old")])
      Events.read(mine().id)
      assert heard(subscription) == ["new"]

      offer = give!()
      assert %{"cursor" => %{"at" => 1}, "principal" => "U-robin", "login" => "robin"} = offer
      assert offer["keys"] |> Enum.map(&hd/1) |> Enum.sort() == ["new", "old"]

      # Its words stay here.
      assert [%{"machine" => "", "status" => "active", "text" => true} = wish] = offer["wishes"]
      assert wish["wish"] == subscription.wish_id
      assert wish["filter"] == %{"kinds" => ["message.created"]}

      moved = Repo.reload!(subscription)
      assert %{status: :active, wish_id: wish_id} = moved
      assert wish_id == subscription.wish_id
      assert moved.source_id == there().id
      assert there().login == "robin on annex"
      assert %{given: true, home: "annex"} = mine()

      # It is read no more here, and nobody is told that it is here.
      refute Events.wanted?(mine().id)
      assert jobs(mine().id) == []
      assert [_one] = jobs(there().id)
      assert %{"logins" => []} = Linked.tell_logins(:work)

      # What both machines read at the change is told once.
      answers!(fn "events-read", _params ->
        rows =
          for key <- ["new", "newer"],
              do: row(key, %{"id" => Ecto.UUID.generate(), "wishes" => [wish_id]})

        %{"events" => rows, "ready" => [wish_id], "more" => false}
      end)

      assert :ok = Events.read(there().id)
      assert heard(subscription) == ["new", "newer"]
    end

    test "offers it again each minute until it arrived, and reads on until then", ctx do
      says([])
      subscription = active!(ctx.session)
      assert {:waiting, "annex is away." <> _} = Home.give(mine().id, "annex")
      assert %{home: "annex", given: false} = mine()

      says([event("meanwhile")])
      assert :ok = perform_job(EventPoll, %{source_id: mine().id})
      assert heard(subscription) == ["meanwhile"]
      assert %{given: false} = mine()

      answers!(&taken/2)
      assert :ok = perform_job(EventPoll, %{source_id: mine().id})
      assert_received {:asked, "annex", "events-offer", "work", %{"keys" => keys}}
      assert ["meanwhile"] = Enum.map(keys, &hd/1)
      assert %{given: true} = mine()
    end

    test "keeps it when the other machine refuses", ctx do
      says([])
      active!(ctx.session)
      answers!(fn _kind, _params -> {:error, "annex is not for work."} end)
      assert {:error, "annex is not for work."} = Home.give(mine().id, "annex")
      assert %{home: "", given: false} = mine()
      assert Events.wanted?(mine().id)
    end

    test "a late refusal takes nothing back once another offer arrived" do
      says([])

      answers!(fn kind, params ->
        Repo.update_all(Source, set: [given: true])
        {:error, taken(kind, params) && "annex had an error."}
      end)

      assert :ok = Home.give(mine().id, "annex")
      assert %{home: "annex", given: true, error: nil} = mine()
    end

    test "takes it back with all that happened meanwhile, once", ctx do
      says([event("old")])
      subscription = active!(ctx.session)
      %{"wishes" => [%{"wish" => wish}]} = give!()

      answers!(fn "events-offer", %{"back" => true, "login" => "robin"} ->
        %{"returns" => true}
      end)

      assert :returns = Home.take_back(mine().id)
      assert %{given: true} = mine()

      returned =
        offer(%{
          "returns" => true,
          "cursor" => %{"at" => 12},
          "keys" => [["there", "2026-12-29T09:00:00.000000Z"]]
        })

      assert {:ok, %{"login" => "robin"}} = Home.take("annex", :work, returned)
      assert %{home: "", given: false, reader: "", cursor: %{"at" => 12}} = mine()
      assert Repo.all(Reader) == []
      assert %{status: :active, wish_id: ^wish, source_id: id} = Repo.reload!(subscription)
      assert id == mine().id

      # The same offer again finds nothing to give back.
      assert {:error, "homebox gave no such login away."} = Home.take("annex", :work, returned)
      says([event("there"), event("new")])
      assert :ok = Events.read(id)
      assert "new" in heard(subscription)
      refute "there" in heard(subscription)
    end

    test "takes it back while another machine reads on for the one that keeps it", ctx do
      says([])
      subscription = active!(ctx.session)
      give!()
      answers!(fn "events-offer", %{"back" => true} -> %{"stays" => true} end)
      assert :stays = Home.take_back(mine().id)
      assert %{home: "", given: false, connected: true} = mine()
      assert %{machine: "annex"} = Repo.get!(Source, Repo.reload!(subscription).source_id)
    end

    test "can be turned off while the machine that keeps it is away", ctx do
      says([])
      subscription = active!(ctx.session)
      give!()
      assert {:error, "annex is away." <> _} = Home.take_back(mine().id)
      id = mine().id
      assert :ok = Events.disconnect(id)
      assert %{connected: false, home: "", given: false} = mine()
      assert %{status: :starting, source_id: ^id} = Repo.reload!(subscription)

      assert {:ok, %{id: ^id}} =
               Events.connect("harbor", %{workspace: "northstar", login: "robin"}, :work)

      assert :ok = Events.read(id)
      assert %{status: :active} = Repo.reload!(subscription)
    end

    test "does not give one away that has to stay" do
      says([])
      id = mine().id

      Ontic.TestEnv.put(:events_stub_principal, {:error, "mcpd does not say."})
      assert {:error, "mcpd does not say."} = Home.give(id, "annex")
      Ontic.TestEnv.put(:events_stub_principal, {:ok, "U-robin"})

      personal = Repo.get_by!(Source, workspace: "home")
      assert {:error, "The link to annex is not for personal."} = Home.give(personal.id, "annex")

      assert {:error, "This machine has no peer named elsewhere." <> _} =
               Home.give(id, "elsewhere")

      places = %{"41" => %{"machine" => "annex", "home_gen" => 1}}
      Repo.update_all(from(s in Source, where: s.id == ^id), set: [places: places])
      assert {:error, "A machine watches a whole project" <> _} = Home.give(id, "annex")
      assert %{home: ""} = mine()
    end

    test "reads for the machine that keeps it, and for no other one", ctx do
      says([])
      active!(ctx.session)
      not_here = {:error, "That login is not connected on homebox."}
      # On here, but not given to annex.
      assert Home.tell_page("annex", :work, question()) == not_here
      give!()

      says([
        event("a", outside?: true),
        event("b", outside?: false),
        event("c", resource: "sales")
      ])

      assert {:ok, answer} = Home.tell_page("annex", :work, question())
      assert %{"cursor" => %{"at" => 1}, "more" => false, "error" => nil} = answer
      assert [a, b, c] = answer["events"]
      refute Map.has_key?(a, "text")
      assert b["text"] == "checkout-api is slow"
      # What nobody wants goes with its key alone.
      assert c == %{
               "key" => "c",
               "at" => "2026-12-29T09:00:00.000000Z",
               "kind" => "message.created"
             }

      assert {:ok, %{"events" => [%{"text" => "checkout-api is slow"} | _]}} =
               Home.tell_page("annex", :work, question(%{"text" => true}))

      for {name, domain, fields} <- [
            {"other", :work, %{}},
            {"annex", :personal, %{}},
            {"annex", :work, %{"login" => "sam"}},
            {"annex", :work, %{"workspace" => "home"}},
            {"annex", :personal, %{"workspace" => "home"}}
          ],
          do: assert(Home.tell_page(name, domain, question(fields)) == not_here)

      # Nothing is saved here but the mark of the cursor.
      assert Repo.all(from r in Record, where: r.source_id == ^mine().id) == []
    end

    test "a cursor it did not give out last begins anew, without the marks of another login",
         ctx do
      test = self()
      says([])
      active!(ctx.session)
      give!()

      install!(fn _wanted, cursor ->
        send(test, {:from, cursor})
        {:ok, %{events: [], cursor: %{"at" => 9, "next" => "p2"}, more?: false}}
      end)

      strange = %{"at" => 7, "next" => "page of another login"}
      assert {:ok, answer} = Home.tell_page("annex", :work, question(%{"cursor" => strange}))
      assert_received {:from, %{"at" => 7} = cursor}
      refute Map.has_key?(cursor, "next")

      assert {:ok, _} = Home.tell_page("annex", :work, question(%{"cursor" => answer["cursor"]}))
      assert_received {:from, %{"at" => 9, "next" => "p2"}}
    end

    test "reads to the end of what there is and says what stopped it", ctx do
      says([])
      active!(ctx.session)
      give!()

      install!(fn
        _wanted, %{"at" => 2} -> {:wait, 30, "Harbor asked for a pause."}
        _wanted, _cursor -> {:ok, %{events: [event("a")], cursor: %{"at" => 2}, more?: true}}
      end)

      assert {:ok, answer} = Home.tell_page("annex", :work, question())
      assert %{"wait" => 30, "error" => "Harbor asked" <> _, "cursor" => %{"at" => 2}} = answer
      assert [%{"key" => "a"}] = answer["events"]
    end

    test "gives no direct message while its own switch is off, and a stage copy reads nothing",
         ctx do
      says([])
      active!(ctx.session)
      give!()
      direct = question(%{"wanted" => [%{"resources" => ["@direct"]}]})
      assert {:error, "Include DMs is off" <> _} = Home.tell_page("annex", :work, direct)
      Repo.update_all(from(s in Source, where: s.id == ^mine().id), set: [include_direct: true])
      assert {:ok, _} = Home.tell_page("annex", :work, direct)

      Ontic.TestEnv.put(Watches, ready: false)
      assert {:error, "homebox does not read" <> _} = Home.tell_page("annex", :work, question())
      assert {:error, "homebox does not read" <> _} = Home.take("annex", :work, offer())
    end

    test "a question of the machine that keeps it says that the offer arrived", ctx do
      says([])
      subscription = active!(ctx.session)
      assert {:waiting, _} = Home.give(mine().id, "annex")
      assert {:ok, _} = Home.tell_page("annex", :work, question())
      assert %{given: true} = mine()
      assert Repo.reload!(subscription).source_id == there().id
    end

    test "a machine that listened to it gets what waited, then hears where to ask" do
      links!([%{}, %{"name" => "cabin"}])
      says([])
      wish = Ecto.UUID.generate()

      asks = %{
        "provider" => "harbor",
        "workspace" => "northstar",
        "login" => "robin",
        "wishes" => [%{"id" => wish, "filter" => %{}}]
      }

      assert {:ok, _} = Linked.tell("cabin", :work, asks)
      Events.read(mine().id)
      says([event("waits")])
      Events.read(mine().id)

      offer = give!()
      assert [%{"machine" => "cabin", "wish" => ^wish, "status" => "active"}] = offer["wishes"]

      assert {:ok, %{"events" => [%{"id" => id, "key" => "waits"}], "more" => true}} =
               Linked.tell("cabin", :work, asks)

      assert {:ok, %{"kept_by" => "annex", "login" => "robin"}} =
               Linked.tell("cabin", :work, Map.put(asks, "have", [id]))

      assert Repo.all(Outgoing) == []
    end

    test "a watch that brings its work to a personal place here goes on, and says so to nobody" do
      {:ok, personal} = Ontic.Threads.create(env_project!(), %{title: "Garden"}, by: :owner)
      place = {:thread, personal.id}
      says([event("old")])
      args = %{"provider" => "harbor", "crossing" => true, "filter" => %{"text_any" => ["slow"]}}
      assert {:ok, subscription} = Events.subscribe(place, :owner, args)
      Events.read(mine().id)
      assert %{crossing: true, status: :active} = Repo.reload!(subscription)

      # The link is for work alone.
      offer = give!()
      assert [wish] = offer["wishes"]
      assert wish |> Map.keys() |> Enum.sort() == ~w(echoes filter machine status text wish)
      assert wish["filter"] == %{}
      refute Jason.encode!(offer) =~ personal.id

      wish_id = subscription.wish_id

      answers!(fn "events-read", _params ->
        row = row("new", %{"id" => Ecto.UUID.generate(), "wishes" => [wish_id]})
        %{"events" => [row], "ready" => [wish_id], "more" => false}
      end)

      assert :ok = Events.read(there().id)
      assert heard(subscription) == ["new"]
      assert_received {:asked, "annex", "events-read", "work", %{"wishes" => [asked]}}
      assert %{"crossing" => false, "filter" => filter} = asked
      assert filter == %{}

      # Right before it is told, this machine has to serve both still.
      assert [job] = all_enqueued(worker: EventWake)
      Repo.update_all(Ontic.Events.Delivery, set: [due_at: DateTime.utc_now()])
      put_env(Ontic.Instances.Config, name: "homebox", domains: [:work])
      assert :ok = perform_job(EventWake, job.args)
      assert %{end_reason: "crossing_closed"} = Repo.reload!(subscription)
    end

    test "a new watch of the owner may cross to a place here, and an agent may not make one",
         ctx do
      {:ok, personal} = Ontic.Threads.create(env_project!(), %{title: "Garden"}, by: :owner)
      says([])
      give!()

      login = %{
        "provider" => "harbor",
        "workspace" => "northstar",
        "login" => "robin",
        "filters" => []
      }

      answers!(fn
        "events", _ -> %{"logins" => [login]}
        "events-check", %{"filter" => filter} -> %{"filter" => filter}
      end)

      args = %{"provider" => "harbor", "crossing" => true}

      assert {:ok, %{crossing: true} = made} =
               Events.subscribe({:thread, personal.id}, :owner, args)

      assert made.source_id == there().id

      assert {:error, "An agent cannot" <> _} =
               Events.subscribe({:thread, personal.id}, ctx.session.id, args)
    end

    test "an agent here that asks for it listens at the machine that keeps it", ctx do
      says([])
      give!()

      answers!(fn
        "events", _ ->
          %{
            "logins" => [
              %{
                "provider" => "harbor",
                "workspace" => "northstar",
                "login" => "robin",
                "filters" => ["resources"]
              }
            ]
          }

        "events-check", %{"filter" => filter} ->
          %{"filter" => filter}
      end)

      wish = %{"provider" => "harbor", "filter" => %{"resources" => ["release-ops"]}}
      assert {:ok, subscription} = Events.subscribe(ctx.session, wish)
      assert subscription.source_id == there().id
    end
  end

  describe "the machine that keeps it, with no login of its own" do
    setup do
      offer!(fn _wanted, _cursor -> flunk("This machine has no login to read.") end)
      Ontic.TestEnv.put(:events_stub_accounts, %{work: [], personal: []})
      :ok
    end

    test "goes on from the cursor, and tells what is new once", ctx do
      wish = Ecto.UUID.generate()

      wishes = [
        %{"machine" => "", "wish" => wish, "filter" => %{}, "text" => true, "status" => "active"}
      ]

      assert {:ok, %{"login" => "robin"}} =
               Home.take("annex", :work, offer(%{"wishes" => wishes}))

      assert %{reader: "annex", connected: true, cursor: %{"at" => 7}, principal_id: "U-robin"} =
               mine()

      assert [%{machine: "annex", status: :active, text: true}] = Repo.all(Wish)
      assert [_soon] = jobs(mine().id)

      answers!(fn
        "events-check", %{"filter" => filter} -> %{"filter" => filter}
        "events-page", _ -> page()
      end)

      args = %{
        "provider" => "harbor",
        "filter" => %{"resources" => ["release-ops"], "text_any" => ["slow"]}
      }

      assert {:ok, subscription} = Events.subscribe(ctx.session, args)
      assert :ok = Events.read(mine().id)
      assert_received {:asked, "annex", "events-page", "work", asked}
      assert %{"cursor" => %{"at" => 7}, "principal" => "U-robin", "login" => "robin"} = asked
      # The words stay here.
      assert Enum.sort(asked["wanted"]) == [%{}, %{"resources" => ["release-ops"]}]
      assert %{status: :active} = Repo.reload!(subscription)
      stop_supervised!({:line, "annex"})

      answers!(fn "events-page", %{"cursor" => %{"at" => 8}} ->
        page(%{"events" => [row("old"), row("new")], "cursor" => %{"at" => 9}})
      end)

      assert :ok = Events.read(mine().id)
      assert heard(subscription) == ["new"]
      assert [_one] = all_enqueued(worker: EventWake)
      assert [%{machine: "annex", event: %{"key" => "new"}}] = Repo.all(Outgoing)
      assert mine().cursor == %{"at" => 9}
      # It is no login of this machine.
      assert [%{logins: []}] = Events.services()
    end

    test "an offer that comes twice changes nothing" do
      assert {:ok, _} = Home.take("annex", :work, offer())
      Repo.update_all(Source, set: [cursor: %{"at" => 20}])
      assert {:ok, %{"login" => "robin"}} = Home.take("annex", :work, offer())
      assert mine().cursor == %{"at" => 20}
      assert [_one] = Repo.all(Reader)
    end

    test "a place here that listened to the other machine goes on, with what waited there", ctx do
      # A workspace of its own, since other tests save these two names the other way round.
      kept = fn -> Repo.get_by!(Source, machine: "", workspace: "tidewater") end
      key = [provider: "harbor", workspace: "tidewater", domain: :work, machine: "annex"]
      old = Repo.insert!(struct!(Source, [login: "robin on annex", connected: true] ++ key))

      login = %{
        "provider" => "harbor",
        "workspace" => "tidewater",
        "login" => "robin",
        "filters" => []
      }

      answers!(fn
        "events", _ ->
          %{"logins" => [login]}

        "events-check", _ ->
          %{"filter" => %{}}

        "events-read", %{"wishes" => wishes} ->
          %{"events" => [], "ready" => Enum.map(wishes, & &1["id"])}
      end)

      args = %{"provider" => "harbor", "machine" => "annex"}
      assert {:ok, %{source_id: id} = subscription} = Events.subscribe(ctx.session, args)
      assert id == old.id
      assert :ok = Events.read(old.id)

      waits = row("waits", %{"id" => Ecto.UUID.generate(), "wishes" => [subscription.wish_id]})
      keys = [["waits", "2026-12-29T09:00:00.000000Z"]]

      assert {:ok, _} =
               Home.take(
                 "annex",
                 :work,
                 offer(%{"workspace" => "tidewater", "waiting" => [waits], "keys" => keys})
               )

      assert heard(subscription) == ["waits"]
      assert %{status: :active, source_id: now} = Repo.reload!(subscription)
      assert now == kept.().id
      refute Repo.reload!(old).connected
      stop_supervised!({:line, "annex"})

      answers!(fn "events-page", _ -> page(%{"events" => [row("waits"), row("next")]}) end)
      assert :ok = Events.read(kept.().id)
      assert heard(subscription) == ["next", "waits"]
    end

    test "saves nothing of a machine that does not answer, or whose answer came too late" do
      wishes = [
        %{"machine" => "", "wish" => Ecto.UUID.generate(), "filter" => %{}, "status" => "active"}
      ]

      assert {:ok, _} = Home.take("annex", :work, offer(%{"wishes" => wishes}))
      id = mine().id
      assert {:error, "annex is away." <> _} = Events.read(id)
      assert %{cursor: %{"at" => 7}, error: "annex is away." <> _} = mine()

      # Something else moved the source while annex read.
      answers!(fn "events-page", _ ->
        Repo.update_all(Source, inc: [version: 1])
        page(%{"events" => [row("late")]})
      end)

      assert :busy = Events.read(id)
      assert mine().cursor == %{"at" => 7}
      assert Repo.all(Outgoing) == []
    end

    test "keeps what came before a pause, and waits as long as the service says" do
      wishes = [
        %{"machine" => "", "wish" => Ecto.UUID.generate(), "filter" => %{}, "status" => "active"}
      ]

      assert {:ok, _} = Home.take("annex", :work, offer(%{"wishes" => wishes}))

      answers!(fn "events-page", _ ->
        page(%{"events" => [row("a")], "error" => "Harbor asked for a pause.", "wait" => 30})
      end)

      assert {:error, "Harbor asked for a pause."} = Events.read(mine().id)
      assert %{cursor: %{"at" => 8}, wait_until: %DateTime{}} = mine()
      assert [%{event: %{"key" => "a"}}] = Repo.all(Outgoing)
      assert_received {:asked, _, "events-page", _, _}
      assert :ok = Events.read(mine().id)
      refute_received {:asked, _, "events-page", _, _}
    end

    test "a second machine with the same person's login joins, and nobody else's does" do
      links!([%{}, %{"name" => "cabin"}])
      assert {:ok, _} = Home.take("annex", :work, offer())
      cabin = %{"login" => "robin-2", "cursor" => %{"at" => 1}}
      assert {:ok, %{"login" => "robin"}} = Home.take("cabin", :work, offer(cabin))
      assert %{reader: "annex", cursor: %{"at" => 7}} = mine()
      readers = Repo.all(from r in Reader, order_by: r.machine, select: {r.machine, r.login})
      assert readers == [{"annex", "robin"}, {"cabin", "robin-2"}]

      other = offer(%{"principal" => "U-sam"})
      assert {:error, "robin is somebody else on homebox."} = Home.take("cabin", :work, other)
    end

    test "a machine without a link for the domain gets no place there" do
      personal = %{"machine" => "cabin", "wish" => Ecto.UUID.generate(), "filter" => %{}}
      links!([%{}, %{"name" => "cabin", "allowed_domains" => ["personal"]}])
      assert {:ok, _} = Home.take("annex", :work, offer(%{"wishes" => [personal]}))
      assert Repo.all(Wish) == []
      put_env(Ontic.Instances.Config, name: "homebox", domains: [:work])
      assert {:error, "homebox is not for personal."} = Home.take("annex", :personal, offer())
    end
  end

  test "each end understands what the other one sends, and one event is told once", ctx do
    says([event("old")])
    subscription = active!(ctx.session, %{"text_any" => ["slow"]})
    Repo.update_all(Subscription, set: [echoes: 3])
    offer = give!()

    # First annex is the one that keeps it, and asks.
    says([event("old"), event("new", outside?: true)], %{"at" => 2})
    wanted = question(%{"wanted" => [%{}], "cursor" => %{"at" => 1}, "text" => true})
    assert {:ok, answer} = Home.tell_page("annex", :work, wanted)

    # Then this machine is, with what crossed the link and nothing else.
    Repo.delete_all(Source)
    offer!(fn _wanted, _cursor -> flunk("This machine has no login to read.") end)
    Ontic.TestEnv.put(:events_stub_accounts, %{work: [], personal: []})
    assert {:ok, %{"login" => "robin"}} = Home.take("annex", :work, offer)
    assert [%{status: :active, wish: wish, echoes: 3}] = Repo.all(Wish)
    assert wish == subscription.wish_id
    answers!(fn "events-page", _asked -> answer end)
    assert :ok = Events.read(mine().id)
    assert_received {:asked, "annex", "events-page", "work", asked}
    assert asked |> Map.keys() |> Enum.sort() == wanted |> Map.keys() |> Enum.sort()
    assert Map.delete(asked, "wanted") == Map.delete(wanted, "wanted")
    assert mine().cursor == %{"at" => 2}
    assert [%{event: %{"key" => "new", "wishes" => [^wish]} = told}] = Repo.all(Outgoing)
    assert told["text"] == "checkout-api is slow"
  end

  test "an edit, an event in several places and an own post cross as the service meant them",
       ctx do
    says([])
    active!(ctx.session)
    offer = give!()

    edit = event("edit", kind: "message.edited", asked_only?: true)
    filed = event("filed", resource: "deploy-log", places: ["deploy-log", "filter:7"])
    says([edit, filed, event("own", echo?: true)], %{"at" => 2})
    edits = %{"kinds" => ["message.edited"], "resources" => ["release-ops"]}
    filters = [edits, %{"resources" => ["release-ops"]}, %{"resources" => ["filter:7"]}]

    assert {:ok, answer} = Home.tell_page("annex", :work, question(%{"wanted" => filters}))

    Repo.delete_all(Source)
    offer!(fn _wanted, _cursor -> flunk("This machine has no login to read.") end)
    Ontic.TestEnv.put(:events_stub_accounts, %{work: [], personal: []})
    assert {:ok, _} = Home.take("annex", :work, offer)

    answers!(fn
      "events-check", %{"filter" => filter} -> %{"filter" => filter}
      "events-page", _ -> page()
    end)

    [edited, plain, saved] =
      for filter <- filters do
        args = %{"provider" => "harbor", "filter" => filter}
        assert {:ok, subscription} = Events.subscribe(ctx.session, args)
        subscription
      end

    assert :ok = Events.read(mine().id)
    stop_supervised!({:line, "annex"})
    answers!(fn "events-page", _asked -> answer end)
    assert :ok = Events.read(mine().id)
    assert heard(edited) == ["edit"]
    assert heard(plain) == []
    assert heard(saved) == ["filed"]
    assert %{echoes: 1} = Repo.reload!(plain)
  end

  test "a thread that moves hears the login where it is kept", ctx do
    thread! = fn ->
      triage = Ontic.Projects.get_by_slug("triage", as: :owner)
      {:ok, thread} = Threads.create(triage, %{title: "Release"}, by: :owner)
      thread
    end

    arrive! = fn row ->
      thread = thread!.()
      row = %{row | "id" => Ecto.UUID.generate(), "wish" => Ecto.UUID.generate()}
      {:ok, :ok} = Repo.transaction(fn -> Along.arrive!(thread, [row]) end)
      [%{status: :active} = came] = Events.of({:thread, thread.id})
      Repo.get!(Source, came.source_id)
    end

    says([])
    thread = thread!.()
    active!(session!(ctx.pm, %{thread_id: thread.id}))
    give!()

    # It leaves the machine that gave the login away, and names the one that keeps it.
    assert [row] = thread |> Along.pack("cabin") |> Jason.encode!() |> Jason.decode!()
    assert %{"machine" => "annex", "login" => "robin", "status" => "active"} = row

    # It comes to that machine from one that did not hear of it yet.
    assert %{machine: "annex", login: "robin on annex"} =
             arrive!.(%{row | "machine" => "homebox"})

    # It comes to the machine that keeps it.
    Repo.delete_all(Source)
    offer!(fn _wanted, _cursor -> flunk("This machine has no login to read.") end)
    assert {:ok, _} = Home.take("annex", :work, offer())
    assert arrive!.(%{row | "machine" => "homebox"}).id == mine().id
  end

  test "a place follows the login to a third machine, if there is a link", ctx do
    links!([%{}])
    offer!(fn _wanted, _cursor -> flunk("This machine has no login to read.") end)

    login = %{
      "provider" => "harbor",
      "workspace" => "tidewater",
      "login" => "robin",
      "filters" => []
    }

    answers!(fn
      "events", _ -> %{"logins" => [login]}
      "events-check", _ -> %{"filter" => %{}}
      "events-read", _ -> %{"kept_by" => "cabin", "login" => "robin"}
    end)

    args = %{"provider" => "harbor", "machine" => "annex"}
    assert {:ok, subscription} = Events.subscribe(ctx.session, args)

    assert {:error, "This machine has no peer named cabin." <> _} =
             Events.read(subscription.source_id)

    assert Repo.reload!(subscription).source_id == subscription.source_id

    # A place that work crosses to needs a link for both, since the login is not here.
    links!([%{}, %{"name" => "cabin"}])
    Repo.update!(Ecto.Changeset.change(subscription, crossing: true))
    assert {:error, "A watch brings work" <> _} = Events.read(subscription.source_id)
    Repo.update!(Ecto.Changeset.change(Repo.reload!(subscription), crossing: false))

    assert :ok = Events.read(subscription.source_id)
    now = Repo.get_by!(Source, machine: "cabin")
    assert Repo.reload!(subscription).source_id == now.id
    assert now.login == "robin on cabin"
    assert [_soon] = jobs(now.id)
  end
end
