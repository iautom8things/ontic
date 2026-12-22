defmodule Ontic.Repo.Migrations.InsertSafeTurnTokens do
  # safe-turn and safe-on-turn joined the seed after the look
  # store was made: the locked fill and text of an irreversible call, so no
  # look can hide Allow once or Approve. A store made before then lacks
  # them. This inserts each one the store lacks, with the seed's values, as
  # one ledgered change by {:system, :look_seed}; a store made later
  # already holds them, and this inserts nothing. No look version is
  # written: the tokens are new, not changed, so Undo and Restore have
  # nothing to walk back. The rendered CSS reads them from the seed either
  # way (Ontic.Look.CSS.safe_block/0).
  use Ecto.Migration

  alias Ontic.Look.Seed

  @names ~w(safe-turn safe-on-turn)

  def up do
    %{rows: rows} =
      repo().query!("SELECT name FROM look_tokens WHERE name = ANY($1)", [@names])

    have = List.flatten(rows)

    case Enum.filter(Seed.tokens(), &(&1.name in @names and &1.name not in have)) do
      [] ->
        :ok

      tokens ->
        ledgered(fn ->
          repo().insert_all(
            "look_tokens",
            for token <- tokens do
              token
              |> Map.take([:name, :group, :sub, :use, :light, :dark, :value, :min, :max])
              |> Map.put(:type, Atom.to_string(token.type))
            end
          )
        end)
    end
  end

  # The rows stay on rollback. look_tokens is append-only (its trigger
  # refuses every DELETE), and an older release reads extra tokens fine.
  def down, do: :ok

  # Plain inserts, as the look migration writes v1, so a column a later
  # migration adds never breaks this one.
  defp ledgered(fun) do
    change_id = Ecto.UUID.bingenerate(version: 7)

    repo().insert_all("changes", [
      %{
        id: change_id,
        actor_kind: "system",
        actor_id: "look_seed",
        reason: "safe-turn and safe-on-turn, from the seed",
        at: NaiveDateTime.utc_now()
      }
    ])

    repo().query!("SELECT set_config('ontic.change_id', $1, true)", [Ecto.UUID.load!(change_id)])
    fun.()
    repo().query!("SELECT set_config('ontic.change_id', '', true)")
  end
end
