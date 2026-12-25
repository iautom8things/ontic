defmodule Ontic.PortableSqlTest do
  # The values Ontic.Repo.Dialect's forms give, and the checks and rescues that
  # stand in for a database's own errors.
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
  alias Ontic.Workers.Worker

  setup {Ontic.ToolsHelpers, :clean_secrets}

  defp project!(attrs \\ %{}) do
    {:ok, project} =
      Projects.create(:owner, Map.merge(%{name: "Queue plans", domain: :work}, attrs))

    project
  end

  # One row whose json column holds the given value.
  defp json(value) do
    from o in fragment("(SELECT 1)"), select: %{json: type(^value, :map)}
  end

  defp text(value), do: from(o in fragment("(SELECT 1)"), select: %{text: type(^value, :string)})

  describe "a dialect form" do
    @describetag spec: "ontic.platform.portable_sql"

    test "finds text by its letter case, or in any case with escapes" do
      for {value, part, found} <- [
            {"a__B%", "__B", true},
            {"a__B%", "__b", false},
            {"axxB", "__B", false},
            {"a%", "%", true},
            {nil, "a", nil}
          ] do
        assert Repo.one(from t in subquery(text(value)), select: contains(t.text, ^part)) == found
      end

      for {value, pattern, found} <- [
            {"Ete 100%", "%ETE 100\\%", true},
            {"ete 1000", "%ete 100\\%", false},
            {"a_b", "A\\_B", true},
            {"axb", "A\\_B", false}
          ] do
        assert Repo.one(from t in subquery(text(value)), select: matches(t.text, ^pattern)) ==
                 found
      end

      squeezed = from t in subquery(text("  A \n\tb ")), select: squeezed(t.text)
      assert Repo.one(squeezed) == "a b"
    end

    test "reads a json number and boolean as text, and only a number as a number" do
      value = %{"n" => 3, "f" => 1.5, "b" => true, "s" => "3", "null" => nil}

      assert Repo.one(
               from j in subquery(json(value)),
                 select:
                   {json_text(j.json, "n"), json_text(j.json, "b"), json_text(j.json, "s"),
                    json_text(j.json, "null"), json_text(j.json, "gone")}
             ) == {"3", "true", "3", nil, nil}

      assert Repo.one(
               from j in subquery(json(value)),
                 select:
                   {json_number(j.json, "n"), json_number(j.json, "f"), json_number(j.json, "s"),
                    json_number(j.json, "b"), json_number(j.json, "gone")}
             ) == {Decimal.new("3"), Decimal.new("1.5"), nil, nil, nil}

      for {part, held} <- [{%{"n" => 3}, true}, {%{"n" => "3"}, false}, {%{"gone" => nil}, false}] do
        assert Repo.one(
                 from j in subquery(json(value)),
                   select: boolean(json_has(j.json, type(^part, :map)))
               ) == held
      end
    end

    test "merges and drops keys of one object, a nested value whole and a null kept" do
      value = %{"a" => 1, "deep" => %{"x" => 1}, "gone" => 1}
      marks = %{"a" => nil, "deep" => %{"y" => 2}}

      assert Repo.one(
               from j in subquery(json(value)),
                 select: type(json_drop(json_merge(j.json, type(^marks, :map)), "gone"), :map)
             ) == %{"a" => nil, "deep" => %{"y" => 2}}
    end

    test "gives a row per item of a json list, and one for a value that is no list" do
      value = %{"list" => ["a", 2, nil], "one" => "b", "none" => []}

      rows =
        Repo.all(
          from j in subquery(json(value)),
            join: e in json_each(j.json),
            on: true,
            join: v in json_items(e.value),
            on: true,
            select: {e.key, v.value}
        )

      assert Enum.sort(rows) == [{"list", nil}, {"list", "2"}, {"list", "a"}, {"one", "b"}]

      for {value, uuid?} <- [
            {String.upcase(Ecto.UUID.generate()), true},
            {String.replace(Ecto.UUID.generate(), "-", ""), false},
            {"nope", false}
          ] do
        assert Repo.one(from t in subquery(text(value)), select: uuid?(t.text)) == uuid?
      end
    end

    test "reads lists by an item they share and by their first object" do
      [a, b, c] = for _ <- 1..3, do: Ecto.UUID.generate(version: 7)

      worker = %Worker{
        ticket_ref: "list-1",
        title: "t",
        repo: "r",
        status: :queued,
        session_ids: [a, b]
      }

      {:ok, _} = Ledger.transact({:system, :fixture}, "fixture", fn _ -> Repo.insert(worker) end)

      for {ids, found} <- [{[b, c], ["list-1"]}, {[c], []}, {[], []}] do
        assert Repo.all(
                 from w in Worker,
                   where: overlaps(w.session_ids, type(^ids, {:array, Ecto.UUID})),
                   select: w.ticket_ref
               ) == found
      end

      items = [%{"file_id" => "f1"}, %{"file_id" => "f2"}]

      list = from o in fragment("(SELECT 1)"), select: %{items: type(^items, {:array, :map})}

      assert Repo.one(
               from l in subquery(list),
                 select: {first_item(l.items, "file_id"), first_item(l.items, "id")}
             ) == {"f1", nil}
    end
  end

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

    Repo.query!("SET LOCAL search_path TO pg_temp")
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
