defmodule Ontic.Repo.Migrations.LetASecondMachineTakeOver do
  @moduledoc """
  A second machine reads a login while the first one is away (ontic.events.lead). A source names
  the machine that should read it and when all of them were asked last. Each machine has its last
  answer, the questions it missed since, since when it answered without a gap, and why it cannot
  read. Each change of the machine that reads is kept for a month,
  with no name when none could.
  """
  use Ecto.Migration

  def change do
    alter table(:event_sources) do
      add :preferred, :text, null: false, default: ""
      add :asked_at, :utc_datetime_usec
    end

    alter table(:event_readers) do
      add :missed, :integer, null: false, default: 0
      add :steady_since, :utc_datetime_usec
      add :error, :text
      add :signed_out, :boolean, null: false, default: false
    end

    create table(:event_moves) do
      add :source_id, references(:event_sources, on_delete: :delete_all), null: false
      add :from, :text
      add :to, :text
      add :reason, :text, null: false
      timestamps(updated_at: false)
    end

    create index(:event_moves, [:source_id, :inserted_at])
  end
end
