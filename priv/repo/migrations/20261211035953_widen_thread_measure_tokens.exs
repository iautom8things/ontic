defmodule Ontic.Repo.Migrations.WidenThreadMeasureTokens do
  # The thread read narrow on a desk: a 768 px lane and a 31em measure
  # (about 70 characters) left wide margins at 1440 px, so the seed's
  # layout-column moved to 960px and measure to 44em, about 99 characters
  # at fs-prose. This moves each row where the store still
  # holds the old seed's value, with its use line, as one ledgered change by
  # {:system, :look_seed}; change_rows keep the old rows. A value anyone
  # changed stays. A store made later already holds the new seed, and this
  # writes nothing. No look version is written: the seed changed, not the
  # look, so Restore to v1 still yields the seed.
  use Ecto.Migration

  alias Ontic.Look.Seed

  @old_seed %{"layout-column" => "768px", "measure" => "31em"}

  def up, do: widen(repo())

  @doc false
  # The move itself, on `repo`, so test/ontic/look/measure_migration_test.exs
  # runs it inside the SQL sandbox.
  def widen(repo) do
    stale =
      for {name, old} <- @old_seed,
          %{num_rows: 1} <-
            [repo.query!("SELECT 1 FROM look_tokens WHERE name = $1 AND value = $2", [name, old])],
          do: {name, old}

    if stale != [] do
      ledgered(repo, fn ->
        for {name, old} <- stale do
          token = Seed.get(name)

          repo.query!(
            "UPDATE look_tokens SET value = $1, use = $2 WHERE name = $3 AND value = $4",
            [token.value, token.use, name, old]
          )
        end
      end)
    end

    :ok
  end

  # The new values stay on rollback. An older release reads them fine, and
  # look_tokens keeps no copy of the old seed to put back.
  def down, do: :ok

  # Plain updates, as the look migration writes v1, so a column a later
  # migration adds never breaks this one.
  defp ledgered(repo, fun) do
    change_id = Ecto.UUID.bingenerate(version: 7)

    repo.insert_all("changes", [
      %{
        id: change_id,
        actor_kind: "system",
        actor_id: "look_seed",
        reason: "a wider thread column and prose measure, from the seed",
        at: NaiveDateTime.utc_now()
      }
    ])

    repo.query!("SELECT set_config('ontic.change_id', $1, true)", [Ecto.UUID.load!(change_id)])
    fun.()
    repo.query!("SELECT set_config('ontic.change_id', '', true)")
  end
end
