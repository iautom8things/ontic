defmodule Ontic.Repo.Migrations.SoftenLightBubbleTokens do
  # Your own messages read as solid black slabs by day while the night look
  # gave them a soft warm grey, so the seed's light bubble moved from
  # #141416 to #ECEAE6 and its text from #FFFFFF to #141416.
  # This moves each one where the store still holds the old seed's day
  # value, as one ledgered change by {:system, :look_seed}; change_rows keep
  # the old rows. A value anyone changed stays, and so does the night value.
  # A store made later already holds the new seed, and this writes nothing.
  # No look version is written: the seed changed, not the look, so Restore
  # to v1 still yields the seed.
  use Ecto.Migration

  alias Ontic.Look.Seed

  @old_seed %{"bubble" => "#141416", "on-bubble" => "#FFFFFF"}

  def up, do: soften(repo())

  @doc false
  # The move itself, on `repo`, so test/ontic/look/bubble_migration_test.exs
  # runs it inside the SQL sandbox.
  def soften(repo) do
    stale =
      for {name, old} <- @old_seed,
          %{num_rows: 1} <-
            [repo.query!("SELECT 1 FROM look_tokens WHERE name = $1 AND light = $2", [name, old])],
          do: {name, old}

    if stale != [] do
      ledgered(repo, fn ->
        for {name, old} <- stale do
          repo.query!("UPDATE look_tokens SET light = $1 WHERE name = $2 AND light = $3", [
            Seed.get(name).light,
            name,
            old
          ])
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
        reason: "your messages' softer day color, from the seed",
        at: NaiveDateTime.utc_now()
      }
    ])

    repo.query!("SELECT set_config('ontic.change_id', $1, true)", [Ecto.UUID.load!(change_id)])
    fun.()
    repo.query!("SELECT set_config('ontic.change_id', '', true)")
  end
end
