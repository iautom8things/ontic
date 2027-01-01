defmodule Ontic.Repo.Migrations.InsertTerminalTokens do
  # The six colors a program prints in a terminal joined the seed after the look store was
  # made. This inserts each one the store lacks, with the seed's value, as one ledgered change by {:system, :look_seed}. A store made later
  # already holds them. No look version is written: the tokens are new, not changed.
  use Ecto.Migration

  import Ecto.Query, only: [from: 2]

  alias Ontic.Look.Seed

  @names ~w(term-red term-green term-yellow term-blue term-magenta term-cyan)

  def up do
    have = repo().all(from(t in "look_tokens", where: t.name in @names, select: t.name))

    case Enum.filter(Seed.tokens(), &(&1.name in @names and &1.name not in have)) do
      [] -> :ok
      tokens -> insert(tokens)
    end
  end

  # The rows stay on rollback. look_tokens refuses a delete, and an older release reads an
  # extra token fine.
  def down, do: :ok

  defp insert(tokens) do
    change_id = Ecto.UUID.generate(version: 7)

    repo().insert_all("changes", [
      %{
        id: Ecto.UUID.dump!(change_id),
        actor_kind: "system",
        actor_id: "look_seed",
        reason: "the colors of a terminal, from the seed",
        at: NaiveDateTime.utc_now()
      }
    ])

    repo().query!("SELECT set_config('ontic.change_id', $1, true)", [change_id])

    repo().insert_all(
      "look_tokens",
      for token <- tokens do
        token
        |> Map.take([:name, :group, :sub, :use, :light, :dark, :value, :min, :max])
        |> Map.put(:type, Atom.to_string(token.type))
      end
    )

    repo().query!("SELECT set_config('ontic.change_id', '', true)")
  end
end
