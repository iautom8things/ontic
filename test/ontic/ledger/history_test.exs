defmodule Ontic.Ledger.HistoryTest do
  # What the ledger's triggers write and refuse on the real tables, on the
  # database this build is for: Postgres's own functions, or the statements of
  # Ontic.Ledger.Triggers.
  use Ontic.DataCase, async: true

  @moduletag :ledger

  import Ontic.Repo.Dialect, only: [query_error: 0]

  alias Ontic.{Agents, Ledger, Ontology, Projects}
  alias Ontic.Ontology.Fact
  alias Ontic.Projects.Project
  alias Ontic.Threads.Lifecycle

  setup {Ontic.ToolsHelpers, :clean_secrets}

  defp ledgered!(fun) do
    {:ok, {change, result}} = Ledger.transact({:system, :fixture}, "fixture", fn _ -> fun.() end)
    {change, result}
  end

  defp history(change_id) do
    Repo.all(
      from r in "change_rows",
        where: r.change_id == type(^change_id, Ecto.UUID),
        order_by: r.at,
        select: %{
          table: r.table_name,
          op: r.op,
          row_id: r.row_id,
          old: type(r.old, :map),
          project_id: type(r.project_id, Ecto.UUID),
          at: type(r.at, :utc_datetime_usec)
        }
    )
  end

  defp project! do
    {:ok, project} = Projects.create(:owner, %{name: "Queue plans", domain: :work})
    project
  end

  defp fact!(project, value) do
    {:ok, node} =
      Ontology.create_node(:owner, %{kind: "ticket", name: "T-1", project_id: project.id})

    attrs = %{subject_id: node.id, predicate: "note", project_id: project.id, value: value}
    {:ok, %{fact: fact}} = Ontology.assert(:owner, attrs)
    fact
  end

  defp retract!(fact) do
    {{:ok, _}, [change]} = Ledger.collect(fn -> Ontology.retract(:owner, fact.id) end)
    change
  end

  @tag spec: "ontic.ledger.change_rows_keep_old_values"
  test "old values keep their JSON types, and a project's row is its own project" do
    project = project!()

    {change, _} =
      ledgered!(fn -> project |> Ecto.Changeset.change(rail_pinned: false) |> Repo.update() end)

    assert [%{table: "projects", op: "UPDATE", old: old} = row] = history(change.id)
    assert row.row_id == project.id
    assert row.project_id == project.id
    assert old["name"] == "Queue plans"
    assert old["rail_pinned"] == true
    assert old["archived_at"] == nil
    # A generated column.
    assert old["domain_id"] == "2cc43414-8be6-700b-8d7f-d6688887c3dd"

    fact = fact!(project, 3)

    {change, _} =
      ledgered!(fn -> fact |> Ecto.Changeset.change(status: :replaced) |> Repo.update() end)

    assert [%{old: old, project_id: id}] = history(change.id)
    assert id == project.id
    assert %{"value" => 3, "qualifiers" => %{}, "retired_at" => nil} = old
  end

  @tag spec: "ontic.ledger.change_rows_keep_old_values"
  test "a list of maps reads back as a list of maps" do
    project = project!()
    source = %{"kind" => "slack", "ref" => "C1"}

    {_, list} =
      ledgered!(fn ->
        Repo.insert(%Ontic.Sources.List{project_id: project.id, sources: [source]})
      end)

    {change, _} =
      ledgered!(fn -> list |> Ecto.Changeset.change(sources: []) |> Repo.update() end)

    assert [%{old: %{"sources" => [^source]}}] = history(change.id)
  end

  @tag spec: "ontic.ledger.history_in_order"
  test "rows written in one instant keep the order they were written in" do
    project = project!()
    names = for n <- 1..40, do: "Name #{n}"

    {change, _} =
      ledgered!(fn ->
        for name <- names,
            do: Repo.update_all(from(p in Project, where: p.id == ^project.id), set: [name: name])

        {:ok, nil}
      end)

    rows = history(change.id)
    assert Enum.map(rows, & &1.old["name"]) == ["Queue plans" | Enum.drop(names, -1)]
    assert rows |> Enum.map(& &1.at) |> Enum.uniq() |> length() == 40
    assert Enum.all?(rows, &DateTime.after?(&1.at, change.at))
  end

  @tag spec: ["ontic.ledger.history_in_order", "ontic.ledger.change_rows_keep_old_values"]
  test "a row written without a trigger keeps its old values and its place" do
    project = project!()
    id = Ecto.UUID.generate()
    thread = %Ontic.Threads.Thread{id: id, title: "Before", project_id: project.id}

    rename = fn name ->
      Repo.update_all(from(p in Project, where: p.id == ^project.id), set: [name: name])
    end

    {:ok, {change, _}} =
      Ledger.transact({:system, :fixture}, "fixture", fn change ->
        for n <- 1..20 do
          for step <- 1..3, do: rename.("Name #{n}.#{step}")
          Lifecycle.audit!(change, thread, %{thread | title: "After"}, [:title])
        end

        {:ok, nil}
      end)

    rows = history(change.id)

    assert Enum.map(rows, & &1.table) ==
             List.flatten(List.duplicate(~w(projects projects projects threads), 20))

    assert rows |> Enum.map(& &1.at) |> Enum.uniq() |> length() == 80
    row = List.last(rows)
    assert {row.row_id, row.project_id} == {thread.id, project.id}
    assert row.old == %{"title" => "Before", "new" => %{"title" => "After"}}
  end

  @tag spec: "ontic.ledger.history_is_append_only"
  test "a version row refuses an update, and no audited row can be deleted" do
    {:ok, %{version: version}} =
      Agents.create(:owner, %{
        slug: "history-#{System.unique_integer([:positive])}",
        name: "History",
        kind: :chat,
        harness: :claude,
        model: "sonnet",
        profile: "work",
        permission: :ask,
        project_id: project!().id
      })

    for {fun, message} <- [
          {fn -> version |> Ecto.Changeset.change(model: "x") |> Repo.update() end,
           "agent_versions is append-only, UPDATE refused"},
          {fn -> Repo.delete(version) end, "agent_versions is append-only, DELETE refused"}
        ] do
      error = assert_raise query_error(), fn -> ledgered!(fun) end
      assert Exception.message(error) =~ message
    end
  end

  @tag spec: "ontic.ontology.req.undo_reverts_named_change"
  test "undo puts a fact back from history, and refuses once another change built on it" do
    fact = fact!(project!(), "Ships today")
    retraction = retract!(fact)
    assert Repo.get!(Fact, fact.id).retired_at
    between = DateTime.utc_now()

    assert {:ok, _} = Ontology.undo(:owner, retraction.id)
    restored = Repo.get!(Fact, fact.id)
    assert {restored.retired_at, restored.value} == {nil, "Ships today"}

    # A read of the past answers from history.
    held = Ontology.facts_for(fact.subject_id, as: :owner, as_of: between)
    assert [%Fact{retired_at: %DateTime{}, end_reason: :retracted}] = held
    assert [%Fact{retired_at: nil}] = Ontology.facts_for(fact.subject_id, as: :owner)

    retraction = retract!(fact)

    ledgered!(fn ->
      {:ok, Repo.update_all(from(f in Fact, where: f.id == ^fact.id), set: [end_reason: :merged])}
    end)

    assert {:error, :changed_since} = Ontology.undo(:owner, retraction.id)
  end
end
