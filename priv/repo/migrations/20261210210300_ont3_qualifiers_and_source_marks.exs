defmodule Ontic.Repo.Migrations.Ont3QualifiersAndSourceMarks do
  # ONT3. Additive only, so the previous release still runs on this schema:
  #
  #   * facts.qualifiers holds a statement's qualifiers (role, scope, via...)
  #     as flat strings. They stay out of object_key, so a changed qualifier
  #     never makes a second standing fact for one statement.
  #   * source_marks holds the refresh high-water marks, one row per project
  #     and mark key, channels and active Slack threads alike, with a
  #     thread's reply count when it was last read. Unaudited, like
  #     watches: a mark moves on every refresh, and projects.refresh_marks
  #     copied its whole map into change_rows each time. The old column stays
  #     readable until a later release drops it.
  # Reversible: rolling back drops the column and the table.
  use Ecto.Migration

  def up do
    # If not exists: a test that runs today's code on an older schema adds
    # the column first, as this does.
    alter table(:facts) do
      add_if_not_exists :qualifiers, :map, null: false, default: %{}
    end

    create constraint(:facts, :facts_qualifiers_object,
             check: "jsonb_typeof(qualifiers) = 'object'"
           )

    create table(:source_marks) do
      add :project_id, references(:projects), null: false
      add :key, :text, null: false
      add :mark, :text, null: false
      add :count, :integer
      timestamps()
    end

    create unique_index(:source_marks, [:project_id, :key])
  end

  def down do
    drop_if_exists unique_index(:source_marks, [:project_id, :key])
    drop_if_exists table(:source_marks)
    drop_if_exists constraint(:facts, :facts_qualifiers_object)

    alter table(:facts) do
      remove_if_exists :qualifiers, :map
    end
  end
end
