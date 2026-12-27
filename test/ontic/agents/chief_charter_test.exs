defmodule Ontic.Agents.ChiefCharterTest do
  # The chief of staff's charter, and how it reaches a chief that was seeded
  # with an older text (ontic.agents.seed_chief_of_staff).
  # async: false -- truncates baseline seeds to seed an older chief from scratch
  use Ontic.DataCase, async: false

  @moduletag :agents

  alias Ontic.{Agents, Domains, Instances, Ledger, Ontology, Repo, Tools}
  alias Ontic.Agents.{ChiefCharter, Seeds}

  @workers ~w(workers.start workers.status workers.read workers.message workers.stop)

  setup do
    truncate_seeds!()
    Ontic.TestEnv.put(Ontic.Identity, display_name: "Rae")
    :ok
  end

  # Seeded texts of earlier builds, for the name the owner had then. The first
  # one of Home is known only by its digest.
  defp old(:home, name),
    do:
      "You are #{name}'s chief of staff. You see every project, work and personal,\nand keep them ahead of what waits on them: status, projects and agents. You\nchange the look when they ask. Cite ontology facts with their [[f-...]]\nmarkers.\n"

  defp old(:starter, name),
    do:
      "You are the chief of staff. You keep #{name} ahead of what waits on them:\nstatus, projects and agents. You change the look when they ask. Cite ontology\nfacts with their [[f-...]] markers.\n"

  # The first charter, which told the chief to find another machine's lead by hand.
  defp first_charter(set, name) do
    was = Ontic.Env.get(Ontic.Identity, [])
    Ontic.TestEnv.put(Ontic.Identity, if(name, do: [display_name: name], else: []))

    text =
      String.replace(
        ChiefCharter.text(set),
        ~r/^- `status_project` lists in `linked`.* with `lead` true\./m,
        "- `status_project` knows this machine only. For a project on another machine, find its lead's thread with `status_threads` and `instance`, and send to `<machine>/<to>`."
      )

    Ontic.TestEnv.put(Ontic.Identity, was)
    text
  end

  # A chief as an earlier build seeded it: the old text, and no word on tools_off.
  defp seed_old!(text, actor \\ {:system, :seeds}) do
    Instances.local!()
    Domains.seed!()
    [chief | _] = Seeds.definitions(nil, :home)

    {:ok, %{agent: agent}} =
      Agents.create(actor, chief |> Map.delete(:tools_off) |> Map.put(:instructions, text))

    agent
  end

  defp change!(attrs, actor \\ :owner) do
    chief = chief()
    {:ok, _} = Agents.update(actor, chief, attrs, chief.version)
  end

  defp seed!(set \\ :home), do: Seeds.run!(nil, set)
  defp chief, do: Agents.get("chief-of-staff")
  defp version, do: Agents.current_version(chief())
  defp held, do: Tools.held(version(), :chat)
  defp changes, do: Repo.aggregate(Ledger.Change, :count)

  @tag spec: "ontic.agents.seed_chief_of_staff"
  test "an old seeded text becomes today's charter once, also under another name" do
    for {wording, name} <- [
          home: "Rae",
          home: "Sam O'Neil's Team",
          starter: "the owner",
          starter: "Kim"
        ] do
      truncate_seeds!()
      seed_old!(old(wording, name))
      assert "workers.start" in held()

      seed!()
      assert version().instructions == ChiefCharter.text(:home)
      assert version().instructions =~ "You are Rae's chief of staff."
      assert @workers -- held() == @workers

      before = {chief().version, changes()}
      seed!()
      assert {chief().version, changes()} == before
    end
  end

  @tag spec: "ontic.agents.seed_chief_of_staff"
  test "eleven versions with the owner's own picks still take it, and every pick stays" do
    seed_old!(old(:home, "Kim"))
    for n <- 1..6, do: change!(%{model: "model-#{n}"}, {:system, :seeds})
    change!(%{permission: :ask})
    change!(%{model: "sonnet"})
    change!(%{mcpd_mounts: []})
    change!(%{tools: version().tools -- ["helpers.*"]})
    assert chief().version == 11
    refute "helpers.ask" in held()
    was = version()

    seed!()
    now = version()
    assert now.n == 12
    assert now.instructions == ChiefCharter.text(:home)

    for field <- ~w(permission model mcpd_mounts tools harness profile autonomy)a,
        do: assert(Map.get(now, field) == Map.get(was, field))

    # What the owner switched off stays off, next to the workers.
    refute "helpers.ask" in held()
    assert @workers -- held() == @workers
    assert "flows.start" in held()
  end

  @tag spec: "ontic.agents.seed_chief_of_staff"
  test "one edited version in between, or an edited text now, keeps the chief as it is" do
    seed_old!(old(:home, "Rae"))
    change!(%{instructions: "Keep notes short."})
    {:ok, _} = Agents.restore_version(:owner, chief(), 1, 2)
    before = version()
    seed!()
    assert version() == before

    truncate_seeds!()
    seed_old!(old(:home, "Rae") <> "Be brief.\n")
    seed!()
    assert version().instructions == old(:home, "Rae") <> "Be brief.\n"
    assert "workers.start" in held()
  end

  @tag spec: "ontic.agents.seed_chief_of_staff"
  test "a Restore of the old text holds after the next seed runs" do
    seed_old!(old(:home, "Rae"))
    seed!()
    {:ok, _} = Agents.restore_version(:owner, chief(), 1, chief().version)
    n = chief().version

    for _ <- 1..2, do: seed!()
    assert chief().version == n
    assert version().instructions == old(:home, "Rae")
  end

  @tag spec: "ontic.agents.seed_chief_of_staff"
  test "the first charter becomes today's under any name, alone or after an older text" do
    for name <- ["Rae", "Sam O'Neil's Team", "Al"], older? <- [false, true] do
      truncate_seeds!()
      seed_old!(if(older?, do: old(:home, name), else: first_charter(:home, name)))
      if older?, do: change!(%{instructions: first_charter(:home, name)}, {:system, :seeds})
      assert version().instructions =~ "`status_project` knows this machine only."

      seed!()
      assert version().instructions == ChiefCharter.text(:home)
      assert version().instructions =~ "`status_project` lists in `linked` the other machines"

      before = {chief().version, changes()}
      seed!()
      assert {chief().version, changes()} == before
    end

    for name <- [nil, "Kim"], do: assert(ChiefCharter.seeded?(first_charter(:starter, name)))
  end

  @tag spec: "ontic.agents.seed_chief_of_staff"
  test "a workers tool the owner switched on again after the first charter stays on" do
    seed_old!(first_charter(:home, "Rae"))
    change!(%{tools_off: @workers}, {:system, :seeds})
    change!(%{tools_off: @workers -- ["workers.status"]})
    seed!()
    assert version().instructions == ChiefCharter.text(:home)
    assert "workers.status" in held()
    refute "workers.start" in held()
  end

  @tag spec: "ontic.agents.seed_chief_of_staff"
  test "a first charter the owner changed, or an older text restored over it, stays" do
    edited = first_charter(:home, "Rae") <> "- Be brief.\n"
    seed_old!(first_charter(:home, "Rae"))
    change!(%{instructions: edited})
    seed!()
    assert version().instructions == edited

    truncate_seeds!()
    seed_old!(old(:home, "Rae"))
    change!(%{instructions: first_charter(:home, "Rae")}, {:system, :seeds})
    {:ok, _} = Agents.restore_version(:owner, chief(), 1, 2)
    seed!()
    assert version().instructions == old(:home, "Rae")
  end

  @tag spec: "ontic.agents.seed_chief_of_staff"
  test "a chief on a Work host is left alone" do
    seed_old!(old(:home, "Rae"), :owner)
    before = version()
    seed!(:work)
    assert version() == before
  end

  @tag spec: ["ontic.agents.seed_chief_of_staff", "ontic.agents.starter_activation"]
  test "a Starter chief the owner's first message made takes the neutral charter at boot" do
    Ontic.TestEnv.put(Ontic.Instances.Config,
      id: "0193a000-0000-7000-8000-000000000303",
      name: "starter-one",
      domains: [:personal],
      seed_set: :starter,
      enabled_harnesses: [:claude, :codex],
      default_domain_focus: :personal
    )

    Ontic.TestEnv.put(Ontic.Runtime.Profiles, check_installed: false)
    :ok = Ontology.Seeds.run!()

    [fresh | _] = Seeds.starter_definitions(harness: :codex, profile: "default")
    assert fresh.slug == "chief-of-staff"
    assert fresh.instructions == ChiefCharter.text(:starter)
    assert @workers -- Tools.held(fresh, :chat) == @workers

    # As the owner's first message made it on an earlier build, under no name.
    older = %{Map.delete(fresh, :tools_off) | instructions: old(:starter, "the owner")}
    {:ok, _} = Agents.create(:owner, older)
    {:ok, _} = Seeds.activate_starter(:owner, harness: :codex, profile: "default")
    change!(%{model: "gpt-other"})
    assert "workers.start" in held()

    :ok = Ontology.Seeds.run!()
    assert version().instructions == ChiefCharter.text(:starter)
    assert version().model == "gpt-other"
    assert version().permission == :ask
    assert @workers -- held() == @workers

    before = changes()
    :ok = Ontology.Seeds.run!()
    assert changes() == before
  end

  @tag spec: "ontic.agents.seed_chief_of_staff"
  test "both charters name only tools the seeded chief holds, and fit their host" do
    homes = Seeds.definitions(nil, :home)
    starters = Seeds.starter_definitions(harness: :codex, profile: "default")

    for {definitions, set} <- [{homes, :home}, {starters, :starter}] do
      definition = Enum.find(definitions, &(&1.slug == "chief-of-staff"))
      held = Tools.held(definition, :chat)
      names = Enum.map(Tools.all(), & &1.name)
      granted = for name <- names, Tools.grants?(held, name), do: String.replace(name, ".", "_")
      every = Enum.map(names, &String.replace(&1, ".", "_"))

      named =
        ~r/`([a-z_]+)`/
        |> Regex.scan(ChiefCharter.text(set), capture: :all_but_first)
        |> List.flatten()
        |> Enum.filter(&(&1 in every))
        |> Enum.uniq()

      assert length(named) > 10
      assert named -- (granted ++ ~w(remember recall)) == []
      assert @workers -- held == @workers
      refute ChiefCharter.text(set) =~ ~r/workers_|flows_|bw_|pr_watch|outbox|\{\{/
      refute ChiefCharter.seeded?(ChiefCharter.text(set))
    end

    assert ChiefCharter.text(:home) =~ "You can read Slack"
    refute ChiefCharter.text(:starter) =~ "You can read Slack"
    Ontic.TestEnv.put(Ontic.Identity, [])
    assert ChiefCharter.text(:starter) =~ "You keep the owner ahead of what waits on them"
  end
end
