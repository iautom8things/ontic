defmodule Ontic.Repo.Migrations.InsertTextMinToken do
  # layout-text-min, the least text width a thread keeps beside the workbench, joined the seed
  # after the look store was made. This inserts it where the store lacks it, with the seed's
  # value, as one ledgered change by {:system, :look_seed}. A store made later already holds
  # it. No look version is written: the token is new, not changed.
  use Ecto.Migration

  import Ecto.Query, only: [from: 2]

  alias Ontic.Look.Seed

  @names ~w(layout-text-min)

  def up do
    have = repo().all(from(t in "look_tokens", where: t.name in @names, select: t.name))

    case Enum.filter(Seed.tokens(), &(&1.name in @names and &1.name not in have)) do
      [] -> :ok
      tokens -> insert(tokens)
    end
  end

  # The row stays on rollback. look_tokens refuses a delete, and an older release reads an
  # extra token fine.
  def down, do: :ok

  defp insert(tokens) do
    change_id = Ecto.UUID.generate(version: 7)

    repo().insert_all("changes", [
      %{
        id: Ecto.UUID.dump!(change_id),
        actor_kind: "system",
        actor_id: "look_seed",
        reason: "the least text width beside the workbench, from the seed",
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
