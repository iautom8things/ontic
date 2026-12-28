defmodule Ontic.Repo.Migrations.AddAnswerToHolds do
  # The owner's answer to a decision before it goes out, and when it goes. An older
  # release ignores both. The answer stays out of history, as the payload does: one
  # that was taken back must be nowhere an agent reads.
  use Ecto.Migration

  @before "ontic_change_rows('id', 'project_id', 'payload')"
  @without "ontic_change_rows('id', 'project_id', 'payload', 'answer')"

  def up do
    alter table(:holds) do
      add :answer, :map
      add :answer_at, :utc_datetime_usec
    end

    attach(@without)
  end

  def down do
    attach(@before)

    alter table(:holds) do
      remove :answer
      remove :answer_at
    end
  end

  defp attach(function) do
    execute("DROP TRIGGER ontic_change_rows ON holds")

    execute(
      "CREATE TRIGGER ontic_change_rows AFTER INSERT OR UPDATE ON holds " <>
        "FOR EACH ROW EXECUTE FUNCTION #{function}"
    )
  end
end
