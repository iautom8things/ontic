defmodule Ontic.Safety.PresetsTest do
  # A preset sets what its plan showed and nothing else, takes back under Locked what was allowed by
  # name, and is saved only once all of it took.
  # async: false -- it writes every agent, the seeded ones too, and the gate's table.
  use Ontic.RuntimeCase, async: false

  @moduletag :runtime
  @moduletag spec: "ontic.web.shell.req.safety_presets"

  alias Ontic.{
    Agents,
    FleetStub,
    Instances,
    OwnServers,
    Projects,
    Repo,
    Runtime,
    Safety,
    Settings
  }

  alias Ontic.{Terminals, Threads, ToolsHelpers}
  alias Ontic.Domains.Crossing
  alias Ontic.Fleet.{Links, Manager, Peer}
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Safety.{AskFirst, Presets, Switches}
  alias Ontic.Sessions.Session

  setup do
    FleetStub.use_stub!()
    Ontic.TestEnv.put(Terminals, backends: [])
    # Tests before this one allow sessions that never ran, and only a session's end clears that.
    :ok = Rows.take_allowed_back()
  end

  defp saved, do: Map.take(Settings.Resolve.export(), ~w(permission safety_preset))
  defp set(preset), do: Presets.set(:owner, Presets.plan(preset))
  defp autonomy(%Agents.Agent{id: id}), do: Agents.current_version(Agents.get(id)).autonomy
  defp autonomy(%Projects.Project{id: id}), do: Projects.get(id, as: :owner).autonomy

  defp project!(name, autonomy) do
    slug = "#{String.downcase(name)}-#{System.unique_integer([:positive])}"
    {:ok, project} = Projects.create(:owner, %{name: name, slug: slug, domain: :personal})
    {:ok, project} = Projects.update_autonomy(:owner, project, autonomy)
    project
  end

  defp agent!(autonomy \\ %{}) do
    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        name: "Kip",
        slug: "kip-#{System.unique_integer([:positive])}",
        kind: :chat,
        harness: :claude,
        profile: "work",
        model: "opus",
        permission: :run_free
      })

    {:ok, %{agent: agent}} = Agents.update_autonomy(:owner, agent, autonomy)
    agent
  end

  defp links!(entries) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))

    full =
      for {name, more} <- entries do
        Map.merge(
          %{
            "name" => name,
            "ssh_target" => "me@" <> name,
            "allowed_domains" => ["work", "personal"]
          },
          more
        )
      end

    File.write!(path, Jason.encode!(full))
    File.chmod!(path, 0o600)
  end

  defp entry(name) do
    Instances.peers_path() |> File.read!() |> Jason.decode!() |> Enum.find(&(&1["name"] == name))
  end

  test "each preset sets its switches, and Standard and Open leave what was allowed by name" do
    garden = project!("Garden", %{"slack_post" => true})
    links!([{"annex", %{}}])

    assert :ok = set(:standard)
    assert saved() == %{"permission" => "ask", "safety_preset" => "standard"}
    state = Safety.read()
    assert %{preset: :standard, free: %{agents: 0, others: []}, ask_first?: true} = state
    assert %{terminals?: true, new_links?: true, setup_pages?: true, links_allow?: true} = state
    assert state.linked_facts?
    assert Presets.differs(state) == []

    assert :ok = set(:open)
    assert saved() == %{"permission" => "run_free", "safety_preset" => "open"}
    assert %{preset: :open, free: %{agents: n, total: n}, linked_facts?: true} = Safety.read()
    assert autonomy(garden)["slack_post"]

    assert :ok = set(:locked)
    assert saved() == %{"permission" => "ask", "safety_preset" => "locked"}
    state = Safety.read()
    assert %{preset: :locked, free: %{agents: 0, others: []}, ask_first?: false} = state

    assert %{terminals?: false, new_links?: false, setup_pages?: false, links_allow?: false} =
             state

    refute state.linked_facts?
    assert Presets.differs(state) == []

    # Going back gives nothing back.
    assert :ok = set(:open)
    refute autonomy(garden)["slack_post"]
    refute Safety.read().links_allow?
  end

  test "Locked takes back every grant, pick and yes, and keeps a no", %{seeded: s} do
    lists = %{"slack_channels" => ["C1"], "jira_edit" => false}
    garden = project!("Garden", Map.merge(lists, %{"slack_post" => true, "cross_domain" => true}))
    letters = project!("Letters", %{"linked_messages" => true, "routines_auto" => true})
    {:ok, _} = Projects.archive(:owner, letters)
    kip = agent!(%{"outside_agents" => true, "slack_reply" => false})
    {:ok, thread} = Threads.create_standalone(%{permission: :run_free}, by: :owner)
    :ok = OwnServers.set(:owner, :all, true)
    :ok = OwnServers.set(:owner, {:thread, thread.id}, true)
    :ok = OwnServers.set(:owner, {:agent, s.pm.id}, false)

    plan = Presets.plan(:locked)
    assert {:thread, thread.id} in plan.work
    assert kip.id in plan.agents
    refute plan.yes?

    assert Enum.sort(for(one <- plan.allowed, do: {one.name, one.rows})) == [
             {"Garden", [:post, :domains]},
             {"Kip", [:programs]},
             {"Letters", [:shared, :routines]}
           ]

    assert :ok = Presets.set(:owner, plan)
    assert autonomy(garden) == lists
    assert autonomy(letters) == %{}
    assert autonomy(kip) == %{"slack_reply" => false}
    assert OwnServers.picked_on() == []
    assert OwnServers.state([{:agent, s.pm.id}, :all]).pick == false
    assert Threads.get(thread.id).permission == :ask
  end

  test "Locked takes back what was allowed for a session or a thread, and a live session asks", %{
    seeded: s
  } do
    live = start!(agent!(), kind: :chat)
    :ok = Rows.allow_session!(live, "Bash:make")
    :ok = Rows.allow_cross_domain!(live, :work)
    assert Rows.point_once?(live, "open", "call-1")
    :ok = Crossing.agreed!(ToolsHelpers.session!(s.pm, %{status: :ended}))

    plan = Presets.plan(:locked)
    assert plan.yes?
    # A yes that came after the owner read the list is not theirs to lose unseen.
    assert {:changed, _now} = Presets.set(:owner, %{plan | yes?: false})
    assert Rows.any_allowed?()

    assert :ok = Presets.set(:owner, plan)
    refute Rows.any_allowed?()
    refute Rows.cross_domain_allowed?(live, :work)
    # It was sent to the desktop driver once, which is no yes.
    refute Rows.point_once?(live, "open", "call-2")
    # Not even a caution stays, so an older message is no new yes.
    refute Repo.exists?(Crossing)
    assert Runtime.info(live).mode == :ask
  end

  test "Locked drops a caution that waits for a yes, with nothing else allowed" do
    asked = %Crossing{thread: "thread:seeds", asked_at: DateTime.utc_now()}
    Repo.insert!(asked)
    assert :ok = set(:standard)
    assert Repo.exists?(Crossing)

    plan = Presets.plan(:locked)
    refute plan.yes?
    assert :ok = Presets.set(:owner, plan)
    refute Repo.exists?(Crossing)
  end

  test "Locked writes a no for every right of a link, and puts away the key of an unknown machine" do
    had = %{"may_call_here" => true, "may_write_here" => true}

    links!([
      {"annex", %{"shared_projects" => "full", "spillover_here" => true}},
      {"harbor", %{"enabled" => false, "may_call_here" => false, "before_off" => had}}
    ])

    for {name, scope} <- [{"annex", :operator}, {"attic", :operator}, {"attic", :agent_work}],
        do: FleetStub.write_key!(name, "key", scope)

    :ok = Manager.subscribe()
    plan = Presets.plan(:locked)
    assert Map.keys(plan.links) == ["annex", "harbor"]
    assert plan.manage == ["annex"]
    assert plan.strays == ["attic"]

    assert :ok = Presets.set(:owner, plan)
    # Its sockets and setup pages here hear of it.
    assert_received :links_changed

    for name <- ~w(annex harbor) do
      for right <- ~w(may_call_here may_write_here may_ask_here may_start_here spillover_here
                      whole_machine may_terminal_here),
          do: assert(entry(name)[right] == false, right)

      assert entry(name)["terminals_off"]
      refute Map.has_key?(entry(name), "before_off")
    end

    assert %{"shared_projects" => "full", "allowed_domains" => ["work", "personal"]} =
             entry("annex")

    assert entry("harbor")["enabled"] == false
    assert File.exists?(Peer.key_path("annex"))
    for scope <- [:operator, :agent_work], do: refute(File.exists?(Peer.key_path("attic", scope)))
  end

  test "a list that changed sets nothing, and work that ended is no change" do
    garden = project!("Garden", %{"slack_post" => true})
    {:ok, thread} = Threads.create_standalone(%{permission: :run_free}, by: :owner)
    {:ok, other} = Threads.create_standalone(%{permission: :run_free}, by: :owner)
    plan = Presets.plan(:locked)
    before = saved()

    # Allowed more, and one made to ask by hand.
    {:ok, _} =
      Projects.update_autonomy(:owner, garden, %{"slack_post" => true, "cross_domain" => true})

    assert {:changed, now} = Presets.set(:owner, plan)
    assert [%{rows: [:post, :domains]}] = now.allowed
    {:ok, _} = Ontic.Repo.update(Ecto.Changeset.change(Threads.get(other.id), permission: :ask))
    assert {:changed, now} = Presets.set(:owner, now)
    assert saved() == before
    assert autonomy(garden)["slack_post"]
    assert Terminals.on?()

    {:ok, _} = Threads.archive(Threads.get(thread.id))
    assert :ok = Presets.set(:owner, now)
    assert saved()["safety_preset"] == "locked"
  end

  test "a grant that is not as it was stays, in the step of its write" do
    garden = project!("Garden", %{"slack_post" => true})
    was = garden.autonomy

    {:ok, _} =
      Projects.update_autonomy(:owner, garden, %{"slack_post" => true, "jira_edit" => true})

    assert {:error, :changed} = Projects.update_autonomy(:owner, garden, %{}, was: was)
    assert autonomy(garden)["jira_edit"]

    :ok = OwnServers.set(:owner, :all, false)
    assert {:error, :changed} = OwnServers.set(:owner, :all, nil, was: true)
    assert OwnServers.state([:all]).pick == false

    links!([{"annex", %{"may_ask_here" => false}}])
    {:ok, %{"annex" => said}} = Links.said()
    links!([{"annex", %{"may_ask_here" => true}}])
    assert {:error, :changed} = Links.take_back("annex", said)
    assert entry("annex")["may_ask_here"]
    FleetStub.write_key!("annex", "key", :operator)
    assert {:error, :changed} = Links.put_away("annex")
    assert File.exists?(Peer.key_path("annex"))
  end

  test "what did not take is named, the preset is not saved, and trying again sets the rest" do
    links!([{"annex", %{}}])
    path = Instances.peers_path()
    good = File.read!(path)
    File.write!(path, "{")

    assert {:left, left} = set(:locked)
    assert left.unread =~ "is not valid"
    assert left.switches == [] and left.agents == []
    assert saved()["safety_preset"] == "by_hand"
    # A key is no stray while nobody can read who is linked.
    assert left.strays == []

    File.write!(path, good)
    # The link can be read now, so the list is another one.
    assert {:changed, now} = Presets.set(:owner, left)
    assert Map.keys(now.links) == ["annex"]
    assert :ok = Presets.set(:owner, now)
    assert saved()["safety_preset"] == "locked"
  end

  test "a live session that the gate still lets run free counts, and is made to ask" do
    :ok = AskFirst.switch(:owner, false)
    agent = agent!()
    live = start!(agent, kind: :chat)
    session = Repo.get(Session, live)
    assert AskFirst.runs_free?(session)

    # Its records say that it asks, as after a change that the session did not hear.
    {:ok, _} = Agents.update(:owner, agent, %{permission: :ask}, agent.version)
    Repo.update!(Ecto.Changeset.change(session, mode: :ask))
    assert Presets.plan(:standard).work == [{:chat, agent.id}]
    assert :ok = set(:standard)
    refute AskFirst.runs_free?(session)
  end

  test "a changed switch differs, a thread that asks under Open does not, and only the owner sets one" do
    {:ok, thread} = Threads.create_standalone(%{permission: :run_free}, by: :owner)
    :ok = set(:open)
    {:ok, _} = Repo.update(Ecto.Changeset.change(Threads.get(thread.id), permission: :ask))
    :ok = Switches.switch(:owner, :new_links, false)
    assert Presets.differs(Safety.read()) == [:new_links]
    # So setting it back leaves that thread alone.
    assert %{agents: [], work: [], switches: [new_links: true]} = Presets.plan(:open)
    assert :ok = set(:open)
    assert Threads.get(thread.id).permission == :ask

    # The same for facts of linked machines.
    :ok = Switches.switch(:owner, :linked_facts, false)
    assert Presets.differs(Safety.read()) == [:linked_facts]
    assert %{switches: [linked_facts: true]} = back = Presets.plan(:open)
    assert :ok = Presets.set(:owner, back)
    assert Switches.on?(:linked_facts)

    plan = Presets.plan(:locked)
    assert {:error, :owner_only} = Presets.set({:system, :test}, plan)
    assert saved()["safety_preset"] == "open"
  end
end
