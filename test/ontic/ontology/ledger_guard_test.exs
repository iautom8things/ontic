defmodule Ontic.Ontology.LedgerGuardTest do
  # B1's tables under A2's ledger: both triggers on every audited table, a
  # raw write refused, agent_versions append-only, and change_rows keeping old
  # values with the project, a hold's payload left out.
  use Ontic.DataCase, async: true

  @moduletag :ontology

  import Ontic.Repo.Dialect, only: [query_error: 0, stored_id: 1]

  alias Ontic.{Agents, Ledger, Ontology, Projects}
  alias Ontic.Ontology.{Fact, Node}

  @b1 ~w(facts fact_sources nodes sources kinds link_kinds conflicts projects agents agent_versions pending_items holds)

  setup do
    Ontology.Seeds.run!()
    :ok
  end

  defp change_row(table, row_id, op) do
    Repo.one!(
      from r in "change_rows",
        where: r.table_name == ^table and r.row_id == ^row_id and r.op == ^op,
        select: %{old: type(r.old, :map), project_id: type(r.project_id, Ecto.UUID)}
    )
  end

  @tag spec: "ontic.ledger.audited_tables_carry_triggers"
  @tag spec: "ontic.ledger.database_refuses_unledgered_writes"
  @tag spec: "ontic.ledger.history_is_append_only"
  test "audited B1 tables carry triggers, refuse unledgered writes and deletes, and keep agent_versions append-only" do
    audited = Ledger.audited_tables()

    for table <- @b1 ++ ~w(look_tokens look_versions profile_domains),
        do: assert(table in audited, "#{table} is not on the audited list")

    assert Ledger.check_triggers() == :ok
    assert Ontic.Ledger.Schema.check_fields() == :ok

    {:ok, %Node{} = node} =
      Ontology.create_node(:owner, %{kind: :note, name: "Probe", domain: :work})

    {:ok, %{fact: %Fact{} = fact}} =
      Ontology.assert(:owner, %{subject_id: node.id, predicate: "note", value: "ledgered"})

    assert_raise query_error(), ~r/write to facts without a change record/, fn ->
      Repo.insert!(%{fact | id: nil, ref: "f-0000000", object_key: "raw"})
    end

    assert_raise query_error(), ~r/facts is append-only, DELETE refused/, fn ->
      Ledger.transact(:owner, "erase", fn _ -> {:ok, Repo.delete!(fact)} end)
    end

    version = Agents.current_version(Agents.get("triage-pm"))

    assert_raise query_error(), ~r/agent_versions is append-only/, fn ->
      Ledger.transact(:owner, "rewrite history", fn _ ->
        {:ok,
         Repo.query!("UPDATE agent_versions SET model = 'haiku' WHERE id = $1", [
           stored_id(version.id)
         ])}
      end)
    end
  end

  @tag spec: "ontic.ledger.change_rows_keep_old_values"
  test "an update keeps the old fact in change_rows with its project" do
    triage = Projects.get_by_slug("triage")
    node = Repo.get!(Node, triage.node_id)

    {:ok, %{fact: fact}} =
      Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: "status",
        value: "live",
        project_id: triage.id
      })

    {:ok, %{corrected: _}} = Ontology.correct(:owner, fact.id, %{value: "paused"})

    assert %{old: nil, project_id: project_id} = change_row("facts", fact.id, "INSERT")
    assert project_id == triage.id

    assert %{old: %{"status" => "current", "retired_at" => nil}, project_id: ^project_id} =
             change_row("facts", fact.id, "UPDATE")

    # The projects table records its own id as project_id.
    assert %{project_id: ^project_id} = change_row("projects", triage.id, "INSERT")
  end
end
