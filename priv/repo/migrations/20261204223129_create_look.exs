defmodule Ontic.Repo.Migrations.CreateLook do
  # The look store (ontic.look): look_tokens and look_versions under the
  # ledger, and version 1 holding the seed, so every database starts with it.
  use Ecto.Migration

  alias Ontic.Ledger.Migration, as: LedgerMigration
  alias Ontic.Look.Seed

  def up do
    create table(:look_tokens, primary_key: false) do
      add :name, :text, primary_key: true
      add :group, :text, null: false
      add :sub, :text
      add :type, :text, null: false
      add :use, :text
      add :light, :text
      add :dark, :text
      add :value, :text
      add :min, :text
      add :max, :text
    end

    create constraint(:look_tokens, :look_tokens_type,
             check:
               "type IN ('color', 'dimension', 'number', 'duration', 'cubic_bezier', 'font_family', 'shadow')"
           )

    create constraint(:look_tokens, :look_tokens_values,
             check:
               "(value IS NOT NULL AND light IS NULL AND dark IS NULL) OR " <>
                 "(value IS NULL AND light IS NOT NULL AND dark IS NOT NULL)"
           )

    create table(:look_versions, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :n, :integer, null: false
      add :change_id, references(:changes, type: :binary_id), null: false
      add :who, :text, null: false
      add :what, :text, null: false
      add :ask, :text
      add :via, :text, null: false
      add :diff, :map, null: false
      add :undoes, :integer
      add :restores, :integer
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:look_versions, [:n])
    create unique_index(:look_versions, [:change_id])

    LedgerMigration.audit_table(:look_tokens, key: :name)
    LedgerMigration.audit_table(:look_versions)
    LedgerMigration.refuse_updates(:look_versions)

    flush()
    seed_v1()
  end

  # Version 1 as one ledgered change by {:system, :look_seed}. Plain inserts,
  # not the app's schemas, so a column a later migration adds never breaks a
  # fresh migrate.
  defp seed_v1 do
    change_id = Ecto.UUID.bingenerate(version: 7)
    what = "The seed look, from tokens.json v#{Seed.source_version()}"
    now = NaiveDateTime.utc_now()

    repo().insert_all("changes", [
      %{id: change_id, actor_kind: "system", actor_id: "look_seed", reason: what, at: now}
    ])

    repo().query!("SELECT set_config('ontic.change_id', $1, true)", [Ecto.UUID.load!(change_id)])

    repo().insert_all(
      "look_tokens",
      for token <- Seed.tokens() do
        token
        |> Map.take([:name, :group, :sub, :use, :light, :dark, :value, :min, :max])
        |> Map.put(:type, Atom.to_string(token.type))
      end
    )

    repo().insert_all("look_versions", [
      %{
        id: Ecto.UUID.bingenerate(version: 7),
        n: 1,
        change_id: change_id,
        who: "system:look_seed",
        what: what,
        via: "seed",
        diff: [],
        inserted_at: now
      }
    ])

    repo().query!("SELECT set_config('ontic.change_id', '', true)")
  end

  def down do
    drop table(:look_versions)
    drop table(:look_tokens)
  end
end
