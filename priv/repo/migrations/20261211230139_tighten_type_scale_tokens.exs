defmodule Ontic.Repo.Migrations.TightenTypeScaleTokens do
  # The type scale held five sizes inside 5 px (12, 13.5, 15, 16 and 17), so
  # rows, buttons and titles all read alike. The seed's
  # fs-meta moved to 14px and fs-lead to 20px, and fs-body took the row
  # titles fs-body-sm drew at 15px. This moves each row where the store
  # still holds the old seed's value, with its use line, as one ledgered
  # change by {:system, :look_seed}; change_rows keep the old rows. A value
  # anyone changed stays. look_tokens refuses a delete, so fs-body-sm keeps
  # its row and Ontic.Look leaves it out. A store made later already holds
  # the new seed, and this writes nothing. No look version is written: the
  # seed changed, not the look, so Restore to v1 still yields the seed.
  use Ecto.Migration

  alias Ontic.Look.Seed

  # fs-body keeps its value; only its use line says more.
  @old_seed %{"fs-meta" => "13.5px", "fs-body" => "16px", "fs-lead" => "19px"}

  def up, do: tighten(repo())

  @doc false
  # The move itself, on `repo`, so test/ontic/look/scale_test.exs runs it
  # inside the SQL sandbox.
  def tighten(repo) do
    stale =
      for {name, old} <- @old_seed,
          token = Seed.get(name),
          %{num_rows: 1} <- [
            repo.query!(
              "SELECT 1 FROM look_tokens WHERE name = $1 AND value = $2 AND (value, use) <> ($3, $4)",
              [name, old, token.value, token.use]
            )
          ],
          do: token

    if stale != [] do
      ledgered(repo, fn ->
        for token <- stale do
          repo.query!("UPDATE look_tokens SET value = $1, use = $2 WHERE name = $3", [
            token.value,
            token.use,
            token.name
          ])
        end
      end)
    end

    :ok
  end

  # The new values stay on rollback. An older release reads them fine, and
  # its fs-body-sm row is still there.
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
        reason: "a tighter type scale, from the seed",
        at: NaiveDateTime.utc_now()
      }
    ])

    repo.query!("SELECT set_config('ontic.change_id', $1, true)", [Ecto.UUID.load!(change_id)])
    fun.()
    repo.query!("SELECT set_config('ontic.change_id', '', true)")
  end
end
