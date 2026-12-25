defmodule Ontic.Ontology.AsOfTest do
  # Transaction-time reads (ontic.ontology.req.as_of_transaction_time) and
  # two-hop neighbors (ontic.ontology.req.neighbors_two_hops): what Ontic
  # held at a past time, rebuilt from change_rows, and a second hop that
  # never passes through a node the view may not read.
  use Ontic.DataCase, async: true

  @moduletag :ontology

  import Ecto.Query
  import Ontic.ToolsHelpers, only: [clean_secrets: 1, seed!: 0, session!: 2, ctx: 1]

  alias Ontic.{Ledger, Ontology, Tools}
  alias Ontic.Ontology.{Fact, Node}

  setup :clean_secrets

  setup do
    %{triage: triage, pm: pm} = seed!()
    %{triage: triage, pm: pm}
  end

  defp node!(attrs) do
    {:ok, node} = Ontology.create_node(:owner, attrs)
    node
  end

  defp assert!(actor \\ :owner, attrs) do
    {:ok, %{fact: fact} = result} = Ontology.assert(actor, attrs)
    {fact, result}
  end

  # The status facts of `node` as `as:` read them at `as_of`.
  defp held(node, as_of, as \\ {:agent, :work}) do
    node.id
    |> Ontology.facts_for(as: as, as_of: as_of)
    |> Enum.map(&{&1.value, &1.status})
    |> Enum.sort()
  end

  defp searched(node, as_of, as) do
    %{facts: facts} = Ontology.search(nil, subject: node.id, as: as, as_of: as_of)
    Enum.map(facts, & &1.value)
  end

  @tag skip: awaits(:search)
  @tag spec: "ontic.ontology.req.as_of_transaction_time"
  test "as_of reads a replaced, a conflict-lost, an overridden and an undone fact as they stood",
       %{triage: triage, pm: pm} do
    ticket = node!(%{kind: "ticket", name: "Quokka migration", project_id: triage.id})
    before_any = DateTime.utc_now()
    {review, _} = assert!(%{subject_id: ticket.id, predicate: "status", value: "In review"})
    after_assert = DateTime.utc_now()

    {:ok, _} = Ontology.replace(:owner, review.id, %{value: "Done"}, nil)

    assert held(ticket, before_any) == []
    assert held(ticket, after_assert) == [{"In review", :current}]
    assert held(ticket, DateTime.utc_now()) == [{"Done", :current}, {"In review", :replaced}]
    assert searched(ticket, after_assert, {:agent, :work}) == ["In review"]

    # A conflict, then the owner keeps the newer value.
    other = node!(%{kind: "ticket", name: "Numbat cleanup", project_id: triage.id})
    {open, _} = assert!(%{subject_id: other.id, predicate: "status", value: "Open"})

    {_closed, %{conflict: conflict}} =
      assert!(%{subject_id: other.id, predicate: "status", value: "Closed"})

    in_conflict = DateTime.utc_now()
    keep = if conflict.fact_a_id == open.id, do: :b, else: :a
    {:ok, _} = Ontology.resolve_conflict(:owner, conflict.id, keep)

    assert held(other, in_conflict) == [{"Closed", :conflict}, {"Open", :conflict}]
    assert held(other, DateTime.utc_now()) == [{"Closed", :current}, {"Open", :replaced}]

    # An agent changes a value the owner confirmed, and they override it.
    session = session!(pm, turn: 1)
    agent = {:agent, pm.id, session.id, 1}
    board = node!(%{kind: "ticket", name: "Board sync", project_id: triage.id})
    {mine, _} = assert!(%{subject_id: board.id, predicate: "status", value: "Blocked"})
    {:ok, _} = Ontology.confirm(:owner, mine.id)

    evidence = %{kind: :jira_issue, locator: %{"key" => "OPS-12"}, url: "https://jira/OPS-12"}

    {:ok, %{fact: theirs}} =
      Ontology.replace(agent, mine.id, %{value: "Unblocked"}, evidence)

    changed = DateTime.utc_now()
    {:ok, _} = Ontology.override(:owner, theirs.id)

    assert held(board, changed) == [{"Blocked", :replaced}, {"Unblocked", :current}]
    assert held(board, DateTime.utc_now()) == [{"Blocked", :current}, {"Unblocked", :replaced}]

    # Undo retires what an assert inserted; before the Undo it stood.
    note = node!(%{kind: "artifact", name: "Poller runbook", project_id: triage.id})
    {undone, _} = assert!(%{subject_id: note.id, predicate: "note", value: "Runs hourly"})
    asserted = DateTime.utc_now()

    change_id =
      Repo.one!(
        from c in Ledger.Change,
          where: c.reason == "Asserted Poller runbook note Runs hourly",
          select: c.id
      )

    {:ok, _} = Ontology.undo(:owner, change_id)

    assert %Fact{retired_at: %DateTime{}} = Repo.get!(Fact, undone.id)
    assert Ontology.facts_for(note.id, as: {:agent, :work}) == []
    assert [%Fact{id: id, retired_at: nil}] = Ontology.facts_for(note.id, as_of: asserted)
    assert id == undone.id

    # A value the owner corrected never reaches an agent, even as_of before the correction.
    vault = node!(%{kind: "ticket", name: "Vault token", project_id: triage.id})

    {secret, _} =
      assert!({:system, :fixture}, %{
        subject_id: vault.id,
        predicate: "note",
        value: "CANARY-AS-OF-SECRET"
      })

    before_correct = DateTime.utc_now()
    {:ok, _} = Ontology.correct(:owner, secret.id, %{value: "stored in 1Password"})

    for as <- [{:agent, :work}, {:agent, :personal}] do
      reads = [
        Ontology.facts_for(vault.id, as: as, as_of: before_correct),
        Ontology.search("CANARY", as: as, as_of: before_correct),
        Ontology.neighbors(vault.id, as: as, as_of: before_correct)
      ]

      refute inspect(reads, limit: :infinity) =~ "CANARY-AS-OF-SECRET"
    end

    assert held(vault, before_correct, :owner) == [{"CANARY-AS-OF-SECRET", :current}]
  end

  @tag spec: "ontic.ontology.req.turn_truth"
  @tag spec: "ontic.ontology.req.neighbors_two_hops"
  @tag spec: "ontic.tools.served_refs_recorded"
  test "depth 2 never passes through a personal node, and its refs are served", %{
    triage: triage,
    pm: pm
  } do
    origin = node!(%{kind: "ticket", name: "Quokka migration", project_id: triage.id})
    zuri = node!(%{kind: "person", name: "Zuri Yale", domain: :work})
    runbook = node!(%{kind: "artifact", name: "Poller runbook", domain: :work})
    dentist = node!(%{kind: "person", name: "Dr Lee", domain: :personal})
    hidden = node!(%{kind: "artifact", name: "Billing export", domain: :work})

    link = fn subject, object ->
      {fact, _} =
        assert!(%{subject_id: subject.id, predicate: "relates_to", object_id: object.id})

      fact
    end

    direct = link.(origin, zuri)
    second = link.(zuri, runbook)
    _private = link.(origin, dentist)
    _through_private = link.(dentist, hidden)

    work = Ontology.neighbors(origin.id, depth: 2)

    assert [
             %{node: %Node{name: "Zuri Yale"}, ref: direct_ref},
             %{node: %Node{name: "Poller runbook"}, hop: 2, via: %Node{name: "Zuri Yale"}} = hop
           ] = work

    assert direct_ref == direct.ref
    assert hop.ref == second.ref
    refute inspect(work) =~ "Billing export"
    refute inspect(work) =~ "Dr Lee"

    personal = Ontology.neighbors(origin.id, depth: 2, as: {:agent, :personal})
    assert Enum.any?(personal, &match?(%{hop: 2, node: %Node{name: "Billing export"}}, &1))
    assert Ontology.neighbors(origin.id) |> length() == 1

    session = session!(pm, turn: 1)

    assert {:ok, %{links: [_direct, %{hop: 2, ref: ref, via: %{name: "Zuri Yale"}}]}} =
             Tools.call(ctx(session), "ontology.neighbors", %{
               "node_id" => origin.id,
               "depth" => 2
             })

    assert ref in Tools.served_refs(session.id, 1)

    assert %{cited: [^ref], uncited: false} =
             Ontic.Turns.check(session, 1, [{:text_delta, %{text: "See [[#{ref}]]"}}])

    key = {session.id, 1}
    assert %{brief: 0, read: 2, cited: 1, changed: 0} = Ontic.Turns.Evidence.receipts([key])[key]
  end
end
