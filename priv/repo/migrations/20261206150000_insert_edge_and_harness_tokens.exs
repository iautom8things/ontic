defmodule Ontic.Repo.Migrations.InsertEdgeAndHarnessTokens do
  # edge and the four harness colors joined the seed after the
  # look store was made, so a store the look migration filled before then
  # lacks them. This inserts each one the store lacks, with the seed's
  # values, as one ledgered change by {:system, :look_seed}. A store made
  # later already holds them, and this inserts nothing. No look version is
  # written: the tokens are new, not changed, so Undo and Restore have
  # nothing to walk back.
  use Ecto.Migration

  alias Ontic.Look.Seed

  @names ~w(edge harness-claude harness-codex harness-antigravity harness-grok)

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
        reason: "edge and the harness colors, from the seed",
        at: NaiveDateTime.utc_now()
      }
    ])

    repo().query!("SELECT set_config('ontic.change_id', $1, true)", [Ecto.UUID.load!(change_id)])
    fun.()
    repo().query!("SELECT set_config('ontic.change_id', '', true)")
  end
end
