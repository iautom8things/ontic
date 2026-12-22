defmodule Ontic.Repo.Migrations.InsertChartSeriesTokens do
  use Ecto.Migration

  alias Ontic.Look.Seed

  @names ~w(chart-series-1 chart-series-2 chart-series-3 chart-series-4)

  def up do
    %{rows: rows} = repo().query!("SELECT name FROM look_tokens WHERE name = ANY($1)", [@names])
    missing = @names -- List.flatten(rows)

    if missing != [] do
      ledgered(fn ->
        repo().insert_all(
          "look_tokens",
          for name <- missing do
            name
            |> Seed.get()
            |> Map.take([:name, :group, :sub, :use, :light, :dark, :value, :min, :max])
            |> Map.put(:type, "color")
          end
        )
      end)
    end
  end

  # look_tokens is append-only. Earlier releases can read the extra tokens.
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
        reason: "Chart series colors from the starting look",
        at: NaiveDateTime.utc_now()
      }
    ])

    repo().query!("SELECT set_config('ontic.change_id', $1, true)", [Ecto.UUID.load!(change_id)])
    fun.()
    repo().query!("SELECT set_config('ontic.change_id', '', true)")
  end
end
