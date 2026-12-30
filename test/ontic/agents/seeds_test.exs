defmodule Ontic.Agents.SeedsTest do
  # The seeded agents, each at v1 through Agents.create.
  use Ontic.DataCase, async: true

  @moduletag :agents

  import Ontic.ToolsHelpers, only: [put_env: 2]

  alias Ontic.{Agents, Domains, Ledger, Ontology, Projects}
  alias Ontic.Agents.{Agent, HouseLines, Icon, WritingRule}
  alias Ontic.Harness.{ACP, Antigravity, Claude, Codex, Grok}
  alias Ontic.Runtime.{Launch, Profiles}

  setup do
    Ontology.Seeds.run!()
    :ok
  end

  defp current(slug) do
    agent = Agents.get(slug)
    {agent, Agents.current_version(agent)}
  end

  defp families(tools), do: tools |> Enum.map(&(&1 |> String.split(".") |> hd())) |> Enum.uniq()

  @tag spec: "ontic.agents.versions_append_only"
  @tag spec: "ontic.agents.seed_chief_of_staff"
  @tag spec: "ontic.agents.seed_triage_pm"
  test "each seeded agent has v1 matching its definition, with chief-of-staff and triage-pm wired" do
    triage = Projects.get_by_slug("triage")
    row_fields = [:slug, :name, :kind, :project_id]

    for definition <- Agents.Seeds.definitions(triage.id) do
      agent = Agents.get(definition.slug)
      assert [%{n: 1, change_id: change_id} = v1] = Agents.versions(agent)
      assert agent.version == 1
      assert Repo.get(Ledger.Change, change_id)
      assert Map.take(agent, row_fields) == Map.take(definition, row_fields)
      assert Map.take(v1, Map.keys(definition) -- row_fields) == Map.drop(definition, row_fields)
    end

    {chief, chief_v} = current("chief-of-staff")
    assert %{kind: :chat, project_id: nil} = chief
    assert chief_v.harness == :claude
    assert chief_v.permission == :run_free
    assert Domains.domain_of({chief_v.harness, chief_v.profile}) == :personal
    assert "look.set_tokens" in chief_v.tools
    assert "conversations.read" in chief_v.tools

    assert Enum.filter(chief_v.tools, &String.starts_with?(&1, "ontology.")) ==
             ["ontology.search", "ontology.explain"]

    {pm, pm_v} = current("triage-pm")
    assert %{kind: :chat, name: "Triage PM"} = pm
    assert pm.project_id == triage.id
    assert {pm_v.harness, pm_v.profile, pm_v.permission} == {:claude, "work", :run_free}
    assert "archive.search" in pm_v.tools
    assert Projects.get_by_slug("triage").lead_agent_id == pm.id

    for rule <- ["[[f-", "needs-owner", "you missed"],
        do: assert(pm_v.instructions =~ rule, "instructions lack #{rule}")
  end

  @tag spec: "ontic.agents.seed_worker_template"
  @tag spec: "ontic.agents.seed_backfill_extractor"
  @tag spec: "ontic.agents.seed_diagnose"
  @tag spec: "ontic.web.shell.req.diagnose_run_free"
  test "worker, backfill-extractor, and the Operator seed with their roles, tools, and run-free defaults" do
    {worker, worker_v} = current("worker")
    assert %{kind: :worker_template, name: "Worker"} = worker
    assert worker_v.permission == :run_free
    assert worker_v.instructions =~ "Ontic worktree"
    refute worker_v.instructions =~ "/implement"
    assert worker_v.instructions =~ "needs-owner"

    {extractor, extractor_v} = current("backfill-extractor")
    assert %{kind: :system, name: "Backfill extractor"} = extractor
    assert {extractor_v.harness, extractor_v.profile} == {:claude, "work"}
    assert extractor_v.builtin_tools == false
    assert families(extractor_v.tools) -- ["archive", "candidates"] == []
    assert extractor_v.tools != []

    {operator, operator_v} = current("operator")
    assert %{kind: :chat, name: "Ontic Operator", project_id: nil} = operator
    assert operator_v.harness == :claude
    assert operator_v.permission == :run_free
    assert operator_v.builtin_tools
    assert Domains.domain_of({operator_v.harness, operator_v.profile}) == :personal
    assert Ontic.Tools.grants?(operator_v.tools, "thread.show_part")

    {:ok, _} = Agents.update(:owner, "operator", %{permission: :ask}, 1)
    Ontology.Seeds.run!()
    assert %{n: 3, permission: :run_free} = elem(current("operator"), 1)
  end

  @tag spec: "ontic.agents.seed_project_manager_template"
  test "project-manager: seeded template holds the generic charter and refuses unknown placeholders" do
    {agent, version} = current("project-manager")
    assert %{kind: :worker_template, name: "PM", project_id: nil} = agent
    assert agent.icon_shape == nil
    assert version.permission == :run_free
    assert version.tools == Ontic.Projects.Lead.tools()
    assert version.instructions == Ontic.Projects.Lead.default_charter()
    assert version.instructions =~ "{{project}}"
    assert version.instructions =~ "{{owner}}"
    assert version.instructions =~ "{{review_label}}"

    changes_before = Repo.aggregate(Ledger.Change, :count)

    assert {:error, %Ecto.Changeset{} = changeset} =
             Agents.update(
               :owner,
               agent,
               %{instructions: "Run {{project}} on {{host}}."},
               agent.version
             )

    assert [instructions: {message, opts}] = changeset.errors
    assert message =~ "{{host}}"
    assert opts[:placeholders] == ["host"]
    assert Agents.get("project-manager").version == agent.version
    assert Repo.aggregate(Ledger.Change, :count) == changes_before

    # Agent tool path also refuses with the placeholder name and writes nothing.
    chief = Agents.get("chief-of-staff")
    session = Ontic.ToolsHelpers.session!(chief)
    ctx = %{actor: {:agent, chief.id, session.id, 1}, scope: :owner, shared_project_id: nil}

    assert {:error, tool_error} =
             Ontic.Tools.Agents.call(
               "agents.update",
               %{
                 "agent" => "project-manager",
                 "instructions" => "Manage {{project}} with {{unknown_var}}."
               },
               ctx
             )

    assert tool_error =~ "{{unknown_var}}"
    assert Repo.aggregate(Ledger.Change, :count) == changes_before
  end

  @worker_v1 """
  You are a worker on one bw ticket. Run /implement on your ticket and see it
  through its verification contract. When the ticket needs Owner (a
  decision, a review, access you lack), apply the needs-owner label to it
  and say what you need.
  """

  @tag spec: "ontic.agents.seed_worker_template"
  @tag spec: "ontic.workers.prompt_workers"
  test "the worker template knows ad-hoc briefs, and a deployed one on its first instructions takes them once" do
    {_agent, version} = current("worker")
    assert version.instructions =~ "On a brief, there is no ticket to label or close."

    {:ok, _} = Agents.update(:owner, "worker", %{instructions: @worker_v1}, 1)
    Ontology.Seeds.run!()
    assert %{n: 3, instructions: instructions} = elem(current("worker"), 1)
    assert instructions == version.instructions
    Ontology.Seeds.run!()
    assert elem(current("worker"), 1).n == 3

    {:ok, _} = Agents.update(:owner, "worker", %{instructions: "Mine now."}, 3)
    Ontology.Seeds.run!()
    assert %{n: 4, instructions: "Mine now."} = elem(current("worker"), 1)
  end

  for text <- [:last, :before_last] do
    @tag spec: "ontic.agents.seed_worker_template", text: text
    test "a worker template on an earlier release's text (#{text}) learns to ask with a card, and an edited one keeps its own",
         ctx do
      {_agent, %{instructions: today}} = current("worker")
      assert today =~ "call decisions_ask with the ticket"

      assert today =~
               ~r/On a brief.*When you need .+, call decisions_ask and say what you need\./s

      assert today =~ "Do not\n  only apply the needs-owner label"

      last = String.replace(today, "call decisions_ask and say what", "say what")

      before_last =
        String.replace(
          last,
          ~r/call decisions_ask with the ticket and .* asks no question\./s,
          "apply the needs-owner label to it and say what you need."
        )

      earlier = Map.fetch!(%{last: last, before_last: before_last}, ctx.text)

      # As the last release left it, its slug free again.
      {worker, _version} = current("worker")

      {:ok, _} =
        Ledger.transact({:system, :test}, "Make room", fn _change ->
          {:ok, worker |> Ecto.Changeset.change(slug: worker.id) |> Repo.update!()}
        end)

      seeded = Enum.find(Agents.Seeds.definitions(nil), &(&1.slug == "worker"))
      {:ok, _} = Agents.create({:system, :seeds}, %{seeded | instructions: earlier})

      assert Agents.Seeds.launch_instructions(earlier, :worker) == earlier
      Ontology.Seeds.run!()
      assert %{n: 2, instructions: ^today} = elem(current("worker"), 1)

      # One the owner put back stays.
      {:ok, _} = Agents.update(:owner, "worker", %{instructions: earlier}, 2)
      Ontology.Seeds.run!()
      assert %{n: 3, instructions: ^earlier} = elem(current("worker"), 1)
    end
  end

  @tag spec: "ontic.web.shell.req.pick_stored"
  test "a chat agent stored without a pick gets the one it already draws, once" do
    drawn = Icon.picks(Agents.list())
    chat = for a <- Agents.list(), a.kind == :chat, do: a.id

    # As rows made before picks were stored.
    {:ok, _} =
      Ledger.transact({:system, :test}, "Unpin the chat agents", fn _change ->
        {:ok,
         Repo.update_all(from(a in Agent, where: a.id in ^chat),
           set: [icon_shape: nil, icon_hue: nil]
         )}
      end)

    assert Enum.all?(chat, &(Icon.stored(Agents.get(&1)) == nil))
    assert Icon.picks(Agents.list()) == drawn

    Ontology.Seeds.run!()
    for id <- chat, do: assert(Icon.stored(Agents.get(id)) == drawn[id])
    assert Agents.get("worker").icon_shape == nil
    assert Agents.get("backfill-extractor").icon_shape == nil

    changes = Repo.aggregate(Ledger.Change, :count)
    Ontology.Seeds.run!()
    assert Repo.aggregate(Ledger.Change, :count) == changes
  end

  @tag spec: "ontic.agents.writing_rule"
  @tag spec: "ontic.tools.house_lines"
  test "every seeded agent and the worker template launch on every harness with the house rule after their instructions" do
    registry = Ontic.TestTmp.dir!("seeds-rule")

    for harness <- ~w(claude codex grok) do
      path = Path.join([registry, "#{harness}-profiles", "config.json"])
      File.mkdir_p!(Path.dirname(path))

      File.write!(
        path,
        Jason.encode!(%{"profiles" => %{"personal" => %{"config_dir" => "/tmp/reg/#{harness}"}}})
      )
    end

    put_env(Launch, shim_dir: "/opt/shims", grok: "/opt/grok/bin/grok")
    put_env(Profiles, root: registry)

    triage = Projects.get_by_slug("triage")
    session = %{id: "s-rule", kind: :chat, token: "t"}

    for definition <- Agents.Seeds.definitions(triage.id),
        harness <- ~w(claude codex antigravity grok)a,
        {:ok, launch} <- [
          Launch.build(%{definition | harness: harness, profile: "personal"}, session, triage)
        ] do
      # The agent reads Ontic's tools by the names it lists them under.
      want =
        Ontic.Tools.wire_text(
          String.trim_trailing(definition.instructions) <>
            "\n\n" <>
            WritingRule.text() <>
            "\n\n" <>
            HouseLines.text(Ontic.Tools.held(definition),
              runs_workers?: Ontic.Tools.grants?(definition.tools, "workers.start"),
              code_mode?: harness == :claude and Map.get(definition, :builtin_tools) != false,
              harness: if(Map.get(definition, :builtin_tools) != false, do: harness)
            )
        )

      assert launch.instructions == want, "#{definition.slug} on #{harness}"

      sent =
        case harness do
          :claude ->
            launch
            |> Claude.argv()
            |> Enum.chunk_every(2, 1)
            |> Enum.find_value(fn
              ["--append-system-prompt", text] -> text
              _ -> nil
            end)

          :codex ->
            Codex.thread_params(%{cwd: launch.cwd, model: nil, instructions: launch.instructions})[
              "developerInstructions"
            ]

          :antigravity ->
            {_lines, state} = ACP.start(Antigravity, launch, harness: :antigravity)

            get_in(Antigravity.open_params(:new, state), [
              "_meta",
              "antigravity",
              "systemPrompt",
              "append"
            ])

          :grok ->
            {_lines, state} =
              ACP.start(Grok, launch,
                harness: :grok,
                extra: %{
                  profile: "personal",
                  instructions?: false,
                  system_prompt?: true,
                  yolo?: false,
                  message: nil
                }
              )

            # Without systemPrompt, Grok puts state.instructions atop the
            # first prompt (grok_test covers that path).
            assert state.instructions == want
            Grok.open_params(:new, state)["systemPrompt"]
        end

      assert sent == want, "#{definition.slug} on #{harness}"
    end

    # Claude takes no harness tool switch-off elsewhere, so the extractor
    # launches on Claude alone; every other definition on all four.
    assert {:error, {:builtin_tools_on, :codex}} =
             Launch.build(
               %{
                 (Agents.Seeds.definitions(triage.id)
                  |> Enum.find(&(&1.slug == "backfill-extractor")))
                 | harness: :codex,
                   profile: "personal"
               },
               session,
               triage
             )

    assert WritingRule.append(nil) == WritingRule.text()
    once = "Be brief.\n\n" <> WritingRule.text()
    assert WritingRule.append(once) == once
  end

  @tag spec: "ontic.agents.watch_grants"
  @tag spec: "ontic.tools.house_lines"
  test "the chief, the triage PM and the worker hold watches, and their lines say to wait with one" do
    for slug <- ~w(chief-of-staff triage-pm worker) do
      {_agent, version} = current(slug)
      assert "watches.*" in version.tools, slug
    end

    lines = HouseLines.text(["watches.*", "workers.*"]) |> String.split("\n")
    watch = Enum.find_index(lines, &(&1 =~ "call `watches_create`"))
    notify = Enum.find_index(lines, &(&1 =~ "pass `notify: true` to `workers_start`"))
    provenance = Enum.find_index(lines, &(&1 =~ "[Ontic:"))
    assert watch < provenance and notify < provenance
    assert Enum.at(lines, watch) =~ "Never wait in a shell loop."
    refute Enum.at(lines, watch) =~ "CronCreate"
    refute HouseLines.text(["messages.*"]) =~ "watches_create"
  end
end
