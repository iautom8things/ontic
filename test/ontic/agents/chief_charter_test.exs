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

  # The fourth charter, whose tools for what waits, runs and is used up knew one machine only,
  # by what the fifth one changed.
  @fifth [
    {"`status_waiting`, `status_workers`, `status_sessions` and `status_usage` take `instance` too. ",
     ""}
  ]

  # The third charter, which knew no pull requests, by what the fourth one changed.
  @fourth [
    {~r/^- `pr_status` is the Pull requests page.*\n/m, ""},
    {"The other tools whose names start with `status_` answer for this machine only.",
     "Your other status tools answer for this machine only."},
    {"`pr_status` shows which watched pull requests are open or merged. Take the rest from the project's PM and say so.",
     "Your tools do not show these states, so take them from the project's PM and say so."}
  ]

  # The second charter, which said "lead" for a project's PM, by what the third one changed.
  # That it is the very text of those builds shows in its digest (`seeded?/1`).
  @third [
    {"bring each request to the PM of the right project",
     "bring each request to the lead of the right project"},
    {"Each project has a PM who runs its work.", "Each project has a lead who runs its work."},
    {"and what its PM should hear.", "and what its lead should hear."},
    {"that the project has no PM yet.", "that the project has no lead yet."},
    {"All work on a project goes to its PM, small",
     "All work on a project goes to its lead, small"},
    {"each with the `to` of its PM there.", "each with the `to` of its lead there."},
    {"That does not tell the PM anything, so send the PM a message for what the PM must do.",
     "That does not tell the lead anything, so send the lead a message for what the lead must do."},
    {"and its PM is made with it. Say both, and when the answer says it has no PM, say why.",
     "and it has no lead yet. Say both."},
    {"so take them from the project's PM and say so.",
     "so take them from the project's lead and say so."}
  ]

  defp fourth_charter(set, name) do
    was = Ontic.Env.get(Ontic.Identity, [])
    Ontic.TestEnv.put(Ontic.Identity, if(name, do: [display_name: name], else: []))
    text = before(ChiefCharter.text(set), @fifth)
    Ontic.TestEnv.put(Ontic.Identity, was)
    text
  end

  defp third_charter(set, name), do: set |> fourth_charter(name) |> before(@fourth)
  defp second_charter(set, name), do: set |> third_charter(name) |> before(@third)

  defp before(text, changes) do
    Enum.reduce(changes, text, fn {now, before}, text ->
      assert text =~ now
      String.replace(text, now, before)
    end)
  end

  # The first charter, which told the chief to find another machine's lead by hand.
  defp first_charter(set, name) do
    String.replace(
      second_charter(set, name),
      ~r/^- `status_project` lists in `linked`.* with `lead` true\./m,
      "- `status_project` knows this machine only. For a project on another machine, find its lead's thread with `status_threads` and `instance`, and send to `<machine>/<to>`."
    )
  end

  # A chief as an earlier build seeded it: the old text, and no word on tools_off.
  defp seed_old!(text, actor \\ {:system, :seeds}, without \\ []) do
    Instances.local!()
    Domains.seed!()
    [chief | _] = Seeds.definitions(nil, :home)

    {:ok, %{agent: agent}} =
      Agents.create(
        actor,
        chief
        |> Map.delete(:tools_off)
        |> Map.merge(%{instructions: text, tools: chief.tools -- without})
      )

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
  test "the second charter becomes today's under any name, and an edited one stays" do
    for name <- ["Rae", "Sam O'Neil's Team", "Al"] do
      truncate_seeds!()
      seed_old!(second_charter(:home, name))
      assert version().instructions =~ "it has no lead yet. Say both."
      seed!()
      assert version().instructions == ChiefCharter.text(:home)

      before = {chief().version, changes()}
      seed!()
      assert {chief().version, changes()} == before
    end

    for set <- [:home, :starter], name <- [nil, "Kim"], set == :starter or name do
      assert ChiefCharter.seeded?(second_charter(set, name))
      refute ChiefCharter.seeded?(second_charter(set, name) <> "- Be brief.\n")
    end

    truncate_seeds!()
    edited = second_charter(:home, "Rae") <> "- Be brief.\n"
    seed_old!(edited)
    seed!()
    assert version().instructions == edited
  end

  @tag spec: "ontic.agents.seed_chief_of_staff"
  test "a chief on the third charter gets pr.status and today's text, once" do
    for name <- ["Rae", "Al"] do
      truncate_seeds!()
      seed_old!(third_charter(:home, name), {:system, :seeds}, ["pr.status"])
      seed!()
      assert version().instructions == ChiefCharter.text(:home)
      assert "pr.status" in held()

      # The owner takes it away, and it stays away.
      change!(%{tools: version().tools -- ["pr.status"]})
      seed!()
      refute "pr.status" in held()
    end

    assert ChiefCharter.seeded?(third_charter(:starter, nil))
  end

  @tag spec: "ontic.agents.seed_chief_of_staff"
  test "a chief on the fourth charter hears once that four tools read other machines too" do
    seed_old!(fourth_charter(:home, "Al"))
    seed!()
    assert version().instructions == ChiefCharter.text(:home)
    # The tools it names are there and take the machine.
    named = ~w(status.sessions status.usage status.waiting status.workers)

    takes =
      for t <- Tools.granted(version()), t.input_schema["properties"]["instance"], do: t.name

    assert named -- takes == []
    before = {chief().version, changes()}
    seed!()
    assert {chief().version, changes()} == before
    assert ChiefCharter.seeded?(fourth_charter(:starter, nil))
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
    for text <- [:old, :second], do: starter_takes!(text)
  end

  defp starter_takes!(text) do
    truncate_seeds!()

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
    text = if text == :old, do: old(:starter, "the owner"), else: second_charter(:starter, nil)
    older = Map.delete(fresh, :tools_off)
    older = %{older | instructions: text, tools: older.tools -- ["pr.status"]}
    {:ok, _} = Agents.create(:owner, older)
    {:ok, _} = Seeds.activate_starter(:owner, harness: :codex, profile: "default")
    change!(%{model: "gpt-other"})
    assert "workers.start" in held()

    :ok = Ontology.Seeds.run!()
    assert version().instructions == ChiefCharter.text(:starter)
    assert version().model == "gpt-other"
    assert version().permission == :ask
    assert @workers -- held() == @workers
    assert "pr.status" in held()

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

    # "lead" is left as a tool's field and as a verb.
    said = Regex.replace(~r/`[^`]*`/, ChiefCharter.text(:home), "")
    refute said =~ ~r/\b(a|its|the|no|project's) lead\b/
    Ontic.TestEnv.put(Ontic.Identity, [])
    assert ChiefCharter.text(:starter) =~ "You keep the owner ahead of what waits on them"
  end
end
