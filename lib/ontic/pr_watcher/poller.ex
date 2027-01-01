defmodule Ontic.PrWatcher.Poller do
  @moduledoc """
  One tick of one GitHub account's PR watches (ontic.workers.pr_watch):

    1. Watches that appear expired or whose target is gone (`Ontic.Watches.gone/1`)
       are locked `FOR UPDATE` and rechecked before stopping, so a concurrent
       renewal cannot lose. Neither asks GitHub.
    2. Live watches are deduplicated by `{repo_slug, pr_number}` before going to
       GitHub in one GraphQL request per batch of up to 50 unique PRs, with the
       account's token from `Ontic.PrWatcher.Token`. Each PR's answer fans out
       independently (with per-watch exception isolation), `rateLimit` updates
       `Ontic.PrWatcher.RateLimit`, and one account completion event
       `{:pr_watch_polled, account, now}` broadcasts on `PrWatcher.topic()`.
    3. Each watch update follows Ontic's durable reservation protocol:
       - Lock the active watch `FOR UPDATE`, recheck expiry/gone, reject stale
         snapshots (`now < last_succeeded_at`), and reconcile any prior
         `pending_delivery` (recovering accepted deliveries across session
         replacement or deferring while an active sender/stalled mailbox is
         still in flight).
       - Recompute transitions from the locked row and reserve `event_n`,
         `event_key`, `message_id`, and pending snapshot atomically in
         `pending_delivery` while keeping `events` unchanged until finalized.
       - Deliver outside the transaction through `Ontic.Watches.Deliver.to_target/5`
         with a `before_dispatch` callback that re-locks the watch, verifies
         status, expiry, target, reservation token, and current `wake_on`, and
         persists the recipient `{id, boot, pid}` before enqueueing.
       - Finalize only the matching reservation token, committing `details`,
         `details_hash`, `last_succeeded_at`, and `state_changed_at` cleanly.
         When `last_event_key` is unchanged, `details_hash` changes or error
         recovery still update and broadcast without waking agents or bumping
         `events`.
    4. A merged PR persists `status: :merged` and `merge_reconcile_pending: true`
       in the same transaction, then reconciles the worker track / worktree
       thread idempotently (`Ontic.PrWatcher.reconcile_merged/2`). A closed PR
       ends as closed.

  GitHub's PR-level `NOT_FOUND` pauses a watch; a 401, a PR-level `FORBIDDEN`,
  or an org SSO refusal errors it. A network failure, 5xx, rate limit, or
  field-level GraphQL error leaves every watch active for the next tick. Only
  the third such check in a row writes an error on the watch, so one that the
  next tick makes good shows nowhere. A login that gives no token says so at once.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ontic.{PrWatcher, Repo, Runtime, Watches, Workers}
  alias Ontic.Ops.Restarted
  alias Ontic.PrWatcher.{GitHub, News, RateLimit, Times, Token, Watch}
  alias Ontic.Runtime.Inbox.Row, as: InboxRow
  alias Ontic.Sessions.Session
  alias Ontic.Usage.WorkLinks
  alias Ontic.Watches.Deliver
  alias Ontic.Workers.Worker

  @batch 50
  @last_look 300
  # A minute lies between two checks.
  @failing_after 3

  @doc """
  Polls `account`'s active watches at `now`, and writes on them that `next` is their next
  check. Returns how many were checked and woken.
  """
  @spec run(String.t(), DateTime.t(), DateTime.t() | nil) ::
          %{checked: non_neg_integer(), woke: non_neg_integer()}
  def run(account, now, next \\ nil) do
    live = account |> active() |> Enum.flat_map(&keep_or_finish(&1, now))

    case live ++ take_last_looks(account, now) do
      [] ->
        %{checked: 0, woke: 0}

      watches ->
        case Token.fetch(account) do
          {:ok, token} ->
            grouped = Enum.group_by(watches, &{&1.repo_slug, &1.pr_number})
            unique_keys = grouped |> Map.keys() |> Enum.sort()

            {totals, rl_acc} =
              unique_keys
              |> Enum.chunk_every(@batch)
              |> Enum.reduce(
                {%{checked: 0, woke: 0}, nil},
                fn keys, {acc, rl} ->
                  {chunk_counts, chunk_rl} = batch_unique(keys, grouped, token, now, next)
                  merged = Map.merge(acc, chunk_counts, fn _k, a, b -> a + b end)
                  {merged, merge_rate_limit(rl, chunk_rl)}
                end
              )

            if rl_acc do
              RateLimit.put(account, %{
                remaining: rl_acc.remaining,
                limit: rl_acc.limit,
                cost: rl_acc.cost,
                reset_at: rl_acc.reset_at,
                updated_at: now,
                batched_prs: length(watches),
                unique_prs: length(unique_keys)
              })
            end

            Phoenix.PubSub.broadcast(
              Ontic.PubSub,
              PrWatcher.topic(),
              {:pr_watch_polled, account, now}
            )

            totals

          {:error, reason} ->
            Logger.warning("pr watcher has no token for #{account}: #{inspect(reason)}")
            words = "Ontic could not read a GitHub token for #{account}."

            if reason == :timeout,
              do: missed(watches, words, now, next),
              else: note(watches, words, now, next)

            %{checked: 0, woke: 0}
        end
    end
  end

  @doc "The active watches `account` reads."
  @spec active(String.t()) :: [Watch.t()]
  def active(account) do
    domains = Enum.filter([:work, :personal], &(PrWatcher.account(&1) == account))
    Repo.all(from w in Watch, where: w.status == :active and w.domain in ^domains)
  end

  @doc """
  The ended watches `account` reads once more: each on the own open PR of a worker that was
  stopped in the last five minutes, after the watch's last check. A worker can be stopped
  within the minute after its merge, before the next check sees it.
  """
  @spec last_looks(String.t(), DateTime.t()) :: [Watch.t()]
  def last_looks(account, now) do
    domains = Enum.filter([:work, :personal], &(PrWatcher.account(&1) == account))

    Repo.all(
      from w in Watch,
        join: k in Worker,
        on: k.ticket_ref == w.target_ref and k.pr_number == w.pr_number,
        where: w.status == :stopped and w.target_kind == :worker and w.domain in ^domains,
        where: not is_nil(k.stopped_at) and k.stage == :pr_open,
        where: w.state_changed_at > ^DateTime.add(now, -@last_look, :second),
        where: is_nil(w.last_checked_at) or w.last_checked_at < w.state_changed_at
    )
  end

  # Taken before the request, so there is one, whatever GitHub answers.
  defp take_last_looks(account, now) do
    looks = last_looks(account, now)
    ids = Enum.map(looks, & &1.id)

    if ids != [],
      do: Repo.update_all(from(w in Watch, where: w.id in ^ids), set: [last_checked_at: now])

    looks
  end

  # Locks and rechecks expiry / dead-target conditions so a concurrent renewal
  # cannot lose to a stale pre-lock read.
  defp keep_or_finish(watch, now) do
    hook(:before_keep, watch)

    maybe_expired? = DateTime.compare(watch.expires_at, now) != :gt
    maybe_gone? = target_gone(watch) != nil

    if not maybe_expired? and not maybe_gone? do
      [watch]
    else
      {:ok, outcome} =
        Repo.transaction(fn ->
          case lock_active(watch.id) do
            nil ->
              :inactive

            current ->
              cond do
                DateTime.compare(current.expires_at, now) != :gt ->
                  updated =
                    current
                    |> Ecto.Changeset.change(
                      status: :stopped,
                      next_check_at: nil,
                      pending_delivery: nil,
                      last_event_summary: "Stopped watching after 30 days.",
                      last_checked_at: now,
                      state_changed_at: now
                    )
                    |> Repo.update!()

                  {:ended, updated}

                target_gone(current) != nil ->
                  updated =
                    current
                    |> Ecto.Changeset.change(
                      status: :stopped,
                      next_check_at: nil,
                      pending_delivery: nil,
                      last_checked_at: now,
                      state_changed_at: now
                    )
                    |> Repo.update!()

                  {:ended, updated}

                true ->
                  {:keep, current}
              end
          end
        end)

      case outcome do
        {:keep, current} ->
          [current]

        {:ended, updated} ->
          PrWatcher.broadcast(PrWatcher.target(updated))
          []

        :inactive ->
          []
      end
    end
  end

  defp batch_unique(keys, grouped, token, now, next) do
    prs = Enum.map(keys, fn {slug, number} = key -> {key, slug, number} end)
    chunk_watches = Enum.flat_map(keys, &Map.fetch!(grouped, &1))
    ids = Enum.map(chunk_watches, & &1.id)

    Repo.update_all(from(w in Watch, where: w.id in ^ids and w.status == :active),
      inc: [checks_count: 1],
      set: next_check(next)
    )

    case GitHub.fetch_with_meta(prs, token) do
      {:ok, results, rate_limit} ->
        counts =
          Enum.reduce(keys, %{checked: 0, woke: 0}, fn key, acc ->
            pr_result = Map.fetch!(results, key)

            Enum.reduce(Map.fetch!(grouped, key), acc, fn watch, inner_acc ->
              {checked, woke} = safe_apply_result(watch, pr_result, now)
              %{inner_acc | checked: inner_acc.checked + checked, woke: inner_acc.woke + woke}
            end)
          end)

        {counts, rate_limit}

      {:error, :sso} ->
        {refuse(
           chunk_watches,
           PrWatcher.account_refusal(:sso),
           now
         ), nil}

      {:error, :unauthorized} ->
        {refuse(chunk_watches, PrWatcher.account_refusal(:unauthorized), now), nil}

      {:error, {:transient, reason}} ->
        Logger.warning("pr watcher request failed: #{inspect(reason)}")
        missed(chunk_watches, "GitHub did not answer. Ontic tries again on the next check.", now)
        {%{checked: 0, woke: 0}, nil}
    end
  end

  defp safe_apply_result(watch, pr_result, now) do
    woke = apply_result(watch, pr_result, now)
    answered(watch)
    {1, woke}
  rescue
    e ->
      if Atom.to_string(e.__struct__) in [
           "Elixir.ExUnit.AssertionError",
           "Elixir.Req.Test.OwnershipError"
         ] do
        reraise e, __STACKTRACE__
      end

      Logger.warning(
        "pr watch #{watch.id} (#{watch.repo_slug}##{watch.pr_number}) apply failed: #{Exception.message(e)}"
      )

      missed([watch], "PR watch check failed. Ontic tries again on the next check.", now)
      {0, 0}
  end

  defp merge_rate_limit(nil, rl), do: rl
  defp merge_rate_limit(rl, nil), do: rl

  defp merge_rate_limit(prev, next) do
    %{
      limit: next.limit,
      remaining: next.remaining,
      cost: prev.cost + next.cost,
      reset_at: next.reset_at || prev.reset_at
    }
  end

  defp refuse(watches, error, now) do
    Enum.each(watches, &finish_if_active(&1, %{status: :errored, error: error}, now))
    %{checked: length(watches), woke: 0}
  end

  defp next_check(nil), do: []
  defp next_check(at), do: [next_check_at: at]

  # Ontic tries such a check again by itself, so only several in a row are an error.
  defp missed(watches, error, now, next \\ nil) do
    ids = Enum.map(watches, & &1.id)
    active = from w in Watch, where: w.id in ^ids and w.status == :active

    Repo.update_all(active,
      inc: [failed_checks: 1],
      set: [last_checked_at: now] ++ next_check(next)
    )

    failing = Repo.all(from w in active, where: w.failed_checks >= @failing_after)
    # After a restart Home says that Ontic catches up, and the network may still be on its way.
    if failing != [] and Restarted.at() == nil, do: note(failing, error, now)
  end

  defp answered(%Watch{failed_checks: 0}), do: :ok

  defp answered(%Watch{id: id}),
    do: Repo.update_all(from(w in Watch, where: w.id == ^id), set: [failed_checks: 0])

  defp note(watches, error, now, next \\ nil) do
    ids = Enum.map(watches, & &1.id)

    Repo.update_all(from(w in Watch, where: w.id in ^ids and w.status == :active),
      set: [error: error, last_checked_at: now, updated_at: now] ++ next_check(next)
    )

    watches
    |> Enum.map(&PrWatcher.target/1)
    |> Enum.uniq()
    |> Enum.each(&PrWatcher.broadcast/1)
  end

  @doc false
  @spec record_poll_error([Watch.t()], String.t(), DateTime.t()) :: :ok
  def record_poll_error(watches, error, now) do
    missed(watches, error, now)
    :ok
  end

  # A last look only moves the worker's row. Nothing wakes on an ended watch.
  defp apply_result(%Watch{status: :stopped} = watch, result, now) do
    with {:ok, %{state: :merged}} <- result, do: PrWatcher.merged!(watch, now)
    0
  end

  defp apply_result(watch, {:error, :not_found}, now) do
    refused(
      watch,
      %{
        status: :paused,
        error: "GitHub can't find this PR for this account. It may have lost access."
      },
      now
    )

    0
  end

  defp apply_result(watch, {:error, :forbidden}, now) do
    refused(
      watch,
      %{status: :errored, error: "GitHub refused this account access to the PR."},
      now
    )

    0
  end

  defp apply_result(watch, {:ok, snap}, now) do
    hook(:before_apply, watch)
    apply_snapshot(watch.id, snap, now, 1, nil)
  end

  defp apply_snapshot(watch_id, snap, now, retries_left, barrier_cleared_pid) do
    {:ok, claim} =
      Repo.transaction(fn -> claim_snapshot(watch_id, snap, now, barrier_cleared_pid) end)

    case claim do
      :skipped ->
        0

      :stale ->
        0

      {:ended, updated} ->
        PrWatcher.broadcast(PrWatcher.target(updated))
        0

      {:probe_barrier, pid} ->
        case Runtime.watch_barrier(pid) do
          {:error, :timeout} ->
            defer_stalled_snapshot(watch_id, snap, now)

          _drained_or_gone ->
            apply_snapshot(watch_id, snap, now, retries_left, pid)
        end

      {:recovered_terminal, updated, restored_target?} ->
        if restored_target?, do: Deliver.restore(PrWatcher.target(updated))
        if updated.status == :merged, do: maybe_reconcile_merged(updated, now)
        PrWatcher.broadcast(PrWatcher.target(updated))
        0

      {:deferred, updated, broadcast?} ->
        if broadcast?, do: PrWatcher.broadcast(PrWatcher.target(updated))
        0

      {:unchanged, updated, broadcast?, restored_target?} ->
        if restored_target?, do: Deliver.restore(PrWatcher.target(updated))
        if broadcast?, do: PrWatcher.broadcast(PrWatcher.target(updated))
        0

      {:committed, updated, state, woke?, restored_target?} ->
        if restored_target?, do: Deliver.restore(PrWatcher.target(updated))
        if state == :merged, do: maybe_reconcile_merged(updated, now)
        PrWatcher.broadcast(PrWatcher.target(updated))
        if woke?, do: 1, else: 0

      {:deliver, reserved_watch, key, details, d_hash, wakes, n, token, message_id,
       restored_target?} ->
        if restored_target?, do: Deliver.restore(PrWatcher.target(reserved_watch))
        hook(:after_reserve, reserved_watch)

        before_dispatch = fn session_id, pid ->
          prepare_delivery(reserved_watch.id, token, wakes, session_id, pid, now)
        end

        delivery =
          deliver_reserved(reserved_watch, wakes, token, message_id, now, before_dispatch)

        case finalize_delivery(
               reserved_watch.id,
               token,
               snap,
               key,
               details,
               d_hash,
               wakes,
               n,
               delivery,
               now
             ) do
          {:retry_triggers, _updated} when retries_left > 0 ->
            apply_snapshot(watch_id, snap, now, retries_left - 1, nil)

          {:retry_triggers, _updated} ->
            0

          woke ->
            woke
        end
    end
  end

  defp defer_stalled_snapshot(watch_id, snap, now) do
    {:ok, result} =
      Repo.transaction(fn ->
        case lock_active(watch_id) do
          nil ->
            :skipped

          current ->
            if stale_snapshot?(current, now) do
              :stale
            else
              details = Times.keep(snap, current, now)
              d_hash = details_hash(details)
              details_changed? = d_hash != current.details_hash

              updated =
                current
                |> Ecto.Changeset.change(
                  details: details,
                  details_hash: d_hash,
                  last_checked_at: now,
                  last_succeeded_at: now
                )
                |> Repo.update!()

              {:deferred, updated, details_changed?}
            end
        end
      end)

    case result do
      {:deferred, updated, true} -> PrWatcher.broadcast(PrWatcher.target(updated))
      _ -> :ok
    end

    0
  end

  defp claim_snapshot(watch_id, snap, now, barrier_cleared_pid) do
    case lock_active(watch_id) do
      nil ->
        :skipped

      current ->
        cond do
          DateTime.compare(current.expires_at, now) != :gt ->
            updated =
              current
              |> Ecto.Changeset.change(
                status: :stopped,
                next_check_at: nil,
                pending_delivery: nil,
                last_event_summary: "Stopped watching after 30 days.",
                last_checked_at: now,
                state_changed_at: now
              )
              |> Repo.update!()

            {:ended, updated}

          target_gone(current) != nil ->
            updated =
              current
              |> Ecto.Changeset.change(
                status: :stopped,
                next_check_at: nil,
                pending_delivery: nil,
                last_checked_at: now,
                state_changed_at: now
              )
              |> Repo.update!()

            {:ended, updated}

          stale_snapshot?(current, now) ->
            :stale

          true ->
            reconcile_pending_and_claim(current, snap, now, barrier_cleared_pid)
        end
    end
  end

  defp stale_snapshot?(%Watch{last_succeeded_at: %DateTime{} = last}, now),
    do: DateTime.compare(now, last) == :lt

  defp stale_snapshot?(_watch, _now), do: false

  defp reconcile_pending_and_claim(current, snap, now, barrier_cleared_pid) do
    details = Times.keep(snap, current, now)
    d_hash = details_hash(details)

    case current.pending_delivery do
      %{} = pending ->
        current_boot = Ontic.Application.boot_id()

        cond do
          accepted_delivery?(pending) ->
            finalize_recovered(current, pending, snap, details, d_hash, now)

          sender_alive?(pending, current_boot) ->
            details_changed? = d_hash != current.details_hash

            updated =
              current
              |> Ecto.Changeset.change(
                details: details,
                details_hash: d_hash,
                last_checked_at: now,
                last_succeeded_at: now
              )
              |> Repo.update!()

            {:deferred, updated, details_changed?}

          recipient_pid = live_pending_recipient_pid(pending, current_boot) ->
            if recipient_pid == barrier_cleared_pid do
              # Barrier already ran outside the tx and the post-barrier accepted_delivery?/1
              # check above confirmed the recipient never accepted this wake.
              cleared =
                current
                |> Ecto.Changeset.change(pending_delivery: nil)
                |> Repo.update!()

              claim_clean(cleared, snap, details, d_hash, now, false)
            else
              # Release FOR UPDATE before calling Runtime.watch_barrier/1 so a
              # recipient running verify_live_delivery/1 can never deadlock.
              {:probe_barrier, recipient_pid}
            end

          true ->
            cleared =
              current
              |> Ecto.Changeset.change(pending_delivery: nil)
              |> Repo.update!()

            claim_clean(cleared, snap, details, d_hash, now, false)
        end

      _none ->
        claim_clean(current, snap, details, d_hash, now, false)
    end
  end

  defp finalize_recovered(current, pending, snap, details, d_hash, now) do
    finalized = finalize_accepted_pending!(current, pending, now)

    if finalized.status != :active do
      {:recovered_terminal, finalized, true}
    else
      claim_clean(finalized, snap, details, d_hash, now, true)
    end
  end

  defp claim_clean(current, snap, details, d_hash, now, restored_target?) do
    key = event_key(snap)
    {wakes, told} = wakes(current, snap, now)

    # Passing checks can become news with time, or when the PR can merge, so an
    # unchanged key alone does not end the look.
    if key == current.last_event_key and wakes == [] do
      had_error? = is_binary(current.error) and current.error != ""
      details_changed? = d_hash != current.details_hash

      updated =
        current
        |> Ecto.Changeset.change(
          details: details,
          details_hash: d_hash,
          last_checked_at: now,
          last_succeeded_at: now,
          error: nil,
          told: told,
          pending_delivery: nil
        )
        |> Repo.update!()

      {:unchanged, updated, details_changed? or had_error? or restored_target?, restored_target?}
    else
      n = current.events + 1

      if wakes == [] do
        updated = commit_state!(current, snap, key, details, d_hash, n, nil, told, now)
        {:committed, updated, snap.state, false, restored_target?}
      else
        token = Ecto.UUID.generate(version: 7)
        message_id = "pr-watch-#{current.id}-#{n}"

        reservation = %{
          "token" => token,
          "event_n" => n,
          "message_id" => message_id,
          "event_key" => key,
          "wakes" => wakes,
          "told" => told,
          "snap" => serialize_snap(snap),
          "reserved_at" => DateTime.to_iso8601(now),
          "boot" => Ontic.Application.boot_id(),
          "sender_pid" => pid_to_string(self()),
          "recipient" => nil
        }

        reserved =
          current
          |> Ecto.Changeset.change(
            pending_delivery: reservation,
            details: details,
            details_hash: d_hash,
            last_checked_at: now,
            last_succeeded_at: now
          )
          |> Repo.update!()

        {:deliver, reserved, key, details, d_hash, wakes, n, token, message_id, restored_target?}
      end
    end
  end

  defp prepare_delivery(watch_id, token, wakes, session_id, pid, now) do
    hook(:before_dispatch, watch_id)

    {:ok, result} =
      Repo.transaction(fn ->
        current = lock_active(watch_id)

        cond do
          is_nil(current) ->
            {:error, :stopped}

          DateTime.compare(current.expires_at, now) != :gt ->
            {:error, :stopped}

          target_gone(current) != nil ->
            {:error, :stopped}

          get_in(current.pending_delivery || %{}, ["token"]) != token ->
            {:error, :stale_reservation}

          not triggers_still_valid?(current, wakes) ->
            {:error, :triggers_changed}

          accepted_delivery?(current.pending_delivery) ->
            {:error, :already_accepted}

          true ->
            recipient = recipient_info(session_id, pid)

            updated_pending =
              Map.put(current.pending_delivery, "recipient", recipient)

            current
            |> Ecto.Changeset.change(pending_delivery: updated_pending)
            |> Repo.update!()

            :ok
        end
      end)

    result
  end

  @doc false
  def verify_live_delivery(%{
        via: "pr.watch",
        pr_watch_id: watch_id,
        pr_watch_token: token,
        pr_watch_wakes: wakes,
        pr_watch_now: now
      }) do
    {:ok, result} =
      Repo.transaction(fn ->
        current = lock_active(watch_id)

        cond do
          is_nil(current) ->
            {:error, :stopped}

          DateTime.compare(current.expires_at, now) != :gt ->
            {:error, :stopped}

          target_gone(current) != nil ->
            {:error, :stopped}

          get_in(current.pending_delivery || %{}, ["token"]) != token ->
            {:error, :stale_reservation}

          not triggers_still_valid?(current, wakes) ->
            {:error, :triggers_changed}

          accepted_delivery?(current.pending_delivery) ->
            {:error, :already_accepted}

          true ->
            :ok
        end
      end)

    result
  end

  def verify_live_delivery(_from), do: :ok

  defp triggers_still_valid?(%Watch{wake_on: wake_on}, wakes) do
    Enum.all?(wakes, fn
      event when event in ["merged", "closed"] -> true
      event -> event in wake_on
    end)
  end

  defp finalize_delivery(watch_id, token, snap, key, details, d_hash, wakes, n, delivery, now) do
    {:ok, outcome} =
      Repo.transaction(fn ->
        current = lock_active(watch_id)

        if is_nil(current) or get_in(current.pending_delivery || %{}, ["token"]) != token do
          :aborted
        else
          finalize_locked(current, snap, key, details, d_hash, wakes, n, delivery, now)
        end
      end)

    case outcome do
      :aborted ->
        0

      {:retry_triggers, updated} ->
        {:retry_triggers, updated}

      {:timed_out, updated} ->
        PrWatcher.broadcast(PrWatcher.target(updated))
        0

      {:transient_error, updated} ->
        PrWatcher.broadcast(PrWatcher.target(updated))
        0

      {:committed, updated, state, delivered?} ->
        if state == :merged, do: maybe_reconcile_merged(updated, now)
        PrWatcher.broadcast(PrWatcher.target(updated))
        if wakes != [] and delivered?, do: 1, else: 0
    end
  end

  defp finalize_locked(current, _snap, _key, _details, _d_hash, _wakes, _n, reason, _now)
       when reason in [:stopped, :stale_reservation] do
    current |> Ecto.Changeset.change(pending_delivery: nil) |> Repo.update!()
    :aborted
  end

  defp finalize_locked(current, snap, key, details, d_hash, _wakes, n, :triggers_changed, now) do
    cleared = current |> Ecto.Changeset.change(pending_delivery: nil) |> Repo.update!()

    case wakes(cleared, snap, now) do
      {[], told} ->
        updated = commit_state!(cleared, snap, key, details, d_hash, n, nil, told, now)
        {:committed, updated, snap.state, false}

      _remaining ->
        {:retry_triggers, cleared}
    end
  end

  defp finalize_locked(
         current,
         _snap,
         _key,
         details,
         d_hash,
         _wakes,
         _n,
         {:timeout, recipient},
         now
       ) do
    pending =
      case recipient do
        {sid, pid} ->
          Map.put(current.pending_delivery, "recipient", recipient_info(sid, pid))

        _ ->
          current.pending_delivery
      end

    fresh_details = preserve_newer_details(current, details, d_hash, now)

    updated =
      current
      |> Ecto.Changeset.change(Map.put(fresh_details, :pending_delivery, pending))
      |> Repo.update!()

    {:timed_out, updated}
  end

  defp finalize_locked(
         current,
         snap,
         _key,
         details,
         d_hash,
         _wakes,
         _n,
         {:error, kind, error_msg},
         now
       )
       when kind == :transient or snap.state == :open do
    # Preserve last_event_key, events, and state enums so the next poll retries
    # wake delivery, while still persisting fresh details and last_succeeded_at
    # (never regressing details if a newer concurrent poll already updated them).
    # That holds also for a session that refused for good while the PR is open: its
    # target can get another one, and until then the error stands on Home.
    # A merged or closed PR stays watched until its thread heard the news.
    fresh_details = preserve_newer_details(current, details, d_hash, now)

    updated =
      current
      |> Ecto.Changeset.change(
        Map.merge(fresh_details, %{
          error: error_msg,
          pending_delivery: nil
        })
      )
      |> Repo.update!()

    {:transient_error, updated}
  end

  defp finalize_locked(current, snap, key, details, d_hash, _wakes, n, other, now) do
    error_msg =
      case other do
        :ok -> nil
        {:error, :permanent, msg} -> msg
      end

    told = current.pending_delivery["told"]
    updated = commit_state!(current, snap, key, details, d_hash, n, error_msg, told, now)
    {:committed, updated, snap.state, other == :ok}
  end

  defp commit_state!(current, snap, key, details, d_hash, n, error_msg, told, now) do
    fresh_details = preserve_newer_details(current, details, d_hash, now)

    base =
      Map.merge(fresh_details, %{
        events: n,
        head_sha: snap.head_sha,
        checks_state: snap.checks,
        review_state: snap.review,
        mergeable: snap.mergeable,
        last_event_key: key,
        last_event_summary: PrWatcher.summary(snap),
        state_changed_at: now,
        error: error_msg,
        told: told,
        pending_delivery: nil
      })

    changes =
      case snap.state do
        :merged ->
          Map.merge(base, %{status: :merged, next_check_at: nil, merge_reconcile_pending: true})

        :closed ->
          Map.merge(base, %{status: :closed, next_check_at: nil})

        :open ->
          base
      end

    current |> Ecto.Changeset.change(changes) |> Repo.update!() |> WorkLinks.ended!()
  end

  defp preserve_newer_details(current, details, d_hash, now) do
    if stale_snapshot?(current, now) do
      %{
        details: current.details,
        details_hash: current.details_hash,
        last_checked_at: current.last_checked_at || now,
        last_succeeded_at: current.last_succeeded_at
      }
    else
      %{
        details: details,
        details_hash: d_hash,
        last_checked_at: now,
        last_succeeded_at: now
      }
    end
  end

  defp finalize_accepted_pending!(current, pending, now) do
    snap_data = pending["snap"] || %{}
    state = parse_state(snap_data["state"])

    base = %{
      events: pending["event_n"] || current.events + 1,
      head_sha: snap_data["head_sha"],
      checks_state: parse_checks(snap_data["checks"]),
      review_state: parse_review(snap_data["review"]),
      mergeable: parse_mergeable(snap_data["mergeable"]),
      last_event_key: pending["event_key"],
      last_event_summary: snap_data["summary"],
      state_changed_at: now,
      error: nil,
      told: pending["told"],
      pending_delivery: nil
    }

    changes =
      case state do
        :merged ->
          Map.merge(base, %{status: :merged, next_check_at: nil, merge_reconcile_pending: true})

        :closed ->
          Map.merge(base, %{status: :closed, next_check_at: nil})

        :open ->
          base
      end

    current |> Ecto.Changeset.change(changes) |> Repo.update!() |> WorkLinks.ended!()
  end

  # Inbox deduplicates per {session_id, message_id}, so check acceptance across
  # all sessions to avoid redelivering an accepted wake to a replacement session.
  defp accepted_delivery?(%{"message_id" => message_id}) when is_binary(message_id) do
    Repo.exists?(
      from r in InboxRow,
        join: s in Session,
        on: s.id == r.session_id,
        where:
          r.message_id == ^message_id and r.via == "pr.watch" and
            (not is_nil(r.delivered_at) or s.status != :ended)
    )
  end

  defp accepted_delivery?(_other), do: false

  defp live_pending_recipient_pid(
         %{"recipient" => %{"id" => sid, "boot" => boot, "pid" => pid_str}},
         current_boot
       )
       when boot == current_boot and is_binary(sid) and is_binary(pid_str) do
    case Runtime.whereis(sid) do
      nil -> nil
      pid -> if pid_to_string(pid) == pid_str, do: pid, else: nil
    end
  end

  defp live_pending_recipient_pid(_pending, _current_boot), do: nil

  defp sender_alive?(%{"boot" => boot, "sender_pid" => pid_str}, current_boot)
       when boot == current_boot and is_binary(pid_str) do
    case string_to_pid(pid_str) do
      nil -> false
      pid when pid == self() -> false
      pid -> Process.alive?(pid)
    end
  end

  defp sender_alive?(_pending, _current_boot), do: false

  defp recipient_info(session_id, nil),
    do: %{"id" => session_id, "boot" => Ontic.Application.boot_id(), "pid" => nil}

  defp recipient_info(session_id, pid) when is_pid(pid),
    do: %{
      "id" => session_id,
      "boot" => Ontic.Application.boot_id(),
      "pid" => pid_to_string(pid)
    }

  defp pid_to_string(pid) when is_pid(pid), do: List.to_string(:erlang.pid_to_list(pid))

  defp string_to_pid(str) when is_binary(str) do
    :erlang.list_to_pid(String.to_charlist(str))
  rescue
    ArgumentError -> nil
  end

  defp serialize_snap(snap) do
    %{
      "state" => Atom.to_string(snap.state),
      "head_sha" => snap.head_sha,
      "checks" => snap.checks && Atom.to_string(snap.checks),
      "review" => snap.review && Atom.to_string(snap.review),
      "mergeable" => snap.mergeable && Atom.to_string(snap.mergeable),
      "summary" => PrWatcher.summary(snap)
    }
  end

  defp parse_state("merged"), do: :merged
  defp parse_state("closed"), do: :closed
  defp parse_state(_open), do: :open

  defp parse_checks("pending"), do: :pending
  defp parse_checks("success"), do: :success
  defp parse_checks("failure"), do: :failure
  defp parse_checks(_), do: nil

  defp parse_review("approved"), do: :approved
  defp parse_review("changes_requested"), do: :changes_requested
  defp parse_review("review_required"), do: :review_required
  defp parse_review(_), do: nil

  defp parse_mergeable("mergeable"), do: :mergeable
  defp parse_mergeable("conflicting"), do: :conflicting
  defp parse_mergeable("unknown"), do: :unknown
  defp parse_mergeable(_), do: nil

  defp maybe_reconcile_merged(watch, now) do
    case hook(:before_merge_reconcile, watch) do
      :simulate_crash -> :ok
      _ -> PrWatcher.reconcile_merged(watch, now)
    end
  end

  defp target_gone(watch) do
    Watches.gone(%Ontic.Watches.Watch{
      target_type: watch.target_kind,
      target_id: watch.target_ref
    })
  end

  defp lock_active(id) do
    Repo.one(from w in Watch, where: w.id == ^id and w.status == :active, lock: "FOR UPDATE")
  end

  defp finish_if_active(watch, changes, now) do
    {:ok, updated} =
      Repo.transaction(fn ->
        case lock_active(watch.id) do
          nil ->
            nil

          current ->
            if stale_snapshot?(current, now) do
              nil
            else
              current
              |> Ecto.Changeset.change(
                Map.merge(
                  %{
                    next_check_at: nil,
                    pending_delivery: nil,
                    last_checked_at: now,
                    state_changed_at: now
                  },
                  changes
                )
              )
              |> Repo.update!()
            end
        end
      end)

    if updated, do: PrWatcher.broadcast(PrWatcher.target(updated))
    updated
  end

  # GitHub keeps one pull request from this account, which its agent can look into.
  defp refused(watch, changes, now) do
    with %Watch{} = updated <- finish_if_active(watch, changes, now),
         {:error, reason} <- PrWatcher.tell_refused(updated, changes.error),
         do: Logger.warning("pr watch #{watch.id} told nobody it was refused: #{inspect(reason)}")
  end

  @doc "The hash of a PR's state that tells a change from a repeat."
  @spec event_key(GitHub.snapshot()) :: String.t()
  def event_key(snap) do
    {snap.state, snap.head_sha, snap.checks, snap.review, snap.mergeable}
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
  end

  @doc "The hash of a PR's UI/count details that detects live progress without waking agents."
  @spec details_hash(map() | nil) :: String.t()
  def details_hash(details) when is_map(details) do
    details
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
  end

  def details_hash(_other), do: details_hash(%{})

  @doc """
  The news in `snap` that `watch`'s `wake_on` names (`Ontic.PrWatcher.News`),
  and what is told after it. A merged or closed PR always notifies, even when `wake_on` is empty, save a
  worker whose own PR it is (`Ontic.PrWatcher.own_pr?/2`).
  """
  @spec wakes(Watch.t(), GitHub.snapshot(), DateTime.t()) :: {[String.t()], News.told() | nil}
  def wakes(watch, %{state: state} = snap, _now) when state in [:merged, :closed],
    do: {end_wakes(watch, snap), watch.told}

  def wakes(watch, snap, now) do
    {news, told} = News.look(watch, snap, now)
    {Enum.filter(news, &(&1 in watch.wake_on)), told}
  end

  defp end_wakes(%Watch{target_kind: kind}, %{state: state}) when kind in [:agent, :thread],
    do: [to_string(state)]

  # The end of its own PR wakes no worker, so one that is done stays asleep.
  defp end_wakes(%Watch{target_ref: ref} = watch, %{state: state} = snap) do
    watch = %{watch | details: Map.get(snap, :details) || watch.details}

    case ref && Workers.get(ref) do
      nil -> []
      worker -> if PrWatcher.own_pr?(worker, watch), do: [], else: [to_string(state)]
    end
  end

  defp deliver_reserved(
         %Watch{target_kind: :worker, target_ref: ref} = watch,
         wakes,
         token,
         message_id,
         now,
         before_dispatch
       ) do
    if not Runtime.live?({:worker, ref}) and Workers.active_count() >= Workers.cap() do
      {:error, :transient, "Waiting for a free worker slot before waking this PR's worker."}
    else
      deliver_to_target(watch, wakes, token, message_id, now, before_dispatch)
    end
  end

  defp deliver_reserved(watch, wakes, token, message_id, now, before_dispatch),
    do: deliver_to_target(watch, wakes, token, message_id, now, before_dispatch)

  defp deliver_to_target(watch, wakes, token, message_id, now, before_dispatch) do
    target = PrWatcher.target(watch)

    from = %{
      via: "pr.watch",
      watch_domain: watch.domain,
      pr_watch_id: watch.id,
      pr_watch_token: token,
      pr_watch_wakes: wakes,
      pr_watch_now: now
    }

    case Deliver.to_target(target, text(watch, wakes), from, message_id, before_dispatch) do
      :ok ->
        :ok

      {:error, :already_accepted} ->
        :ok

      {:error, reason} when reason in [:stopped, :stale_reservation, :triggers_changed] ->
        reason

      {:error, {:timeout, recipient}} ->
        {:timeout, recipient}

      {:error, reason} when reason in [:gone, :not_resumable, :archived] ->
        why = "Ontic could not wake this PR's session."

        # The next poll tries again, so one line has to do.
        if watch.error != why,
          do: Logger.warning("pr watch #{watch.id} wake refused permanently: #{inspect(reason)}")

        {:error, :permanent, why}

      {:error, reason}
      when reason in [:not_live, :not_applicable] and watch.target_kind == :worker ->
        {:error, :transient, "No session to wake for this PR's news."}

      {:error, reason} ->
        Logger.warning("pr watch #{watch.id} wake failed transiently: #{inspect(reason)}")
        {:error, :transient, "Ontic could not wake this PR's session."}
    end
  end

  defp hook(name, arg) do
    case Ontic.Env.get(__MODULE__, []) |> Keyword.get(:hooks) do
      hooks when is_map(hooks) ->
        case Map.get(hooks, name) do
          fun when is_function(fun, 1) -> fun.(arg)
          _ -> :ok
        end

      _ ->
        :ok
    end
  end

  @doc """
  The wake for `watch` on `wakes`: the PR, safe PR state enums, sanitized
  failing check names + validated `https://github.com/` run URLs, validated
  reviewer logins, and what to do, tailored to whether the target is a worker
  or a PM/thread. Suggested `gh` commands always carry `-R <repo_slug>` so
  multi-repo targets never run against the wrong checkout. PR titles, head
  branches, bodies, and comments never reach it.
  """
  @spec text(Watch.t(), [String.t()]) :: String.t()
  # copy: agent
  def text(watch, wakes) do
    repo = watch.repo_slug
    pr = "#{repo}##{watch.pr_number}"
    n = watch.pr_number
    worker? = watch.target_kind == :worker
    details = watch.details || %{}

    lines = Enum.map(wakes, &wake_line(&1, n, repo, worker?, details))

    tail =
      if Enum.any?(wakes, &(&1 in ["merged", "closed"])),
        do: " Ontic stopped watching this PR.",
        else:
          " Ontic keeps watching this PR and wakes you again if it needs you, so don't poll it."

    "PR watch: #{pr}#{pr_state_note(details, wakes)}. " <> Enum.join(lines, " ") <> tail
  end

  defp pr_state_note(details, wakes) do
    pr_state =
      cond do
        "merged" in wakes -> "merged"
        "closed" in wakes -> "closed"
        details["pr_state"] in ~w(open merged closed) -> details["pr_state"]
        true -> nil
      end

    merge_state =
      if details["merge_state"] in ~w(clean behind blocked unstable dirty draft has_hooks),
        do: details["merge_state"]

    parts =
      Enum.reject(
        [
          pr_state && "state: #{pr_state}",
          merge_state && "merge_state: #{merge_state}",
          if(details["is_draft"] == true, do: "draft")
        ],
        &is_nil/1
      )

    case parts do
      [] -> ""
      list -> " (" <> Enum.join(list, ", ") <> ")"
    end
  end

  defp wake_line("checks_failed", n, repo, true, details) do
    "Checks failed on its latest commit#{failing_checks_note(details)}. Run `gh pr checks #{n} -R #{repo}` to see full logs; check whether it is a CI flake (rerun if flaky) or a real regression before fixing and pushing."
  end

  defp wake_line("checks_failed", n, repo, false, details) do
    "Checks failed on its latest commit#{failing_checks_note(details)}. Check `gh pr checks #{n} -R #{repo}` or delegate flake/regression investigation and fixes to a worker."
  end

  defp wake_line("checks_passed", _n, _repo, _worker?, details) do
    "Checks passed on its latest commit" <>
      case details do
        %{"is_draft" => true} ->
          "."

        %{"merge_state" => state} when state in ~w(clean unstable has_hooks) ->
          ", and it can merge."

        %{"merge_state" => "blocked"} ->
          ", but GitHub still blocks the merge. A review may be missing, or only an admin may merge it."

        %{"merge_state" => state} when state in ~w(behind dirty) ->
          ", but it can't merge until its branch has the changes of its base."

        _unknown ->
          "."
      end <> optional_note(details)
  end

  defp wake_line("changes_requested", n, repo, true, details) do
    "#{changes_requested_lead(details)} Read the review with `gh pr view #{n} -R #{repo} --comments` and address it."
  end

  defp wake_line("changes_requested", n, repo, false, details) do
    "#{changes_requested_lead(details)} Read `gh pr view #{n} -R #{repo} --comments` and address or delegate fixes to a worker."
  end

  defp wake_line("approved", _n, _repo, _worker?, details) do
    case PrWatcher.reviewers(details, :approved) do
      [] -> "A reviewer approved it."
      [login] -> "Reviewer @#{login} approved it."
      logins -> "Reviewers #{Enum.map_join(logins, ", ", &("@" <> &1))} approved it."
    end
  end

  defp wake_line("merge_conflict", _n, _repo, true, _details),
    do: "It has a merge conflict with its base branch. Rebase onto the base, resolve it and push."

  defp wake_line("merge_conflict", _n, _repo, false, _details),
    do:
      "It has a merge conflict with its base branch. Rebase or delegate resolving it to a worker."

  defp wake_line("merged", _n, _repo, _worker?, _details), do: "The pull request was merged."

  defp wake_line("closed", _n, _repo, _worker?, _details),
    do: "The pull request was closed without merging."

  # Counts alone, never a name.
  defp optional_note(details) do
    for {key, one, many} <- [
          {"optional_failed", "1 optional check failed.", "optional checks failed."},
          {"optional_running", "1 optional check still runs.", "optional checks still run."}
        ],
        n = details[key],
        is_integer(n) and n > 0,
        into: "",
        do: " " <> if(n == 1, do: one, else: "#{n} #{many}")
  end

  defp failing_checks_note(details) do
    case PrWatcher.failing_checks(details) do
      [] ->
        ""

      checks ->
        formatted =
          Enum.map_join(checks, ", ", fn
            %{name: name, url: url} when is_binary(url) -> "#{name} (#{url})"
            %{name: name} -> name
          end)

        " [failing: #{formatted}]"
    end
  end

  defp changes_requested_lead(details) do
    case PrWatcher.reviewers(details, :changes_requested) do
      [] -> "A reviewer requested changes."
      [login] -> "Reviewer @#{login} requested changes."
      logins -> "Reviewers #{Enum.map_join(logins, ", ", &("@" <> &1))} requested changes."
    end
  end
end
