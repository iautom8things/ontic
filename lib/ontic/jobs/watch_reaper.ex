defmodule Ontic.Jobs.WatchReaper do
  @moduledoc "A paused watch is its own Keep or Stop card on Schedules."
  use Oban.Worker,
    queue: :default,
    unique: [period: :infinity, states: [:available, :scheduled, :retryable]]

  import Ecto.Query
  alias Ontic.{Repo, Watches}
  alias Ontic.Sessions.Session
  alias Ontic.Watches.{Governance, Watch}

  def schedule(now) do
    Oban.insert!(new(%{}, scheduled_at: Governance.midnight(now)))
  end

  @impl Oban.Worker
  def perform(_) do
    now = DateTime.utc_now()
    schedule(now)
    reap(now)
    :ok
  end

  def reap(now) do
    cutoff = DateTime.add(now, -7, :day)

    recent =
      from s in Session,
        where:
          s.last_visit_at > ^cutoff and
            fragment("?::text", s.thread_id) == parent_as(:watch).target_id

    stale =
      from w in Watch,
        as: :watch,
        where:
          w.status == :active and w.kind == :interval and w.target_type == :thread and
            not w.reserved and w.quiet_since <= ^cutoff and
            (is_nil(w.expires_at) or w.expires_at > ^now) and not exists(recent),
        select: w

    {:ok, paused} =
      Repo.transaction(fn ->
        {_, rows} = Repo.update_all(stale, set: [status: :paused, updated_at: now])
        if rows != [], do: Watches.cancel_jobs(Enum.map(rows, & &1.id))
        rows
      end)

    for w <- paused, do: Watches.broadcast({:thread, w.target_id})
    length(paused)
  end

  def keep(id, now \\ DateTime.utc_now()) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         {:ok, w} <-
           Repo.transaction(fn ->
             w =
               Repo.one(
                 from w in Watch, where: w.id == ^uuid and w.status == :paused, lock: "FOR UPDATE"
               )

             if is_nil(w), do: Repo.rollback(:not_paused)

             if w.expires_at && not DateTime.after?(w.expires_at, now) do
               Watches.finish!(w, :expired, :expired, now)
             else
               resume(w, now)
             end
           end) do
      Watches.broadcast({w.target_type, w.target_id})
      :ok
    end
  end

  defp resume(w, now) do
    at = DateTime.add(now, w.interval_seconds)

    w =
      w
      |> Ecto.Changeset.change(
        status: :active,
        held: nil,
        quiet_streak: 0,
        quiet_since: nil,
        next_run_at: at
      )
      |> Repo.update!()

    {:ok, _} = Watches.schedule(w, at)
    w
  end
end
