defmodule Ontic.Repo.Migrations.KeepChunkItemsOutOfHistory do
  # Each status change of a chunk copied its whole list of items into change_rows,
  # which the app can never change. The live row keeps the list, and nothing reads
  # an old one. The history trigger is attached again without that column, as
  # holds.payload is left out. The rows written so far stay as they are.
  use Ecto.Migration

  @keep "ontic_change_rows('id', 'project_id')"
  @leave_out "ontic_change_rows('id', 'project_id', 'items')"

  def up, do: attach(@leave_out)
  def down, do: attach(@keep)

  defp attach(function) do
    execute("DROP TRIGGER ontic_change_rows ON backfill_chunks")

    execute(
      "CREATE TRIGGER ontic_change_rows AFTER INSERT OR UPDATE ON backfill_chunks " <>
        "FOR EACH ROW EXECUTE FUNCTION #{function}"
    )
  end
end
