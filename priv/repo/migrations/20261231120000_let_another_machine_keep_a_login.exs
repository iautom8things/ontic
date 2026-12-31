defmodule Ontic.Repo.Migrations.LetAnotherMachineKeepALogin do
  @moduledoc """
  A login that another machine keeps (ontic.events.home). The source on the machine with the login
  names that machine and whether it has it by now. The source there names the machine that reads
  for it, and a table lists each machine that has the login.
  """
  use Ecto.Migration

  def change do
    alter table(:event_sources) do
      add :home, :text, null: false, default: ""
      add :given, :boolean, null: false, default: false
      add :reader, :text, null: false, default: ""
    end

    create table(:event_readers) do
      add :source_id, references(:event_sources, on_delete: :delete_all), null: false
      add :machine, :text, null: false
      add :login, :text, null: false
      timestamps()
    end

    create unique_index(:event_readers, [:source_id, :machine])
  end
end
