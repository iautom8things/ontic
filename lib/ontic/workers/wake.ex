defmodule Ontic.Workers.Wake do
  @moduledoc "Bound attempts to wake a stranded inbox or forward a worker deploy across restarts."
  use Ontic, :schema
  import Ecto.Query
  alias Ontic.Repo

  schema "pm_wakes" do
    field :key, :string
    field :attempts, :integer
    field :retry_at, :utc_datetime_usec
    timestamps()
  end

  @spec take?(String.t()) :: boolean()
  def take?(key) do
    now = DateTime.utc_now()
    later = DateTime.add(now, 60)

    retry =
      from w in __MODULE__,
        where: w.attempts < 3 and w.retry_at <= ^now,
        update: [inc: [attempts: 1], set: [retry_at: ^later, updated_at: ^now]]

    {count, _} =
      Repo.insert_all(
        __MODULE__,
        [
          %{
            id: Ecto.UUID.generate(version: 7),
            key: key,
            attempts: 1,
            retry_at: later,
            inserted_at: now,
            updated_at: now
          }
        ],
        on_conflict: retry,
        conflict_target: :key
      )

    count == 1
  end
end
