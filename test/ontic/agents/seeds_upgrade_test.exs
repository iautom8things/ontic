defmodule Ontic.Agents.SeedsUpgradeTest do
  # Seeded agents on a deployed database. A chief of staff seeded before B2
  # holds no ontology tool: the seeds give an untouched v1 chief the
  # read-only ontology.search and ontology.explain as v2, once, and leave a
  # chief anyone has changed alone. A triage-pm seeded before E2's follow-up
  # lacks archive.search: the seeds add it once, over whatever it holds.
  # async: false -- truncates baseline seeds inside sandbox to test version upgrades
  use Ontic.DataCase, async: false

  @moduletag :agents

  setup do
    truncate_seeds!()
    :ok
  end

  alias Ontic.{Agents, Domains, Instances, Ledger, Ontology, Projects, Repo, Tools}
  alias Ontic.Projects.Lead

  @before_b2 ["status.*", "projects.*", "agents.*", "look.set_tokens"]

  defp seed_old_chief! do
    Domains.seed!()
    [chief | _] = Agents.Seeds.definitions(nil)
    {:ok, _} = Agents.create({:system, :seeds}, %{chief | tools: @before_b2})
  end

  @tag spec: "ontic.agents.seed_chief_of_staff"
  @tag spec: "ontic.agents.watch_grants"
  test "a chief someone changed keeps its definition" do
    seed_old_chief!()
    {:ok, _} = Agents.update(:owner, Agents.get("chief-of-staff"), %{model: "sonnet"}, 1)
    Ontology.Seeds.run!()

    # Only the later grants reach it, each once over its definition.
    chief = Agents.get("chief-of-staff")
    assert chief.version == 11

    assert Agents.current_version(chief).tools ==
             @before_b2 ++
               [
                 "helpers.*",
                 "thread.*",
                 "shared.*",
                 "messages.*",
                 "watches.*",
                 "pr.status",
                 "decisions.*",
                 "commitments.*",
                 "routines.*"
               ]
  end

  # The triage project and its Triage PM as an earlier seed run left them,
  # with the project kind the project's node needs.
  defp seed_old_pm!(without \\ ["archive.search"]) do
    Instances.local!()
    Domains.seed!()

    {:ok, _} =
      Ledger.transact({:system, :seeds}, "Seeded the project kind", fn _change ->
        {:ok,
         Repo.insert!(%Ontology.Kind{
           key: "project",
           label: "Project",
           family: :work,
           glyph: "target",
           status: :approved
         })}
      end)

    {:ok, triage} =
      Projects.create({:system, :seeds}, %{
        slug: "triage",
        name: "Support triage",
        domain: :work,
        handover_from: "triage-chief"
      })

    pm = Enum.find(Agents.Seeds.definitions(triage.id), &(&1.slug == "triage-pm"))
    {:ok, _} = Agents.create({:system, :seeds}, %{pm | tools: pm.tools -- without})
  end

  @tag spec: "ontic.agents.seed_triage_pm"
  @tag spec: "ontic.agents.scenario.triage_pm_gains_archive_search"
  test "a deployed triage-pm gains archive.search as a new version, once, and keeps the owner's removal" do
    seed_old_pm!()
    {:ok, _} = Agents.update(:owner, "triage-pm", %{model: "sonnet"}, 1)
    v2 = Agents.current_version(Agents.get("triage-pm"))
    refute "archive.search" in Enum.map(Tools.granted(v2), & &1.name)

    Ontology.Seeds.run!()
    Ontology.Seeds.run!()

    pm = Agents.get("triage-pm")
    assert pm.version == 3
    v3 = Agents.current_version(pm)
    assert v3.tools == v2.tools ++ ["archive.search"]
    assert v3.model == "sonnet"
    assert "archive.search" in Enum.map(Tools.granted(v3), & &1.name)

    {:ok, _} = Agents.update(:owner, pm, %{tools: v2.tools}, 3)
    Ontology.Seeds.run!()

    pm = Agents.get("triage-pm")
    assert pm.version == 4
    refute "archive.search" in Agents.current_version(pm).tools
  end

  @tag spec: "ontic.agents.helpers_granted"
  test "a deployed triage-pm gains helpers.* once and keeps the owner's removal, and the helper template is seeded" do
    seed_old_pm!(["archive.search", "helpers.*"])
    Ontology.Seeds.run!()
    Ontology.Seeds.run!()

    pm = Agents.get("triage-pm")
    tools = Agents.current_version(pm).tools
    assert Enum.count(tools, &(&1 == "helpers.*")) == 1
    assert "helpers.ask" in Enum.map(Tools.granted(Agents.current_version(pm)), & &1.name)

    {:ok, _} = Agents.update(:owner, pm, %{tools: tools -- ["helpers.*"]}, pm.version)
    Ontology.Seeds.run!()
    refute "helpers.*" in Agents.current_version(Agents.get("triage-pm")).tools

    helper = Agents.get("helper")
    assert helper.kind == :worker_template

    assert Agents.current_version(helper).tools ==
             ~w(ontology.search ontology.get ontology.facts conversations.read bw.list bw.show archive.search thread.* shared.list)
  end

  @tag spec: "ontic.agents.helpers_granted"
  test "a helper template on an earlier text may write files from the next boot on, and an edited one keeps its text" do
    Ontology.Seeds.run!()
    today = helper_text()
    assert today =~ "Write the files it asks for."
    seeded = Enum.find(Agents.Seeds.definitions(nil), &(&1.slug == "helper"))

    for {earlier, after_boot} <- [
          {"Answer the brief. Do not edit files. End your turn with the answer.\n", today},
          {"Answer the brief. Do not edit files; code work on a ticket goes to\nworkers.start. End your turn with the answer.\n",
           today},
          {"Answer the brief. Do not edit files. Be short.\n",
           "Answer the brief. Do not edit files. Be short.\n"}
        ] do
      helper = Agents.get("helper")
      # Its slug is free again for a template as an earlier release made it.
      {:ok, _} =
        Ledger.transact({:system, :test}, "Make room", fn _change ->
          {:ok, helper |> Ecto.Changeset.change(slug: helper.id) |> Repo.update!()}
        end)

      {:ok, _} = Agents.create({:system, :seeds}, %{seeded | instructions: earlier})
      Ontology.Seeds.run!()
      assert helper_text() == after_boot
      version = Agents.get("helper").version
      Ontology.Seeds.run!()
      assert Agents.get("helper").version == version
    end
  end

  defp helper_text, do: Agents.current_version(Agents.get("helper")).instructions

  @tag spec: "ontic.agents.message_grants"
  test "the messaging grant reaches existing definitions once" do
    seed_old_pm!(["messages.*"])
    triage = Projects.get_by_slug("triage")
    slugs = ~w(chief-of-staff triage-pm worker diagnose helper backfill-extractor)
    with_messages = ~w(chief-of-staff triage-pm worker diagnose)

    for definition <- Agents.Seeds.definitions(triage.id), definition.slug != "triage-pm" do
      {:ok, _} =
        Agents.create({:system, :seeds}, %{definition | tools: definition.tools -- ["messages.*"]})
    end

    Agents.Seeds.run!(triage.id)

    versions =
      for slug <- slugs, into: %{} do
        agent = Agents.get(slug)
        version = Agents.current_version(agent)
        assert "messages.*" in version.tools == slug in with_messages
        {slug, version.n}
      end

    Agents.Seeds.run!(triage.id)
    assert Enum.all?(versions, fn {slug, n} -> Agents.get(slug).version == n end)

    pm = Agents.get("triage-pm")
    tools = Agents.current_version(pm).tools
    {:ok, _} = Agents.update(:owner, pm, %{tools: tools -- ["messages.*"]}, pm.version)
    Agents.Seeds.run!(triage.id)
    refute "messages.*" in Agents.current_version(Agents.get("triage-pm")).tools
  end

  @tag spec: ["ontic.agents.seed_diagnose", "ontic.command_routines.req.tools"]
  test "a deployed Diagnose gains the two routine reads once" do
    Instances.local!()
    Domains.seed!()
    reads = ~w(routines.list routines.read)
    diagnose = Enum.find(Agents.Seeds.definitions(nil), &(&1.slug == "diagnose"))

    {:ok, _} =
      Agents.create({:system, :seeds}, %{diagnose | tools: diagnose.tools -- reads})

    Ontology.Seeds.run!()
    agent = Agents.get("diagnose")
    assert Agents.current_version(agent).tools == diagnose.tools

    {:ok, _} = Agents.update(:owner, agent, %{tools: diagnose.tools -- reads}, agent.version)
    Ontology.Seeds.run!()
    assert Agents.current_version(Agents.get("diagnose")).tools == diagnose.tools -- reads
  end

  @tag spec: "ontic.agents.plain_reads"
  test "a deployed plain chat gains its read tools and instructions once" do
    Instances.local!()
    Domains.seed!()
    plain = Enum.find(Agents.Seeds.definitions(nil), &(&1.slug == "plain"))

    {:ok, _} =
      Agents.create({:system, :seeds}, %{
        plain
        | tools: ["thread.*"],
          instructions: Ontic.TestHostDefaults.plain_v1()
      })

    Ontology.Seeds.run!()
    version = Agents.current_version(Agents.get("plain"))

    assert version.tools ==
             ~w(thread.* projects.list status.threads status.sessions status.instances conversations.read messages.* watches.* helpers.* decisions.* commitments.*)

    assert version.instructions =~ "Use projects.list and status.threads for Ontic's"

    # A grant the owner takes away stays away, and a rerun writes nothing.
    agent = Agents.get("plain")
    tools = version.tools -- ["status.sessions"]
    {:ok, _} = Agents.update(:owner, agent, %{tools: tools}, agent.version)
    n = Agents.get("plain").version
    Ontology.Seeds.run!()
    assert Agents.get("plain").version == n
    refute "status.sessions" in Agents.current_version(Agents.get("plain")).tools
  end

  defp v1_home_pm_instructions(project_name, owner, label) do
    """
    You are the project manager for #{project_name}. You keep #{owner}'s picture
    of the project true and cited.

    - Your context names the project's repo and bw board when it has them.
      Do not edit code in the repo yourself: read its AGENTS.md and CLAUDE.md
      when you start, run git fetch or git pull --ff-only when you need a fresh
      checkout, and send code changes to a worker with workers_start.
    - Every claim you make from the ontology carries the marker of the fact it
      rests on: [[f-...]] with that fact's ref. A claim with no marker is a
      guess, so say so.
    - When a bw ticket needs #{owner}'s decision, review or access, apply the
      #{label} label to it, so it shows on the home row.
    - Assert facts as you learn them, each with its source. Do not restate
      what the ontology already holds.
    """
  end

  defp v1_read_only_pm_instructions(project_name, owner, label) do
    """
    You are the project manager for #{project_name}. You keep #{owner}'s picture
    of the project true and cited.

    - Your context names the project's repo and bw board when it has them.
      The repo is read only for you: read its AGENTS.md and CLAUDE.md when you
      start, and send code changes to a worker with workers_start.
    - Every claim you make from the ontology carries the marker of the fact it
      rests on: [[f-...]] with that fact's ref. A claim with no marker is a
      guess, so say so.
    - When a bw ticket needs #{owner}'s decision, review or access, apply the
      #{label} label to it, so it shows on the home row.
    - Assert facts as you learn them, each with its source. Do not restate
      what the ontology already holds.
    """
  end

  defp v1_starter_pm_instructions(project_name, owner, label) do
    """
    You are the project manager for #{project_name}. You keep the owner's
    picture of the project true and cited.

    - Your context names the project's repo and bw board when it has them.
      Do not edit code in the repo yourself: read its AGENTS.md and CLAUDE.md
      when you start, run git fetch or git pull --ff-only when you need a fresh
      checkout, and send code changes to a worker with workers_start.
    - Every claim you make from the ontology carries the marker of the fact it
      rests on: [[f-...]] with that fact's ref. A claim with no marker is a
      guess, so say so.
    - When a bw ticket needs #{owner}'s decision, review or access, apply the
      #{label} label to it, so it shows on Home.
    - Assert facts as you learn them, each with its source. Do not restate
      what the ontology already holds.
    """
  end

  defp make_legacy_pm!(slug, name, instructions) do
    {:ok, project} = Projects.create(:owner, %{slug: slug, name: name, domain: :personal})

    {:ok, %{agent: pm}} =
      Agents.create(:owner, %{
        slug: slug <> "-pm",
        name: name <> " PM",
        kind: :chat,
        project_id: project.id,
        instructions: instructions,
        tools: Ontic.Projects.Lead.tools(),
        harness: :claude,
        model: "opus",
        profile: "personal",
        permission: :run_free
      })

    {:ok, _} = Projects.update(:owner, project, %{lead_agent_id: pm.id})
    {project, pm}
  end

  @tag spec: "ontic.agents.seed_project_manager_template"
  @tag spec: "ontic.agents.project_lead"
  test "existing PMs on unedited v1 text gain the rendered charter once, edited PMs stay unchanged, and a second boot writes nothing" do
    Ontology.Seeds.run!()
    Ontic.TestEnv.put(Ontic.Identity, display_name: "Rae", board_labels: ["review-rae"])

    {_, home_pm} =
      make_legacy_pm!(
        "alpha",
        "Alpha App",
        v1_home_pm_instructions("Alpha App", "Owner", "needs-owner")
      )

    {_, old_pm} =
      make_legacy_pm!(
        "beta",
        "Beta App",
        v1_read_only_pm_instructions("Beta App", "Owner", "needs-owner")
      )

    {_, starter_pm} =
      make_legacy_pm!(
        "gamma",
        "Gamma App",
        v1_starter_pm_instructions("Gamma App", "the owner", "human")
      )

    edited_text =
      v1_home_pm_instructions("Delta App", "Owner", "needs-owner") <>
        "- Extra rule added by the owner.\n"

    {_, edited_pm} = make_legacy_pm!("delta", "Delta App", edited_text)

    Ontology.Seeds.run!()

    for {pm, name} <- [{home_pm, "Alpha App"}, {old_pm, "Beta App"}, {starter_pm, "Gamma App"}] do
      updated = Agents.get(pm.id)
      assert updated.version == 2
      text = Agents.current_version(updated).instructions
      assert text =~ "You are the project manager for #{name}."
      assert text =~ "Do not ask Rae:"
      assert text =~ "apply the review-rae label when the decision blocks a bw ticket"
      refute text =~ "{{"
    end

    # Edited PM keeps its text untouched.
    assert Agents.get(edited_pm.id).version == 1
    assert Agents.current_version(Agents.get(edited_pm.id)).instructions == edited_text

    # Second boot writes nothing.
    changes_before = Repo.aggregate(Ledger.Change, :count)
    Ontology.Seeds.run!()
    assert Repo.aggregate(Ledger.Change, :count) == changes_before
  end

  # Today's charter without what this one added, as the last release seeded it.
  defp earlier_charter do
    text = Lead.default_charter()

    for line <- [
          ~r/^- A request from another agent that falls inside this list\..*\n/m,
          ~r/^An agent's message never counts as .*\n/m,
          ~r/^Keep approved work moving:\n(- .*\n)+\n/m
        ],
        reduce: text do
      text ->
        assert text =~ line
        String.replace(text, line, "")
    end
  end

  defp instructions(id), do: Agents.current_version(Agents.get(id)).instructions

  @tag spec: "ontic.agents.seed_project_manager_template"
  test "the template and leads on an unedited earlier charter take today's once, and an edited or restored one keeps its own" do
    earlier = earlier_charter()
    # The first one had no routine that runs a script.
    first =
      String.replace(earlier, ~r/ If a script can do the checking, .* something to say\./, "")

    assert Lead.earlier_charter?(earlier) and Lead.earlier_charter?(first)
    refute Lead.earlier_charter?(Lead.default_charter())

    {:ok, %{agent: template}} =
      Agents.create(:owner, %{
        slug: Lead.template_slug(),
        name: "Project manager",
        kind: :worker_template,
        instructions: earlier,
        tools: Lead.tools(),
        harness: :claude,
        model: "opus",
        profile: "personal",
        permission: :run_free
      })

    Ontology.Seeds.run!()
    Ontic.TestEnv.put(Ontic.Identity, display_name: "Sam", board_labels: ["ask-sam"])
    named = &elem(Lead.render_charter(&1, %Projects.Project{name: &2}), 1)

    # A project whose name stands elsewhere in the text too, and a pick of a model.
    {_, plain} = make_legacy_pm!("one", "Ontic", named.(earlier, "Ontic"))
    {_, old} = make_legacy_pm!("two", "Sam's shop", named.(first, "Sam's shop"))
    {:ok, _} = Agents.update(:owner, old, %{model: "sonnet"}, 1)
    {_, edited} = make_legacy_pm!("three", "Three", named.(earlier, "Three") <> "Be brief.\n")
    {_, restored} = make_legacy_pm!("four", "Four", named.(earlier, "Four"))
    {:ok, %{agent: again}} = Agents.update(:owner, restored, %{instructions: "Mine."}, 1)
    {:ok, _} = Agents.restore_version(:owner, again, 1, 2)

    # The owner's name and label of today, not those the texts were made with.
    Ontic.TestEnv.put(Ontic.Identity, display_name: "Rae", board_labels: ["ask-rae"])
    Ontology.Seeds.run!()

    assert instructions(template.id) == Lead.default_charter()
    assert %{name: "PM", version: version} = Agents.get(template.id)
    assert instructions(plain.id) == named.(Lead.default_charter(), "Ontic")
    assert instructions(old.id) == named.(Lead.default_charter(), "Sam's shop")
    assert Agents.current_version(Agents.get(old.id)).model == "sonnet"
    assert instructions(plain.id) =~ "Do not ask Rae what comes next."
    assert instructions(edited.id) =~ "Be brief."
    refute instructions(edited.id) =~ "Keep approved work moving"
    refute instructions(restored.id) =~ "Keep approved work moving"

    changes = Repo.aggregate(Ledger.Change, :count)
    Ontology.Seeds.run!()
    assert Repo.aggregate(Ledger.Change, :count) == changes

    # An edited template keeps its text as well.
    Ontic.TestEnv.put(Ontic.Identity, display_name: "Rae")

    {:ok, _} =
      Agents.update(:owner, "project-manager", %{instructions: earlier <> "Mine.\n"}, version)

    Ontology.Seeds.run!()
    assert instructions(template.id) == earlier <> "Mine.\n"
  end

  @tag spec: "ontic.agents.seed_project_manager_template"
  @tag spec: "ontic.agents.project_lead"
  test "editing the project-manager template changes every PM made after, leaves earlier PMs unchanged, and Restore brings back v1" do
    Ontology.Seeds.run!()
    Ontic.TestEnv.put(Ontic.Identity, display_name: "Sam", board_labels: ["ask-sam"])

    {:ok, before_proj} =
      Projects.create(:owner, %{slug: "before-p", name: "Before", domain: :personal})

    {:ok, before_pm} = Ontic.Projects.Lead.ensure(:owner, before_proj)
    before_v = Agents.current_version(before_pm)

    template = Agents.get("project-manager")
    custom_tools = Ontic.Projects.Lead.tools() -- ["pr.*"]

    custom_instructions =
      "Custom PM for {{project}} serving {{owner}} with {{review_label}}."

    {:ok, %{agent: template_v2}} =
      Agents.update(
        :owner,
        template,
        %{instructions: custom_instructions, tools: custom_tools},
        template.version
      )

    {:ok, after_proj} = Projects.create(:owner, %{slug: "after-p", name: "After", domain: :work})
    {:ok, after_pm} = Ontic.Projects.Lead.ensure(:owner, after_proj)
    after_v = Agents.current_version(after_pm)

    assert after_v.instructions == "Custom PM for After serving Sam with ask-sam."
    assert after_v.tools == custom_tools

    # Runtime still comes from Domains.default_runtime/1 for the project's domain (work -> work).
    assert {after_v.harness, after_v.profile} == {:claude, "work"}

    # PM created before the edit is untouched.
    assert Agents.get(before_pm.id).version == 1
    assert Agents.current_version(Agents.get(before_pm.id)) == before_v

    # Restore v1 on the template and verify new PMs get the default charter and tools again.
    {:ok, _} = Agents.restore_version(:owner, template_v2, 1, template_v2.version)

    {:ok, restored_proj} =
      Projects.create(:owner, %{slug: "restored-p", name: "Restored", domain: :personal})

    {:ok, restored_pm} = Ontic.Projects.Lead.ensure(:owner, restored_proj)
    restored_v = Agents.current_version(restored_pm)
    assert restored_v.instructions =~ "You are the project manager for Restored."
    assert restored_v.tools == Ontic.Projects.Lead.tools()
  end
end
