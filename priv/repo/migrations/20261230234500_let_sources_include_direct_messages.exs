defmodule Ontic.Repo.Migrations.LetSourcesIncludeDirectMessages do
  @moduledoc """
  The owner may let a watch follow all direct messages of a login (ontic.events.slack_direct).
  """
  use Ecto.Migration

  def change do
    alter table(:event_sources) do
      add :include_direct, :boolean, null: false, default: false
    end
  end
end
