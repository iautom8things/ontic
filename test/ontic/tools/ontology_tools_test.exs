defmodule Ontic.Tools.OntologyToolsTest do
  # The ontology family over /mcp: writes attributed to the calling turn and
  # citing it, the per-turn report, domain-scoped reads, retired values kept
  # out, and served refs recorded once per session, turn and ref.
  use OnticWeb.ConnCase, async: true

  @moduletag :tools

  import Ecto.Query
  import Ontic.ToolsHelpers

  alias Ontic.{Ledger, Ontology, Pending, Projects, Repo, Tools}
  alias Ontic.Ledger.Change
  alias Ontic.Ontology.{Fact, FactSource, Node, Source}
  alias Ontic.Pending.Item
  alias Ontic.Tools.ServedRef

  setup :clean_secrets

  defmodule TransactionSpy do
    @behaviour Ontic.Secrets

    @impl Ontic.Secrets
    def screen(_text, _opts) do
      send(self(), {:screened, Ontic.Repo.in_transaction?()})
      :clean
    end
  end

  setup do
    seeded = seed!()

    {:ok, poller} =
      Ontology.create_node(:owner, %{
        kind: :repo,
        name: "Salesforce poller",
        project_id: seeded.triage.id
      })

    Map.put(seeded, :poller, poller)
  end

  defp sources_of(fact) do
    Repo.all(
      from s in Source,
        join: fs in FactSource,
        on: fs.source_id == s.id,
        where: fs.fact_id == ^fact.id,
        select: s
    )
  end

  defp change_for(fact) do
    Repo.one(
      from c in Change,
        join: r in "change_rows",
        on: r.change_id == c.id,
        where: r.table_name == "facts" and r.row_id == ^fact.id and r.op == "INSERT",
        select: c
    )
  end

  @tag spec: "ontic.tools.report_groups_turn"
  @tag spec: "ontic.ontology.req.project_truth"
  @tag spec: "ontic.runtime.session.req.context_block"
  test "inferences stay quiet and delegated choices require reasons and cite their agent", ctx do
    session = session!(ctx.pm, turn: 1)
    b = bearer!(session)

    args = %{
      "subject_name" => "Indexing",
      "predicate" => "agreement",
      "value" => "Try GIN",
      "qualifiers" => %{"role" => "provisional"}
    }

    {:ok, %{fact: premise}} =
      Ontology.assert(:owner, %{
        subject_id: ctx.poller.id,
        project_id: ctx.triage.id,
        predicate: "note",
        value: "Large tables"
      })

    assert {:ok, %{"fact" => %{"ref" => ref}}} =
             call_tool(b, "ontology.assert", Map.put(args, "derived_from", [premise.ref]))

    assert %{current: [], attention: []} = Ontology.Resolver.agreements(ctx.triage)
    {_, pins} = Ontic.Context.claims(ctx.triage, :work, DateTime.utc_now())
    refute Enum.any?(pins, &(&1.ref == ref))
    assert {:ok, _} = Ontology.retract(:owner, premise.id)
    assert [%{ref: ^ref}] = Ontology.Resolver.agreements(ctx.triage).attention

    assert {:ok, %{"facts" => []}} =
             call_tool(b, "ontology.report", %{"summary" => "Brainstorming"})

    refute Repo.exists?(
             from i in Item, where: i.kind == :report and i.refs["session_id"] == ^session.id
           )

    assert {:tool_error, _} =
             call_tool(b, "ontology.assert", put_in(args, ["qualifiers", "role"], "owner"))

    args = %{args | "subject_name" => "Search", "qualifiers" => %{"role" => "delegated"}}
    assert {:tool_error, _} = call_tool(b, "ontology.assert", args)

    assert {:ok, _} =
             call_tool(
               b,
               "ontology.assert",
               put_in(args, ["qualifiers", "note"], "Faster lookups")
             )

    assert [fact] = Ontology.Resolver.agreements(ctx.triage).current
    assert fact.qualifiers["note"] == "Faster lookups"
    {lines, _} = Ontic.Context.claims(ctx.triage, :work, DateTime.utc_now())
    assert Enum.join(lines) =~ "delegated agent decision (Faster lookups) Try GIN"
    assert change_for(fact).actor_id == ctx.pm.id
    assert Enum.any?(sources_of(fact), &(&1.locator["session_id"] == session.id))
  end

  @tag spec: "ontic.ontology.req.decision_records"
  @tag spec: "ontic.ontology.req.links_never_loop"
  test "an agent records who decided, why and what a decision replaced", ctx do
    b = bearer!(session!(ctx.pm, turn: 1))
    u = System.unique_integer([:positive])
    {old, new} = {"Queue in Redis #{u}", "Queue in Postgres #{u}"}

    record = fn subject, args ->
      call_tool(
        b,
        "ontology.assert",
        Map.merge(%{"subject_kind" => "decision", "subject_name" => subject}, args)
      )
    end

    replaces = &%{"predicate" => "supersedes", "object_kind" => "decision", "object_name" => &1}

    assert {:ok, %{"fact" => %{"review" => "unreviewed", "qualifiers" => %{"note" => _}}}} =
             record.(new, %{
               "predicate" => "decided_by",
               "object_kind" => "person",
               "object_name" => "Ana Diaz #{u}",
               "qualifiers" => %{"note" => "Sent using Claude"}
             })

    assert {:ok, %{"fact" => %{"value" => "One store to back up"}}} =
             record.(new, %{"predicate" => "because", "value" => "One store to back up"})

    assert {:ok, %{"outcome" => "created"}} = record.(new, replaces.(old))
    assert {:tool_error, _} = record.(old, replaces.(new))
    assert {:tool_error, _} = record.(new, replaces.(new))
  end

  @tag spec: "ontic.ontology.req.project_truth"
  test "an agent with fresh external evidence cannot replace an owner agreement", ctx do
    {:ok, %{fact: owner}} =
      Ontology.capture_agreement(:owner, ctx.triage, "Storage", "SQLite", %{"message" => "1"})

    session = session!(ctx.pm, turn: 1)
    actor = {:agent, ctx.pm.id, session.id, 1}
    source = %{kind: :jira_issue, locator: %{"key" => "ABC-42"}}

    assert {:error, :reserved_agreement} =
             Ontology.replace(actor, owner.id, %{value: "Redis"}, [source])

    assert {:error, :reserved_agreement} =
             Ontology.assert(actor, %{
               predicate: "agreement",
               subject_id: owner.subject_id,
               value: "Redis"
             })

    assert {:error, :owner_only} = Ontology.revise_agreement(actor, owner, :retire)
    assert Repo.reload!(owner).status == :current
    assert {:ok, _} = Ontology.revise_agreement(:owner, owner, :retire)

    for role <- ["delegated", "provisional"] do
      assert {:error, :retracted} =
               Ontology.capture_agreement(actor, ctx.triage, "Storage", "SQLite", %{
                 "role" => role,
                 "note" => "Small tables"
               })
    end

    assert [] == Ontology.Resolver.agreements(ctx.triage).current

    assert {:ok, _} =
             Ontology.capture_agreement(:owner, ctx.triage, "Storage", "SQLite", %{
               "message" => "2"
             })
  end

  @tag spec: "ontic.tools.assert_reads_slot_first"
  test "the served assert description tells agents to read the slot and use replaces", ctx do
    %{"result" => %{"tools" => tools}} =
      ctx.pm |> session!() |> bearer!() |> mcp("tools/list") |> json_response(200)

    %{"description" => description} =
      Enum.find(tools, &(&1["name"] == Tools.wire_name("ontology.assert")))

    assert description =~ "read the slot first with " <> Tools.wire_text("ontology.facts")
    assert description =~ "pass replaces when the state changed"
  end

  @tag spec: "ontic.tools.mcp_on_agent_endpoint"
  @tag spec: "ontic.tools.writes_attributed_to_turn"
  test "assert, replace and get attribute writes to the calling turn, preserve sources, and return node props",
       ctx do
    {:ok, runbook} =
      Ontology.create_node(:owner, %{
        kind: :repo,
        name: "Triage runbook",
        props: %{"url" => "https://github.com/example/triage-runbook"},
        project_id: ctx.triage.id
      })

    session = session!(ctx.pm, turn: 4)
    bearer = bearer!(session)

    assert {:ok,
            %{"node" => %{"props" => %{"url" => "https://github.com/example/triage-runbook"}}}} =
             call_tool(bearer, "ontology.get", %{"id" => runbook.id})

    assert {:ok, %{"fact" => %{"ref" => ref}, "outcome" => "created"}} =
             call_tool(bearer, "ontology.assert", %{
               "subject_kind" => "person",
               "subject_name" => "Zuri Yale",
               "predicate" => "stakeholder_of",
               "object_id" => ctx.triage.node_id,
               "valid_from" => "2026-12-04T09:00:00Z"
             })

    fact = Repo.get_by!(Fact, ref: ref)
    assert fact.valid_from == ~U[2026-12-04 09:00:00.000000Z]
    assert %Change{actor_kind: :agent, session_id: sid, turn_seq: 4} = change_for(fact)
    assert sid == session.id
    assert change_for(fact).actor_id == ctx.pm.id

    assert [%Source{kind: :harness_turn, locator: %{"session_id" => ^sid, "turn" => 4}}] =
             sources_of(fact)

    {:ok, %{fact: old}} =
      Ontology.assert(:owner, %{
        subject_id: ctx.poller.id,
        predicate: "note",
        value: "polls every 15 minutes",
        project_id: ctx.triage.id
      })

    turn!(session, 6)

    assert {:ok, %{"fact" => %{"ref" => new_ref}, "replaced" => %{"ref" => old_ref}}} =
             call_tool(bearer, "ontology.replace", %{
               "fact" => old.ref,
               "value" => "polls every 5 minutes",
               "sources" => [
                 %{"kind" => "bw_ticket", "locator" => %{"board" => "ontic", "id" => "app-3k2"}}
               ]
             })

    assert old_ref == old.ref
    replaced = Repo.get_by!(Fact, ref: new_ref)
    kinds = replaced |> sources_of() |> Enum.map(&{&1.kind, &1.locator}) |> Enum.sort()

    assert kinds == [
             {:bw_ticket, %{"board" => "ontic", "id" => "app-3k2"}},
             {:harness_turn, %{"session_id" => session.id, "turn" => 6}}
           ]

    assert change_for(replaced).turn_seq == 6
  end

  @tag spec: "ontic.tools.writes_attributed_to_turn"
  @tag spec: "ontic.ontology.req.link_kinds_check_kinds"
  test "refusals for bad kinds, domains, link kinds, or confirmed facts leave no orphan node or change",
       ctx do
    {:ok, garage} =
      Ontology.create_node(:owner, %{kind: :repo, name: "Garage repo", domain: :personal})

    {:ok, case_poller} =
      Ontology.create_node(:owner, %{kind: :repo, name: "Case poller", project_id: ctx.triage.id})

    {:ok, %{fact: old}} =
      Ontology.assert(:owner, %{
        subject_id: ctx.poller.id,
        predicate: "relates_to",
        object_id: ctx.triage.node_id,
        project_id: ctx.triage.id
      })

    {:ok, %{fact: confirmed}} =
      Ontology.replace(:owner, old.id, %{object_id: case_poller.id}, nil)

    {:ok, _confirmed} = Ontology.confirm(:owner, confirmed.id)

    bearer = ctx.pm |> session!() |> bearer!()
    {nodes, changes} = {count(Node), count(Change)}
    new_subject = %{"subject_kind" => "person", "subject_name" => "Rita Okafor"}

    refusals = [
      {"ontology.assert",
       %{
         "subject_kind" => "conversation",
         "subject_name" => "cedar-4c",
         "predicate" => "works_on",
         "object_kind" => "ticket",
         "object_name" => "CP-2"
       }, "works_on does not run from conversation"},
      {"ontology.assert",
       Map.merge(new_subject, %{
         "predicate" => "relates_to",
         "object_kind" => "spaceship",
         "object_name" => "Apollo"
       }), "spaceship is not a kind"},
      {"ontology.assert",
       Map.merge(new_subject, %{
         "predicate" => "relates_to",
         "object_id" => garage.id
       }), "no node this session can see"},
      {"ontology.assert", Map.merge(new_subject, %{"predicate" => "relates_to", "value" => "x"}),
       "relates_to links to a node"},
      {"ontology.assert",
       Map.merge(new_subject, %{
         "predicate" => "note",
         "object_kind" => "repo",
         "object_name" => "Support triage"
       }), "note holds a value"},
      {"ontology.replace",
       %{"fact" => old.ref, "object_kind" => "repo", "object_name" => "Support triage"},
       "no longer stands"},
      {"ontology.replace",
       %{"fact" => confirmed.ref, "object_kind" => "repo", "object_name" => "Support triage"},
       "Owner confirmed that fact"}
    ]

    for {tool, args, said} <- refusals do
      assert {:tool_error, message} = call_tool(bearer, tool, args)
      assert message =~ said
    end

    assert {count(Node), count(Change)} == {nodes, changes}
  end

  @tag spec: "ontic.visibility.agent_text_screened"
  test "assert, replace and link_artifact screen with no database transaction open", ctx do
    use_secrets(impl: TransactionSpy)
    bearer = ctx.pm |> session!() |> bearer!()

    assert {:ok, %{"fact" => %{"ref" => ref}}} =
             call_tool(bearer, "ontology.assert", %{
               "subject_kind" => "person",
               "subject_name" => "Rita Okafor",
               "predicate" => "relates_to",
               "object_kind" => "repo",
               "object_name" => "Support triage"
             })

    assert screens() == [false, false, false]

    assert {:ok, %{"outcome" => "replaced"}} =
             call_tool(bearer, "ontology.replace", %{
               "fact" => ref,
               "object_kind" => "repo",
               "object_name" => "Case poller"
             })

    assert screens() == [false, false]

    assert {:ok, %{"artifact" => _artifact}} =
             call_tool(bearer, "ontology.link_artifact", %{
               "subject_kind" => "person",
               "subject_name" => "Yuki Tanaka",
               "name" => "Poller runbook",
               "url" => "https://example.test/poller-runbook"
             })

    assert screens() == [false, false, false]
  end

  defp screens(acc \\ []) do
    receive do
      {:screened, open?} -> screens([open? | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  @tag spec: "ontic.tools.report_groups_turn"
  test "a report lists exactly the facts its turn asserted or replaced", ctx do
    session = session!(ctx.pm, turn: 4)
    b = bearer!(session)

    assert_note = fn text ->
      {:ok, %{"fact" => %{"ref" => ref}}} =
        call_tool(b, "ontology.assert", %{
          "subject_id" => ctx.poller.id,
          "predicate" => "note",
          "value" => text
        })

      ref
    end

    f1 = assert_note.("F1 the poller logs to Datadog")
    turn!(session, 5)
    f2 = assert_note.("F2 the poller retries three times")
    f3 = assert_note.("F3 the poller owner is Zuri")
    f4 = assert_note.("F4 the poller runs on homebox")

    {:ok, %{"fact" => %{"ref" => f5}}} =
      call_tool(b, "ontology.replace", %{
        "fact" => f4,
        "value" => "F5 the poller runs on annex-prod"
      })

    open_reports = fn ->
      Repo.all(from i in Item, where: i.kind == :report and i.status == :open)
    end

    before = length(open_reports.())

    assert {:ok, %{"facts" => refs}} =
             call_tool(b, "ontology.report", %{"summary" => "Noted how the poller runs."})

    assert Enum.sort(refs) == Enum.sort([f2, f3, f4, f5])
    refute f1 in refs
    assert length(open_reports.()) == before + 1
    [item] = Enum.filter(open_reports.(), &(&1.refs["session_id"] == session.id))
    assert Enum.sort(item.refs["fact_refs"]) == Enum.sort(refs)
    assert item.summary =~ "Triage PM: Noted how the poller runs."
  end

  @tag spec: "ontic.tools.reads_scoped"
  @tag spec: "ontic.domains.req.scoped_reads"
  test "a work session reads no personal node, fact or project; the chief reads both", ctx do
    env = Ontic.ToolsHelpers.env_project!()
    personal = Repo.get!(Node, env.node_id)
    work = Repo.get!(Node, ctx.triage.node_id)

    {:ok, %{fact: dentist}} =
      Ontology.assert(:owner, %{
        subject_id: personal.id,
        predicate: "note",
        value: "dentist appointment moved to Friday CANARY-PERSONAL",
        project_id: env.id
      })

    {:ok, %{fact: zuri}} =
      Ontology.assert(:owner, %{
        subject_id: work.id,
        predicate: "note",
        value: "Zuri owns the Salesforce poller CANARY-WORK",
        project_id: ctx.triage.id
      })

    {:ok, %{fact: link}} =
      Ontology.assert(:owner, %{
        subject_id: work.id,
        predicate: "relates_to",
        object_id: personal.id
      })

    pm = ctx.pm |> session!() |> bearer!()
    chief = ctx.chief |> session!() |> bearer!()

    assert {:ok, %{"facts" => []}} = call_tool(pm, "ontology.search", %{"q" => "Friday"})

    assert {:ok, %{"facts" => [%{"ref" => ref}]}} =
             call_tool(pm, "ontology.search", %{"q" => "Zuri"})

    assert ref == zuri.ref

    assert {:ok, %{"facts" => [%{"ref" => d_ref}]}} =
             call_tool(chief, "ontology.search", %{"q" => "Friday"})

    assert d_ref == dentist.ref

    responses =
      [
        call_tool(pm, "ontology.search", %{"q" => "CANARY"}),
        call_tool(pm, "ontology.neighbors", %{"node_id" => work.id}),
        call_tool(pm, "ontology.facts", %{"node_id" => work.id}),
        call_tool(pm, "ontology.get", %{"id" => personal.id}),
        call_tool(pm, "status.project", %{"project" => "agent-environment"}),
        call_tool(pm, "status.project", %{"project" => "triage"})
      ]
      |> inspect(limit: :infinity)

    assert {:tool_error, _} = call_tool(pm, "ontology.explain", %{"ref" => link.ref})
    refute responses =~ "CANARY-PERSONAL"
    refute responses =~ "Agent environment"
    refute responses =~ link.ref
    assert responses =~ "CANARY-WORK"

    assert {:ok, %{"facts" => facts}} = call_tool(chief, "ontology.search", %{"q" => "CANARY"})
    assert Enum.sort(Enum.map(facts, & &1["ref"])) == Enum.sort([dentist.ref, zuri.ref])
  end

  @tag spec: "ontic.tools.served_refs_recorded"
  @tag spec: "ontic.tools.reads_scoped"
  @tag spec: "ontic.visibility.retired_values_hidden"
  test "served refs record visible facts once per session/turn and never expose or record retired or cross-domain facts",
       ctx do
    env = Ontic.ToolsHelpers.env_project!()

    {:ok, %{fact: link}} =
      Ontology.assert(:owner, %{
        subject_id: ctx.triage.node_id,
        predicate: "relates_to",
        object_id: env.node_id,
        project_id: ctx.triage.id
      })

    {:ok, %{fact: old}} =
      Ontology.assert(:owner, %{
        subject_id: ctx.poller.id,
        predicate: "note",
        value: "poll_interval 15 minutes",
        project_id: ctx.triage.id
      })

    {:ok, %{fact: new}} = Ontology.correct(:owner, old.id, %{value: "poll_interval 5 minutes"})

    {:ok, _} =
      Ledger.transact(:owner, "Noted three refs", fn _change ->
        {:ok,
         Pending.open!(:owner, %{
           kind: :report,
           summary: "See #{old.ref}, #{link.ref} and #{new.ref}.",
           project_id: ctx.triage.id
         })}
      end)

    session = session!(ctx.pm, turn: 2)
    b = bearer!(session)

    seen =
      inspect([
        call_tool(b, "ontology.facts", %{"node_id" => ctx.poller.id}),
        call_tool(b, "ontology.facts", %{"node_id" => ctx.poller.id}),
        call_tool(b, "ontology.explain", %{"ref" => old.ref}),
        call_tool(b, "ontology.get", %{"id" => old.ref})
      ])

    refute seen =~ "15 minutes"
    assert seen =~ "5 minutes"

    assert {:tool_error, _} = call_tool(b, "ontology.explain", %{"ref" => link.ref})
    assert {:ok, %{"items" => items}} = call_tool(b, "status.waiting")
    assert inspect(items) =~ old.ref

    served = Tools.served_refs(session.id, 2)
    assert served == [new.ref]
    assert Repo.all(ServedRef.for_turn(session.id, 2)) == served
    assert count("served_refs") == 1

    # Another session does not inherit a ref served only to this session.
    {:ok, %{fact: separate}} =
      Ontology.assert(:owner, %{
        subject_id: ctx.poller.id,
        predicate: "note",
        value: "separate work note",
        project_id: ctx.triage.id
      })

    {:ok, _} = call_tool(b, "ontology.get", %{"id" => separate.ref})
    assert separate.ref in Tools.served_refs(session.id, 2)

    other = session!(ctx.pm, turn: 2)
    {:ok, _} = other |> bearer!() |> call_tool("status.waiting")
    refute separate.ref in Tools.served_refs(other.id, 2)
  end

  @tag spec: "ontic.ontology.req.confirmed_fact_change_needs_evidence"
  test "ontology.replace and assert(replaces:) accept new external sources and stored source_ids on confirmed facts",
       ctx do
    {:ok, %{fact: old}} =
      Ontology.assert(:owner, %{
        subject_id: ctx.poller.id,
        predicate: "note",
        value: "checkout is 5 commits behind",
        project_id: ctx.triage.id,
        sources: [%{kind: :artifact, locator: %{"path" => "/repo/kiln/old.md"}}]
      })

    {:ok, _} = Ontology.confirm(:owner, old.id)
    bearer = ctx.pm |> session!(turn: 3) |> bearer!()

    assert {:tool_error, msg} =
             call_tool(bearer, "ontology.replace", %{
               "fact" => old.ref,
               "value" => "checkout is current",
               "sources" => [
                 %{"kind" => "artifact", "locator" => %{"path" => "/repo/kiln/old.md"}}
               ]
             })

    assert msg =~ "Owner confirmed that fact"

    assert {:tool_error, msg2} =
             call_tool(bearer, "ontology.replace", %{
               "fact" => old.ref,
               "value" => "checkout is current",
               "sources" => [%{"kind" => "manual", "locator" => %{"note" => "my own claim"}}]
             })

    assert msg2 =~ "Owner confirmed that fact"

    assert {:ok, %{"fact" => %{"ref" => new_ref}, "outcome" => "replaced"}} =
             call_tool(bearer, "ontology.replace", %{
               "fact" => old.ref,
               "value" => "checkout is current on main",
               "sources" => [
                 %{
                   "kind" => "artifact",
                   "locator" => %{"path" => "/repo/kiln/CHANGELOG.md", "commit" => "abc123"}
                 }
               ]
             })

    new_fact = Repo.get_by!(Fact, ref: new_ref)
    assert new_fact.agent_changed

    {:ok, _} = Ontology.confirm(:owner, new_fact.id)

    {:ok, %{fact: other_fact}} =
      Ontology.assert(:owner, %{
        subject_id: ctx.poller.id,
        predicate: "note",
        value: "other work note",
        project_id: ctx.triage.id,
        sources: [%{kind: :bw_ticket, locator: %{"board" => "kiln", "id" => "kn-12"}}]
      })

    {:ok, %{"sources" => [explained_source | _]}} =
      call_tool(bearer, "ontology.explain", %{"ref" => other_fact.ref})

    work_source_id = explained_source["source_id"]

    assert {:ok, %{"fact" => %{"ref" => third_ref}, "outcome" => "replaced"}} =
             call_tool(bearer, "ontology.assert", %{
               "replaces" => new_fact.ref,
               "predicate" => "note",
               "value" => "checkout is current per kn-12",
               "sources" => [%{"source_id" => work_source_id, "excerpt" => "kn-12 updated main"}]
             })

    assert Repo.get_by!(Fact, ref: third_ref).agent_changed

    {:ok, personal_project} =
      Ontic.Projects.create(:owner, %{
        name: "Personal Secret #{System.unique_integer([:positive])}",
        kind: :initiative,
        domain: :personal
      })

    {:ok, %{fact: personal_fact}} =
      Ontology.assert(:owner, %{
        subject_id: personal_project.node_id,
        predicate: "note",
        value: "private note",
        project_id: personal_project.id,
        sources: [%{kind: :artifact, locator: %{"path" => "/private/secret.md"}}]
      })

    [personal_source] = sources_of(personal_fact)

    assert {:tool_error, err} =
             call_tool(bearer, "ontology.replace", %{
               "fact" => third_ref,
               "value" => "leaked",
               "sources" => [%{"source_id" => personal_source.id}]
             })

    assert err =~ "unknown source_id"
  end

  @tag spec: "ontic.ontology.req.statement_qualifiers"
  test "only the owner writes the role owner, and a refused call leaves nothing behind", ctx do
    bearer = ctx.pm |> session!() |> bearer!()
    name = "Shelf #{System.unique_integer([:positive])}"

    args = %{
      "subject_kind" => "repo",
      "subject_name" => name,
      "predicate" => "note",
      "value" => "The gate is off."
    }

    for role <- ["owner", " Owner "] do
      assert {:tool_error, message} =
               call_tool(
                 bearer,
                 "ontology.assert",
                 Map.put(args, "qualifiers", %{"role" => role})
               )

      assert message =~ "only they can write it"
    end

    refute Repo.exists?(from n in Node, where: n.name == ^name)

    assert {:ok, %{"fact" => %{"ref" => ref}}} = call_tool(bearer, "ontology.assert", args)

    assert {:tool_error, message} =
             call_tool(bearer, "ontology.replace", %{
               "fact" => ref,
               "value" => "The gate is gone.",
               "qualifiers" => %{"role" => "owner"}
             })

    assert message =~ "only they can write it"
    fact = Repo.get_by!(Fact, ref: ref)
    assert fact.status == :current

    new = %{value: "The gate is gone.", qualifiers: %{"role" => "owner"}}
    assert {:error, :owners_role} = Ontology.replace({:backfill, "run"}, fact.id, new, nil)

    assert {:ok, %{fact: %{qualifiers: %{"role" => "owner"}}}} =
             Ontology.replace(:owner, fact.id, new, nil)
  end
end
