defmodule Ontic.Repo.Migrations.AddEffortToSessions do
  # Stage OW (ontic.helpers): a session records the effort level its starter
  # named, and a helper session (helpers.ask) is a kind of its own. Additive:
  # a new nullable column and a wider kind check.
  use Ecto.Migration

  def up do
    alter table(:sessions) do
      add :effort, :text
    end

    create constraint(:sessions, :sessions_effort,
             check: "effort IN ('low', 'medium', 'high', 'xhigh', 'max')"
           )

    drop constraint(:sessions, :sessions_kind)

    create constraint(:sessions, :sessions_kind,
             check: "kind IN ('chat', 'worker', 'extractor', 'eval', 'helper')"
           )
  end

  def down do
    drop constraint(:sessions, :sessions_kind)

    create constraint(:sessions, :sessions_kind,
             check: "kind IN ('chat', 'worker', 'extractor', 'eval')"
           )

    drop constraint(:sessions, :sessions_effort)

    alter table(:sessions) do
      remove :effort
    end
  end
end
