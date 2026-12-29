Code.require_file("backfill_helper.exs", __DIR__)

defmodule Ontic.Backfill.MergeTest do
  # The ordered merge (ontic.backfill.merge_*), driven by candidates written
  # straight through the ledger, as finished chunks leave them.
  use Ontic.DataCase, async: true

  @moduletag :backfill

  import Ontic.BackfillHelper
  import Ontic.ToolsHelpers, only: [clean_secrets: 1]

  alias Ontic.{Backfill, Ontology, Pending, Repo}
  alias Ontic.Backfill.{Audit, Candidate, Merge}
  alias Ontic.Ledger.Change
  alias Ontic.Ontology.{Conflict, Fact, FactSource, Node, Source}

  setup :clean_secrets

  setup do
    %{triage: triage} = fresh_project!()
    link_kinds!()
    run = run!(triage)
    %{triage: triage, run: run}
  end

  defp slack(n, ts, at), do: {"m#{n}", at, %{"channel" => "C07TRIAGE", "ts" => ts}}

  defp merge!(run) do
    {:ok, stats} = Merge.run(Repo.reload!(run))
    stats
  end

  defp facts(predicate, subject \\ "Support triage") do
    Repo.all(
      from f in Fact,
        join: n in Node,
        on: n.id == f.subject_id,
        where: f.predicate == ^predicate and n.name_key == ^Node.normalize(subject),
        order_by: [asc: f.valid_from, asc: f.inserted_at]
    )
  end

  defp history(predicate, subject \\ "Support triage") do
    for f <- facts(predicate, subject), do: {f.value_text, f.status, f.valid_from, f.valid_to}
  end

  defp cited_kinds(fact) do
    Repo.all(
      from fs in FactSource,
        join: s in Source,
        on: s.id == fs.source_id,
        where: fs.fact_id == ^fact.id,
        select: s.kind
    )
    |> Enum.sort()
  end

  @expected [
    {"30 seconds", :replaced, ~U[2026-10-22 00:00:00.000000Z], ~U[2026-11-20 00:00:00.000000Z]},
    {"60 seconds", :replaced, ~U[2026-11-20 00:00:00.000000Z], ~U[2026-12-01 00:00:00.000000Z]},
    {"90 seconds", :current, ~U[2026-12-01 00:00:00.000000Z], nil}
  ]

  @tag spec: "ontic.ontology.req.nodes_unique_by_normalized_name"
  test "one project's pull request never ends the status of another's with the same number",
       %{triage: app, run: run} do
    %{triage: api} = fresh_project!()
    u = System.unique_integer([:positive])

    runs =
      for {project, run, repo, status, at} <- [
            {app, run, "acme/app#{u}", "merged", ~U[2026-09-16 00:00:00Z]},
            {api, run!(api), "acme/api#{u}", "up for review", ~U[2026-11-05 00:00:00Z]}
          ] do
        {:ok, _} = Ontic.Projects.update(:owner, project, %{repo_key: repo})
        chunk = chunk!(run, :archive, 1, [{uuid(1), at}])

        candidate!(chunk, uuid(1),
          subject: "PR #60",
          subject_kind: "pull_request",
          predicate: "status",
          value: status
        )

        status!(chunk, :done)
        merge!(run)
        {repo, status}
      end

    for {repo, status} <- runs,
        do: assert([{^status, :current, _from, nil}] = history("status", repo <> "#60"))
  end

  @tag spec: "ontic.backfill.merge_checks_link_kinds"
  test "only valid candidates make nodes and facts, and the digest counts each violation",
       %{run: run} do
    at = ~U[2026-11-20 00:00:00Z]
    chunk = chunk!(run, :archive, 1, Enum.map(1..3, &{uuid(&1), at}))

    from_pane =
      candidate!(chunk, uuid(1),
        subject: "cedar-4c",
        subject_kind: "conversation",
        predicate: "works_on",
        value: "CP-2",
        object_kind: "ticket"
      )

    to_pane =
      candidate!(chunk, uuid(2),
        subject: "Zuri Yale",
        subject_kind: "person",
        predicate: "works_on",
        value: "cedar-4c",
        object_kind: "conversation"
      )

    valid =
      candidate!(chunk, uuid(3),
        subject: "Zuri Yale",
        subject_kind: "person",
        predicate: "works_on",
        value: "CP-2",
        object_kind: "ticket"
      )

    status!(chunk, :done)
    assert %{created: 1, skipped: 2} = merge!(run)
    assert %Candidate{status: :merged, fact_id: fact_id} = Repo.reload!(valid)
    assert %Fact{id: ^fact_id, object_node_id: ticket_id} = Repo.one!(Fact)
    assert %Node{kind_key: "ticket", name: "CP-2"} = Repo.get!(Node, ticket_id)
    refute Repo.exists?(from n in Node, where: n.name == "cedar-4c")

    assert %Candidate{status: :skipped, note: from_note} = Repo.reload!(from_pane)
    assert %Candidate{status: :skipped, note: to_note} = Repo.reload!(to_pane)
    assert from_note == "works_on does not run from conversation"
    assert to_note == "works_on does not run to conversation"

    assert Ontic.Backfill.Digest.build(run).skipped == [
             %{note: from_note, count: 1},
             %{note: to_note, count: 1}
           ]
  end

  @tag spec: "ontic.backfill.merge_world_time_order"
  @tag spec: "ontic.backfill.scn.order_independent_merge"
  @tag spec: "ontic.ontology.req.replacements_follow_world_time"
  test "one merge pass per candidate, in every arrival order, ends each value at the next one",
       %{run: run} do
    values = [
      {"30 seconds", ~U[2026-10-22 00:00:00Z]},
      {"60 seconds", ~U[2026-11-20 00:00:00Z]},
      {"90 seconds", ~U[2026-12-01 00:00:00Z]}
    ]

    orders = for a <- 0..2, b <- 0..2, c <- 0..2, length(Enum.uniq([a, b, c])) == 3, do: [a, b, c]

    for {order, i} <- Enum.with_index(orders, 1), {k, j} <- Enum.with_index(order) do
      {value, at} = Enum.at(values, k)
      n = i * 10 + j
      chunk = chunk!(run, :archive, n, [{uuid(n), at}])

      candidate!(chunk, uuid(n),
        subject: "Case order #{i}",
        predicate: "poll_interval",
        value: value
      )

      status!(chunk, :done)
      merge!(run)
    end

    for i <- 1..length(orders) do
      subject = "Case order #{i}"
      assert {i, history("poll_interval", subject)} == {i, @expected}
      [thirty, sixty, ninety] = facts("poll_interval", subject)
      assert {thirty.replaced_by_id, sixty.replaced_by_id} == {sixty.id, ninety.id}
    end

    assert Repo.aggregate(Conflict, :count) == 0
  end

  @tag spec: "ontic.backfill.merge_world_time_order"
  @tag spec: "ontic.backfill.merge_upserts"
  @tag spec: "ontic.backfill.scn.conflict_replaced_in_one_change"
  @tag spec: "ontic.ontology.req.conflicts_name_standing_facts"
  @tag spec: "ontic.ontology.req.replacements_follow_world_time"
  @tag :capture_log
  test "a later value replaces a conflict's values in one change, and a screen cut short on one replaces none",
       %{run: run} do
    at = ~U[2026-11-01 00:00:00Z]
    a = chunk!(run, :archive, 1, [{uuid(1), at}])
    b = chunk!(run, :archive, 2, [{uuid(2), at}])
    candidate!(a, uuid(1), predicate: "owner", value: "Alice")
    candidate!(b, uuid(2), predicate: "owner", value: "Bob")
    Enum.each([a, b], &status!(&1, :done))
    merge!(run)
    bob = Enum.find(facts("owner"), &(&1.value_text == "Bob"))

    c = chunk!(run, :archive, 3, [{uuid(3), ~U[2026-11-05 00:00:00Z]}])
    carol = candidate!(c, uuid(3), predicate: "owner", value: "Carol")
    status!(c, :done)

    # Every screen of a write that names Bob's fact is cut short.
    Ontic.ToolsHelpers.use_secrets(impl: Ontic.BackfillHelper.CutShortOn)
    Ontic.ToolsHelpers.put_env(Ontic.BackfillHelper.CutShortOn, marker: bob.ref)

    assert_raise RuntimeError, ~r/secret-scan did not finish/, fn ->
      Merge.run(Repo.reload!(run))
    end

    assert %Candidate{status: :pending} = Repo.reload!(carol)

    assert history("owner") == [
             {"Alice", :conflict, ~U[2026-11-01 00:00:00.000000Z], nil},
             {"Bob", :conflict, ~U[2026-11-01 00:00:00.000000Z], nil}
           ]

    one_conflict!("Support triage")

    Ontic.ToolsHelpers.use_secrets(impl: Ontic.ToolsHelpers)
    merge!(run)

    assert history("owner") == [
             {"Alice", :replaced, ~U[2026-11-01 00:00:00.000000Z],
              ~U[2026-11-05 00:00:00.000000Z]},
             {"Bob", :replaced, ~U[2026-11-01 00:00:00.000000Z], ~U[2026-11-05 00:00:00.000000Z]},
             {"Carol", :current, ~U[2026-11-05 00:00:00.000000Z], nil}
           ]

    # The first conflict settled, and none ever opened between Carol and a
    # value she replaced.
    ids = Enum.map(facts("owner"), & &1.id)

    assert [%Conflict{status: :resolved}] =
             Repo.all(from c in Conflict, where: c.fact_a_id in ^ids or c.fact_b_id in ^ids)
  end

  # Ana Diaz, confirmed by the owner at 2026-11-05, and the agent's change to
  # Zuri Yale at 2026-11-10 that replaced her, with its agent_changed item.
  defp agent_changed!(run) do
    a = chunk!(run, :archive, 1, [{uuid(1), ~U[2026-11-05 00:00:00Z]}])
    candidate!(a, uuid(1), predicate: "owner", value: "Ana Diaz")
    status!(a, :done)
    merge!(run)
    [ana] = facts("owner")
    {:ok, _} = Ontology.confirm(:owner, ana.id)

    b = chunk!(run, :archive, 2, [{uuid(2), ~U[2026-11-10 00:00:00Z]}])
    candidate!(b, uuid(2), predicate: "owner", value: "Zuri Yale")
    status!(b, :done)
    merge!(run)

    assert [_ana, %Fact{agent_changed: true, status: :current} = zuri] = facts("owner")
    assert [item] = Pending.open_for(:agent_changed, "fact_id", zuri.id)
    {ana, zuri, item}
  end

  @tag spec: "ontic.backfill.merge_world_time_order"
  @tag spec: "ontic.backfill.scn.agent_change_keeps_start"
  @tag spec: "ontic.ontology.req.confirmed_fact_change_needs_evidence"
  test "an earlier value folds into an agent's change to a confirmed fact without moving its start",
       %{run: run} do
    {_ana, zuri, item} = agent_changed!(run)

    # After Ana's start, so it is Zuri Yale's own episode, earlier than its
    # start.
    c = chunk!(run, :archive, 3, [{uuid(3), ~U[2026-11-07 00:00:00Z]}])
    early = candidate!(c, uuid(3), predicate: "owner", value: "Zuri Yale")
    status!(c, :done)
    merge!(run)

    assert history("owner") == [
             {"Ana Diaz", :replaced, ~U[2026-11-05 00:00:00.000000Z],
              ~U[2026-11-10 00:00:00.000000Z]},
             {"Zuri Yale", :current, ~U[2026-11-10 00:00:00.000000Z], nil}
           ]

    zuri_id = zuri.id
    assert %Candidate{status: :merged, fact_id: ^zuri_id} = Repo.reload!(early)
    assert {:ok, _} = Ontology.override(:owner, zuri.id)
    assert %{status: :settled} = Pending.get(item.id)
  end

  @reverted [
    {"Zuri Yale", :replaced, ~U[2026-10-28 00:00:00.000000Z], ~U[2026-11-05 00:00:00.000000Z]},
    {"Ana Diaz", :replaced, ~U[2026-11-05 00:00:00.000000Z], ~U[2026-11-09 00:00:00.000000Z]},
    {"Zuri Yale", :current, ~U[2026-11-09 00:00:00.000000Z], nil}
  ]

  @tag spec: "ontic.backfill.merge_world_time_order"
  @tag spec: "ontic.backfill.scn.pass_independent_reversion"
  @tag spec: "ontic.backfill.scn.reversion_opens_episode"
  @tag spec: "ontic.backfill.merge_folds_equal_values"
  test "the same candidates, a reversion among them, commit the same facts in one pass and in many",
       %{run: run} do
    values = [
      {"Zuri Yale", ~U[2026-11-01 00:00:00Z]},
      {"Ana Diaz", ~U[2026-11-05 00:00:00Z]},
      {"Zuri Yale", ~U[2026-11-09 00:00:00Z]},
      {"Zuri Yale", ~U[2026-10-28 00:00:00Z]}
    ]

    write = fn subject, n, {value, at} ->
      chunk = chunk!(run, :archive, n, [{uuid(n), at}])
      candidate!(chunk, uuid(n), subject: subject, predicate: "owner", value: value)
      status!(chunk, :done)
    end

    values |> Enum.with_index(1) |> Enum.each(fn {v, n} -> write.("Case one pass", n, v) end)
    merge!(run)
    assert history("owner", "Case one pass") == @reverted

    orders =
      for a <- 0..3,
          b <- 0..3,
          c <- 0..3,
          d <- 0..3,
          length(Enum.uniq([a, b, c, d])) == 4,
          do: [a, b, c, d]

    for {order, i} <- Enum.with_index(orders, 1), {k, j} <- Enum.with_index(order) do
      write.("Case order #{i}", 100 + i * 10 + j, Enum.at(values, k))
      merge!(run)
    end

    for i <- 1..length(orders) do
      subject = "Case order #{i}"
      hist = history("owner", subject)
      assert {i, hist} == {i, @reverted}

      for [{_, _, _, to}, {_, _, from, _}] <- Enum.chunk_every(hist, 2, 1, :discard),
          do: assert(to == from)

      [zuri, ana, again] = facts("owner", subject)
      assert {zuri.replaced_by_id, ana.replaced_by_id} == {ana.id, again.id}
      # The first episode cites its own two sources, and keeps citing the
      # third when a later pass split it off; the new episode cites it.
      assert Repo.aggregate(from(fs in FactSource, where: fs.fact_id == ^zuri.id), :count) in 2..3
      assert Repo.aggregate(from(fs in FactSource, where: fs.fact_id == ^again.id), :count) == 1
    end

    assert Repo.aggregate(Conflict, :count) == 0
  end

  @tag spec: "ontic.backfill.merge_skips_retracted"
  @tag spec: "ontic.ontology.req.retraction_memory"
  test "a value the owner retracted lands again only from a source after the retraction",
       %{run: run} do
    write = fn n, at ->
      chunk = chunk!(run, :archive, n, [{uuid(n), at}])
      c = candidate!(chunk, uuid(n), predicate: "owner", value: "Zuri Yale")
      status!(chunk, :done)
      c
    end

    write.(1, ~U[2026-11-01 00:00:00Z])
    merge!(run)
    [zuri] = facts("owner")
    {:ok, _} = Ontology.retract(:owner, zuri.id, nil)

    stale = write.(2, ~U[2026-11-02 00:00:00Z])
    merge!(run)

    assert %Candidate{status: :skipped, note: note} = Repo.reload!(stale)
    assert note =~ "retracted"
    assert [%Fact{retired_at: %DateTime{}}] = facts("owner")

    later = write.(3, DateTime.add(DateTime.utc_now(), 3600))
    merge!(run)

    assert %Candidate{status: :merged} = Repo.reload!(later)
    assert [_retracted, %Fact{status: :current, retired_at: nil}] = facts("owner")
  end

  @tag spec: "ontic.backfill.merge_skips_put_away"
  test "a later read of the same source collects nothing that was put away", %{run: run} do
    write = fn n, value ->
      chunk = chunk!(run, :archive, n, [{uuid(n), ~U[2026-11-01 00:00:00Z]}])
      c = candidate!(chunk, uuid(n), subject_kind: "ticket", predicate: "status", value: value)
      status!(chunk, :done)
      c
    end

    write.(1, "open")
    merge!(run)

    {:ok, %{total: 1, change_id: change_id}} =
      Ontology.put_away(:owner, run.project_id, subjects: ["ticket"], apply: true)

    again = write.(2, "open")
    changed = write.(3, "done")
    merge!(run)

    for candidate <- [again, changed] do
      assert %Candidate{status: :skipped, note: note} = Repo.reload!(candidate)
      assert note =~ "put away"
    end

    assert [%Fact{end_reason: :put_away}] = facts("status")

    {:ok, _} = Ontology.undo(:owner, change_id)
    assert [%Fact{end_reason: nil, retired_at: nil}] = facts("status")
  end

  @same_time [
    {[
       {"Alice", ~U[2026-11-01 00:00:00Z]},
       {"Carol", ~U[2026-11-01 00:00:00Z]},
       {"Bob", ~U[2026-10-30 00:00:00Z]},
       {"Bob", ~U[2026-10-28 00:00:00Z]}
     ],
     [
       {"Alice", :conflict, ~U[2026-11-01 00:00:00.000000Z], nil},
       {"Bob", :replaced, ~U[2026-10-28 00:00:00.000000Z], ~U[2026-11-01 00:00:00.000000Z]},
       {"Carol", :conflict, ~U[2026-11-01 00:00:00.000000Z], nil}
     ]},
    {[
       {"Zuri Yale", ~U[2026-11-05 00:00:00Z]},
       {"Ana Diaz", ~U[2026-11-01 00:00:00Z]},
       {"Zuri Yale", ~U[2026-11-01 00:00:00Z]}
     ],
     [
       {"Ana Diaz", :conflict, ~U[2026-11-01 00:00:00.000000Z], nil},
       {"Zuri Yale", :conflict, ~U[2026-11-01 00:00:00.000000Z], nil}
     ]}
  ]

  defp orders([]), do: [[]]
  defp orders(list), do: for(x <- list, rest <- orders(list -- [x]), do: [x | rest])

  # The slot's two standing values share one open conflict and its one
  # item, and every replaced value reads replaced by one that stands.
  defp one_conflict!(subject) do
    facts = facts("owner", subject)
    by_id = Map.new(facts, &{&1.id, &1})
    standing = facts |> Enum.filter(&Fact.standing?/1) |> Enum.map(& &1.id) |> Enum.sort()
    ids = Map.keys(by_id)

    assert [conflict] =
             Repo.all(
               from c in Conflict,
                 where: c.status == :open and (c.fact_a_id in ^ids or c.fact_b_id in ^ids)
             )

    assert Enum.sort(Conflict.fact_ids(conflict)) == standing
    assert [_item] = Pending.open_for(:conflict, "conflict_id", conflict.id)

    for %Fact{status: :replaced, replaced_by_id: by} <- facts,
        do: assert(Fact.standing?(by_id[by]))
  end

  @tag spec: "ontic.backfill.merge_world_time_order"
  @tag spec: "ontic.backfill.merge_conflicts_same_time_only"
  @tag spec: "ontic.backfill.scn.pass_independent_same_time"
  @tag spec: "ontic.backfill.scn.same_time_conflict"
  @tag spec: "ontic.ontology.scn.same_time_merge_conflict"
  test "values that share the latest time stand in one conflict in one pass and in many",
       %{run: run} do
    for {{values, expected}, s} <- Enum.with_index(@same_time) do
      write = fn subject, n, {value, at} ->
        chunk = chunk!(run, :archive, n, [{uuid(n), at}])
        candidate!(chunk, uuid(n), subject: subject, predicate: "owner", value: value)
        status!(chunk, :done)
      end

      one = "Case #{s} one pass"
      values |> Enum.with_index(1) |> Enum.each(fn {v, n} -> write.(one, s * 1000 + n, v) end)
      merge!(run)

      subjects =
        for {order, i} <- Enum.with_index(orders(Enum.to_list(0..(length(values) - 1))), 1) do
          subject = "Case #{s} order #{i}"

          for {k, j} <- Enum.with_index(order) do
            write.(subject, s * 1000 + 100 + i * 10 + j, Enum.at(values, k))
            merge!(run)
          end

          subject
        end

      for subject <- [one | subjects] do
        assert {subject, Enum.sort(history("owner", subject))} == {subject, expected}
        one_conflict!(subject)
      end
    end
  end

  @tag spec: "ontic.backfill.merge_folds_equal_values"
  @tag spec: "ontic.backfill.merge_world_time_order"
  @tag spec: "ontic.backfill.scn.later_pass_node_equivalence"
  test "a later pass's name declared equivalent to a linked node folds into that link",
       %{run: run} do
    a = chunk!(run, :archive, 0, [{uuid(1), ~U[2026-11-20 00:00:00Z]}])
    candidate!(a, uuid(1), predicate: "blocked_by", value: "Ana Diaz", object_kind: "person")
    status!(a, :done)
    merge!(run)

    b = chunk!(run, :archive, 1, [{uuid(2), ~U[2026-11-10 00:00:00Z]}])

    candidate!(b, uuid(2),
      predicate: "blocked_by",
      value: "Ana D.",
      object_kind: "person",
      equivalents: ["Ana Diaz"]
    )

    status!(b, :done)
    merge!(run)

    assert [fact] = facts("blocked_by")
    assert fact.valid_from == ~U[2026-11-10 00:00:00.000000Z]
    assert Repo.aggregate(from(fs in FactSource, where: fs.fact_id == ^fact.id), :count) == 2
    assert Repo.all(from n in Node, where: n.kind_key == "person", select: n.name) == ["Ana Diaz"]

    assert [%{value: "Ana D.", folded_into: "Ana Diaz"}] =
             Backfill.digest(Repo.reload!(run)).equivalences
  end

  @tag spec: "ontic.backfill.merge_stays_in_domain"
  @tag spec: "ontic.backfill.scn.personal_node_held_back"
  test "a work run writes nothing on a personal node and lists what it held back", %{run: run} do
    {:ok, personal} =
      Ontology.create_node(:owner, %{kind: :person, name: "Zuri Yale", domain: :personal})

    at = ~U[2026-11-20 00:00:00Z]
    a = chunk!(run, :archive, 0, Enum.map(1..3, &{uuid(&1), at}))

    about =
      candidate!(a, uuid(1),
        subject: "zuri yale",
        subject_kind: "person",
        predicate: "note",
        value: "runs the poller"
      )

    pointing =
      candidate!(a, uuid(2), predicate: "blocked_by", value: "Zuri Yale", object_kind: "person")

    candidate!(a, uuid(3), predicate: "blocked_on", value: "Jira access")
    status!(a, :done)
    merge!(run)

    refute Repo.exists?(
             from f in Fact,
               where: f.subject_id == ^personal.id or f.object_node_id == ^personal.id
           )

    for candidate <- [about, pointing] do
      assert %Candidate{status: :skipped, note: note} = Repo.reload!(candidate)
      assert note == "person Zuri Yale is in the personal domain, which work sessions cannot read"
    end

    assert [_jira] = facts("blocked_on")

    assert [%{note: "person Zuri Yale is in the personal domain" <> _, count: 2}] =
             Backfill.digest(Repo.reload!(run)).skipped

    # A work session reads a change about no fact by its reason.
    reasons = Repo.all(from c in Change, where: c.actor_kind == :backfill, select: c.reason)
    assert "Skipped 1 candidates" in reasons
    refute Enum.any?(reasons, &(&1 =~ "Zuri Yale" or &1 =~ "personal"))
  end

  @tag spec: "ontic.backfill.candidate_text_stays_live"
  @tag spec: "ontic.backfill.scn.candidate_text_not_in_history"
  test "marking candidates merged or skipped copies none of their text into history", %{run: run} do
    at = ~U[2026-11-20 00:00:00Z]
    a = chunk!(run, :archive, 0, [{uuid(1), at}, {uuid(2), at}])

    merged =
      candidate!(a, uuid(1),
        predicate: "depends_on",
        value: "VALUE-TEXT-5521",
        equivalents: ["EQUIVALENT-TEXT-5521"],
        excerpt: "EXCERPT-TEXT-5521 says the poller depends on it"
      )

    skipped = candidate!(a, uuid(2), predicate: "dependsOn", value: "SKIPPED-TEXT-5521")
    status!(a, :done)
    merge!(run)

    assert %Candidate{status: :merged} = Repo.reload!(merged)
    assert %Candidate{status: :skipped} = Repo.reload!(skipped)

    olds =
      Repo.all(
        from r in "change_rows",
          where: r.table_name == "fact_candidates" and r.op == "UPDATE",
          select: type(r.old, :map)
      )

    assert length(olds) >= 2
    assert Enum.all?(olds, &(&1["status"] == "pending"))
    refute Jason.encode!(olds) =~ "-TEXT-5521"
  end

  @tag spec: "ontic.backfill.chunk_items_stay_live"
  test "a chunk's status changes keep its items out of history", %{run: run} do
    items = [{uuid(1), ~U[2026-11-20 00:00:00Z]}]
    chunk = chunk!(run, :archive, 0, items, status: :pending)
    chunk |> status!(:running) |> status!(:done)

    olds =
      Repo.all(
        from r in "change_rows",
          where: r.table_name == "backfill_chunks" and r.op == "UPDATE" and r.row_id == ^chunk.id,
          order_by: r.at,
          select: type(r.old, :map)
      )

    assert Enum.map(olds, & &1["status"]) == ["pending", "running"]
    assert Enum.all?(olds, &(&1["record_count"] == 1))
    refute Enum.any?(olds, &is_map_key(&1, "items"))
    assert [%{"id" => id}] = Repo.reload!(chunk).items
    assert id == uuid(1)
  end

  @tag spec: "ontic.ontology.req.replacements_follow_world_time"
  @tag spec: "ontic.ontology.scn.late_older_value_lands_replaced"
  @tag spec: "ontic.backfill.merge_world_time_order"
  test "an older value merged after a newer one lands already replaced by it", %{run: run} do
    c40 = chunk!(run, :archive, 40, [{uuid(40), ~U[2026-11-20 00:00:00Z]}])
    candidate!(c40, uuid(40), predicate: "poll_interval", value: "60 seconds")
    status!(c40, :done)
    merge!(run)
    [sixty] = facts("poll_interval")

    c3 = chunk!(run, :archive, 3, [{uuid(3), ~U[2026-10-22 00:00:00Z]}])
    candidate!(c3, uuid(3), predicate: "poll_interval", value: "30 seconds")
    status!(c3, :done)
    merge!(run)

    [thirty, current] = facts("poll_interval")
    assert current.id == sixty.id
    assert current.status == :current
    assert thirty.status == :replaced
    assert thirty.valid_to == ~U[2026-11-20 00:00:00.000000Z]
    assert thirty.replaced_by_id == sixty.id
    assert Repo.aggregate(Conflict, :count) == 0
  end

  @tag spec: "ontic.backfill.merge_world_time_order"
  @tag spec: "ontic.backfill.scn.observed_at_fills_valid_from"
  @tag spec: "ontic.backfill.extractors_write_candidates"
  @tag spec: "ontic.backfill.merge_folds_equal_values"
  @tag spec: "ontic.backfill.scn.case_and_space_fold"
  @tag spec: "ontic.ontology.req.sources_are_pointers"
  test "values equal but for case and spacing fold into one fact, taking observed_at under a backfill change",
       %{run: run} do
    at = ~U[2026-11-03 14:05:00Z]
    a = chunk!(run, :archive, 0, [{"4c1e9a02-77b3-4f0e-9d4b-0a8f5e2d6c11", at}])
    s = chunk!(run, :slack, 0, [slack(1, "1793714700.000200", at)])
    candidate!(a, "4c1e9a02-77b3-4f0e-9d4b-0a8f5e2d6c11", predicate: "owner", value: "Zuri Yale")
    candidate!(s, "m1", predicate: "owner", value: "zuri  yale")
    Enum.each([a, s], &status!(&1, :done))
    merge!(run)

    assert [%Fact{status: :current, review: :unreviewed} = fact] = facts("owner")
    assert fact.valid_from == ~U[2026-11-03 14:05:00.000000Z]

    assert Enum.all?(
             Repo.all(Candidate),
             &(is_nil(&1.valid_from) and Candidate.world_time(&1) == fact.valid_from)
           )

    assert cited_kinds(fact) == [:archive_turn, :slack_message]
    assert Repo.aggregate(Conflict, :count) == 0

    change =
      Repo.one(from c in Change, where: c.actor_kind == :backfill and like(c.reason, "Asserted%"))

    assert change.actor_id == run.id
  end

  @tag spec: "ontic.backfill.merge_folds_equal_values"
  @tag spec: "ontic.backfill.scn.declared_equivalence_folds"
  @tag spec: "ontic.backfill.merge_conflicts_same_time_only"
  @tag spec: "ontic.backfill.scn.many_valued_no_conflict"
  test "declared equivalences fold and reach the digest; undeclared many-valued facts stand side by side",
       %{run: run} do
    at = ~U[2026-11-20 00:00:00Z]
    a = chunk!(run, :archive, 0, Enum.map(1..4, &{uuid(&1), at}))
    candidate!(a, uuid(1), predicate: "depends_on", value: "SFDC poller")

    candidate!(a, uuid(2),
      predicate: "depends_on",
      value: "Salesforce poller",
      equivalents: ["SFDC poller"]
    )

    candidate!(a, uuid(3), predicate: "blocked_on", value: "blocked on auth")
    candidate!(a, uuid(4), predicate: "blocked_on", value: "blocked on OAuth")
    status!(a, :done)
    merge!(run)

    assert [depends] = facts("depends_on")
    assert Repo.aggregate(from(fs in FactSource, where: fs.fact_id == ^depends.id), :count) == 2

    blocked = facts("blocked_on")
    assert Enum.map(blocked, & &1.status) == [:current, :current]

    assert blocked |> Enum.map(& &1.value_text) |> Enum.sort() == [
             "blocked on OAuth",
             "blocked on auth"
           ]

    assert Repo.aggregate(Conflict, :count) == 0

    assert [%{value: "Salesforce poller", folded_into: "SFDC poller"}] =
             Backfill.digest(Repo.reload!(run)).equivalences
  end

  @tag spec: "ontic.backfill.merge_upserts"
  @tag spec: "ontic.backfill.scn.merge_rerun_adds_nothing"
  test "a second merge over committed candidates adds no fact, source, citation or conflict",
       %{run: run} do
    a =
      chunk!(
        run,
        :archive,
        0,
        Enum.map(1..6, &{uuid(&1), DateTime.add(~U[2026-11-01 00:00:00Z], &1 * 86_400)})
      )

    s = chunk!(run, :slack, 0, [slack(1, "1795168800.000300", ~U[2026-11-20 10:00:00Z])])

    for {n, value} <- [{1, "30 seconds"}, {2, "60 seconds"}, {3, "60 seconds"}] do
      candidate!(a, uuid(n), predicate: "poll_interval", value: value)
    end

    candidate!(a, uuid(4), predicate: "blocked_on", value: "Jira access")
    candidate!(a, uuid(5), predicate: "owner", value: "Zuri Yale")
    candidate!(s, "m1", predicate: "owner", value: "Zuri Yale")
    candidate!(a, uuid(6), predicate: "note", value: "the poller moved to 15 minutes")
    Enum.each([a, s], &status!(&1, :done))

    merge!(run)
    counts = fn -> Enum.map([Fact, Source, FactSource, Conflict], &Repo.aggregate(&1, :count)) end
    before = counts.()

    assert :ok = Ontic.Jobs.Backfill.Merge.perform(%Oban.Job{args: %{"run_id" => run.id}})

    assert counts.() == before
    refute Repo.exists?(from c in Candidate, where: c.status == :pending)
  end

  @tag spec: "ontic.ontology.req.nodes_unique_by_normalized_name"
  @tag spec: "ontic.ontology.scn.one_node_per_name"
  test "merges resolve one node per kind and name, and a close name joins the review list",
       %{run: run} do
    at = ~U[2026-11-03 00:00:00Z]
    a = chunk!(run, :archive, 0, Enum.map(1..3, &{uuid(&1), at}))
    s = chunk!(run, :slack, 0, [slack(1, "1793714700.000200", at)])

    candidate!(a, uuid(1),
      subject: "Zuri Yale",
      subject_kind: "person",
      predicate: "note",
      value: "runs the poller"
    )

    candidate!(s, "m1",
      subject: "zuri  yale",
      subject_kind: "person",
      predicate: "note",
      value: "on call"
    )

    status!(s, :done)
    status!(a, :done)
    merge!(run)

    a2 = chunk!(run, :archive, 1, [{uuid(4), at}])

    candidate!(a2, uuid(4),
      subject: "Zur Yale",
      subject_kind: "person",
      predicate: "note",
      value: "new hire"
    )

    status!(a2, :done)
    merge!(run)

    names = Repo.all(from n in Node, where: n.kind_key == "person", select: n.name_key)
    assert Enum.sort(names) == ["zur yale", "zuri yale"]

    assert Enum.any?(Ontology.near_matches(kind: :person), fn m ->
             Enum.sort([m.a.name_key, m.b.name_key]) == ["zur yale", "zuri yale"]
           end)
  end

  @tag spec: "ontic.backfill.duplicate_audit"
  @tag spec: "ontic.backfill.scn.audit_counts"
  @tag spec: "ontic.backfill.scn.audit_after_bad_candidates"
  @tag spec: "ontic.ontology.req.predicate_is_approved_link_kind"
  test "the audit finds no exact duplicate or bad predicate and lists near pairs at 0.8 or more",
       %{run: run, triage: triage} do
    at = ~U[2026-11-20 00:00:00Z]
    a = chunk!(run, :archive, 0, Enum.map(1..6, &{uuid(&1), at}))

    for {n, value} <- [
          {1, "blocked on the Salesforce sandbox refresh"},
          {2, "blocked on Salesforce sandbox refresh"},
          {3, "blocked on auth"},
          {4, "blocked on OAuth"}
        ] do
      candidate!(a, uuid(n), predicate: "blocked_on", value: value)
    end

    status!(a, :done)
    merge!(run)

    assert Audit.threshold() == 0.8
    audit = Audit.run(triage.id)
    assert audit.exact_duplicates == []
    assert audit.unapproved_predicates == []
    assert [%{similarity: 0.9} = pair] = audit.near_duplicates

    values = Enum.sort([Repo.get!(Fact, pair.a).value_text, Repo.get!(Fact, pair.b).value_text])

    assert values == [
             "blocked on Salesforce sandbox refresh",
             "blocked on the Salesforce sandbox refresh"
           ]

    assert [%{similarity: 0.9}] = Backfill.digest(Repo.reload!(run)).near_duplicates

    b = chunk!(run, :archive, 1, [{uuid(5), at}, {uuid(6), at}])

    candidate!(b, uuid(5),
      predicate: "blocked_on",
      value: "Blocked on the Salesforce sandbox refresh"
    )

    candidate!(b, uuid(6), predicate: "blockedOn", value: "blocked on auth")
    status!(b, :done)
    before = Repo.aggregate(Fact, :count)
    merge!(run)

    assert Repo.aggregate(Fact, :count) == before
    assert Repo.get_by!(Candidate, predicate: "blockedOn").status == :skipped
    audit = Backfill.audit(triage.id)
    assert {audit.exact_duplicates, audit.unapproved_predicates} == {[], []}
  end

  @tag spec: "ontic.backfill.slack_sources_titled"
  test "a Slack source takes its channel's listed name as its title, on a new fact and on a fold",
       %{triage: triage, run: run} do
    # The run is running, so no list can be proposed now; the run's list
    # is written as it stood when the run started.
    {:ok, {_change, run}} =
      Ontic.Ledger.transact({:system, :test}, "Link the run to its list", fn _ ->
        list =
          Repo.insert!(%Ontic.Sources.List{
            project_id: triage.id,
            status: :approved,
            approved_at: DateTime.utc_now(),
            sources: [
              %{
                "kind" => "slack",
                "name" => "#triage",
                "id" => "C07TRIAGE",
                "reason" => "Triage"
              },
              %{"kind" => "slack", "name" => "triage-eng", "reason" => "The poller talk"},
              %{
                "kind" => "slack",
                "name" => "D0C77KN4DR8",
                "id" => "D0C77KN4DR8",
                "reason" => "Notes"
              }
            ]
          })

        {:ok, run |> Ecto.Changeset.change(source_list_id: list.id) |> Repo.update!()}
      end)

    at = ~U[2026-11-20 00:00:00Z]
    a = chunk!(run, :slack, 0, [slack(1, "1795651200.000100", at)])

    dm =
      chunk!(run, :slack, 2, [
        {"m2", at, %{"channel" => "D0C77KN4DR8", "ts" => "1795651200.000200"}}
      ])

    candidate!(a, "m1", predicate: "poll_interval", value: "60 seconds")
    candidate!(dm, "m2", predicate: "owner", value: "Zuri Yale")
    Enum.each([a, dm], &status!(&1, :done))
    merge!(run)

    eng =
      chunk!(run, :slack, 1, [
        {"m3", at, %{"channel" => "triage-eng", "ts" => "1795651200.000300"}}
      ])

    candidate!(eng, "m3", predicate: "poll_interval", value: "60 seconds")
    status!(eng, :done)
    merge!(run)

    titles =
      Repo.all(
        from s in Source,
          where: s.kind == :slack_message,
          select: {fragment("?->>'channel'", s.locator), s.title}
      )
      |> Map.new()

    assert titles == %{
             "C07TRIAGE" => "#triage",
             "triage-eng" => "#triage-eng",
             "D0C77KN4DR8" => nil
           }

    assert [%Fact{} = fact] = facts("poll_interval")
    assert cited_kinds(fact) == [:slack_message, :slack_message]
  end
end
