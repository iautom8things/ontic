defmodule Ontic.Ontology.Sync.Refused do
  @moduledoc """
  A fact this machine did not take from a linked one, and why. `mark` is the one the fact
  has there, and `here` the one this machine has of it, if any. For a day, or until one of
  the two changes, `Ontic.Ontology.Sync.ids/3` answers that machine with its own mark, so
  that neither side sends the fact again. No other machine hears of it.
  """
  use Ecto.Schema

  import Ecto.Query

  alias Ontic.Repo

  @keep_s 24 * 60 * 60

  @primary_key false
  schema "fact_sync_refused" do
    field :fact_id, Ecto.UUID, primary_key: true
    field :machine, :string, primary_key: true
    field :project_id, Ecto.UUID
    field :mark, :string
    field :here, :string
    field :reason, :string
    field :at, :utc_datetime_usec
  end

  @doc "What still counts of the refusals towards `machine`: `{fact_id, mark, here}`."
  @spec towards(String.t(), String.t()) :: [{String.t(), String.t(), String.t() | nil}]
  def towards(project_id, machine) do
    Repo.all(
      from r in __MODULE__,
        where: r.project_id == ^project_id and r.machine == ^machine and r.at > ^day_ago(),
        select: {r.fact_id, r.mark, r.here}
    )
  end

  @doc "How many facts of `machine` this one refused, by reason."
  @spec counts(String.t(), String.t()) :: %{String.t() => pos_integer()}
  def counts(project_id, machine) do
    from(r in __MODULE__,
      where: r.project_id == ^project_id and r.machine == ^machine and r.at > ^day_ago(),
      group_by: r.reason,
      select: {r.reason, count(r.fact_id)}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc "Keeps the refusals of one call. Each has `fact_id`, `mark`, `here` and `reason`."
  @spec remember(String.t(), String.t(), [map()]) :: :ok
  def remember(_project_id, _machine, []), do: :ok

  def remember(project_id, machine, refusals) do
    Repo.delete_all(
      from r in __MODULE__, where: r.project_id == ^project_id and r.at <= ^day_ago()
    )

    shared = %{project_id: project_id, machine: machine, at: DateTime.utc_now()}
    entries = refusals |> Enum.uniq_by(& &1.fact_id) |> Enum.map(&Map.merge(&1, shared))

    Repo.insert_all(__MODULE__, entries,
      on_conflict: {:replace, [:project_id, :mark, :here, :reason, :at]},
      conflict_target: [:fact_id, :machine]
    )

    :ok
  end

  @doc "Deletes the refusals that count no more, also those of a project that syncs no longer."
  @spec forget_old(DateTime.t()) :: :ok
  def forget_old(now) do
    Repo.delete_all(from r in __MODULE__, where: r.at <= ^day_ago(now))
    :ok
  end

  defp day_ago(now \\ DateTime.utc_now()), do: DateTime.add(now, -@keep_s, :second)
end
