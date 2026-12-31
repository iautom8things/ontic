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

  defp call(method, path \\ "", params \\ %{}, status \\ 200, key \\ "operator") do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer #{key}")
    |> dispatch(OnticWeb.AgentEndpoint, method, "/peer/v1/operator/events" <> path, params)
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
end
