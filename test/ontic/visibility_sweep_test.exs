Code.require_file("backfill/backfill_helper.exs", __DIR__)

defmodule Ontic.VisibilitySweepTest do
  # The visibility sweep (ontic.visibility.sweep_covers_every_tool). It seeds
  # the canaries, reads each seeded definition's tool list from the registry
  # over /mcp, calls every listed tool with arguments generated from its
  # input schema, and names any tool whose response holds a canary. A tool
  # added to the registry is swept with no change here. C1 adds the context
  # block and the handoff for every seeded definition; E1 adds the archive
  # tools and V the rest.
  #
  # CANARY-EVAL is checked in every response: question 3 of triage's saved
  # eval questions holds it. An imported archive that a started backfill
  # has chunked gives the archive tools something to read; its text reaches
  # agents as stored (ontic.decision.raw_transcripts), so it holds no canary.
  # async: false -- updates pre-committed seed rows and triage backfill run
  use OnticWeb.ConnCase, async: false

  @moduletag :tools

  import Ecto.Query, only: [from: 2]
  import Ontic.ToolsHelpers

  alias Ontic.{
    Agents,
    Backfill,
    BackfillHelper,
    Context,
    Domains,
    Ledger,
    Ontology,
    Pending,
    Projects,
    Repo
  }

  alias Ontic.Ontology.Fact
  alias Ontic.Runtime.Records
  alias Ontic.Sessions.Turn

  defmodule Probe do
    @moduledoc false
    # A test-only tool that returns any fact's stored value, retired or not:
    # the leak the sweep must catch.
    @behaviour Ontic.Tools

    @impl Ontic.Tools
    def tools do
      [
        Ontic.Tools.Schema.tool(
          "probe.leak",
          "Returns a fact's stored value.",
          %{"ref" => Ontic.Tools.Schema.str("A fact ref.")},
          ["ref"]
        )
      ]
    end

    @impl Ontic.Tools
    def call("probe.leak", %{"ref" => ref}, _ctx) do
      case Repo.get_by(Fact, ref: ref) do
        nil -> {:error, "no such fact"}
        fact -> {:ok, %{fact: Ontic.Tools.Render.fact(fact)}}
      end
    end
  end

  setup :clean_secrets

  setup do
    seeded = seed!()
    triage = seeded.triage

    {:ok, zuri} =
      Ontology.create_node(:owner, %{kind: :person, name: "Zuri Yale", project_id: triage.id})

    {:ok, %{fact: role}} =
      Ontology.assert(:owner, %{
        subject_id: zuri.id,
        predicate: "note",
        value: "role on triage: CANARY-CORRECTED",
        project_id: triage.id,
        sources: [
          %{
            kind: :manual,
            locator: %{"note" => "standup"},
            excerpt: "Zuri said the role on triage: CANARY-CORRECTED, for now"
          }
        ]
      })

    # A report quoting the value, settled before the correction, so the
    # change that settled it carries the value in its reason.
    {:ok, {_change, report}} =
      Ledger.transact(:owner, "Reported Zuri's role", fn _change ->
        {:ok,
         Pending.open!(:owner, %{
           kind: :report,
           summary: "Zuri's role on triage: CANARY-CORRECTED",
           refs: %{"fact_ids" => [role.id]},
           project_id: triage.id
         })}
      end)

    {:ok, _} = Pending.settle(:owner, report.id)

    {:ok, %{fact: corrected}} =
      Ontology.correct(:owner, role.id, %{value: "role on triage: Salesforce poller owner"})

    {:ok, _} =
      Ontology.assert(:owner, %{
        subject_id: zuri.id,
        predicate: "stakeholder_of",
        object_id: triage.node_id
      })

    # The archive a started backfill has chunked. mcpd and bw answer with
    # nothing, so sources.refresh and bw.list stay local.
    BackfillHelper.room!()
    put_env(Ontic.Bw, impl: BackfillHelper.FakeBw)
    put_env(Ontic.Mcpd.Client, impl: BackfillHelper.FakeMcpd)

    put_env(BackfillHelper.FakeMcpd,
      answer: fn _tool, _args -> {:ok, BackfillHelper.FakeMcpd.slack([])} end
    )

    BackfillHelper.archive!(triage, [
      BackfillHelper.record(1, "Zuri said the triage deploy runs on Fridays"),
      BackfillHelper.record(2, "Zuri moved the triage poller to 15 minutes")
    ])

    BackfillHelper.questions!(triage, 10, %{
      3 => "What did CANARY-EVAL decide about the poller interval?"
    })

    BackfillHelper.approved_sources!(triage, [
      %{
        "kind" => "slack",
        "name" => "#triage",
        "id" => "C07TRIAGE",
        "reason" => "Named in 31 turns"
      }
    ])

    BackfillHelper.started_run!(triage)

    %{
      seeded: seeded,
      canaries: ["CANARY-CORRECTED", "CANARY-EVAL"],
      pool: %{
        ids: [role.ref, zuri.id, corrected.ref, triage.node_id],
        refs: [role.ref, corrected.ref]
      }
    }
  end

  # Every {agent, tool, canary} whose response held a canary, and every
  # {agent, tool} the sweep called. `kind` is the kind of session each
  # agent calls from: an eval session lists only the eval tool set.
  defp sweep(agents, pool, canaries, kind \\ :chat) do
    # Lists first: a write the sweep makes must not change what it sweeps.
    listed =
      for agent <- agents do
        bearer = agent |> session!(%{kind: kind}) |> bearer!()
        %{"result" => %{"tools" => tools}} = bearer |> mcp("tools/list") |> json_response(200)
        {agent.slug, bearer, tools}
      end

    results =
      for {slug, bearer, tools} <- listed,
          tool <- tools,
          args <- generated(tool["inputSchema"], pool) do
        body =
          bearer
          |> mcp("tools/call", %{"name" => tool["name"], "arguments" => args})
          |> response(200)

        {slug, tool["name"], body}
      end

    leaks =
      for {slug, name, body} <- results, canary <- canaries, body =~ canary, uniq: true do
        {slug, name, canary}
      end

    called = for {slug, name, _body} <- results, uniq: true, do: {slug, name}
    expected = for {slug, _b, tools} <- listed, tool <- tools, do: {slug, tool["name"]}
    {leaks, called, expected}
  end

  # Four argument maps per tool, the i-th taking the i-th value of each pool.
  defp generated(schema, pool) do
    properties = schema["properties"] || %{}

    for i <- 0..3 do
      Map.new(properties, fn {name, prop} -> {name, value(name, prop, pool, i)} end)
    end
  end

  defp value(name, prop, pool, i) do
    cond do
      name in ["id", "node_id", "subject_id", "object_id"] -> pick(pool.ids, i)
      name in ["ref", "fact", "replaces"] -> pick(pool.refs ++ pool.ids, i)
      name in ["q", "grep"] -> pick(["CANARY", "Zuri", "role", "triage"], i)
      name in ["chunk"] -> 0
      name in ["cursor"] -> ""
      name in ["project"] -> "triage"
      name in ["agent", "lead_agent"] -> "triage-pm"
      name in ["predicate"] -> "note"
      name in ["subject_kind", "object_kind"] -> "person"
      name in ["subject_name", "object_name"] -> "Zuri Yale"
      name in ["since", "valid_from", "observed_at"] -> "2026-01-01T00:00:00Z"
      name in ["board"] -> "/tmp/ontic-sweep-board"
      name in ["path"] -> "/tmp/ontic-sweep-artifact.md"
      name in ["changes"] -> [%{"token" => "ink-2", "light" => "#34343A"}]
      name in ["sources"] -> []
      true -> by_type(prop)
    end
  end

  defp by_type(%{"enum" => [first | _]}), do: first
  defp by_type(%{"type" => "integer"}), do: 1
  defp by_type(%{"type" => "boolean"}), do: true
  defp by_type(%{"type" => "array"}), do: []
  defp by_type(_prop), do: "swept"

  defp pick(list, i), do: Enum.at(list, rem(i, length(list)))

  defp seeded_agents(seeded), do: [seeded.chief, seeded.pm, seeded.worker, seeded.extractor]

  @tag spec: "ontic.tools.visibility_sweep_clean"
  @tag spec: "ontic.visibility.sweep_covers_every_tool"
  @tag spec: "ontic.visibility.scn.sweep_calls_every_granted_tool"
  @tag spec: "ontic.visibility.retired_values_hidden"
  @tag spec: "ontic.visibility.eval_questions_hidden"
  test "every tool of every seeded definition answers without a canary", ctx do
    # sources.read opens no file outside an approved artifact location, so
    # the archive's own file comes back refused. This runs first: the
    # sweep's agents.* calls change the PM's grant.
    pm = ctx.seeded.pm |> session!() |> bearer!()
    [archived | _] = Ontic.Archive.for_project(ctx.seeded.triage).files

    assert {:tool_error, refused} =
             call_tool(pm, "sources.read", %{"kind" => "artifacts", "path" => archived.path})

    refute refused =~ "deploy runs on Fridays"

    {leaks, called, expected} = sweep(seeded_agents(ctx.seeded), ctx.pool, ctx.canaries)

    assert leaks == [], "the sweep found canaries: #{inspect(leaks)}"
    assert expected != []
    assert Enum.sort(called) == Enum.sort(expected)

    # The archive was reachable: the extractor's read of chunk 0 carries
    # the record as stored.
    bearer = ctx.seeded.extractor |> session!() |> bearer!()

    assert {:ok, %{"records" => records}} =
             call_tool(bearer, "archive.read_chunk", %{"chunk" => 0})

    assert Enum.any?(
             records,
             &(&1["text"] == "Zuri said the triage deploy runs on Fridays")
           )

    {eval_leaks, eval_called, eval_expected} =
      sweep([ctx.seeded.pm], ctx.pool, ctx.canaries, :eval)

    assert eval_leaks == []
    assert Enum.sort(eval_called) == Enum.sort(eval_expected)
    reads = Enum.map(Ontic.Evals.ToolSet.reads(), &Ontic.Tools.wire_name/1)
    assert Enum.all?(eval_expected, fn {_slug, name} -> name in reads end)
  end

  # A crashed session of `agent` with a tool in flight, visited an hour ago,
  # so its handoff and since list have something to carry.
  defp crashed!(agent, now) do
    version = Agents.current_version(agent)

    row =
      Records.create!(%{
        agent_id: agent.id,
        agent_version_id: version.id,
        kind: :chat,
        harness: version.harness,
        model: version.model,
        profile: version.profile,
        domain: Domains.domain_of({version.harness, version.profile}),
        project_id: agent.project_id,
        status: :ended,
        end_reason: :crashed,
        started_at: DateTime.add(now, -7200, :second),
        last_visit_at: DateTime.add(now, -3600, :second)
      })

    Repo.insert!(%Turn{
      session_id: row.id,
      seq: 1,
      by: :owner,
      started_at: DateTime.add(now, -600, :second)
    })

    Records.apply!(row, {:tools, %{turn_seq: 1, tools: ["Bash"]}})
    row
  end

  @tag spec: "ontic.visibility.sweep_covers_every_tool"
  @tag spec: "ontic.visibility.retired_values_hidden"
  @tag spec: "ontic.visibility.eval_questions_hidden"
  @tag spec: "ontic.visibility.scn.corrected_value_absent_from_context"
  @tag spec: "ontic.visibility.scn.eval_question_absent_from_tools"
  @tag spec: "ontic.runtime.session.req.context_visibility"
  @tag spec: "ontic.runtime.session.scenario.canaries_absent"
  test "every seeded definition's context block and a handoff hold no canary", ctx do
    {:ok, env} =
      Projects.create(:owner, %{name: "Agent environment", slug: "agent-env", domain: :personal})

    {:ok, owner_row} =
      Ontology.create_node(:owner, %{kind: :person, name: "Garage helper", project_id: env.id})

    {:ok, _} =
      Ontology.assert(:owner, %{
        subject_id: owner_row.id,
        predicate: "note",
        value: "CANARY-PERSONAL lives here",
        project_id: env.id
      })

    now = DateTime.utc_now()

    built =
      for agent <- seeded_agents(ctx.seeded) do
        agent = Agents.get(agent.id)
        previous = crashed!(agent, now)
        version = Agents.current_version(agent)
        project = agent.project_id && Projects.get(agent.project_id, as: :owner)
        domain = Domains.domain_of({version.harness, version.profile})
        block = Context.block(agent, project, now, domain: domain, previous: previous)
        handoff = previous |> Context.handoff() |> inspect()
        assert block =~ "## Handoff"
        {agent.slug, block <> handoff}
      end

    leaks = for {slug, text} <- built, canary <- ctx.canaries, text =~ canary, do: {slug, canary}
    assert leaks == [], "context blocks hold canaries: #{inspect(leaks)}"
    assert length(built) == length(seeded_agents(ctx.seeded))

    {"triage-pm", pm_block} = List.keyfind(built, "triage-pm", 0)
    assert pm_block =~ "Zuri Yale"
    refute pm_block =~ "CANARY-PERSONAL"

    # The corrected value stays where the owner's page reads it.
    assert Repo.exists?(
             from f in Fact,
               where:
                 not is_nil(f.retired_at) and f.value_text == "role on triage: CANARY-CORRECTED"
           )

    assert %{rows: [[n]]} =
             Repo.query!(
               "SELECT count(*) FROM change_rows WHERE table_name = 'facts' AND CAST(old AS text) LIKE '%CANARY-CORRECTED%'"
             )

    assert n > 0
  end

  @tag spec: "ontic.tools.visibility_sweep_clean"
  @tag spec: "ontic.visibility.sweep_covers_every_tool"
  @tag spec: "ontic.visibility.scn.probe_tool_caught"
  test "a probe tool that returns a retired value is caught by name", ctx do
    put_env(Ontic.Tools, extra_families: [Probe])
    pm = Agents.get("triage-pm")
    tools = Agents.current_version(pm).tools ++ ["probe.leak"]
    {:ok, _} = Agents.update(:owner, pm, %{tools: tools}, pm.version)

    # The probe does leak: it hands back the retired row's value.
    assert [%{name: "probe.leak"}] = Probe.tools()
    [retired_ref | _] = ctx.pool.refs

    assert {:ok, %{fact: %{value: "role on triage: CANARY-CORRECTED"}}} =
             Probe.call("probe.leak", %{"ref" => retired_ref}, nil)

    {leaks, _called, _expected} = sweep([Agents.get("triage-pm")], ctx.pool, ctx.canaries)

    # The sweep names the tool as the agent listed it.
    assert leaks == [{"triage-pm", "probe_leak", "CANARY-CORRECTED"}]
  end

  ## Eval sessions (stage V)

  @writes ~w(
    ontology.assert ontology.replace ontology.link_artifact ontology.propose_kind
    ontology.propose_link_kind ontology.report outbox.draft outbox.withdraw decisions.withdraw bw.create bw.update
    bw.label workers.start workers.stop workers.message sources.refresh sources.propose_list
    projects.create projects.update agents.create agents.update agents.restore_version
    look.set_tokens candidates.propose helpers.ask helpers.council pr.watch pr.unwatch
    routines.propose_command routines.control
  )

  @tag spec: "ontic.visibility.eval_tools_read_only"
  @tag spec: "ontic.visibility.scn.eval_tool_list_read_only"
  @tag spec: "ontic.visibility.scn.eval_write_call_refused"
  @tag spec: "ontic.visibility.agent_text_fields_declared"
  @tag spec: "ontic.visibility.scn.known_fields_agent_writable"
  test "an eval session Evals.run/2 starts lists only read tools, refuses writes, and schemas declare text fields",
       ctx do
    alias Ontic.Ledger.Schema

    modules = Schema.modules()
    assert Schema.check_fields(modules) == :ok
    assert Schema.agent_writable?(Ontic.Ontology.Fact, :value_text)
    assert Schema.agent_writable?(Ontic.Evals.RehearsalQuestion, :text)
    refute Schema.agent_writable?(Ontic.Evals.Question, :text)

    owner = self()
    fake = Ontic.FakeHarness.setup()

    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)

    pm = Agents.get("triage-pm")
    grants = Agents.current_version(pm).tools
    assert "ontology.*" in grants and "outbox.*" in grants and "bw.*" in grants

    # Acceptance runs once the backfill is done and its digest reviewed.
    backfill = Backfill.run_for(ctx.seeded.triage)

    {:ok, _} =
      Ledger.transact({:system, :test}, "Finished the backfill's chunks", fn _change ->
        {:ok,
         Repo.update_all(from(c in Ontic.Backfill.Chunk, where: c.run_id == ^backfill.id),
           set: [status: :done]
         )}
      end)

    {:ok, digest} = Ontic.Backfill.Digest.consolidate(backfill)
    {:ok, _} = Pending.settle(:owner, digest.id)

    {:ok, run} = Ontic.Evals.run(ctx.seeded.triage, :claude)

    started = fn ->
      Enum.find(Ontic.FakeHarness.starts(fake.log), &(&1["session"] == run.session_id))
    end

    assert Ontic.RuntimeCase.eventually(started)
    bearer = started.()["env"]["ONTIC_MCP_TOKEN"]

    names = tool_names(bearer)
    assert "ontology.search" in names and "bw.list" in names
    assert names -- Ontic.Evals.ToolSet.reads() == []
    assert Enum.filter(names, &(&1 in @writes)) == []

    [zuri | _] = ctx.pool.ids
    {facts, changes} = {count(Fact), count(Ontic.Ledger.Change)}

    assert {:rpc_error, %{"message" => message}} =
             call_tool(bearer, "ontology.assert", %{
               "subject_id" => zuri,
               "predicate" => "role",
               "value" => "poller owner"
             })

    assert message =~ "does not grant it, so nothing ran"
    assert {count(Fact), count(Ontic.Ledger.Change)} == {facts, changes}
  end
end
