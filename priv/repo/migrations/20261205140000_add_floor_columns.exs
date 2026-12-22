defmodule Ontic.Repo.Migrations.AddFloorColumns do
  # Stage C3 (ontic.runtime.floor, ontic.tools.uncited_turn_marked). A tool
  # hold names its class and records when its one-time allowance was used;
  # a turn records the fact refs its answer cited and whether it was served
  # refs and cited none; a session records the permission mode it dropped to
  # (gate-answered or ask-first) when the floor narrowed it. Additive only.
  use Ecto.Migration

  def change do
    alter table(:holds) do
      add :class, :text
      add :used_at, :utc_datetime_usec
    end

    create constraint(:holds, :holds_class,
             check:
               "class IN ('delete', 'external_message', 'remote_delete', 'sql_delete', 'spending', 'unreadable')"
           )

    # The gate's allowance lookup: approved, unspent tool holds by digest.
    create index(:holds, [:digest],
             where: "kind = 'tool' AND status = 'approved' AND used_at IS NULL",
             name: :holds_unspent_allowances
           )

    alter table(:turns) do
      add :cited_refs, {:array, :text}, null: false, default: []
      add :uncited, :boolean, null: false, default: false
    end

    alter table(:sessions) do
      add :mode, :text
    end

    create constraint(:sessions, :sessions_mode,
             check: "mode IN ('run_free', 'ask', 'gate_answered')"
           )
  end
end
