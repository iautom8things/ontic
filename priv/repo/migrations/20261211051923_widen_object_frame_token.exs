defmodule Ontic.Repo.Migrations.WidenObjectFrameToken do
  # The 44em measure runs prose to 748 px at fs-prose, past the 640 px
  # object frame, so a card under a reply was narrower than the reply.
  # The seed's layout-object moved to 768px. This moves the
  # row where the store still holds 640px, with its use line, as one
  # ledgered change by {:system, :look_seed}; change_rows keep the old row.
  # A value anyone changed stays, and a store made later already holds the
  # new seed. No look version is written: the seed changed, not the look.
  use Ecto.Migration

  alias Ontic.Look.Seed

  @name "layout-object"
  @old "640px"

  def up, do: widen(repo())

  @doc false
  # The move itself, on `repo`, so test/ontic/look/measure_migration_test.exs
  # runs it inside the SQL sandbox.
  def widen(repo) do
    %{num_rows: stale} =
      repo.query!("SELECT 1 FROM look_tokens WHERE name = $1 AND value = $2", [@name, @old])

    if stale == 1, do: ledgered(repo)
    :ok
  end

  # The new value stays on rollback; an older release reads it fine.
  def down, do: :ok

  defp ledgered(repo) do
    change_id = Ecto.UUID.bingenerate(version: 7)
    token = Seed.get(@name)

    repo.insert_all("changes", [
      %{
        id: change_id,
        actor_kind: "system",
        actor_id: "look_seed",
        reason: "an object frame wider than the prose measure, from the seed",
        at: NaiveDateTime.utc_now()
      }
    ])

    repo.query!("SELECT set_config('ontic.change_id', $1, true)", [Ecto.UUID.load!(change_id)])

    repo.query!(
      "UPDATE look_tokens SET value = $1, use = $2 WHERE name = $3 AND value = $4",
      [token.value, token.use, @name, @old]
    )

    repo.query!("SELECT set_config('ontic.change_id', '', true)")
  end
end
