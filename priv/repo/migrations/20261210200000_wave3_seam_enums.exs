defmodule Ontic.Repo.Migrations.Wave3SeamEnums do
  # Additive read-side enum widening one release ahead of writers so rolling
  # back never crashes Ecto.Enum loading on sessions.kind (:side_chat) or
  # accounts.system (:jira_user, :github_user).
  use Ecto.Migration

  def up do
    drop constraint(:sessions, :sessions_kind)

    create constraint(:sessions, :sessions_kind,
             check: "kind IN ('chat', 'worker', 'extractor', 'eval', 'helper', 'side_chat')"
           )

    drop constraint(:accounts, :accounts_system)

    create constraint(:accounts, :accounts_system,
             check: "system IN ('slack_user', 'slack_bot', 'jira_user', 'github_user')"
           )
  end

  def down do
    drop constraint(:accounts, :accounts_system)

    create constraint(:accounts, :accounts_system, check: "system IN ('slack_user', 'slack_bot')")

    drop constraint(:sessions, :sessions_kind)

    create constraint(:sessions, :sessions_kind,
             check: "kind IN ('chat', 'worker', 'extractor', 'eval', 'helper')"
           )
  end
end
