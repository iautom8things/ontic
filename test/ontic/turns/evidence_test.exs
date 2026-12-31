defmodule Ontic.Turns.EvidenceTest do
  use Ontic.RuntimeCase, async: true
  @moduletag :context

  import Ontic.Repo.Dialect, only: [query_error: 0]

  alias Ontic.{FakeHarness, Ontology, Repo, Tools, ToolsHelpers, Turns}
  alias Ontic.Tools.ServedRef
  alias Ontic.Turns.Evidence

  # Refuses the test's own writes to one table. Another test's go through.
  @refuse_served_refs if Application.compile_env(:ontic, :db, :postgres) == :sqlite,
                        do: """
                        CREATE TRIGGER refuse_served_refs BEFORE INSERT ON served_refs
                        BEGIN SELECT RAISE(ABORT, 'check_violation'); END
                        """,
                        else: """
                        CREATE TEMP TABLE served_refs
                        (LIKE public.served_refs INCLUDING ALL, CHECK (false)) ON COMMIT DROP
                        """

  setup %{seeded: s} do
    {:ok, node} =
      Ontology.create_node(:owner, %{
        kind: :decision,
        name: "Backup cadence",
        project_id: s.triage.id
      })

    {:ok, %{fact: fact}} =
      Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: "status",
        value: "Weekly",
        valid_from: DateTime.utc_now(),
        project_id: s.triage.id
      })

    %{fact: fact}
  end

  @tag spec: "ontic.ontology.req.turn_truth"
  @tag spec: "ontic.runtime.session.req.context_block"
  test "reset and profile changes rebuild even when the authorized claim is unchanged", %{
    seeded: s,
    fact: fact
  } do
    session = %{project_id: s.triage.id, harness: :claude, profile: "work"}
    prompt = %{text: "continue", context: nil}
    {_, first} = Ontic.Context.TruthSet.prompt(session, prompt, nil)

    assert {%{context: nil}, %{sent: []}} =
             Ontic.Context.TruthSet.prompt(session, prompt, first.snapshot)

    {reset, _} = Ontic.Context.TruthSet.prompt(session, prompt, nil)
    assert reset.context =~ fact.ref

    {changed, delivery} =
      Ontic.Context.TruthSet.prompt(
        %{session | harness: :codex, profile: "team"},
        prompt,
        first.snapshot
      )

    assert changed.context =~ "Access changed"
    assert changed.context =~ fact.ref
    assert delivery.retained == []
  end

  @tag spec: "ontic.ontology.req.turn_truth"
  @tag spec: "ontic.runtime.session.req.context_block"
  test "unchanged turns retain citations until the brief withdraws the claim", %{
    seeded: s,
    log: log,
    fact: fact
  } do
    id = start!(s.pm, harness: :claude, profile: "work", model: "sonnet")
    say!(id, "first", "first")
    await_status(id, :idle)
    assert List.last(FakeHarness.prompts(log))["text"] =~ "Weekly"
    say!(id, "again", "!reply [[#{fact.ref}]]")
    await_status(id, :idle)
    refute List.last(FakeHarness.prompts(log))["text"] =~ "Weekly"
    ref = fact.ref

    assert %{brief: 0, retained: n, cited: 1, cited_refs: [^ref]} =
             Evidence.receipts([{id, 2}])[{id, 2}]

    assert n > 0
    {:ok, _} = Ontology.correct(:owner, fact.id, %{value: "Daily"})
    say!(id, "changed", "!reply [[#{fact.ref}]]")
    await_status(id, :idle)
    text = List.last(FakeHarness.prompts(log))["text"]
    assert text =~ "Withdrawn"
    assert text =~ "Daily"
    assert Repo.get_by!(Ontic.Sessions.Turn, session_id: id, seq: 3).cited_refs == []
  end

  @tag spec: "ontic.ontology.req.turn_truth"
  test "a claim that only lost its place is not called withdrawn", %{seeded: s, fact: fact} do
    session = %{project_id: s.triage.id, harness: :claude, profile: "work"}
    prompt = %{text: "continue", context: nil}
    {first, delivery} = Ontic.Context.TruthSet.prompt(session, prompt, nil)
    assert first.context =~ fact.ref

    for n <- 1..60 do
      {:ok, node} =
        Ontology.create_node(:owner, %{
          kind: :decision,
          name: "Newer #{n}",
          project_id: s.triage.id
        })

      {:ok, _} =
        Ontology.assert(:owner, %{
          subject_id: node.id,
          predicate: "status",
          value: String.duplicate("newer ", 80),
          valid_from: DateTime.add(DateTime.utc_now(), n),
          project_id: s.triage.id
        })
    end

    {full, delivery} = Ontic.Context.TruthSet.prompt(session, prompt, delivery.snapshot)
    assert full.context =~ "left out to fit"
    refute full.context =~ fact.ref
    refute full.context =~ "Withdrawn"
    assert fact.ref in Enum.map(delivery.retained, & &1.ref)

    {quiet, delivery} = Ontic.Context.TruthSet.prompt(session, prompt, delivery.snapshot)
    assert quiet.context == nil

    # Still out of the brief, a change to it is sent.
    {:ok, _} = Ontology.confirm(:owner, fact.id)
    {changed, delivery} = Ontic.Context.TruthSet.prompt(session, prompt, delivery.snapshot)
    assert changed.context =~ "## Changed since you read them\n- Backup cadence: status Weekly"
    refute changed.context =~ "Withdrawn"

    {:ok, _} = Ontology.retract(:owner, fact.id)
    {gone, delivery} = Ontic.Context.TruthSet.prompt(session, prompt, delivery.snapshot)
    assert gone.context =~ "Withdrawn. Stop using these claims: #{fact.ref}"

    assert {%{context: nil}, _} =
             Ontic.Context.TruthSet.prompt(session, prompt, delivery.snapshot)
  end

  @tag spec: "ontic.ontology.req.turn_truth"
  test "a work turn credits neither personal facts nor a real ref supplied only by the user", %{
    seeded: s,
    log: log,
    fact: fact
  } do
    {:ok, home} = Ontic.Projects.create(:owner, %{name: "Private", domain: :personal})

    {:ok, secret} =
      Ontology.create_node(:owner, %{
        kind: :decision,
        name: "Private cadence",
        project_id: home.id
      })

    {:ok, %{fact: hidden}} =
      Ontology.assert(:owner, %{
        subject_id: secret.id,
        predicate: "status",
        value: "Private value",
        project_id: home.id,
        valid_from: DateTime.utc_now()
      })

    id = start!(s.pm, harness: :claude, profile: "work", model: "sonnet")
    {:ok, %{fact: corrected}} = Ontology.correct(:owner, fact.id, %{value: "Daily"})
    say!(id, "user-ref", "!reply [[#{hidden.ref}]] [[#{fact.ref}]]")
    await_status(id, :idle)
    [brief, _] = String.split(List.last(FakeHarness.prompts(log))["text"], "</ontic-context>")
    assert brief =~ corrected.ref
    refute brief =~ hidden.ref
    refute brief =~ fact.ref
    assert Repo.get_by!(Ontic.Sessions.Turn, session_id: id, seq: 1).cited_refs == []

    refute Repo.exists?(
             from e in Evidence, where: e.session_id == ^id and e.ref in ^[hidden.ref, fact.ref]
           )

    # Even a saved pin from before a domain change must not reveal this fact.
    Evidence.record(id, 1, :tool, [Ontic.Context.TruthSet.pin(hidden, "decision")])
    assert %{read: 0} = Evidence.receipts([{id, 1}], :all)[{id, 1}]
    assert %{} == Evidence.receipts([{id, 1}], :personal)
  end

  @tag spec: "ontic.ontology.req.turn_truth"
  @tag spec: "ontic.tools.served_refs_recorded"
  test "an answer with thousands of refs is recorded whole", %{seeded: s} do
    session = ToolsHelpers.session!(s.pm)
    refs = for n <- 1..7_000, do: "f-#{n}"

    pins = for ref <- refs, do: %{ref: ref, digest: "digest", decision: false}
    Evidence.record(session.id, 1, :tool, pins)
    assert Evidence.credited(session.id, 1, refs) == refs

    ServedRef.insert!(ServedRef.entries(session.id, 1, refs, DateTime.utc_now()))
    assert Tools.served_refs(session.id, 1) == Enum.sort(refs)
  end

  @tag spec: "ontic.ontology.req.turn_truth"
  test "receipts of several sessions stay apart, and no turn finds nothing", %{
    seeded: s,
    fact: fact
  } do
    [one, two] = for _ <- 1..2, do: ToolsHelpers.session!(s.pm)

    for session <- [one, two] do
      ctx = ToolsHelpers.ctx(session)
      assert {:ok, _} = Tools.call(ctx, "ontology_get", %{"id" => fact.ref})
      Turns.check(session, 1, [{:text_delta, %{text: "[[#{fact.ref}]]"}}])
    end

    assert Evidence.receipts([]) == %{}
    assert Evidence.receipts([{one.id, 2}]) == %{}
    assert [{one.id, 1}] == Map.keys(Evidence.receipts([{one.id, 1}, {two.id, 2}]))

    both = Evidence.receipts([{one.id, 1}, {two.id, 1}])
    assert %{read: 1, cited: 1} = both[{one.id, 1}]
    assert %{read: 1, cited: 1} = both[{two.id, 1}]

    writes = [{one.id, fact.ref}, {two.id, "f-7k2q9mx"}]
    assert Evidence.visible_writes([], :all) == MapSet.new()
    assert Evidence.visible_writes(writes, :all) == MapSet.new([{one.id, fact.ref}])
  end

  @tag spec: "ontic.ontology.req.turn_truth"
  test "an old turn lists what it cited alone", %{seeded: s, fact: fact} do
    session = ToolsHelpers.session!(s.pm)
    key = {session.id, 1}
    ref = fact.ref
    assert {:ok, _} = Tools.call(ToolsHelpers.ctx(session), "ontology_get", %{"id" => ref})
    turn = Repo.get_by!(Ontic.Sessions.Turn, session_id: session.id, seq: 1)
    change = &Repo.update!(Ecto.Changeset.change(turn, &1))

    change.(inserted_at: DateTime.add(DateTime.utc_now(), -13, :day))
    assert %{cited_only: false, read: 1, context_refs: [^ref]} = Evidence.receipts([key])[key]

    old = DateTime.add(DateTime.utc_now(), -15, :day)
    change.(inserted_at: old)
    assert Evidence.receipts([key]) == %{}

    change.(inserted_at: old, cited_refs: [ref])

    assert %{cited_only: true, cited_refs: [^ref], context_refs: []} =
             Evidence.receipts([key])[key]
  end

  if Application.compile_env(:ontic, :db, :postgres) == :sqlite do
    @tag spec: "ontic.ontology.req.turn_truth"
    test "receipts read their turns by index, not the whole table", %{seeded: s} do
      ids = for _ <- 1..2, do: ToolsHelpers.session!(s.pm).id

      for keys <- [for(seq <- 1..30, do: {hd(ids), seq}), for(id <- ids, do: {id, 1})] do
        {plan, name} = plan(fn -> Evidence.receipts(keys) end)
        reads = Enum.filter(plan, &(&1 =~ ~r/^(SCAN|SEARCH) #{name}\b/))

        assert reads != [], "no read of turn_truth_refs in #{inspect(plan)}"

        for read <- reads,
            do: assert(read =~ ~r/^SEARCH .*\(session_id=\? AND turn_seq=\?/, inspect(plan))
      end
    end

    # How SQLite reads the tables of the one query `fun` runs, and what that
    # query calls turn_truth_refs.
    defp plan(fun) do
      test = self()
      id = {__MODULE__, make_ref()}

      :telemetry.attach(
        id,
        [:ontic, :repo, :query],
        fn _, _, meta, _ -> if self() == test, do: send(test, {id, meta.query, meta.params}) end,
        nil
      )

      fun.()
      :telemetry.detach(id)
      assert_received {^id, sql, params}
      refute_received {^id, _, _}
      assert [_, name] = Regex.run(~r/"turn_truth_refs" AS (\w+)/, sql)
      %{rows: rows} = Repo.query!("EXPLAIN QUERY PLAN " <> sql, params)
      {Enum.map(rows, &List.last/1), name}
    end
  end

  @tag spec: "ontic.ontology.req.turn_truth"
  @tag spec: "ontic.tools.served_refs_recorded"
  test "a failed served-ref write rolls back tool evidence", %{seeded: s, fact: fact} do
    session = ToolsHelpers.session!(s.pm)
    ctx = ToolsHelpers.ctx(session)

    Repo.query!(@refuse_served_refs, [], write: true)

    assert_raise query_error(), ~r/check_violation/, fn ->
      Tools.call(ctx, "ontology_get", %{"id" => fact.ref})
    end

    assert [] == Evidence.credited(session.id, 1, [fact.ref])
    assert [] == Tools.served_refs(session.id, 1)
  end

  @tag spec: "ontic.ontology.req.turn_truth"
  @tag spec: "ontic.tools.uncited_turn_marked"
  test "a repeated tool read counts once and an invented marker earns nothing", %{
    seeded: s,
    fact: fact
  } do
    session = ToolsHelpers.session!(s.pm)
    ctx = ToolsHelpers.ctx(session)

    for _ <- 1..2 do
      assert {:ok, _} = Tools.call(ctx, "ontology_get", %{"id" => fact.ref})
    end

    assert %{cited: [], uncited: true} =
             Turns.check(session, 1, [{:text_delta, %{text: "[[f-7k2q9mx]]"}}])

    key = {session.id, 1}
    assert %{brief: 0, read: 1, cited: 0, changed: 0} = Evidence.receipts([key])[key]

    assert Repo.get_by!(Evidence, session_id: session.id).digest ==
             Ontic.Context.TruthSet.digest(fact)

    assert [] == Ontic.Context.TruthSet.returned(%{text: "[[#{fact.ref}]]"})
  end
end
