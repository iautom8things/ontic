defmodule Ontic.Jobs.ReliabilitySweep do
  @moduledoc """
  Periodic self-healing reconciler for Ontic's watch, schedule, PR watcher,
  snooze, house, PM handoff, agent promise, local hold delivery, peer outbox,
  remote worker watch, multi-stage flows, and cross-machine truth sync chains.
  Runs every 2 minutes via Oban Cron (and self-schedules as a fallback) so a
  discarded Oban job or transient lock contention can never silently strand an
  active watcher, flow run, or cross-machine chain until reboot.
  """
  use Oban.Worker,
    queue: :watches,
    max_attempts: 1,
    unique: [
      period: :infinity,
      states: [:available, :scheduled, :retryable]
    ]

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ontic.{Flows, House, PrWatcher, Repo, Watches}
  alias Ontic.Fleet.{RemoteNotify, Store}

  alias Ontic.Jobs.{
    DecisionAnswer,
    HoldDeliveryReconcile,
    PeerOutboxDrain,
    PmHandoffSweep,
    PromiseWake,
    PrWatchPoll,
    SnoozeWake
  }

  alias Ontic.Ontology.{TruthRevision, TruthSnapshot}
  alias Ontic.Projects.Project
  alias Ontic.PrWatcher.Watch, as: PrWatch
  alias Ontic.Runtime.Asks
  alias Ontic.Schedules.Reconcile, as: SchedulesReconcile
  alias Ontic.Watches.Reconcile, as: WatchesReconcile

  @incomplete ~w(available scheduled executing retryable)
  @every 120

  @doc "Enqueues the next periodic reliability sweep in `seconds` (default 120s)."
  @spec schedule(non_neg_integer()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def schedule(seconds \\ @every), do: Oban.insert(new(%{}, schedule_in: seconds))

  @impl Oban.Worker
  def perform(_job) do
    if Watches.ready?() do
      _ = schedule(@every)
      _ = run(DateTime.utc_now())
      :ok
    else
      {:snooze, 5}
    end
  end

  @doc """
  Checks and heals every self-scheduling and orchestration chain at `now`:
    * active watches missing a live `WatchTick` (clearing stranded `reserved: true`);
    * the `WatchReaper` chain if missing;
    * enabled routines missing a live `ScheduleTick` or with unfinished runs;
    * command runs nobody follows, their unsent messages and routines without a tick,
      which report nothing here (`Ontic.CommandRoutines.Reconcile.sweep/1`);
    * GitHub accounts with active PR watches missing a live `PrWatchPoll`;
    * non-archived snoozed threads missing a live `SnoozeWake`;
    * answers to decisions that are past their time (`DecisionAnswer`);
    * stale interrupted `House.Run` placeholder rows;
    * superseded ship `:decision_ask` holds whose target SHA is already live;
    * active PM handoff commitments missing a `PmHandoffSweep` job;
    * open/blocked `agent_promises` with `due_at` and nil `reminded_at` missing a `PromiseWake` job;
    * unreceipted approved local `Holds.Delivery` intents missing a `HoldDeliveryReconcile` job;
    * expired or stranded `Fleet.Outbox` messages missing a `PeerOutboxDrain` job;
    * stale `Fleet.RemoteNotify` watches;
    * stuck or interrupted `Ontic.Flows` runs missing a `FlowAdvance` job or with finished sessions;
    * queued workers that no freed place started, which report nothing here;
    * idle workers whose starter has not heard of their last turn, the same;
    * threads whose move to another machine was lost on the way, the same;
    * eval runs of linked machines that nobody fetched in time, the same;
    * periodic `TruthSnapshot` peer sync for configured grants.
  """
  @spec run(DateTime.t()) :: %{
          watches: map(),
          schedules: map(),
          pr_accounts: [String.t()],
          pr_merged: [String.t()],
          snoozes: [String.t()],
          house: map(),
          ship_holds: [String.t()],
          pm_handoffs: boolean(),
          promises: [String.t()],
          hold_deliveries: boolean(),
          peer_outbox: %{expired: non_neg_integer(), scheduled: [String.t()]},
          remote_watches: [String.t()],
          flows: %{harvested: [String.t()], enqueued: [String.t()]},
          truth_sync: [String.t()]
        }
  def run(now \\ DateTime.utc_now()) do
    watches = WatchesReconcile.sweep(now)
    schedules = SchedulesReconcile.sweep(now)
    Ontic.CommandRoutines.Reconcile.sweep(now)
    pr_accounts = sweep_pr_watches(now)
    pr_merged = PrWatcher.reconcile_pending_merges(now)
    snoozes = SnoozeWake.reconcile_boot(now: now).inserted
    DecisionAnswer.reconcile_boot(now: now)
    house = House.reconcile_interrupted(now: now, stale_seconds: 300)
    _ = Ontic.Cards.Asks.reconcile_interrupted(DateTime.add(now, -300, :second))
    ship_holds = Enum.map(Asks.withdraw_superseded_ship_holds(), & &1.ref)
    pm_handoffs = PmHandoffSweep.reconcile_if_pending(now)
    promises = PromiseWake.reconcile(now)
    hold_deliveries = HoldDeliveryReconcile.reconcile_if_pending()
    peer_outbox = PeerOutboxDrain.reconcile(now)
    remote_watches = RemoteNotify.reconcile_stale(now, peer_lookup: &Store.get/1)
    flows = Flows.reconcile_stuck(now: now)
    if Ontic.Runtime.Recovery.ready?(), do: Ontic.Workers.promote_async()
    Ontic.Workers.notify_waiting()
    Ontic.Threads.Away.settle(now)
    Ontic.Evals.Guests.sweep(now)
    truth_sync = sweep_truth_snapshots()

    report = %{
      watches: watches,
      schedules: schedules,
      pr_accounts: pr_accounts,
      pr_merged: pr_merged,
      snoozes: snoozes,
      house: house,
      ship_holds: ship_holds,
      pm_handoffs: pm_handoffs,
      promises: promises,
      hold_deliveries: hold_deliveries,
      peer_outbox: peer_outbox,
      remote_watches: remote_watches,
      flows: flows,
      truth_sync: truth_sync
    }

    if repaired?(report) do
      Logger.warning("ReliabilitySweep healed stranded background work: #{inspect(report)}")
    end

    report
  end

  defp sweep_pr_watches(now) do
    accounts =
      Repo.all(from w in PrWatch, where: w.status == :active, distinct: true, select: w.domain)
      |> Enum.map(&PrWatcher.account/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    Enum.reduce(accounts, [], fn account, acc ->
      has_job? =
        Repo.exists?(
          from j in Oban.Job,
            where:
              j.worker == ^inspect(PrWatchPoll) and j.state in @incomplete and
                fragment("?->>'account' = ?", j.args, ^account)
        )

      if has_job? do
        acc
      else
        case PrWatcher.schedule_confirmed(account, now) do
          {:ok, _job} -> [account | acc]
          {:error, _} -> acc
        end
      end
    end)
    |> Enum.reverse()
  end

  defp sweep_truth_snapshots do
    case TruthRevision.grants() do
      grants when is_map(grants) and map_size(grants) > 0 ->
        for {peer_name, projects} <- grants,
            is_map(projects),
            %{status: :online, allowed_domains: domains} <- [Store.get(peer_name)],
            {slug, %{"publisher" => hex, "domain" => domain}} <- projects,
            is_binary(hex),
            {:ok, public} when byte_size(public) == 32 <- [Base.decode16(hex, case: :mixed)],
            %Project{} = project <- [Repo.get_by(Project, slug: slug)],
            to_string(project.domain) == domain,
            project.domain in domains,
            sync_peer_truth(peer_name, project, public) == :ok do
          "#{peer_name}/#{slug}"
        end

      _ ->
        []
    end
  rescue
    error ->
      Logger.warning("ReliabilitySweep truth snapshot sync skipped: #{Exception.message(error)}")
      []
  end

  defp sync_peer_truth(peer_name, project, public) do
    case TruthSnapshot.request(peer_name, project, public) do
      {:ok, _ids} -> :ok
      _ -> :error
    end
  rescue
    _ -> :error
  catch
    :exit, _ -> :error
  end

  defp repaired?(%{
         watches: w,
         schedules: s,
         pr_accounts: pr,
         pr_merged: pr_merged,
         snoozes: sn,
         house: h,
         ship_holds: ship_holds,
         pm_handoffs: pm_handoffs,
         promises: promises,
         hold_deliveries: hold_deliveries,
         peer_outbox: outbox,
         remote_watches: remote_watches,
         flows: flows,
         truth_sync: truth_sync
       }) do
    w.expired > 0 or w.inserted != [] or w.released != [] or
      s.reclaimed != [] or s.caught_up != [] or s.missed != [] or s.scheduled != [] or
      pr != [] or pr_merged != [] or sn != [] or h.reconciled_runs > 0 or h.requeued_jobs != [] or
      ship_holds != [] or pm_handoffs or promises != [] or hold_deliveries or
      outbox.expired > 0 or outbox.scheduled != [] or remote_watches != [] or
      flows.harvested != [] or flows.enqueued != [] or truth_sync != []
  end
end
