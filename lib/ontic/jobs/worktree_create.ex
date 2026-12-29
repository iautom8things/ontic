defmodule Ontic.Jobs.WorktreeCreate do
  @moduledoc """
  Makes the new worktree a thread is bound to (ontic.worktrees.async_create),
  so no page waits on git or a build. `Ontic.Threads.create_in_worktree/3`
  inserts it with the pending thread, in one transaction. It runs
  `Ontic.Worktrees.ensure_detailed/3` with `new: true`, on the branch as it
  is when it exists, then marks the thread
  ready with the path and any problem the setup named, or failed with the
  setup's words, and broadcasts
  `{:thread_worktree, thread_id, state}` on `Ontic.Threads.worktree_topic/1`
  for the thread's project.

  One attempt only: a retry could find half a setup, and the failure says
  what to do. Unique on repo and branch while a job waits or runs, and its
  timeout outlasts `Ontic.Worktrees`' own 10 minute limit on the setup.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 2,
    unique: [keys: [:repo, :branch], states: :incomplete, period: :infinity]

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Repo, Threads, Worktrees}
  alias Ontic.Threads.Thread

  @incomplete ~w(available scheduled executing retryable)

  @impl Oban.Worker
  def timeout(_job), do: to_timeout(minute: 12)

  @doc """
  Reconciles worktree creation jobs interrupted by a restart at boot.
  Makes executing jobs from before this VM started available again (giving
  back their attempt), and fails any pending thread whose job is gone so
  nothing wedges in `worktree_state: :pending` for 90 minutes or forever.
  """
  @spec reconcile_boot(keyword()) :: %{requeued: [integer()], failed: [String.t()]}
  def reconcile_boot(opts \\ []) do
    before = Keyword.get_lazy(opts, :before, &vm_started_at/0)
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    worker = Oban.Worker.to_string(__MODULE__)

    {_n, requeued} =
      Repo.update_all(
        from(j in Oban.Job,
          where:
            j.worker == ^worker and j.state == "executing" and
              (is_nil(j.attempted_at) or j.attempted_at < ^before),
          select: j.id
        ),
        set: [state: "available", scheduled_at: now],
        inc: [attempt: -1]
      )

    # Ensure attempt never drops below 0 if attempted_at was nil before start.
    Repo.update_all(
      from(j in Oban.Job, where: j.id in ^requeued and j.attempt < 0),
      set: [attempt: 0]
    )

    waiting =
      from j in Oban.Job,
        where:
          j.worker == ^worker and j.state in @incomplete and
            fragment("?->>'thread_id'", j.args) == type(parent_as(:thread).id, :string)

    orphaned =
      Repo.all(
        from t in Thread,
          as: :thread,
          where: t.worktree_state == :pending and not exists(waiting)
      )

    failed =
      Enum.map(orphaned, fn thread ->
        {:ok, _} =
          Threads.worktree_made(
            thread,
            {:error, "Ontic restarted before worktree setup finished. Try again."}
          )

        thread.id
      end)

    %{requeued: requeued, failed: failed}
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"thread_id" => id, "repo" => repo, "branch" => branch}} = job) do
    case Threads.get(id) do
      %{worktree_state: :pending} = thread ->
        try do
          result =
            case Worktrees.ensure_detailed(repo, branch, new: true) do
              {:ok, path, meta} -> {:ok, path, meta[:setup_log]}
              {:error, message, _meta} -> {:error, message}
            end

          {:ok, _thread} = made(thread, result, job.args["back"])
          :ok
        rescue
          error ->
            if job.attempt >= job.max_attempts do
              _ =
                made(
                  thread,
                  {:error,
                   "The worktree's setup stopped. " <>
                     Ontic.Reason.words(error, "A worktree's setup")},
                  job.args["back"]
                )
            end

            reraise error, __STACKTRACE__
        end

      _gone_or_settled ->
        :ok
    end
  end

  # A thread that was moved here goes back to where it was.
  defp made(thread, {:error, text}, %{} = back), do: Threads.Place.back(thread, back, text)
  defp made(thread, result, _back), do: Threads.worktree_made(thread, result)

  defp vm_started_at do
    age =
      System.monotonic_time(:microsecond) -
        :erlang.convert_time_unit(:erlang.system_info(:start_time), :native, :microsecond)

    DateTime.add(DateTime.utc_now(), -age, :microsecond)
  end
end
