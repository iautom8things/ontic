defmodule Ontic.Ontology.AssertTest do
  # The ontology's write rules in the sandbox: approved predicates, merged
  # sources, conflicts, replacements in world-time order, evidence for a
  # confirmed fact, corrections, gone sources and the actor on every change.
  # async: false -- contends on shared poll_interval/Zuri Yale unique indexes
  use Ontic.DataCase, async: false

  @moduletag :ontology

  import Ecto.Query

  alias Ontic.{Agents, Domains, Ledger, Ontology, Pending}
  alias Ontic.Ledger.Change
  alias Ontic.Ontology.{Conflict, Fact, FactSource, Source}
  alias Ontic.Sessions.Session

  setup do
    Ontology.Seeds.run!()
    triage = Ontic.Projects.get_by_slug("triage")
    pm = session!("triage-pm", 4)

    {:ok, zuri} =
      Ontology.create_node(:owner, %{kind: :person, name: "Zuri Yale", domain: :work})

    {:ok, ticket} = Ontology.create_node(:owner, %{kind: :ticket, name: "bw-7q2", domain: :work})

    %{
      triage: triage,
      case_triage: Repo.get!(Ontic.Ontology.Node, triage.node_id),
      pm: pm,
      zuri: zuri,
      ticket: ticket
    }
  end

  defp session!(slug, turn) do
    agent = Agents.get(slug)
    version = Agents.current_version(agent)

    session =
      Repo.insert!(%Session{
        agent_id: agent.id,
        agent_version_id: version.id,
        kind: :chat,
        harness: version.harness,
        model: version.model,
        profile: version.profile,
        domain: Domains.domain_of({version.harness, version.profile}),
        project_id: agent.project_id,
        status: :running
      })

    {:agent, agent.id, session.id, turn}
  end

  defp slack(ts, excerpt \\ nil),
    do: %{kind: :slack_message, locator: %{channel: "C07TRIAGE", ts: ts}, excerpt: excerpt}

  defp bw(id), do: %{kind: :bw_ticket, locator: %{board: "triage", ticket: id}}

  # A source Ontic fetched and stored, named by its id as evidence.
  defp fetched!(spec) do
    {:ok, {_change, source}} =
      Ledger.transact({:system, :sources}, "Fetched a source", fn _change ->
        {:ok,
         Source.insert_or_get!(%Source{
           kind: spec.kind,
           locator: spec.locator,
           locator_key: Source.locator_key(spec.locator),
           observed_at: DateTime.utc_now()
         })}
      end)

    %{source_id: source.id, excerpt: spec[:excerpt]}
  end

  defp poll_interval! do
    {:ok, _} =
      Ontology.propose_link_kind(:owner, %{
        key: "poll_interval",
        label: "poll interval",
        from_kinds: ["project"],
        object: :value,
        cardinality: :one
      })

    :ok
  end

  defp count(table), do: Repo.one!(from(r in table, select: count()))

  @tag spec: "ontic.ontology.req.link_kinds_check_kinds"
  test "refused link kinds write no fact, source, citation or change", ctx do
    {:ok, pane} = Ontology.create_node(:owner, %{kind: :conversation, name: "cedar-4c"})
    tables = [Fact, Source, FactSource, Change]
    before = Enum.map(tables, &count/1)

    attrs = %{
      subject_id: pane.id,
      predicate: "works_on",
      object_id: ctx.ticket.id,
      sources: [slack("1795883400.000400")]
    }

    assert {:error, {:kinds_outside_link, "works_on", :from, "conversation", ["person", "agent"]}} =
             Ontology.assert(:owner, attrs)

    assert {:error, {:kinds_outside_link, "works_on", :to, "conversation", ["project", "ticket"]}} =
             Ontology.assert(:owner, %{attrs | subject_id: ctx.zuri.id, object_id: pane.id})

    assert Enum.map(tables, &count/1) == before

    assert {:ok, %{outcome: :created}} =
             Ontology.assert(:owner, %{attrs | predicate: "relates_to"})
  end

  defp cited(fact) do
    Repo.all(
      from fs in FactSource,
        join: s in Source,
        on: s.id == fs.source_id,
        where: fs.fact_id == ^fact.id,
        select: {s.kind, s.locator_key}
    )
    |> Enum.sort()
  end

  describe "predicates" do
    @tag spec: "ontic.ontology.req.agents_propose_owner_approves"
    @tag spec: "ontic.ontology.req.predicate_is_approved_link_kind"
    test "unknown and unapproved predicates write nothing, and only the owner's approval lets facts use them",
         ctx do
      before = for t <- ["facts", "sources", "fact_sources", "changes"], do: count(t)

      assert {:error, {:unknown_predicate, "blocked_by_maybe"}} =
               Ontology.assert(ctx.pm, %{
                 subject_id: ctx.zuri.id,
                 predicate: "blocked_by_maybe",
                 object_id: ctx.case_triage.id,
                 sources: [slack("1732712345.000100")]
               })

      assert for(t <- ["facts", "sources", "fact_sources", "changes"], do: count(t)) == before

      assert {:ok, %{status: :proposed}} =
               Ontology.propose_link_kind(ctx.pm, %{
                 key: "escalates_to",
                 label: "escalates to",
                 from_kinds: ["ticket"],
                 to_kinds: ["person"],
                 cardinality: :many
               })

      assert [proposal] = Pending.list_open(DateTime.utc_now(), kind: :proposal)
      assert proposal.refs == %{"link_kind_key" => "escalates_to"}

      escalate = %{subject_id: ctx.ticket.id, predicate: "escalates_to", object_id: ctx.zuri.id}
      facts = count("facts")

      assert {:error, {:proposed_predicate, "escalates_to"}} = Ontology.assert(ctx.pm, escalate)
      assert {:error, :owner_only} = Ontology.approve_link_kind(ctx.pm, "escalates_to")
      assert count("facts") == facts
      assert Pending.get(proposal.id).status == :open

      assert {:ok, %{status: :approved}} = Ontology.approve_link_kind(:owner, "escalates_to")
      settled = Pending.get(proposal.id)
      assert settled.status == :settled
      assert Repo.get!(Change, settled.settled_change_id).actor_kind == :owner

      assert {:ok, %{outcome: :created, fact: %Fact{status: :current}}} =
               Ontology.assert(ctx.pm, escalate)
    end
  end

  describe "equal facts" do
    @tag spec: "ontic.ontology.req.equal_fact_gains_sources"
    test "equal facts fold case and spaces and gain only the sources they lack", ctx do
      stake = %{
        subject_id: ctx.zuri.id,
        predicate: "stakeholder_of",
        object_id: ctx.case_triage.id
      }

      {:ok, %{fact: fact, outcome: :created}} =
        Ontology.assert(
          {:system, :fixture},
          Map.put(stake, :sources, [slack("1732712345.000100")])
        )

      assert {:ok, %{fact: %{id: same}, outcome: :merged}} =
               Ontology.assert(ctx.pm, Map.put(stake, :sources, [bw("bw-7q2")]))

      assert same == fact.id
      links = count("fact_sources")

      assert {:ok, %{outcome: :merged}} =
               Ontology.assert(ctx.pm, Map.put(stake, :sources, [bw("bw-7q2")]))

      assert count("fact_sources") == links

      assert cited(fact) == [
               {:bw_ticket, ~s({"board":"triage","ticket":"bw-7q2"})},
               {:slack_message, ~s({"channel":"C07TRIAGE","ts":"1732712345.000100"})}
             ]

      assert [_one] = Repo.all(from f in Fact, where: f.subject_id == ^ctx.zuri.id)

      {:ok, %{fact: note}} =
        Ontology.assert(ctx.pm, %{
          subject_id: ctx.zuri.id,
          predicate: "note",
          value: "Owns the poller"
        })

      assert {:ok, %{fact: %{id: same_note}, outcome: :merged}} =
               Ontology.assert(ctx.pm, %{
                 subject_id: ctx.zuri.id,
                 predicate: "note",
                 value: " owns  the POLLER"
               })

      assert same_note == note.id
    end
  end

  describe "single-valued disagreement" do
    @tag spec: "ontic.ontology.req.single_valued_disagreement_conflicts"
    test "a different value without replaces: opens one conflict and one item", ctx do
      poll_interval!()

      at = %{
        subject_id: ctx.case_triage.id,
        predicate: "poll_interval",
        project_id: ctx.triage.id
      }

      {:ok, %{fact: thirty}} = Ontology.assert(ctx.pm, Map.put(at, :value, "30 seconds"))

      assert {:ok, %{fact: sixty, outcome: :conflict, conflict: conflict}} =
               Ontology.assert(ctx.pm, Map.put(at, :value, "60 seconds"))

      assert Repo.get!(Fact, thirty.id).status == :conflict
      assert Repo.get!(Fact, sixty.id).status == :conflict

      assert [%Conflict{status: :open} = open] = Repo.all(Conflict)
      assert open.id == conflict.id
      assert MapSet.new(Conflict.fact_ids(open)) == MapSet.new([thirty.id, sixty.id])
      assert Enum.all?([thirty, sixty], &Fact.standing?(Repo.get!(Fact, &1.id)))

      assert [item] = Pending.list_open(DateTime.utc_now(), kind: :conflict)
      assert item.refs["conflict_id"] == conflict.id
      assert item.project_id == ctx.triage.id
    end
  end

  describe "replace and review" do
    setup ctx do
      poll_interval!()

      {:ok, %{fact: thirty}} =
        Ontology.assert({:system, :fixture}, %{
          subject_id: ctx.case_triage.id,
          predicate: "poll_interval",
          value: "30 seconds",
          valid_from: ~U[2026-10-22 00:00:00.000000Z],
          project_id: ctx.triage.id
        })

      %{thirty: thirty}
    end

    @tag spec: "ontic.ontology.req.replacements_follow_world_time"
    test "replace/4 marks the old fact replaced at the new fact's valid_from", ctx do
      assert {:ok, %{fact: sixty, replaced: old}} =
               Ontology.replace(
                 ctx.pm,
                 ctx.thirty.id,
                 %{value: "60 seconds", valid_from: ~U[2026-11-20 00:00:00.000000Z]},
                 slack("1732799000.000100")
               )

      assert old.status == :replaced
      assert old.valid_to == ~U[2026-11-20 00:00:00.000000Z]
      assert old.replaced_by_id == sixty.id
      assert sixty.status == :current
      refute Fact.standing?(old)
      assert Fact.standing?(sixty)

      facts = Ontology.facts_for(ctx.case_triage.id, as: {:agent, :work})
      assert %Fact{status: :replaced} = Enum.find(facts, &(&1.id == ctx.thirty.id))
      assert %Fact{status: :current} = Enum.find(facts, &(&1.id == sixty.id))
    end

    @tag spec: "ontic.ontology.req.confirmed_fact_change_needs_evidence"
    test "an agent replaces a confirmed fact only with evidence, and Override puts it back",
         ctx do
      {:ok, _} = Ontology.confirm(:owner, ctx.thirty.id)
      facts = count("facts")

      assert {:error, :evidence_required} =
               Ontology.replace(ctx.pm, ctx.thirty.id, %{value: "90 seconds"}, nil)

      assert count("facts") == facts

      # A turn, a manual source, a blank locator, and a source the fact already
      # cites (by source_id or by kind and locator) are not evidence.
      cited = fetched!(slack("1733200000.000100"))

      {:ok, %{outcome: :merged}} =
        Ontology.assert(:owner, %{
          subject_id: ctx.thirty.subject_id,
          predicate: "poll_interval",
          value: ctx.thirty.value,
          sources: [cited]
        })

      turn =
        fetched!(%{kind: :harness_turn, locator: %{"session_id" => "s-1", "turn" => 1}})

      manual = fetched!(%{kind: :manual, locator: %{"note" => "agent claim"}})
      blank_locator = %{kind: :artifact, locator: %{"path" => "  "}}

      for weak <- [
            turn,
            %{kind: :harness_turn, locator: %{"session_id" => "s-1", "turn" => 2}},
            manual,
            %{kind: :manual, locator: %{"note" => "inline claim"}},
            blank_locator,
            cited,
            slack("1733200000.000100")
          ] do
        assert {:error, :evidence_required} =
                 Ontology.replace(ctx.pm, ctx.thirty.id, %{value: "90 seconds"}, weak)
      end

      assert count("facts") == facts

      # A new external source spec (like a repo artifact or fresh Slack message)
      # succeeds, marks agent_changed, and opens Override.
      assert {:ok, %{fact: forty_five}} =
               Ontology.replace(
                 ctx.pm,
                 ctx.thirty.id,
                 %{value: "45 seconds"},
                 %{kind: :artifact, locator: %{"path" => "/repo/README.md"}}
               )

      assert %Fact{status: :current, agent_changed: true} = forty_five
      assert {:ok, %Fact{id: restored}} = Ontology.override(:owner, forty_five.id)
      assert restored == ctx.thirty.id

      evidence = fetched!(slack("1733300000.000200"))

      assert {:ok, %{fact: ninety}} =
               Ontology.replace(ctx.pm, ctx.thirty.id, %{value: "90 seconds"}, evidence)

      assert %Fact{status: :current, agent_changed: true} = ninety

      assert {:slack_message, ~s({"channel":"C07TRIAGE","ts":"1733300000.000200"})} in cited(
               ninety
             )

      assert [item] = Pending.list_open(DateTime.utc_now(), kind: :agent_changed)
      assert "override" in item.offers

      assert {:ok, %Fact{id: back, status: :current}} = Ontology.override(:owner, ninety.id)
      assert back == ctx.thirty.id
      assert %Fact{status: :replaced, review: :overridden} = Repo.get!(Fact, ninety.id)
      assert Pending.get(item.id).status == :settled

      # A second Override never brings the agent's value back.
      assert {:error, :nothing_to_override} = Ontology.override(:owner, ctx.thirty.id)
      assert {:error, :not_standing} = Ontology.override(:owner, ninety.id)
      assert %Fact{status: :current} = Repo.get!(Fact, ctx.thirty.id)
      assert %Fact{status: :replaced, review: :overridden} = Repo.get!(Fact, ninety.id)
    end

    @tag spec: "ontic.ontology.req.correct_retires_and_keeps_sources"
    test "correct/3 writes a confirmed fact citing the owner's correction and retires the old one",
         ctx do
      archive = %{kind: :archive_turn, locator: %{archive: "triage-chief", chunk: 12}}

      {:ok, %{fact: wrong}} =
        Ontology.assert(ctx.pm, %{
          subject_id: ctx.zuri.id,
          predicate: "note",
          value: "45 seconds",
          sources: [slack("1732712345.000100"), archive]
        })

      assert {:error, :owner_only} = Ontology.correct(ctx.pm, wrong.id, %{value: "60 seconds"})

      assert {:ok, %{fact: right, corrected: old}} =
               Ontology.correct(:owner, wrong.id, %{value: "60 seconds"})

      assert right.review == :confirmed
      assert right.value == "60 seconds"
      assert right.corrected_from_id == wrong.id
      assert right.replaced_by_id == nil
      # The old sources said 45 seconds, so the correction cites their word only.
      assert [{:manual, _locator}] = cited(right)
      assert %Fact{review: :corrected, retired_at: %DateTime{}} = old

      %{rows: [[actor]]} =
        Repo.query!(
          """
          SELECT c.actor_kind FROM change_rows r JOIN changes c ON c.id = r.change_id
          WHERE r.table_name = 'facts' AND r.row_id = $1 AND r.op = 'UPDATE'
          """,
          [wrong.id]
        )

      assert actor == "owner"
    end

    @tag spec: "ontic.ontology.req.source_gone_only_on_not_found"
    test "only a definite not-found marks a source gone, and its facts stay", ctx do
      message = slack("1732712345.000100")

      {:ok, %{fact: a}} =
        Ontology.assert(ctx.pm, %{
          subject_id: ctx.zuri.id,
          predicate: "note",
          value: "owns the poller",
          sources: [message]
        })

      {:ok, %{fact: b}} =
        Ontology.assert(ctx.pm, %{
          subject_id: ctx.zuri.id,
          predicate: "note",
          value: "on call",
          sources: [message]
        })

      source = Repo.get_by!(Source, kind: :slack_message)

      for transient <- [
            {:error, :timeout},
            {:error, :econnrefused},
            :mcpd_restarting,
            :login_expired
          ] do
        assert :kept = Ontology.source_gone(source.id, transient)
      end

      assert Repo.get!(Source, source.id).gone_at == nil

      # One not-found, or a second within a day, or one read with the other
      # domain's login, is not enough.
      day_ago = DateTime.add(DateTime.utc_now(), -25, :hour)

      assert {:ok, %Source{gone_at: nil, first_not_found_at: %DateTime{}}} =
               Ontology.source_gone(source.id, :not_found, {:system, :sources}, at: day_ago)

      assert {:ok, %Source{gone_at: nil}} =
               Ontology.source_gone(
                 source.id,
                 {:not_found, "channel_not_found"},
                 {:system, :sources},
                 at: DateTime.add(day_ago, 1, :hour)
               )

      assert :kept =
               Ontology.source_gone(source.id, :not_found, {:system, :sources}, domain: :work)

      assert {:ok, %Source{gone_at: %DateTime{}}} =
               Ontology.source_gone(source.id, :not_found, {:system, :sources}, domain: :personal)

      assert is_nil(source.project_id)
      refute Enum.any?(Ontology.facts_for(ctx.zuri.id, as: {:agent, :work}), & &1.source_gone)

      marks =
        Map.new(
          Ontology.facts_for(ctx.zuri.id, as: {:agent, :personal}),
          &{&1.id, &1.source_gone}
        )

      assert marks[a.id] == true
      assert marks[b.id] == true

      # A later successful read clears both marks.
      assert {:ok, %Source{gone_at: nil, first_not_found_at: nil}} =
               Ontology.source_found(source.id)

      assert Enum.all?(
               Ontology.facts_for(ctx.zuri.id, as: {:agent, :personal}),
               &(&1.source_gone == false)
             )
    end
  end

  describe "sources" do
    @tag spec: "ontic.ontology.req.sources_are_pointers"
    test "two facts citing one Slack message share one sources row, and excerpts stay under 281",
         ctx do
      excerpt = String.duplicate("x", 120)
      message = slack("1732712345.000100", excerpt)

      for value <- ["owns the poller", "on call"] do
        {:ok, _} =
          Ontology.assert(ctx.pm, %{
            subject_id: ctx.zuri.id,
            predicate: "note",
            value: value,
            sources: [message]
          })
      end

      assert [%Source{kind: :slack_message} = row] =
               Repo.all(from s in Source, where: s.kind == :slack_message)

      assert row.locator_key ==
               Source.locator_key(%{"ts" => "1732712345.000100", "channel" => "C07TRIAGE"})

      assert [^excerpt, ^excerpt] =
               Repo.all(from fs in FactSource, where: not is_nil(fs.excerpt), select: fs.excerpt)

      {:ok, _} =
        Ontology.assert(ctx.pm, %{
          subject_id: ctx.zuri.id,
          predicate: "note",
          value: "long",
          sources: [slack("1732799999.000300", String.duplicate("y", 400))]
        })

      assert Repo.one!(from fs in FactSource, select: max(fragment("char_length(?)", fs.excerpt))) ==
               280

      exactly = String.duplicate("z", 280)
      assert FactSource.cap(exactly) == exactly
      assert String.length(FactSource.cap(exactly <> "!")) == 280

      assert Source.locator_key(%{channel: "C07&ts=1"}) !=
               Source.locator_key(%{channel: "C07", ts: "1"})
    end
  end

  describe "actors" do
    @tag spec: "ontic.ontology.req.changes_record_actor"
    test "an agent's assert names its agent, session and turn, cites that turn, and cannot run the owner-only actions",
         ctx do
      {:agent, agent_id, session_id, 4} = ctx.pm

      {:ok, %{fact: fact}} =
        Ontology.assert(ctx.pm, %{
          subject_id: ctx.zuri.id,
          predicate: "stakeholder_of",
          object_id: ctx.case_triage.id
        })

      %{rows: [[change_id]]} =
        Repo.query!(
          "SELECT change_id FROM change_rows WHERE table_name = 'facts' AND row_id = $1 AND op = 'INSERT'",
          [fact.id]
        )

      change = Repo.get!(Change, Ecto.UUID.load!(change_id))

      assert %Change{
               actor_kind: :agent,
               actor_id: ^agent_id,
               session_id: ^session_id,
               turn_seq: 4
             } = change

      assert %DateTime{} = change.at
      assert Agents.get("triage-pm").id == agent_id

      assert cited(fact) == [{:harness_turn, ~s({"session_id":"#{session_id}","turn":4})}]
      assert {:error, :owner_only} = Ontology.confirm(ctx.pm, fact.id)
      assert {:error, :owner_only} = Ontology.override(ctx.pm, fact.id)
      assert {:error, :owner_only} = Ontology.retire_node(ctx.pm, ctx.zuri.id)
      assert {:error, :owner_only} = Ontology.approve_kind(ctx.pm, "person")
    end
  end

  describe "B1 review follow-ups" do
    @tag spec: "ontic.ontology.req.work_sessions_never_read_personal"
    test "explain leaves out a conflict whose other fact the reader cannot see", ctx do
      {:ok, work} = Ontic.Projects.create(:owner, %{name: "Case routing", domain: :work})

      {:ok, personal} =
        Ontic.Projects.create(:owner, %{name: "Agent environment", domain: :personal})

      routing = Repo.get!(Ontic.Ontology.Node, work.node_id)

      {:ok, %{fact: a}} =
        Ontology.assert(:owner, %{
          subject_id: ctx.case_triage.id,
          predicate: "part_of",
          object_id: routing.id
        })

      {:ok, %{conflict: %Conflict{}}} =
        Ontology.assert(:owner, %{
          subject_id: ctx.case_triage.id,
          predicate: "part_of",
          object_id: personal.node_id
        })

      assert {:ok, %{conflict: nil}} = Ontology.explain(a.ref, as: {:agent, :work})
      assert {:ok, %{conflict: %Conflict{}}} = Ontology.explain(a.ref, as: {:agent, :personal})
    end
  end

  describe "data and tools follow-ups" do
    @tag spec: "ontic.web.project.req.fact_undo"
    test "undo refuses a change that wrote no fact and writes nothing", _ctx do
      {:ok, {change, _item}} =
        Ledger.transact(:owner, "Opened a report", fn _change ->
          {:ok, Pending.open!(:owner, %{kind: :report, summary: "A report.", refs: %{}})}
        end)

      before = count("changes")
      assert {:error, :nothing_to_undo} = Ontology.undo(:owner, change.id)
      assert count("changes") == before
    end
  end

  describe "exact undo" do
    defp asserting_change(fact) do
      Repo.one!(
        from c in Change,
          join: r in "change_rows",
          on: r.change_id == c.id,
          where: r.table_name == "facts" and r.row_id == ^fact.id and r.op == "INSERT",
          select: c.id
      )
    end

    defp stakeholder!(ctx) do
      {:ok, %{fact: fact}} =
        Ontology.assert(ctx.pm, %{
          subject_id: ctx.zuri.id,
          predicate: "stakeholder_of",
          object_id: ctx.case_triage.id,
          project_id: ctx.triage.id,
          sources: [slack("1732712345.000100")]
        })

      fact
    end

    @tag spec: "ontic.ontology.req.undo_reverts_named_change"
    test "undo of an assert the owner confirmed since is refused and changes nothing", ctx do
      fact = stakeholder!(ctx)
      assert_change = asserting_change(fact)
      {:ok, _} = Ontology.confirm(:owner, fact.id)
      before = count("changes")

      assert {:error, :changed_since} = Ontology.undo(:owner, assert_change)

      assert %Fact{retired_at: nil, review: :confirmed} = Repo.get!(Fact, fact.id)
      assert count("changes") == before
    end

    @tag spec: "ontic.ontology.req.undo_reverts_named_change"
    test "undo of an untouched assert retires the fact it wrote, in a change naming it", ctx do
      fact = stakeholder!(ctx)
      assert_change = asserting_change(fact)

      assert {:ok, %Change{id: ^assert_change}} = Ontology.undo(:owner, assert_change)

      refute is_nil(Repo.get!(Fact, fact.id).retired_at)
      assert Repo.exists?(from c in Change, where: c.undoes_change_id == ^assert_change)
    end
  end

  @tag spec: "ontic.ontology.req.repo_node_reconciled"
  test "ontology.assert naming a repo by its key or its path reuses the repo's node", %{pm: pm} do
    {:ok, cedar} =
      Ontology.create_node(:owner, %{
        kind: :repo,
        name: "cedar",
        domain: :work,
        props: %{"repo_key" => "northwind/cedar", "path" => "/Users/example/dev/work/cedar"}
      })

    {:ok, specled} =
      Ontology.create_node(:owner, %{
        kind: :repo,
        name: "specled_ex",
        domain: :personal,
        props: %{"repo_key" => "specleddev/specled_ex"}
      })

    {:agent, _agent, session_id, _turn} = pm
    ctx = Ontic.Tools.Context.for_session(Repo.get!(Session, session_id))

    owns = fn repo ->
      Ontic.Tools.call(ctx, "ontology.assert", %{
        "subject_kind" => "person",
        "subject_name" => "Zuri Yale",
        "predicate" => "owns",
        "object_kind" => "repo",
        "object_name" => repo
      })
    end

    assert {:ok, _} = owns.("northwind/cedar")
    assert {:ok, _} = owns.("/Users/example/dev/work/cedar")
    assert [_one] = Repo.all(from f in Fact, where: f.object_node_id == ^cedar.id)
    refute Repo.get_by(Ontic.Ontology.Node, kind_key: "repo", name_key: "northwind/cedar")

    # A work session never lands on the personal repo's node.
    assert {:ok, _} = owns.("specleddev/specled_ex")
    assert Repo.all(from f in Fact, where: f.object_node_id == ^specled.id) == []
  end
end
