defmodule Ontic.Repo.Migrations.KeepCandidateTextOutOfHistory do
  # A candidate's excerpt, value and declared equivalents are text other
  # people wrote, and they stay in the live fact_candidates row only
  # (ontic.decision.pointers_not_copies; ontic.backfill.candidate_text_stays_live).
  # The merge updates every candidate it marks or skips, and each update
  # copied the whole old row into change_rows, which the app can never
  # change. The history trigger is attached again leaving those columns out,
  # as holds.payload is left out, so change_rows keeps each status change
  # and none of the text.
  use Ecto.Migration

  @keep "ontic_change_rows('id', 'project_id')"
  @leave_out "ontic_change_rows('id', 'project_id', 'excerpt', 'value', 'equivalents')"

  def up do
    execute("DROP TRIGGER ontic_change_rows ON fact_candidates")
    execute(trigger(@leave_out))
  end

  def down do
    execute("DROP TRIGGER ontic_change_rows ON fact_candidates")
    execute(trigger(@keep))
  end

  defp trigger(function) do
    "CREATE TRIGGER ontic_change_rows AFTER INSERT OR UPDATE ON fact_candidates " <>
      "FOR EACH ROW EXECUTE FUNCTION #{function}"
  end
end
