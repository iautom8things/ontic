defmodule Ontic.Ledger.Migration do
  @moduledoc """
  What a migration calls to put a table under the ledger. The ledger's own
  migration creates the trigger functions; these attach them.

      def change do
        create table(:holds) do
          ...
        end

        Ontic.Ledger.Migration.audit_table(:holds, exclude: [:payload])
      end

    * `audit_table/2` attaches `ontic_require_change` (BEFORE INSERT, UPDATE
      or DELETE: no change id and every DELETE refused) and
      `ontic_change_rows` (AFTER INSERT or UPDATE: one `change_rows` row with
      the old values and project_id). `:key` names the column `change_rows`
      records as the row id (default `:id`), `:project_key` the column it
      records as project_id (default `:project_id`; the projects table passes
      `:id`), and `:exclude` lists columns left out of the old values. It
      revokes DELETE and TRUNCATE from `ontic_app`.
    * `refuse_updates/1` makes an audited version table refuse UPDATE too.
    * `append_only/1` refuses UPDATE and DELETE outright and revokes UPDATE,
      DELETE and TRUNCATE from `ontic_app`, for history tables that sit
      outside the change-id rule.

  The revokes run only where the `ontic_app` role exists, so a test
  database without it migrates too. On ontic_prod, bin/ontic-db-setup creates
  the role before any migration runs.

  The `*_sql` functions return the statements as `{up, down}` pairs.
  """
  import Ecto.Migration, only: [execute: 2]

  @identifier ~r/\A[a-z_][a-z0-9_]*\z/

  @doc "Attaches the ledger triggers to `table` and revokes DELETE and TRUNCATE."
  def audit_table(table, opts \\ []), do: run(audit_sql(table, opts))

  @doc "Makes `table` refuse UPDATE, even with a change id set."
  def refuse_updates(table), do: run(refuse_updates_sql(table))

  @doc "Makes `table` refuse UPDATE and DELETE and revokes them from `ontic_app`."
  def append_only(table), do: run(append_only_sql(table))

  @doc false
  def audit_sql(table, opts \\ []) do
    table = identifier!(table)
    key = opts |> Keyword.get(:key, :id) |> identifier!()
    project_key = opts |> Keyword.get(:project_key, :project_id) |> identifier!()

    # ontic_change_rows(key, project key, excluded...)
    args =
      Enum.map_join(
        [key, project_key | Enum.map(Keyword.get(opts, :exclude, []), &identifier!/1)],
        ", ",
        &"'#{&1}'"
      )

    [
      {"CREATE TRIGGER ontic_require_change BEFORE INSERT OR UPDATE OR DELETE ON #{table} " <>
         "FOR EACH ROW EXECUTE FUNCTION ontic_require_change()",
       "DROP TRIGGER ontic_require_change ON #{table}"},
      {"CREATE TRIGGER ontic_change_rows AFTER INSERT OR UPDATE ON #{table} " <>
         "FOR EACH ROW EXECUTE FUNCTION ontic_change_rows(#{args})",
       "DROP TRIGGER ontic_change_rows ON #{table}"},
      revoke_sql(table, "DELETE, TRUNCATE")
    ]
  end

  @doc false
  def refuse_updates_sql(table) do
    table = identifier!(table)

    [
      {"CREATE TRIGGER ontic_refuse_update BEFORE UPDATE ON #{table} " <>
         "FOR EACH ROW EXECUTE FUNCTION ontic_refuse_write()",
       "DROP TRIGGER ontic_refuse_update ON #{table}"}
    ]
  end

  @doc false
  def append_only_sql(table) do
    table = identifier!(table)

    [
      {"CREATE TRIGGER ontic_append_only BEFORE UPDATE OR DELETE ON #{table} " <>
         "FOR EACH ROW EXECUTE FUNCTION ontic_refuse_write()",
       "DROP TRIGGER ontic_append_only ON #{table}"},
      revoke_sql(table, "UPDATE, DELETE, TRUNCATE")
    ]
  end

  defp revoke_sql(table, privileges) do
    {"""
     DO $$ BEGIN
       IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'ontic_app') THEN
         REVOKE #{privileges} ON #{table} FROM ontic_app;
       END IF;
     END $$
     """, "SELECT 1"}
  end

  defp run(statements), do: Enum.each(statements, fn {up, down} -> execute(up, down) end)

  defp identifier!(name) do
    name = to_string(name)

    Regex.match?(@identifier, name) ||
      raise ArgumentError, "not a table or column name: #{inspect(name)}"

    name
  end
end
