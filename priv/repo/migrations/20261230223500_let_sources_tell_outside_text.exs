defmodule Ontic.Repo.Migrations.LetSourcesTellOutsideText do
  @moduledoc """
  The owner may let the text of outside authors reach the agents of a source
  (ontic.events.outside_text).
  """
  use Ecto.Migration

  def change do
    alter table(:event_sources) do
      add :outside_text, :boolean, null: false, default: false
    end
  end
end
