defmodule Ontic.PortableSqlTest do
  # The queries that use Ontic.Repo.Dialect, and the checks and rescues that stand
  # in for a database's own errors. test/ontic/repo/dialect_test.exs has the
  # values each form gives.
  use Ontic.DataCase, async: true

  @moduletag :ledger

  import Ecto.Query
  import Ontic.Repo.Dialect

  alias Ontic.Backfill.Audit
  alias Ontic.{Instances, Ledger, Ontology, Projects, Spaces, ThreadGroups}
  alias Ontic.Holds.Hold
  alias Ontic.Ontology.Fact
  alias Ontic.Projects.Project
  alias Ontic.Repo.Dialect

  @hide_instances if Application.compile_env(:ontic, :db, :postgres) == :sqlite,
                    do: "ALTER TABLE instances RENAME TO elsewhere",
                    else: "SET LOCAL search_path TO pg_temp"

  setup {Ontic.ToolsHelpers, :clean_secrets}

  defp project!(attrs \\ %{}) do
    {:ok, project} =
      Projects.create(:owner, Map.merge(%{name: "Queue plans", domain: :work}, attrs))

    project
  end

  # The audit's near matches use Postgres search.
  @tag skip: only(:postgres)
  @tag spec: "ontic.platform.portable_sql"
  test "exact duplicates match by letter case and white space, oldest first" do
    project = project!()

    {:ok, node} =
      Ontology.create_node(:owner, %{kind: "ticket", name: "T", project_id: project.id})

    [one, two, other] =
      for value <- ["Ships  today", " ships\ntoday ", "ships"] do
        {:ok, %{fact: fact}} =
          Ontology.assert(:owner, %{
            subject_id: node.id,
            predicate: "note",
            project_id: project.id,
            value: "note #{System.unique_integer()}"
          })

        {:ok, _} =
          Ledger.transact({:system, :fixture}, "fixture", fn _change ->
            {:ok,
             Repo.update_all(from(f in Fact, where: f.id == ^fact.id), set: [value_text: value])}
          end)

        fact.id
      end

    assert %{exact_duplicates: [[^one, ^two]]} = Audit.run(project.id)
    refute other in [one, two]
  end

  describe "a missing reference" do
    @describetag spec: "ontic.platform.reference_checks"

    # The error comes from the check, with no write sent for the key to fail.
    defp refused(table, fun) do
      handler = {__MODULE__, self()}
      :telemetry.attach(handler, [:ontic, :repo, :query], &__MODULE__.sent/4, self())
      result = fun.()
      :telemetry.detach(handler)
      refute_received {:write, ^table}
      result
    end

    def sent(_event, _times, %{query: query}, pid) do
      with true <- self() == pid,
           [_, table] <- Regex.run(~r/^(?:INSERT INTO|UPDATE) "(\w+)"/, query),
           do: send(pid, {:write, table})
    end

    test "is refused before a group member is written" do
      gone = Ecto.UUID.generate(version: 7)
      {:ok, group} = ThreadGroups.create("Focus")

      for {id, target, field} <- [
            {gone, {:worker, "w-1"}, :group_id},
            {group.id, {:agent, gone}, :agent_id},
            {group.id, {:thread, gone}, :thread_id}
          ] do
        assert {:error, changeset} =
                 refused("thread_group_members", fn -> ThreadGroups.put_member(id, target) end)

        assert changeset.errors == [
                 {field,
                  {"does not exist",
                   [constraint: :foreign, constraint_name: "thread_group_members_#{field}_fkey"]}}
               ]
      end
    end

    test "is refused before a project is written" do
      gone = Ecto.UUID.generate(version: 7)

      assert {:error, changeset} =
               refused("projects", fn ->
                 Projects.create(:owner, %{name: "Gone", domain: :work, repo_node_id: gone})
               end)

      assert [repo_node_id: {"does not exist", _}] = changeset.errors

      project = project!()

      assert {:error, changeset} =
               refused("projects", fn ->
                 Projects.update(:owner, project, %{repo_node_id: gone})
               end)

      assert [repo_node_id: {"does not exist", _}] = changeset.errors
    end

    test "keeps a project out of a space on the other side of the wall" do
      project = project!()
      {:ok, space} = Spaces.create(:work, "Side")
      {:ok, _} = Spaces.move_project(project.id, space.id)
      joined = Repo.reload!(project)

      changeset =
        project
        |> Project.changeset(%{domain: :personal})
        |> Repo.check_reference(
          :space_id,
          from(s in Spaces.Space, where: s.domain == :personal),
          joined.space_id
        )

      assert [space_id: {"does not exist", opts}] = changeset.errors
      assert opts[:constraint_name] == "projects_space_wall"
    end
  end

  @tag spec: "ontic.platform.reference_checks"
  test "a failed query is known by name" do
    missing =
      try do
        Repo.transaction(fn -> Repo.all(from(t in "no_such_table", select: t.id)) end)
      rescue
        error in query_error() -> error
      end

    assert Dialect.missing_table?(missing)
    refute Dialect.missing_table?(%RuntimeError{message: "no"})
    refute Dialect.transaction_failed?(missing)
  end

  @tag spec: "ontic.platform.portable_sql"
  test "the self row's id reads as text, and as nil before the table exists" do
    assert Instances.self_id() == Instances.local!().id

    Repo.query!(@hide_instances, [], write: true)
    assert Instances.self_id() == nil
  end

  @tag spec: "ontic.platform.portable_sql"
  test "a hold's marks merge into what its row holds now" do
    hold = %Hold{kind: :tool, payload: %{"refusal" => "cap", "card_error" => "x", "keep" => 1}}
    marks = %{"refusal" => nil}
    json = from o in fragment("(SELECT 1)"), select: %{payload: type(^hold.payload, :map)}

    assert Repo.one(
             from h in subquery(json),
               select: type(json_merge(h.payload, type(^marks, :map)), :map)
           ) == %{"refusal" => nil, "card_error" => "x", "keep" => 1}
  end
end
