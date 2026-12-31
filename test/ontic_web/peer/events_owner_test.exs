defmodule OnticWeb.Peer.EventsOwnerTest do
  # What the owner's page on a linked machine reads of the subscriptions here and does with them
  # (ontic.web.shell.req.linked_watches): only in the domains the link serves, at both ends.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.web.shell.req.linked_watches"

  import Ontic.EventsStub, only: [event: 2, install!: 1]

  alias Ontic.{Events, FleetStub, Instances, Projects, Repo, Threads, ToolsHelpers, Watches}

  setup do
    Ontic.TestEnv.put(Watches, ready: true)
    ToolsHelpers.clean_secrets(%{})
    seeded = ToolsHelpers.seed!()
    FleetStub.use_stub!()
    for scope <- [:operator, :agent_work], do: FleetStub.write_key!("annex", "#{scope}", scope)
    link!(["work"])
    says([])
    seeded
  end

  defp link!(domains) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    entry = %{name: "annex", ssh_target: "me@annex", allowed_domains: domains}
    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
  end

  defp says(events),
    do: install!(fn _wanted, _cursor -> {:ok, %{events: events, cursor: %{}, more?: false}} end)

  defp call(method, path \\ "", params \\ %{}, status \\ 200, key \\ "operator"),
    do: ask(method, "/events" <> path, params, status, key)

  defp ask(method, path, params \\ %{}, status \\ 200, key \\ "operator") do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer #{key}")
    |> dispatch(OnticWeb.AgentEndpoint, method, "/peer/v1/operator" <> path, params)
    |> json_response(status)
  end

  defp press(id, action, status \\ 200),
    do: call(:post, "", %{"id" => id, "action" => action}, status)

  defp thread!(domain) do
    {:ok, project} =
      Projects.create(:owner, %{
        name: "Quillfeather #{System.unique_integer([:positive])}",
        domain: domain
      })

    {:ok, thread} = Threads.create(project, %{title: "Watch the #{domain} things"}, by: :owner)
    thread
  end

  defp subscribe!(target, args \\ %{}) do
    {:ok, s} = Events.subscribe(target, :owner, Map.merge(%{"provider" => "harbor"}, args))
    :ok = Events.read(s.source_id)
    s
  end

  test "it answers the subscriptions of the link's domain with what they heard", %{pm: pm} do
    work = subscribe!({:thread, thread!(:work).id}, %{"filter" => %{"text_any" => ["slow"]}})
    subscribe!({:agent, pm.id})
    subscribe!({:thread, thread!(:personal).id}, %{"workspace" => "home"})

    # Work that wakes a personal thread is of both domains.
    crossing = %{"crossing" => true, "workspace" => "northstar"}
    subscribe!({:thread, thread!(:personal).id}, crossing)

    says([event("one", actor: "Sam")])
    :ok = Events.read(work.source_id)

    answer = call(:get)
    refute inspect(answer) =~ "personal"
    assert [of_pm, of_thread] = Enum.sort_by(answer["subscriptions"], & &1["title"])
    assert of_pm["title"] == pm.name
    assert of_thread["id"] == work.id
    assert of_thread["title"] == "Watch the work things"
    assert %{"provider" => "harbor", "workspace" => "northstar"} = of_thread["source"]
    assert %{"since" => 1, "delivery" => %{"status" => "waiting"}} = of_thread["heard"]

    assert %{"matches" => [found]} = call(:get, "/" <> work.id)
    assert %{"actor" => "Sam", "text" => "checkout-api is slow"} = found["record"]
    assert found["turn"] == nil

    # The other tab of Watches there shows their number.
    assert OnticWeb.LinkedSubscriptions.open_domains([:work]) == [:work, :work]

    # An agent's key opens none of it.
    call(:get, "", %{}, 403, "agent_work")
  end

  test "a tap pauses, resumes and ends one, and what is not shared reads as gone" do
    work = subscribe!({:thread, thread!(:work).id})
    private = subscribe!({:thread, thread!(:personal).id}, %{"workspace" => "home"})
    crossing = %{"crossing" => true, "workspace" => "northstar"}
    crossing = subscribe!({:thread, thread!(:personal).id}, crossing)

    assert press(work.id, "pause") == %{"done" => true}
    assert Repo.reload!(work).status == :paused
    press(work.id, "resume")
    assert Repo.reload!(work).status == :starting
    press(work.id, "end")
    assert %{status: :ended, end_reason: "unsubscribed"} = Repo.reload!(work)

    gone = press(Ecto.UUID.generate(), "end", 422)
    for s <- [private, crossing], do: assert(press(s.id, "end", 422) == gone)
    for s <- [private, crossing], do: assert(call(:get, "/" <> s.id, %{}, 422) == gone)
    assert Repo.reload!(private).status != :ended

    link!(["work", "personal"])
    assert length(call(:get)["subscriptions"]) == 3
    press(private.id, "end")
    assert Repo.reload!(private).status == :ended
    assert %{"error" => _} = press(crossing.id, "explode", 422)
  end

  test "Change there sets the filter and the times, and refuses what is no filter" do
    work = subscribe!({:thread, thread!(:work).id})
    private = subscribe!({:thread, thread!(:personal).id}, %{"workspace" => "home"})

    change = fn id, fields, status ->
      call(:post, "", Map.merge(%{"id" => id, "action" => "change"}, fields), status)
    end

    filter = %{"text_any" => ["slow"], "kinds" => []}
    until = DateTime.utc_now() |> DateTime.add(1, :hour) |> DateTime.truncate(:second)
    fields = %{"filter" => filter, "muted_until" => DateTime.to_iso8601(until)}
    assert %{"filter" => %{"text_any" => ["slow"]} = now} = change.(work.id, fields, 200)
    assert map_size(now) == 1
    assert %{filter: ^now, muted_until: %DateTime{}, expires_at: nil} = Repo.reload!(work)

    change.(work.id, %{"muted_until" => nil}, 200)
    assert %{filter: ^now, muted_until: nil} = Repo.reload!(work)

    for bad <- [%{"filter" => %{"kinds" => "all"}}, %{"filter" => "x"}, %{"expires_at" => "soon"}],
        do: assert(%{"error" => _} = change.(work.id, bad, 422))

    gone = change.(Ecto.UUID.generate(), fields, 422)
    assert change.(private.id, fields, 422) == gone
  end

  describe "the logins here" do
    @describetag spec: "ontic.web.shell.req.linked_logins"

    @login %{"provider" => "harbor", "workspace" => "northstar", "login" => "robin"}
    @work Map.put(@login, "domain", "work")
    @private %{@work | "workspace" => "home", "domain" => "personal"}

    defp turn(login, on?, status \\ 200),
      do: ask(:post, "/event_logins", Map.put(login, "on", on?), status)

    test "stand with their state, and only those of the link's domain" do
      assert %{"services" => [%{"provider" => "harbor", "logins" => [login]}]} =
               answer = ask(:get, "/event_logins")

      refute inspect(answer) =~ "personal"
      assert %{"workspace" => "northstar", "on" => true, "direct" => false} = login

      link!(["work", "personal"])
      assert %{"services" => [%{"logins" => [_, _, _]}]} = ask(:get, "/event_logins")

      ask(:get, "/event_logins", %{}, 403, "agent_work")
    end

    test "a service without a login is told only over a link for both domains" do
      Ontic.TestEnv.put(:events_stub_accounts, %{work: [], personal: []})
      Ontic.TestEnv.put(:events_stub_missing, {:absent, "There is no login at all."})
      for s <- Events.connected(), do: Events.disconnect(s.id)
      assert %{"services" => []} = ask(:get, "/event_logins")

      link!(["work", "personal"])

      assert %{"services" => [%{"logins" => [], "missing" => %{"words" => "There is no" <> _}}]} =
               ask(:get, "/event_logins")

      # That the service cannot be asked says nothing of who has a login there.
      link!(["work"])
      Ontic.TestEnv.put(:events_stub_missing, {:failing, "It does not answer."})

      assert %{"services" => [%{"missing" => %{"kind" => "failing"}}]} =
               ask(:get, "/event_logins")
    end

    test "a tap turns one off and on, and one of the other domain reads as gone" do
      on? = fn -> Enum.any?(Events.connected(), &(&1.workspace == "northstar")) end
      turn(@work, false)
      refute on?.()
      turn(@work, true)
      assert on?.()

      gone = turn(%{@work | "workspace" => "nowhere"}, true, 422)

      for turn_on? <- [true, false],
          do: assert(turn(@private, turn_on?, 422) == gone)

      assert Enum.any?(Events.connected(), &(&1.workspace == "home"))
      ask(:post, "/event_logins", Map.put(@work, "on", true), 403, "agent_work")
    end

    test "a tap turns its direct messages on and off, never for the other domain or an agent" do
      direct? = fn workspace ->
        Enum.find(Events.connected(), &(&1.workspace == workspace)).include_direct
      end

      for on? <- [true, false, true] do
        ask(:post, "/event_logins", Map.put(@work, "direct", on?))
        assert direct?.("northstar") == on?
      end

      gone =
        ask(:post, "/event_logins", Map.put(%{@work | "workspace" => "x"}, "direct", true), 422)

      assert ask(:post, "/event_logins", Map.put(@private, "direct", true), 422) == gone
      refute direct?.("home")

      ask(:post, "/event_logins", Map.put(@work, "direct", false), 403, "agent_work")
      assert direct?.("northstar")
    end

    test "a tap turns text from outside authors on and off, never for the other domain or an agent" do
      id = fn workspace -> Enum.find(Events.connected(), &(&1.workspace == workspace)).id end
      tap = &%{"id" => &1, "outside_text" => &2}
      work = id.("northstar")

      for on? <- [true, false, true] do
        ask(:post, "/event_logins", tap.(work, on?))
        assert %{"told" => [%{"id" => ^work, "on" => ^on?}]} = ask(:get, "/event_logins")
      end

      gone = ask(:post, "/event_logins", tap.(Ecto.UUID.generate(), true), 422)
      assert ask(:post, "/event_logins", tap.(id.("home"), true), 422) == gone
      refute Enum.find(Events.connected(), &(&1.workspace == "home")).outside_text

      ask(:post, "/event_logins", tap.(work, false), 403, "agent_work")
      assert Enum.find(Events.connected(), &(&1.id == work)).outside_text
    end

    test "one names its places, and one of the other domain reads as gone" do
      assert %{"resources" => ["release-ops", "deploy-log"], "kinds" => [_ | _]} =
               ask(:get, "/event_choices", @work)

      gone = ask(:get, "/event_choices", %{@work | "workspace" => "nowhere"}, 422)
      assert ask(:get, "/event_choices", @private, 422) == gone
    end

    test "the owner there subscribes an agent here to a login here" do
      thread = thread!(:work)
      wish = Map.merge(@login, %{"here" => true, "filter" => %{"resources" => ["release-ops"]}})
      assert %{"status" => _} = ask(:post, "/threads/#{thread.id}/events", wish)

      assert [%{source: %{machine: ""}, target_id: target_id}] = Events.list()
      assert target_id == thread.id
    end
  end
end
