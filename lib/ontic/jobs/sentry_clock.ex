defmodule Ontic.Jobs.SentryClock do
  @moduledoc """
  Wakes a watch of a Sentry project at its next time (ontic.sentry.clock). Each link has one job
  that waits, and none while nothing is due. What it does then is `Ontic.Sentry.Clock`.
  """
  use Oban.Worker,
    queue: :orchestration,
    max_attempts: 5,
    unique: [
      period: :infinity,
      keys: [:link_id],
      states: [:available, :scheduled, :retryable]
    ]

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Instances, Repo, Sentry}
  alias Ontic.Sentry.{Clock, Link}

  # A rule that leaves its time in the past must not turn into a loop.
  @pause 60

  @doc "Puts the job of `link` at its next time, but not before `earliest`."
  @spec set!(Link.t(), DateTime.t() | nil) :: :ok
  def set!(link, earliest \\ nil) do
    if at = Clock.next(link) do
      at = if earliest, do: Enum.max([at, earliest], DateTime), else: at

      %{link_id: link.id, home_gen: link.home_gen}
      |> new(scheduled_at: at, replace: [scheduled: [:scheduled_at, :args]])
      |> Oban.insert!()
    end

    :ok
  end

  @doc "Wakes the watch of `link` at once, also when nothing is due."
  @spec now!(Link.t()) :: :ok
  def now!(link) do
    %{link_id: link.id, home_gen: link.home_gen}
    |> new(scheduled_at: DateTime.utc_now(), replace: [scheduled: [:scheduled_at, :args]])
    |> Oban.insert!()

    :ok
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"link_id" => id, "home_gen" => home_gen}}) do
    now = DateTime.utc_now()

    with :ok <- Clock.run(id, home_gen, now) do
      Sentry.write(id, home_gen, &set!(&1, DateTime.add(now, @pause)))
      :ok
    end
  end

  @doc "Makes the job of each watch here that lost it. A watch that has one keeps it."
  @spec reconcile() :: :ok
  def reconcile do
    here = Instances.name()

    links =
      from l in Link, where: l.home_machine == ^here and l.status in [:shadow, :active]

    for link <- Repo.all(links), do: Sentry.write(link.id, link.home_gen, &set!/1)
    :ok
  end
end
