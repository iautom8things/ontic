defmodule Ontic.SafetyTest do
  # What the Safety page reads: who runs free, what was allowed by name, and what links may do.
  use Ontic.DataCase, async: true

  @moduletag :runtime
  @moduletag spec: "ontic.web.shell.req.safety_page"

  import Ontic.ToolsHelpers, only: [session!: 2]

  alias Ontic.{Agents, Instances, OwnServers, Projects, Repo, Safety, Threads}
  alias Ontic.Workers.Worker

  defp unique(name), do: "#{name}-#{System.unique_integer([:positive])}"

  defp project!(name, domain, autonomy) do
    slug = unique(String.downcase(name))
    {:ok, project} = Projects.create(:owner, %{name: name, slug: slug, domain: domain})
    {:ok, project} = Projects.update_autonomy(:owner, project, autonomy)
    project
  end

  defp agent!(name, permission, more \\ %{}) do
    attrs = %{
      name: name,
      slug: unique(String.downcase(name)),
      kind: :chat,
      harness: :claude,
      profile: "work",
      model: "claude-sonnet-4-6",
      permission: permission
    }

    {:ok, %{agent: agent}} = Agents.create(:owner, Map.merge(attrs, more))
    agent
  end

  defp worker!(agent, permission, status) do
    ref = unique("harbor")

    {:ok, {_change, worker}} =
      Ontic.Ledger.transact({:system, :test}, "A worker", fn _change ->
        {:ok,
         Repo.insert!(%Worker{
           ticket_ref: ref,
           title: "Paint the shed",
           board: "/tmp/b",
           repo: "/tmp/b",
           status: status,
           permission: permission
         })}
      end)

    if status == :started,
      do: session!(agent, kind: :worker, ticket_ref: ref, mode: permission)

    worker
  end

  defp links!(entries) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))

    full =
      for {name, more} <- entries,
          do: Map.merge(%{name: name, ssh_target: "me@" <> name, allowed_domains: ~w(work)}, more)

    File.write!(path, Jason.encode!(full))
    File.chmod!(path, 0o600)
  end

  defp names(things), do: Enum.map(things, & &1.name)

  test "counts who runs free, each by its own pick" do
    %{free: before} = Safety.read()
    had = Map.new(before.others)

    free = agent!("Kip", :run_free)
    asks = agent!("Reed", :ask)

    for permission <- [:run_free, :ask],
        do: {:ok, _} = Threads.create_standalone(%{permission: permission}, by: :owner)

    worker!(asks, :run_free, :queued)
    worker!(asks, :run_free, :started)
    worker!(asks, :ask, :started)

    # Run free that the floor narrowed is gate-answered, and still runs free.
    session!(asks, kind: :helper, mode: :gate_answered)
    session!(free, kind: :helper, mode: :ask)
    session!(free, kind: :helper, mode: :run_free, status: :ended)

    %{free: free_now} = Safety.read()
    assert free_now.agents == before.agents + 1
    assert free_now.total == before.total + 2

    assert Map.new(free_now.others) == %{
             thread: Map.get(had, :thread, 0) + 1,
             worker: Map.get(had, :worker, 0) + 2,
             helper: Map.get(had, :helper, 0) + 1
           }
  end

  test "the Operator counts as its own chat runs, whatever its definition says" do
    Ontic.Ontology.Seeds.run!()
    operator = Ontic.Operator.agent()
    before = Safety.read().free.agents

    {:ok, %{agent: operator}} =
      Agents.update(:owner, operator, %{permission: :ask}, operator.version)

    assert Safety.read().free.agents == before

    session!(operator, mode: :ask)
    assert Safety.read().free.agents == before - 1
  end

  test "the nearest preset is Open only when more than half of the agents run free" do
    for {free, total, preset} <- [{8, 14, :open}, {7, 14, :standard}, {0, 0, :standard}],
        do: assert(Safety.closest(%{free: %{agents: free, total: total}}) == preset)
  end

  test "lists the projects and agents where the owner allowed it, and no one who only inherits it" do
    garden = project!("Garden", :personal, %{"jira_edit" => true, "routines_auto" => true})
    letters = project!("Letters", :personal, %{"cross_domain" => true})
    agent!("Kip", :ask, %{project_id: garden.id})
    reed = agent!("Reed", :ask, %{project_id: garden.id})
    {:ok, _} = Agents.update_autonomy(:owner, reed, %{"outside_agents" => true})
    {:ok, _} = Agents.update_autonomy(:owner, Agents.get(reed.id), %{"slack_post" => true})

    %{grants: grants} = Safety.read()
    assert %{kind: :project, name: "Garden", key: garden.slug} in grants.post
    assert %{kind: :agent, name: "Reed", key: reed.slug} in grants.post
    assert "Garden" in names(grants.routines)
    assert "Letters" in names(grants.domains)
    refute "Kip" in names(grants.post ++ grants.routines)

    {:ok, _} = Projects.archive(:owner, letters)
    refute "Letters" in names(Safety.read().grants.domains)
  end

  test "lists the default and each pick for the owner's MCP servers that is on" do
    assert Safety.read().servers == []
    kip = agent!("Kip", :ask)
    reed = agent!("Reed", :ask)
    {:ok, thread} = Threads.create_standalone(%{title: "Seed order"}, by: :owner)
    helper = session!(kip, kind: :helper, title: "Count the seeds")
    over = session!(kip, kind: :helper, status: :ended)

    for thing <- [
          {:agent, kip.id},
          {:thread, thread.id},
          {:helper, helper.id},
          {:helper, over.id}
        ],
        do: :ok = OwnServers.set(:owner, thing, true)

    :ok = OwnServers.set(:owner, {:agent, reed.id}, false)

    assert [
             %{kind: :agent, name: "Kip"},
             %{kind: :thread, name: "Seed order"},
             %{kind: :helper, name: "Count the seeds"}
           ] = Safety.read().servers

    :ok = OwnServers.set(:owner, :all, true)
    assert [%{kind: :all} | _picks] = Safety.read().servers
  end

  describe "links" do
    setup do
      Ontic.FleetStub.use_stub!()
      Ontic.TestEnv.put(Ontic.Terminals, on?: true)
      :ok
    end

    test "each has the rights that count, and those that cannot are left out" do
      none = %{may_call_here: false, spillover_here: true, whole_machine: true}

      links!([
        {"annex", %{allowed_domains: ~w(work personal)}},
        {"attic", none},
        {"harbor", %{may_start_here: false}}
      ])

      assert [annex, attic, harbor] = Safety.read().links
      assert annex.all?
      assert annex.rights == [:connect, :write, :ask, :start, :manage, :terminals]
      assert %{rights: [], all?: false} = attic
      assert %{rights: [:connect, :write, :ask], all?: false, shared?: false} = harbor

      Ontic.TestEnv.put(Ontic.Terminals, on?: false)
      assert [%{all?: true, rights: rights} | _rest] = Safety.read().links
      refute :terminals in rights
    end

    test "a shared project names the links of the other domain that can see it" do
      letters = project!("Letters", :personal, %{"linked_messages" => true})

      links!([
        {"annex", %{allowed_domains: ~w(work personal)}},
        {"attic", %{may_call_here: false}},
        {"harbor", %{shared_projects: "files"}}
      ])

      state = Safety.read()

      assert [%{links: [{"harbor", :files}]}] =
               for(s <- state.shared, s.project.id == letters.id, do: s)

      assert Enum.map(state.links, & &1.shared?) == [false, true, true]

      # A frame on annex names annex alone.
      framed = Safety.read("annex")
      assert names(framed.links) == ["annex"]
      assert Enum.all?(framed.shared, &(&1.links == []))

      # An archived project stays open to the link, so it stays here.
      {:ok, _} = Projects.archive(:owner, letters)
      assert letters.id in Enum.map(Safety.read().shared, & &1.project.id)
    end

    test "a list that cannot be read says so" do
      links!([])
      assert %{links: [], links_error: nil} = Safety.read()
      File.write!(Instances.peers_path(), "{")
      assert %{links: [], links_error: "is not valid JSON"} = Safety.read()
    end
  end
end
