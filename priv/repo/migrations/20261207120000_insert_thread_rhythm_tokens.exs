defmodule Ontic.Repo.Migrations.InsertThreadRhythmTokens do
  # The thread's prose tokens joined the seed after
  # the look store was made: fs-prose, the prose and code block line heights,
  # the gap-* rhythm and ref-fill. This inserts each one a store lacks, with
  # the seed's values, and moves measure (66ch to 31em) and fs-code (.85em
  # to .88em) to the seed's values where the store still holds the old
  # seed's, as one ledgered change by {:system, :look_seed}; change_rows keep
  # their old rows. A value anyone changed stays. A store made later already
  # holds the new seed, and this writes nothing. No look version is written:
  # the seed changed, not the look, so Restore to v1 still yields the seed.
  use Ecto.Migration

  alias Ontic.Look.Seed

  @names ~w(ref-fill fs-prose fs-code-block lh-prose lh-prose-phone lh-code-block
            gap-item gap-para gap-para-phone gap-head gap-head-after gap-block
            gap-block-phone gap-turn gap-turn-phone)

  @old_seed %{"measure" => "66ch", "fs-code" => ".85em"}

  def up do
    %{rows: rows} = repo().query!("SELECT name FROM look_tokens WHERE name = ANY($1)", [@names])
    have = List.flatten(rows)
    missing = Enum.filter(Seed.tokens(), &(&1.name in @names and &1.name not in have))

    stale =
      for {name, old} <- @old_seed,
          %{num_rows: 1} <-
            [
              repo().query!("SELECT 1 FROM look_tokens WHERE name = $1 AND value = $2", [
                name,
                old
              ])
            ],
          do: {name, old}

    if missing != [] or stale != [] do
      ledgered(fn ->
        if missing != [] do
          repo().insert_all(
            "look_tokens",
            for token <- missing do
              token
              |> Map.take([:name, :group, :sub, :use, :light, :dark, :value, :min, :max])
              |> Map.put(:type, Atom.to_string(token.type))
            end
          )
        end

        for {name, old} <- stale do
          token = Seed.get(name)

          repo().query!(
            "UPDATE look_tokens SET value = $1, min = $2, max = $3 WHERE name = $4 AND value = $5",
            [token.value, token.min, token.max, name, old]
          )
        end
      end)
    end
  end

  # The rows stay on rollback. look_tokens is append-only (its trigger
  # refuses every DELETE), an older release reads extra tokens fine, and it
  # renders 31em and .88em.
  def down, do: :ok

  # Plain inserts and updates, as the look migration writes v1, so a column
  # a later migration adds never breaks this one.
  defp ledgered(fun) do
    change_id = Ecto.UUID.bingenerate(version: 7)

    repo().insert_all("changes", [
      %{
        id: change_id,
        actor_kind: "system",
        actor_id: "look_seed",
        reason: "the thread's prose tokens, from the seed",
        at: NaiveDateTime.utc_now()
      }
    ])

    repo().query!("SELECT set_config('ontic.change_id', $1, true)", [Ecto.UUID.load!(change_id)])
    fun.()
    repo().query!("SELECT set_config('ontic.change_id', '', true)")
  end
end
