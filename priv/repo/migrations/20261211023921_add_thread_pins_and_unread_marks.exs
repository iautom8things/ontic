defmodule Ontic.Repo.Migrations.AddThreadPinsAndUnreadMarks do
  # Stage CTXMENU1. Additive: a thread the owner pinned to the top of its rail
  # section, a thread they marked unread on its newest chat session, and a
  # wider end_reason check for a session they handed off to a fresh one.
  use Ecto.Migration

  import Ontic.Compat.LegacyOwner, only: [old: 1]

  @end_reasons ~w(finished #{old("ended_by_owner")} idle crashed hung host_restarted quota login_expired harness_switched error)

  def up do
    alter table(:threads) do
      add :pinned_at, :utc_datetime_usec
    end

    # if_not_exists: a test that migrates part way adds it early.
    alter table(:sessions) do
      add_if_not_exists :unread_mark_at, :utc_datetime_usec
    end

    end_reasons(@end_reasons ++ ["handed_off"])
  end

  def down do
    end_reasons(@end_reasons)

    alter table(:sessions) do
      remove_if_exists :unread_mark_at, :utc_datetime_usec
    end

    alter table(:threads) do
      remove :pinned_at
    end
  end

  defp end_reasons(values) do
    drop constraint(:sessions, :sessions_end_reason)
    list = Enum.map_join(values, ", ", &"'#{&1}'")
    create constraint(:sessions, :sessions_end_reason, check: "end_reason IN (#{list})")
  end
end
