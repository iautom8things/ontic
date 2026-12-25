defmodule Ontic.Lint.MigrationsLintTest do
  use ExUnit.Case, async: true

  @moduletag :lint

  import ExUnit.CaptureIO

  alias Mix.Tasks.Ontic.Lint.Migrations

  defp migration(name, body, attrs \\ "") do
    file = Path.join(Ontic.TestTmp.dir!("migrations"), "20261204000000_#{name}.exs")

    File.write!(file, """
    defmodule Ontic.Repo.Migrations.Fixture do
      use Ecto.Migration
    #{attrs}
    #{body}
    end
    """)

    file
  end

  defp refusal(file) do
    error = assert_raise Mix.Error, fn -> Migrations.run([file]) end
    error.message
  end

  defp passes(file) do
    output = capture_io(fn -> assert Migrations.run([file]) == :ok end)
    assert output =~ "none destructive"
  end

  describe "refuses destructive operations" do
    @tag spec: "ontic.platform.migration_lint_refuses"
    test "destructive Ecto ops, raw SQL, helper calls, pipes, and captures" do
      cases = [
        {"def change, do: alter(table(:facts), do: remove(:value_text))",
         "removes a column: remove(:value_text)"},
        {"def change, do: rename(table(:facts), :value_text, to: :text_value)",
         "renames a column: rename(table(:facts), :value_text, to: :text_value)"},
        {"def change, do: alter(table(:sources), do: modify(:kind, :integer, from: :string))",
         "changes a column's type: modify(:kind, :integer, from: :string)"},
        {"def change, do: alter(table(:sources), do: add(:origin, :string, null: false))",
         "adds a NOT NULL column without a default to an existing table"},
        {"def up, do: drop(table(:facts))", "drops a table: drop(table(:facts))"},
        {"def change, do: rename(table(:facts), to: table(:claims))", "renames a table"},
        {"def up, do: drop(index(:nodes, [:kind_key, :name_key], name: :nodes_kind_name_key))",
         "drops an index"},
        {~s|def up, do: execute("ALTER TABLE facts DROP COLUMN value_text")|,
         "runs SQL that drops a column"},
        {~s|def up, do: execute(~S(DROP TABLE facts))|, "runs SQL that drops a table"},
        {~s|def up, do: execute("DROP INDEX nodes_kind_name_key")|,
         "runs SQL that drops an index"},
        {~s|def up, do: execute("ALTER TABLE sources ADD COLUMN origin text NOT NULL")|,
         "runs SQL that adds a NOT NULL column without a default"},
        {~s|def up, do: alter(table(:sources), do: modify(:kind, :text))|,
         "modifies a column with no from: to show its old type"},
        {"""
         def up, do: Enum.each([:value_text], &strip/1)
         defp strip(column), do: alter(table(:facts), do: remove(column))
         """, "removes a column: remove(column)"},
        {"def up, do: table(:facts) |> drop()", "drops a table: drop(table(:facts))"}
      ]

      for {body, operation} <- cases do
        file = migration("bad", body)
        message = refusal(file)
        assert message =~ "#{file}:"
        assert message =~ operation
      end
    end

    @tag spec: "ontic.platform.migration_lint_refuses"
    test "passes an additive migration and ignores down/0 and down-only helpers" do
      passes(
        migration("additive", """
        def up do
          create table(:widgets) do
            add :name, :string, null: false
            timestamps()
          end

          alter table(:sources) do
            add :note, :string
            add :status, :string, null: false, default: "new"
            modify :kind, :string, null: true, from: {:string, null: false}
          end

          create index(:facts, [:project_id])
          execute("CREATE INDEX facts_kind ON facts (kind)")
          idx = index(:facts, [:kind])
          drop_if_exists idx
        end

        def down do
          t = table(:widgets)
          drop t
          undo()
        end

        defp undo, do: drop(table(:widgets))
        """)
      )
    end

    @tag spec: "ontic.platform.migration_lint_rebuild"
    test "passes a table built again under its own name, and no other drop or rename" do
      passes(
        migration("rebuild", """
        def up do
          create table(:new_kinds), do: add(:key, :text)
          execute("CREATE TABLE new_facts (id TEXT)")
          drop table(:kinds)
          rename table(:new_kinds), to: table(:kinds)
          execute("DROP TABLE facts")
          execute(~s(ALTER TABLE "new_facts" RENAME TO "facts"))
        end
        """)
      )

      for {body, operation} <- [
            {"drop(table(:kinds)); rename(table(:other_kinds), to: table(:kinds))",
             "drops a table: drop(table(:kinds))"},
            {"drop(table(:nodes)); rename(table(:new_kinds), to: table(:kinds))",
             "drops a table: drop(table(:nodes))"},
            {~s|execute("DROP TABLE facts"); execute("ALTER TABLE new_fact RENAME TO fact")|,
             "runs SQL that drops a table"},
            {~s|execute("ALTER TABLE new_facts RENAME TO claims")|, "renames a table or column"},
            {~s|execute("DROP TABLE facts; ALTER TABLE new_facts RENAME TO facts; DROP TABLE nodes")|,
             "runs SQL that drops a table"}
          ] do
        assert refusal(migration("bad", "def up do\n#{String.replace(body, "; ", "\n")}\nend")) =~
                 operation
      end
    end

    @tag spec: "ontic.platform.migration_lint_refuses"
    test "passes the repo's own migrations and names a missing path" do
      assert capture_io(fn -> Migrations.run([]) end) =~ "none destructive"

      assert_raise Mix.Error, ~r/no such file or directory: nope/, fn ->
        Migrations.run(["nope"])
      end
    end
  end

  describe "@delayed_drop" do
    @remove """
    def change do
      alter table(:facts) do
        remove :value_text
      end
    end
    """

    @tag spec: "ontic.platform.migration_delayed_drop"
    test "a migration naming the release passes, and empty or nil release is refused" do
      passes(migration("delayed", @remove, ~s(@delayed_drop "0.3.0")))

      for attr <- [~s(@delayed_drop ""), ~s(@delayed_drop "  "), "@delayed_drop nil"] do
        message = refusal(migration("empty", @remove, attr))
        assert message =~ "removes a column: remove(:value_text)"
        assert message =~ "its @delayed_drop names no release"
      end
    end
  end
end
