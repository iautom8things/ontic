defmodule Ontic.Ops.ShipReceipt do
  @moduledoc """
  Durable per-attempt deployment receipts and recovery coordination for
  self-hosted `bin/ontic-ship` runs (ontic.deploy.req.ship_receipt,
  ontic.runtime.session.req.recovery).

  Each deployment attempt owns one authoritative JSON file at
  `<state>/ship/attempts/<deploy-id>/state.json` (mode 0600, written by atomic
  rename) plus `<state>/ship/attempts/<deploy-id>/job.log`.

  At boot, after `Ontic.Runtime.Recovery` settles asks, revokes bearers and
  reaps stale child processes, any interrupted chat or worker session matching
  a local deployment attempt is coordinated here:

    * While the attempt is non-terminal (`prepared`, `accepted`, `migrating`,
      `restarting`, `verifying`, `rolling_back`) and within its persisted
      `deadline_at`, the session's logical launch key (`{:chat, agent_id}`,
      `{:thread, thread_id}`, `{:worker, ticket_ref}`) is held in ETS so no
      browser message, helper answer, hold decision or watch can launch it
      before verification finishes.
    * Once `state.json` reaches `phase: "finished"` (or the deadline expires /
      the detached job vanishes), the coordinator acquires the logical launch
      lock, reloads the session, inserts one deterministic inbox message
      (`message_id: "ship-<deploy_id>"`) via `Ontic.Runtime.Inbox.put/2`,
      releases the hold and either resumes the exact original session row on a
      verified outcome (`code` 0 or 3) or ends it as `:host_restarted` with
      the receipt preserved for thread history and `Ontic.Context` handoff.
  """
  use GenServer

  require Logger

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Instances, Paths, Repo, Runtime, Stamp, Threads, Watches}
  alias Ontic.Ops.{Cmd, Disk, Health}
  alias Ontic.Runtime.{Asks, Inbox, Records}
  alias Ontic.Sessions.Session
  alias Ontic.Threads.{Onward, Thread}
  alias Ontic.Workers.Worker

  @table :ontic_ship_receipt_holds
  @max_state_bytes 65_536
  @max_message_chars 500
  @default_poll_ms 1_000
  @default_deadline_seconds 600
  @missing_job_polls 3
  @controller_missing_job_polls 30

  @nonterminal_phases ~w(prepared accepted migrating restarting verifying rolling_back)
  @terminal_phases ~w(finished abandoned)
  @valid_phases @nonterminal_phases ++ @terminal_phases
  @valid_outcomes ~w(verified migration_failed rolled_back failed indeterminate abandoned)
  @valid_modes ~w(ship drill follow)

  @type attempt :: %{
          deploy_id: String.t(),
          version: pos_integer(),
          mode: String.t(),
          phase: String.t(),
          deploy_hold_check: String.t() | nil,
          instance_id: String.t() | nil,
          source_boot_id: String.t() | nil,
          caller_session: String.t() | nil,
          caller_turn_seq: pos_integer() | nil,
          release: String.t() | nil,
          target_sha: String.t() | nil,
          target_short_sha: String.t() | nil,
          prev_release: String.t() | nil,
          prev_sha: String.t() | nil,
          old_pid: integer() | nil,
          controller_managed: boolean(),
          job_pid: integer() | nil,
          running_sha: String.t() | nil,
          verified_pid: integer() | nil,
          code: integer() | nil,
          outcome: String.t() | nil,
          rolled_back_to: String.t() | nil,
          rollback_attempted_to: String.t() | nil,
          protocol_canary: String.t() | nil,
          tailnet_smoke: String.t() | nil,
          promotion: String.t() | nil,
          message: String.t() | nil,
          reruns: [map()],
          started_at: DateTime.t() | nil,
          deadline_at: DateTime.t() | nil,
          finished_at: DateTime.t() | nil
        }

  ## Supervision & ETS queries

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Whether `key` (a logical Runtime session key) is actively held for deploy verification."
  @spec held?(term()) :: boolean()
  def held?(key) do
    case :ets.whereis(@table) do
      :undefined -> false
      tid -> :ets.member(tid, key)
    end
  end

  @doc "Whether `session_id` is actively held for deploy verification."
  @spec held_session?(String.t()) :: boolean()
  def held_session?(session_id) when is_binary(session_id),
    do: hold_for_session(session_id) != nil

  def held_session?(_), do: false

  @doc "Hold metadata for `session_id`, or nil."
  @spec hold_for_session(String.t()) :: map() | nil
  def hold_for_session(session_id) when is_binary(session_id) do
    case :ets.whereis(@table) do
      :undefined ->
        nil

      tid ->
        tid
        |> :ets.tab2list()
        |> Enum.find_value(fn
          {_key, %{session_id: ^session_id} = meta} -> meta
          _ -> nil
        end)
    end
  end

  def hold_for_session(_), do: nil

  @doc "Hold metadata for `key`, or nil."
  @spec hold_for(term()) :: map() | nil
  def hold_for(key) do
    case :ets.whereis(@table) do
      :undefined ->
        nil

      tid ->
        case :ets.lookup(tid, key) do
          [{^key, meta}] -> meta
          [] -> nil
        end
    end
  end

  @doc false
  # Clears active holds and watches in tests.
  def reset_for_test(server \\ __MODULE__) do
    if GenServer.whereis(server) do
      GenServer.call(server, :reset)
    else
      :ok
    end
  end

  ## Paths & record loading

  @doc "Directory holding `attempts/<deploy-id>/state.json`."
  @spec ship_dir(keyword()) :: Path.t()
  def ship_dir(opts \\ []) do
    Keyword.get_lazy(opts, :ship_dir, fn -> Path.join(Paths.state_dir(), "ship") end)
  end

  @doc "Canonical job log path derived strictly from `deploy_id` (never from receipt JSON)."
  @spec log_path(String.t(), keyword()) :: Path.t() | nil
  def log_path(deploy_id, opts \\ []) when is_binary(deploy_id) do
    case Ecto.UUID.cast(deploy_id) do
      {:ok, uuid} -> Path.join([ship_dir(opts), "attempts", uuid, "job.log"])
      :error -> nil
    end
  end

  @doc "PubSub topic notified when a deploy receipt for `session_id` resolves."
  @spec topic(String.t()) :: String.t()
  def topic(session_id) when is_binary(session_id), do: "ship:receipt:" <> session_id

  @doc """
  Pre-reserves logical launch keys for non-ended chat/worker sessions that
  match a local deployment attempt before endpoints accept requests and before
  `Recovery.boot/0` finishes cleanup and reaping.
  """
  @spec preload_holds(keyword()) :: non_neg_integer()
  def preload_holds(opts \\ []) do
    case :ets.whereis(@table) do
      :undefined ->
        0

      tid ->
        do_preload_holds(tid, opts)
    end
  end

  @doc "Removes pre-recovery holds that were not claimed by Recovery's active watches."
  @spec clear_unclaimed_pre_holds() :: :ok
  def clear_unclaimed_pre_holds do
    :persistent_term.put({__MODULE__, :recovery_completed}, true)

    case :ets.whereis(@table) do
      :undefined ->
        :ok

      tid ->
        tid
        |> :ets.tab2list()
        |> Enum.each(fn
          {key, %{pre_recovery: true}} -> :ets.delete(tid, key)
          _ -> :ok
        end)

        :ok
    end
  end

  @doc "Loads and validates one attempt record by UUID."
  @spec load_attempt(String.t(), keyword()) :: {:ok, attempt()} | {:error, term()}
  def load_attempt(deploy_id, opts \\ []) when is_binary(deploy_id) do
    attempts_dir = Path.join(ship_dir(opts), "attempts")

    with {:ok, uuid} <- Ecto.UUID.cast(deploy_id),
         :ok <- ensure_real_dir(attempts_dir),
         attempt_dir = Path.join(attempts_dir, uuid),
         :ok <- ensure_real_dir(attempt_dir) do
      read_and_validate(Path.join(attempt_dir, "state.json"), uuid)
    else
      :error -> {:error, :invalid_deploy_id}
      {:error, reason} -> {:error, reason}
    end
  end

  @override_note "The owner bypassed the deploy hold with --override-hold from the shell."

  @doc "Report only what the latest local controller attempt establishes after a hold."
  def deploy_hold_receipt do
    instance = local_instance_id()

    case Enum.find(list_attempts(), &(is_binary(instance) and &1.instance_id == instance)) do
      %{deploy_hold_check: "bypassed"} ->
        @override_note <> " The next deploy is on hold."

      %{phase: "restarting"} ->
        "The deploy is already switching releases. The next deploy is on hold."

      %{phase: "verifying"} ->
        "The switch already started. Verification is running. The next deploy is on hold."

      %{phase: "rolling_back"} ->
        "Rollback is underway. The next deploy is on hold."

      %{phase: "finished", outcome: "verified", code: 0} ->
        "The last deploy already passed verification. The next deploy is on hold."

      %{phase: "migrating", deploy_hold_check: "checking"} ->
        "Hold recorded. The final check is underway. Check deploy status before assuming it stopped."

      %{phase: phase, deploy_hold_check: "clear"} when phase in ~w(prepared accepted migrating) ->
        "Deploy on hold. The job will stop before switching releases."

      %{phase: "finished", deploy_hold_check: "held"} ->
        "Deploy held before the switch."

      _ ->
        "Hold recorded for future deploys. The last deploy status is unclear."
    end
  end

  @doc "Lists all valid attempt records under `<ship_dir>/attempts`, newest first."
  @spec list_attempts(keyword()) :: [attempt()]
  def list_attempts(opts \\ []) do
    attempts_dir = Path.join(ship_dir(opts), "attempts")

    with :ok <- ensure_real_dir(attempts_dir),
         {:ok, entries} <- File.ls(attempts_dir) do
      entries
      |> Enum.reduce([], fn entry, acc ->
        case load_attempt(entry, opts) do
          {:ok, attempt} -> [attempt | acc]
          {:error, _} -> acc
        end
      end)
      |> Enum.sort_by(
        fn a ->
          ts = a.finished_at || a.started_at || ~U[1970-01-01 00:00:00Z]
          {DateTime.to_unix(ts, :microsecond), a.deploy_id}
        end,
        :desc
      )
    else
      _ -> []
    end
  end

  @doc """
  Finds the deployment attempt matching `session`'s interrupted turn, if any.

  Matches only records for this local instance, `caller_session == session.id`,
  and `caller_turn_seq` equal to the session's open turn (or newest
  `host_restarted` turn when reopening after an earlier interrupted write).
  Returns `:none`, `{:pending, attempt}`, `{:terminal, attempt}`, or
  `{:expired, attempt}`.
  """
  @spec match_session(Session.t(), keyword()) ::
          :none
          | {:pending, attempt()}
          | {:terminal, attempt()}
          | {:expired, attempt()}
  def match_session(session, opts \\ [])

  def match_session(%Session{id: session_id, kind: kind}, opts)
      when kind in [:chat, :worker] do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

    candidates =
      opts
      |> list_attempts()
      |> Enum.filter(fn a ->
        a.caller_session == session_id and restart_attempt?(a)
      end)

    if candidates == [] do
      :none
    else
      target_turn = Keyword.get_lazy(opts, :turn_seq, fn -> session_turn_seq(session_id) end)

      if is_integer(target_turn) do
        local_id = Keyword.get_lazy(opts, :instance_id, &local_instance_id/0)

        candidates
        |> Enum.filter(fn a ->
          a.caller_turn_seq == target_turn and instance_matches?(a.instance_id, local_id)
        end)
        |> Enum.sort_by(
          fn a ->
            active_rank = if a.phase in @nonterminal_phases, do: 1, else: 0
            ts = a.finished_at || a.started_at || ~U[1970-01-01 00:00:00Z]
            {DateTime.to_unix(ts, :microsecond), active_rank, a.deploy_id}
          end,
          :desc
        )
        |> List.first()
        |> classify_attempt(now)
      else
        :none
      end
    end
  end

  def match_session(_session, _opts), do: :none

  @doc "All terminal deployment receipts recorded for `session_id` (or list of session ids), oldest first."
  @spec receipts_for_session(String.t() | [String.t()], keyword()) :: [attempt()]
  def receipts_for_session(session_ids, opts \\ [])

  def receipts_for_session(session_id, opts) when is_binary(session_id),
    do: receipts_for_session([session_id], opts)

  def receipts_for_session(session_ids, opts) when is_list(session_ids) do
    id_set = session_ids |> Enum.filter(&is_binary/1) |> MapSet.new()

    if MapSet.size(id_set) == 0 do
      []
    else
      candidates =
        opts
        |> list_attempts()
        |> Enum.filter(fn a ->
          MapSet.member?(id_set, a.caller_session) and a.phase == "finished"
        end)

      if candidates == [] do
        []
      else
        local_id = Keyword.get_lazy(opts, :instance_id, &local_instance_id/0)

        candidates
        |> Enum.filter(&instance_matches?(&1.instance_id, local_id))
        |> Enum.reverse()
      end
    end
  end

  def receipts_for_session(_, _opts), do: []

  @doc "Most recent terminal restart-causing deployment receipt for `session_id`, or nil."
  @spec latest_for_session(String.t(), keyword()) :: attempt() | nil
  def latest_for_session(session_id, opts \\ []) when is_binary(session_id) do
    session_id
    |> receipts_for_session(opts)
    |> Enum.filter(&restart_attempt?/1)
    |> List.last()
  end

  @doc """
  Copies any undelivered `[Ontic: deploy]` inbox rows from earlier ended
  `:host_restarted` sessions in the same logical chain (chat agent, project
  thread, or worker ticket) into `new_session`, so a resumable session or a
  retry after a failed launch never loses its deploy receipt. Pass
  `skip_deploy_id:` when the new session's fresh handoff prompt already carries
  that specific deploy receipt so only that deploy's inbox row skips copying
  while still being marked delivered on launch success (any other pending
  deploy receipts in the chain are still copied). Returns `{source_row_ids,
  staged_row_ids}` so the caller can confirm delivery on success
  (`confirm_deploy_inbox_carry/1`) or remove staged copies on launch failure
  (`abort_deploy_inbox_carry/1`).
  """
  @spec stage_deploy_inbox_carry(Session.t(), keyword()) :: {[String.t()], [String.t()]}
  def stage_deploy_inbox_carry(session, opts \\ [])

  def stage_deploy_inbox_carry(%Session{id: new_id, kind: kind} = session, opts)
      when kind in [:chat, :worker] do
    skip_mid =
      case Keyword.get(opts, :skip_deploy_id) do
        did when is_binary(did) and did != "" -> receipt_message_id(did)
        _ -> nil
      end

    prev_ids = prior_chain_session_ids(session)

    if prev_ids == [] do
      {[], []}
    else
      rows =
        Repo.all(
          from r in Ontic.Runtime.Inbox.Row,
            where:
              r.session_id in ^prev_ids and r.by == :system and r.via == "deploy" and
                is_nil(r.delivered_at) and not is_nil(r.text),
            order_by: [asc: r.inserted_at]
        )

      Enum.reduce(rows, {[], []}, fn row, {sources, staged} ->
        if skip_mid != nil and row.message_id == skip_mid do
          {[row.id | sources], staged}
        else
          body = strip_system_header(row.text)

          case Inbox.put(new_id, %{
                 message_id: row.message_id,
                 by: :system,
                 from: %{via: "deploy"},
                 text: body
               }) do
            {:ok, copy} -> {[row.id | sources], [copy.id | staged]}
            :duplicate -> {[row.id | sources], staged}
          end
        end
      end)
    end
  end

  def stage_deploy_inbox_carry(_, _opts), do: {[], []}

  @doc "Marks previously staged source deploy inbox rows delivered once launch succeeds."
  @spec confirm_deploy_inbox_carry([String.t()]) :: :ok
  def confirm_deploy_inbox_carry(row_ids) when is_list(row_ids) do
    Enum.each(row_ids, &(:ok = Inbox.delivered!(&1)))
    :ok
  end

  def confirm_deploy_inbox_carry(_), do: :ok

  @doc "Deletes staged deploy inbox copies from a session whose launch failed."
  @spec abort_deploy_inbox_carry([String.t()]) :: :ok
  def abort_deploy_inbox_carry([]), do: :ok

  def abort_deploy_inbox_carry(row_ids) when is_list(row_ids) do
    Repo.delete_all(from r in Ontic.Runtime.Inbox.Row, where: r.id in ^row_ids)
    :ok
  end

  def abort_deploy_inbox_carry(_), do: :ok

  defp prior_chain_session_ids(%Session{id: new_id, kind: :worker, ticket_ref: ref})
       when is_binary(ref) do
    Repo.all(
      from s in Session,
        where:
          s.kind == :worker and s.ticket_ref == ^ref and s.id != ^new_id and
            s.status == :ended and s.end_reason == :host_restarted,
        select: s.id
    )
  end

  defp prior_chain_session_ids(%Session{id: new_id, kind: :chat, thread_id: tid})
       when is_binary(tid) do
    Repo.all(
      from s in Session,
        where:
          s.kind == :chat and s.thread_id == ^tid and s.id != ^new_id and
            s.status == :ended and s.end_reason == :host_restarted,
        select: s.id
    )
  end

  defp prior_chain_session_ids(%Session{id: new_id, kind: :chat, agent_id: aid, thread_id: nil})
       when is_binary(aid) do
    Repo.all(
      from s in Session,
        where:
          s.kind == :chat and s.agent_id == ^aid and is_nil(s.thread_id) and s.id != ^new_id and
            s.status == :ended and s.end_reason == :host_restarted,
        select: s.id
    )
  end

  defp prior_chain_session_ids(_), do: []

  ## Recovery coordination

  @doc """
  Holds `session`'s logical launch key and polls until the matching deployment
  attempt finishes or expires, then reconciles and launches/ends `session`.

  Called synchronously by `Ontic.Runtime.Recovery` after cleanup and reaping
  so the hold is active before `Recovery.boot/0` returns or unrelated requests
  can launch `session`.
  """
  @spec hold_and_watch(
          Session.t(),
          attempt(),
          (Session.t() -> {:ok, String.t()} | {:error, term()}),
          keyword()
        ) :: :ok
  def hold_and_watch(%Session{} = session, attempt, launcher, opts \\ [])
      when is_function(launcher, 1) do
    server = Keyword.get(opts, :server, __MODULE__)
    key = logical_key(session)
    callers = [self() | Process.get(:"$callers", [])]
    GenServer.call(server, {:hold_and_watch, key, session, attempt, launcher, opts, callers})
  end

  @doc """
  Resolves a terminal or expired deployment attempt immediately under the
  logical launch lock. Returns `:resumed` or `:host_restarted`.
  """
  @spec resolve(
          Session.t(),
          attempt(),
          (Session.t() -> {:ok, String.t()} | {:error, term()}),
          keyword()
        ) :: :resumed | :host_restarted
  def resolve(%Session{} = session, attempt, launcher, opts \\ [])
      when is_function(launcher, 1) do
    hold_key = Keyword.get(opts, :release_hold_key)
    key = logical_key(session)

    try do
      now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
      resumable_fn = Keyword.get(opts, :resumable?, &default_resumable?/1)
      serving_sha = Keyword.get_lazy(opts, :serving_sha, &serving_release_sha/0)
      lock_fn = Keyword.get(opts, :with_lock, &Runtime.with_launch_lock/2)

      lock_fn.(key, fn ->
        do_resolve(
          session.id,
          key,
          hold_key,
          attempt,
          launcher,
          now,
          resumable_fn,
          serving_sha,
          opts
        )
      end)
    after
      if hold_key, do: release_hold(hold_key)
      release_pre_hold(key)
    end
  end

  @doc "Logical Runtime key for a chat or worker session."
  @spec logical_key(Session.t()) :: term()
  def logical_key(%Session{kind: :worker, ticket_ref: ref}) when is_binary(ref),
    do: {:worker, ref}

  def logical_key(%Session{kind: :chat, thread_id: thread_id}) when is_binary(thread_id),
    do: {:thread, thread_id}

  def logical_key(%Session{kind: :chat, agent_id: agent_id}) when is_binary(agent_id),
    do: {:chat, agent_id}

  def logical_key(%Session{id: id}), do: {:session, id}

  ## Formatting

  @doc "Structured system message queued into the caller session's inbox."
  @spec message(attempt(), keyword()) :: String.t()
  def message(attempt, opts \\ []) do
    Enum.join([deployment_message(attempt, opts) | receipt_notes(attempt)], "\n")
  end

  defp deployment_message(attempt, opts) do
    short_id = String.slice(attempt.deploy_id, 0, 8)
    req = attempt.target_short_sha || attempt.release || "unknown"
    prev = attempt.prev_release || "none"
    log = log_path(attempt.deploy_id, opts) || "unavailable"

    case attempt.outcome do
      "verified" ->
        serving = attempt.running_sha || req

        pid_part =
          if attempt.verified_pid, do: " from launchd PID #{attempt.verified_pid}", else: ""

        tailnet = attempt.tailnet_smoke || "skipped"
        canary = attempt.protocol_canary || "unknown"

        promo_lines =
          cond do
            attempt.mode != "ship" ->
              ["This #{attempt.mode} deployment does not promote origin/live."]

            attempt.promotion == "promoted" ->
              ["Origin/live is already promoted to this release."]

            true ->
              [
                "Promotion to origin/live remains unconfirmed.",
                "Run bin/ontic-ship --promote-only #{attempt.deploy_id} to reconcile it."
              ]
          end

        ([
           "Deployment #{short_id} verified.",
           "Requested #{req}. Previously #{prev}.",
           "Serving #{serving}#{pid_part}.",
           "Local health passed. Tailnet smoke: #{tailnet}.",
           "Protocol canary: #{canary}.",
           "",
           if(!opts[:detached],
             do: "Your previous turn stopped during this deployment.",
             else: "The detached job finished."
           ),
           "The deployment is complete. Do not deploy it again.",
           ""
         ] ++
           promo_lines ++
           ["", "Job log at #{log}"])
        |> Enum.join("\n")

      "rolled_back" ->
        restored = attempt.rolled_back_to || prev

        pid_part =
          if attempt.verified_pid, do: " and verified PID #{attempt.verified_pid}", else: ""

        reason = attempt.message || "Verification failed."

        [
          "Deployment #{short_id} failed verification.",
          "Ontic restored #{restored}#{pid_part}.",
          "Reason: #{reason}",
          migrations_note(),
          "This deployment did not promote origin/live.",
          "",
          "Inspect the failed deployment before attempting another.",
          "Job log at #{log}"
        ]
        |> Enum.join("\n")

      "migration_failed" ->
        reason = attempt.message || "Database migration failed before switching releases."

        [
          "Deployment #{short_id} stopped: migration failed.",
          "Requested #{req}. Previously #{prev}.",
          "Reason: #{reason}",
          "Current release and serving process were not restarted. This deployment did not promote origin/live.",
          "",
          "Inspect the migration error before attempting another deployment.",
          "Job log at #{log}"
        ]
        |> Enum.join("\n")

      "failed" when attempt.code in [1, 75] ->
        Enum.join(
          [
            "Deployment #{short_id} stopped before switching releases.",
            "Requested #{req}. Previously #{prev}.",
            attempt.message,
            "Job log at #{log}"
          ],
          "\n"
        )

      "failed" ->
        reason = attempt.message || "Deployment failed without restoring a verified release."
        attempted = attempt.rollback_attempted_to

        attempt_line =
          if attempted,
            do: "Rollback to #{attempted} was attempted and did not verify.",
            else: "No verified rollback target was restored."

        [
          "Deployment #{short_id} failed (exit #{attempt.code || 4}).",
          "Requested #{req}. Previously #{prev}.",
          attempt_line,
          "Reason: #{reason}",
          "This deployment did not promote origin/live.",
          "",
          "Reconcile host state before attempting another deployment.",
          "Job log at #{log}"
        ]
        |> Enum.join("\n")

      _indeterminate ->
        reason =
          attempt.message ||
            "The deployment did not record a verified outcome before the deadline."

        [
          "Deployment #{short_id} ended with an unresolved outcome.",
          "Requested #{req}. Previously #{prev}.",
          "Reason: #{reason}",
          "Do not assume success or run another deployment until you inspect host state.",
          "Job log at #{log}"
        ]
        |> Enum.join("\n")
    end
  end

  defp receipt_notes(%{deploy_hold_check: "bypassed"} = attempt),
    do: [@override_note | rerun_summary(attempt)]

  defp receipt_notes(attempt), do: rerun_summary(attempt)

  defp rerun_summary(%{reruns: [_ | _] = tests}) do
    {passed, failed} = Enum.split_with(tests, & &1["passed"])

    for {result, [_ | _] = group} <- [{"passed", passed}, {"failed", failed}] do
      names =
        Enum.map_join(group, ", ", fn test ->
          ~s(#{test["module"]} #{test["name"]} [#{test["at"]}])
        end)

      "#{length(group)} #{result} on rerun. #{names}"
    end
  end

  defp rerun_summary(_), do: []

  @doc "System line shown in a thread while a deploy attempt for the session is still verifying."
  @spec verifying_line(map()) :: map()
  def verifying_line(%{deploy_id: deploy_id} = meta) when is_binary(deploy_id) do
    short_id = String.slice(deploy_id, 0, 8)
    req = meta[:target_sha] || meta[:release] || "new release"
    at = meta[:started_at] || DateTime.utc_now()

    %{
      id: "sys-" <> receipt_message_id(deploy_id),
      type: :system,
      icon: "hero-arrow-path-micro",
      tone: "quiet",
      text: "Deploy #{short_id} for #{req} is verifying. Waiting for the result before resuming.",
      at: at,
      turn_seq: meta[:turn_seq],
      caller_session: meta[:session_id],
      deploy_id: deploy_id,
      restarted?: true,
      verifying?: true
    }
  end

  @doc "Compact single-line summary for thread history (live and ended sessions)."
  @spec thread_line(attempt()) :: map()
  def thread_line(attempt) do
    short_id = String.slice(attempt.deploy_id, 0, 8)
    at = attempt.finished_at || attempt.started_at || DateTime.utc_now()
    req = attempt.target_short_sha || attempt.release || "unknown"

    {icon, tone, text} =
      case attempt.outcome do
        "verified" ->
          serving = attempt.running_sha || req
          pid_part = if attempt.verified_pid, do: " (PID #{attempt.verified_pid})", else: ""

          {"hero-check-circle-micro", "live",
           "Deploy #{short_id} verified #{Stamp.at(at)}: serving #{serving}#{pid_part}."}

        "rolled_back" ->
          restored = attempt.rolled_back_to || attempt.prev_release || "previous release"

          {"hero-arrow-uturn-left-micro", "turn",
           "Deploy #{short_id} failed verification #{Stamp.at(at)} and rolled back to #{restored}."}

        "migration_failed" ->
          {"hero-exclamation-triangle-micro", "turn",
           "Deploy #{short_id} for #{req} stopped #{Stamp.at(at)}: migration failed; previous release stayed live."}

        "failed" when attempt.deploy_hold_check == "held" ->
          {"hero-pause-circle-micro", "turn",
           "Deploy #{short_id} stopped on hold #{Stamp.at(at)} before switching releases."}

        "failed" ->
          {"hero-exclamation-triangle-micro", "stuck",
           "Deploy #{short_id} for #{req} failed #{Stamp.at(at)}. Inspect host state before retrying."}

        _other ->
          {"hero-exclamation-triangle-micro", "stuck",
           "Deploy #{short_id} for #{req} finished without a verified receipt #{Stamp.at(at)}."}
      end

    %{
      id: "sys-" <> receipt_message_id(attempt.deploy_id),
      type: :system,
      icon: icon,
      tone: tone,
      text: Enum.join([text | receipt_notes(attempt)], " "),
      at: at,
      turn_seq: attempt[:caller_turn_seq],
      caller_session: attempt[:caller_session],
      deploy_id: attempt.deploy_id,
      restarted?: restart_attempt?(attempt)
    }
  end

  @doc "Short context-handoff lines for fresh sessions starting after a failed or non-resumable deploy."
  @spec handoff_lines(attempt(), keyword()) :: [String.t()]
  def handoff_lines(attempt, opts \\ []) do
    short_id = String.slice(attempt.deploy_id, 0, 8)
    req = attempt.target_short_sha || attempt.release || "unknown"
    prev = attempt.prev_release || "none"
    log = log_path(attempt.deploy_id, opts)

    base =
      case attempt.outcome do
        "verified" ->
          serving = attempt.running_sha || req

          pid_part =
            if attempt.verified_pid, do: " (verified PID #{attempt.verified_pid})", else: ""

          promo =
            if attempt.mode == "ship" and attempt.promotion != "promoted",
              do:
                " Run `bin/ontic-ship --promote-only #{attempt.deploy_id}` to reconcile origin/live.",
              else: ""

          "Deploy #{short_id} (requested #{req}, previously #{prev}) verified serving #{serving}#{pid_part}.#{promo}"

        "rolled_back" ->
          restored = attempt.rolled_back_to || prev

          "Deploy #{short_id} (requested #{req}) failed verification and rolled back to #{restored}. #{migrations_note()} Inspect before retrying."

        _other ->
          "Deploy #{short_id} (requested #{req}, previously #{prev}) ended as #{attempt.outcome || "unresolved"}: #{attempt.message || "inspect host state before retrying"}."
      end

    lines = [base | receipt_notes(attempt)]
    if log, do: lines ++ ["Deploy job log: #{log}"], else: lines
  end

  # A SQLite ship puts its snapshot back unless the new release had answered.
  if Application.compile_env(:ontic, :db, :postgres) == :sqlite do
    defp migrations_note,
      do: "The job log says whether the database went back to its snapshot."
  else
    defp migrations_note, do: "Database migrations from the candidate remain applied."
  end

  ## GenServer implementation

  @impl GenServer
  def init(opts) do
    tid =
      case :ets.whereis(@table) do
        :undefined -> :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])
        existing -> existing
      end

    if Keyword.get(opts, :preload, false) and
         not :persistent_term.get({__MODULE__, :recovery_completed}, false) do
      try do
        do_preload_holds(tid, opts)
      rescue
        err ->
          Logger.warning("ShipReceipt pre-recovery hold preload failed: #{inspect(err)}")
      end
    end

    if Keyword.get(opts, :preload, false) do
      try do
        Health.record_boot()
      rescue
        err ->
          Logger.warning("ShipReceipt boot history recording failed: #{inspect(err)}")
      end

      send(self(), :notifications)
    end

    {:ok, %{table: tid, watches: %{}, resolving: %{}}}
  end

  @impl GenServer
  def handle_call(:reset, _from, state) do
    for {_key, watch} <- state.watches do
      if watch.timer, do: Process.cancel_timer(watch.timer)
    end

    :ets.delete_all_objects(state.table)
    {:reply, :ok, %{state | watches: %{}, resolving: %{}}}
  end

  def handle_call({:hold_and_watch, key, session, attempt, launcher, opts, callers}, _from, state) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    poll_ms = Keyword.get(opts, :poll_ms, @default_poll_ms)
    remaining_ms = remaining_deadline_ms(attempt, now)
    deadline_mono = System.monotonic_time(:millisecond) + remaining_ms

    meta = %{
      deploy_id: attempt.deploy_id,
      session_id: session.id,
      turn_seq: attempt.caller_turn_seq,
      release: attempt.release,
      target_sha: attempt.target_short_sha || attempt.target_sha,
      started_at: attempt.started_at || now,
      deadline_mono: deadline_mono
    }

    :ets.insert(state.table, {key, meta})

    state = cancel_watch(state, key)
    timer = Process.send_after(self(), {:poll, key}, poll_ms)

    watch = %{
      session: session,
      attempt: attempt,
      launcher: launcher,
      opts: opts,
      callers: callers,
      poll_ms: poll_ms,
      deadline_mono: deadline_mono,
      missing_job_count: 0,
      timer: timer
    }

    {:reply, :ok, put_in(state.watches[key], watch)}
  end

  @impl GenServer
  def handle_info(:notifications, state) do
    # Starting a session may call back into this server. Never wait on it here.
    {_pid, ref} =
      spawn_monitor(fn ->
        if Runtime.Recovery.ready?(), do: deliver_notifications([])
      end)

    {:noreply, Map.put(state, :notifications, ref)}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{notifications: ref} = state) do
    Process.send_after(self(), :notifications, to_timeout(second: 5))
    {:noreply, Map.delete(state, :notifications)}
  end

  def handle_info({:poll, key}, state) do
    case Map.get(state.watches, key) do
      nil ->
        {:noreply, state}

      watch ->
        case check_watch(watch) do
          {:resolve, resolved_attempt} ->
            state = drop_watch(state, key)
            opts = Keyword.put(watch.opts, :release_hold_key, key)

            # Run resolution outside the GenServer loop and monitor the worker
            # so any crash still releases the ETS hold cleanly.
            on_resolved = Keyword.get(watch.opts, :on_resolved)

            {_pid, ref} =
              spawn_monitor(fn ->
                if is_list(watch[:callers]) and watch.callers != [] do
                  Process.put(:"$callers", watch.callers)
                end

                outcome = resolve(watch.session, resolved_attempt, watch.launcher, opts)
                if is_function(on_resolved, 2), do: on_resolved.(watch.session.id, outcome)
              end)

            {:noreply, put_in(state.resolving[ref], key)}

          {:continue, updated_watch} ->
            timer = Process.send_after(self(), {:poll, key}, updated_watch.poll_ms)
            {:noreply, put_in(state.watches[key], %{updated_watch | timer: timer})}
        end
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.pop(state.resolving, ref) do
      {nil, _resolving} ->
        {:noreply, state}

      {key, resolving} ->
        if not Map.has_key?(state.watches, key), do: release_hold(key)
        {:noreply, %{state | resolving: resolving}}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # Restart recovery owns interrupted turns. A detached build can also fail
  # without a restart or finish after the submitting turn has already ended.
  @doc false
  def deliver_notifications(opts) do
    dir = ship_dir(opts)

    with {:ok, entries} <- File.ls(dir) do
      for "notify-" <> id = entry <- entries,
          {:ok, %{phase: "finished", caller_session: sid} = attempt} <- [load_attempt(id, opts)],
          is_binary(sid),
          is_binary(attempt.instance_id),
          attempt.instance_id == Keyword.get_lazy(opts, :instance_id, &local_instance_id/0),
          not held_session?(sid),
          %Session{kind: kind} = row when kind in [:chat, :worker] <- [Repo.get(Session, sid)],
          not held?(logical_key(row)) do
        mid = receipt_message_id(id)

        if notify_caller(row, attempt, mid, opts) in [:ok, :undeliverable] do
          File.rm(Path.join(dir, entry))
        end
      end
    end
  end

  defp notify_caller(row, attempt, mid, opts) do
    case Watches.target(row) do
      {:ok, target} ->
        if delivered_to_target?(target, mid, row.id) do
          :ok
        else
          deliver_to_target(target, row, attempt, mid, opts)
        end

      {:error, _} ->
        :undeliverable
    end
  end

  defp deliver_to_target({:thread, tid} = target, _row, attempt, mid, opts) do
    case Repo.get(Thread, tid) do
      nil ->
        :undeliverable

      %Thread{archived_at: %DateTime{}} ->
        :undeliverable

      %Thread{} = thread ->
        case Onward.where(target) do
          nil -> deliver_here(thread, target, attempt, mid, opts)
          place -> Onward.pass_on(place, target, text(attempt, opts), %{via: "deploy"}, mid)
        end
    end
  end

  defp deliver_to_target({:agent, aid} = target, _row, attempt, mid, opts) do
    case Agents.get(aid) do
      nil ->
        :undeliverable

      agent ->
        case Runtime.lookup({:chat, aid}) do
          sid when is_binary(sid) ->
            deliver_to_sid(sid, target, attempt, mid, opts)

          nil ->
            open_and_deliver_agent(agent, target, attempt, mid, opts)
        end
    end
  end

  defp deliver_to_target({:worker, ref} = target, row, attempt, mid, opts) do
    case Runtime.lookup({:worker, ref}) do
      sid when is_binary(sid) ->
        deliver_to_sid(sid, target, attempt, mid, opts)

      nil ->
        open_and_deliver_worker(ref, row, target, attempt, mid, opts)
    end
  end

  defp deliver_here(thread, target, attempt, mid, opts) do
    case Runtime.lookup({:thread, thread.id}) do
      sid when is_binary(sid) -> deliver_to_sid(sid, target, attempt, mid, opts)
      nil -> open_and_deliver_thread(thread, target, attempt, mid, opts)
    end
  end

  defp open_and_deliver_thread(%Thread{id: tid} = thread, target, attempt, mid, opts) do
    case newest_for_target(target) do
      %Session{status: status} = newest when status in [:running, :waiting] ->
        # Recovery or launch has not registered a live process yet; keep notify-<id> for retry.
        deliver_if_process_live(newest, target, attempt, mid, opts)

      %Session{status: status} = newest when status in [:idle, :starting] ->
        if newest.agent_id == thread.agent_id do
          case Runtime.wake_for_message(newest) do
            :unchanged ->
              deliver_if_process_live(newest, target, attempt, mid, opts)

            {:ok, sid} ->
              deliver_to_sid(sid, target, attempt, mid, opts)

            {:error, reason} when reason in [:no_thread, :not_resumable] ->
              start_fresh_thread(thread, target, attempt, mid, opts)

            {:error, reason} ->
              {:error, reason}
          end
        else
          # Thread switched pilot/agent while the old session sat idle; close the stale row and start fresh.
          end_stale_switched_thread_row(tid, newest)
          start_fresh_thread(thread, target, attempt, mid, opts)
        end

      %Session{status: :ended} = newest ->
        if resumable_for_thread?(newest, thread) do
          case Runtime.resume_for_message(newest) do
            {:ok, sid} ->
              deliver_to_sid(sid, target, attempt, mid, opts)

            {:error, :live} ->
              deliver_if_live({:thread, tid}, target, attempt, mid, opts)

            {:error, reason} when reason in [:deploy_verifying, :draining] ->
              {:error, reason}

            {:error, _reason} ->
              start_fresh_thread(thread, target, attempt, mid, opts)
          end
        else
          start_fresh_thread(thread, target, attempt, mid, opts)
        end

      nil ->
        start_fresh_thread(thread, target, attempt, mid, opts)
    end
  end

  defp open_and_deliver_agent(agent, target, attempt, mid, opts) do
    key = {:chat, agent.id}

    case newest_for_target(target) do
      %Session{status: status} = newest when status in [:running, :waiting] ->
        deliver_if_process_live(newest, target, attempt, mid, opts)

      %Session{status: status} = newest when status in [:idle, :starting] ->
        case Runtime.wake_for_message(newest) do
          :unchanged ->
            deliver_if_process_live(newest, target, attempt, mid, opts)

          {:ok, sid} ->
            deliver_to_sid(sid, target, attempt, mid, opts)

          {:error, reason} ->
            {:error, reason}
        end

      %Session{status: :ended} = newest ->
        if resumable_for_agent?(newest, agent) do
          case Runtime.resume_for_message(newest) do
            {:ok, sid} ->
              deliver_to_sid(sid, target, attempt, mid, opts)

            {:error, :live} ->
              deliver_if_live(key, target, attempt, mid, opts)

            {:error, reason} when reason in [:deploy_verifying, :draining] ->
              {:error, reason}

            {:error, _reason} ->
              start_fresh_agent(agent, target, attempt, mid, opts)
          end
        else
          start_fresh_agent(agent, target, attempt, mid, opts)
        end

      nil ->
        start_fresh_agent(agent, target, attempt, mid, opts)
    end
  end

  defp open_and_deliver_worker(ref, row, target, attempt, mid, opts) do
    key = {:worker, ref}

    case newest_for_target(target) do
      %Session{status: status} = newest when status in [:running, :waiting] ->
        deliver_if_process_live(newest, target, attempt, mid, opts)

      %Session{status: status} = newest when status in [:idle, :starting] ->
        case Runtime.wake_for_message(newest) do
          :unchanged ->
            deliver_if_process_live(newest, target, attempt, mid, opts)

          {:ok, sid} ->
            deliver_to_sid(sid, target, attempt, mid, opts)

          {:error, reason} ->
            {:error, reason}
        end

      %Session{status: :ended} = newest ->
        if newest.end_reason != :ended_by_owner and default_resumable?(newest) do
          case Runtime.resume_for_message(newest) do
            {:ok, sid} ->
              deliver_to_sid(sid, target, attempt, mid, opts)

            {:error, :live} ->
              deliver_if_live(key, target, attempt, mid, opts)

            {:error, reason} when reason in [:deploy_verifying, :draining] ->
              {:error, reason}

            {:error, reason} ->
              fallback_worker_starter(row, ref, attempt, mid, opts, {:error, reason})
          end
        else
          fallback_worker_starter(row, ref, attempt, mid, opts, {:error, :worker_ended})
        end

      nil ->
        fallback_worker_starter(row, ref, attempt, mid, opts, {:error, :worker_missing})
    end
  end

  defp fallback_worker_starter(row, ref, attempt, mid, opts, default_error) do
    starter_id = row.parent_session_id || worker_starter_session_id(ref)

    case starter_id && Repo.get(Session, starter_id) do
      %Session{kind: :chat} = starter ->
        notify_caller(starter, attempt, mid, opts)

      _ ->
        default_error
    end
  end

  defp worker_starter_session_id(ref) do
    Repo.one(
      from w in Worker,
        where: w.ticket_ref == ^ref,
        select: w.started_by_session_id,
        limit: 1
    )
  end

  defp start_fresh_thread(%Thread{id: tid, agent_id: aid}, target, attempt, mid, opts) do
    case Runtime.start_session(aid, kind: :chat, thread_id: tid) do
      {:ok, sid} ->
        deliver_to_sid(sid, target, attempt, mid, opts)

      {:error, :live} ->
        deliver_if_live({:thread, tid}, target, attempt, mid, opts)

      {:error, :archived} ->
        :undeliverable

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp start_fresh_agent(agent, target, attempt, mid, opts) do
    case Runtime.start_session(agent, kind: :chat) do
      {:ok, sid} ->
        deliver_to_sid(sid, target, attempt, mid, opts)

      {:error, :live} ->
        deliver_if_live({:chat, agent.id}, target, attempt, mid, opts)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp end_stale_switched_thread_row(tid, %Session{id: sid}) do
    Runtime.with_launch_lock({:thread, tid}, fn ->
      with nil <- Runtime.lookup({:thread, tid}),
           nil <- Runtime.whereis(sid),
           %Session{status: status} = existing when status in [:idle, :starting] <-
             Repo.get(Session, sid),
           nil <- Records.open_turn(sid) do
        Records.end_row!(existing, :harness_switched, DateTime.utc_now())
      else
        _ -> :ok
      end
    end)
  end

  defp deliver_if_process_live(row, target, attempt, mid, opts) do
    if Runtime.whereis(row.id) != nil do
      send_receipt(row, target, attempt, mid, opts)
    else
      {:error, :not_live}
    end
  end

  defp deliver_if_live(key, target, attempt, mid, opts) do
    case Runtime.lookup(key) do
      sid when is_binary(sid) -> deliver_to_sid(sid, target, attempt, mid, opts)
      nil -> {:error, :not_live}
    end
  end

  defp deliver_to_sid(sid, target, attempt, mid, opts) do
    case Repo.get(Session, sid) do
      %Session{} = row -> send_receipt(row, target, attempt, mid, opts)
      nil -> {:error, :not_live}
    end
  end

  defp delivered_to_target?(target, mid, source_session_id) do
    target_query = target_rows(target)

    Repo.exists?(
      from r in Inbox.Row,
        join: s in subquery(target_query),
        on: s.id == r.session_id,
        where:
          r.message_id == ^mid and
            (s.status != :ended or
               (not is_nil(r.delivered_at) and
                  (s.id != ^source_session_id or s.end_reason != :host_restarted)))
    )
  end

  defp newest_for_target(target) do
    Repo.one(
      from s in target_rows(target),
        order_by: [desc: s.inserted_at, desc: s.updated_at],
        limit: 1
    )
  end

  defp target_rows({:thread, tid}),
    do: from(s in Session, where: s.kind == :chat and s.thread_id == ^tid)

  defp target_rows({:agent, aid}),
    do: from(s in Session, where: s.kind == :chat and s.agent_id == ^aid and is_nil(s.thread_id))

  defp target_rows({:worker, ref}),
    do: from(s in Session, where: s.kind == :worker and s.ticket_ref == ^ref)

  defp resumable_for_thread?(%Session{} = row, %Thread{} = thread) do
    row.agent_id == thread.agent_id and
      row.end_reason not in [:harness_switched, :error, :crashed, :hung, :login_expired] and
      default_resumable?(row) and
      case {thread.harness, thread.profile} do
        {nil, _} ->
          case Agents.get(thread.agent_id) do
            nil -> false
            agent -> matches_agent_version?(row, agent)
          end

        {harness, profile} ->
          row.harness == harness and
            Ontic.Runtime.Profiles.same_login?(harness, row.profile, profile)
      end
  end

  defp resumable_for_agent?(%Session{} = row, agent) do
    row.agent_id == agent.id and
      row.end_reason not in [:harness_switched, :error, :crashed, :hung, :login_expired] and
      default_resumable?(row) and
      matches_agent_version?(row, agent)
  end

  defp matches_agent_version?(%Session{} = row, %{id: id, version: n}) do
    case Repo.get_by(Ontic.Agents.Version, agent_id: id, n: n) do
      %{harness: harness, profile: profile} ->
        row.harness == harness and
          Ontic.Runtime.Profiles.same_login?(harness, row.profile, profile)

      _ ->
        true
    end
  end

  defp receipt(attempt, opts),
    do:
      reconcile_serving_sha(
        attempt,
        Keyword.get_lazy(opts, :serving_sha, &serving_release_sha/0)
      )

  defp text(attempt, opts),
    do: attempt |> receipt(opts) |> message(Keyword.put(opts, :detached, true))

  defp send_receipt(row, target, attempt, mid, opts) do
    receipt = receipt(attempt, opts)
    text = message(receipt, Keyword.put(opts, :detached, true))

    with :ok <- Runtime.send_system(row.id, text, "deploy", mid) do
      if match?({:thread, _}, target) do
        {:thread, tid} = target
        _ = Threads.message_in(tid)
      end

      broadcast_resolved(row, receipt, :resumed)
      :ok
    end
  end

  defp cancel_watch(state, key) do
    case Map.pop(state.watches, key) do
      {%{timer: timer}, watches} when not is_nil(timer) ->
        Process.cancel_timer(timer)
        %{state | watches: watches}

      {_, watches} ->
        %{state | watches: watches}
    end
  end

  defp drop_watch(state, key), do: cancel_watch(state, key)

  defp release_hold(key) do
    case :ets.whereis(@table) do
      :undefined -> :ok
      tid -> :ets.delete(tid, key)
    end

    :ok
  end

  defp check_watch(watch) do
    attempt =
      case load_attempt(watch.attempt.deploy_id, watch.opts) do
        {:ok, fresh} -> fresh
        {:error, _} -> watch.attempt
      end

    cond do
      attempt.phase == "finished" ->
        {:resolve, attempt}

      attempt.phase == "abandoned" ->
        {:resolve, indeterminate(attempt, "Deployment submission was abandoned before starting.")}

      System.monotonic_time(:millisecond) >= watch.deadline_mono ->
        {:resolve,
         indeterminate(
           attempt,
           "Deployment did not record a terminal result before its verification deadline."
         )}

      true ->
        job_alive? = Keyword.get(watch.opts, :job_alive?, &default_job_alive?/1)

        if job_alive?.(attempt) do
          {:continue, %{watch | attempt: attempt, missing_job_count: 0}}
        else
          count = watch.missing_job_count + 1

          limit =
            if Map.get(attempt, :controller_managed, false),
              do:
                Keyword.get(
                  watch.opts,
                  :controller_missing_job_polls,
                  @controller_missing_job_polls
                ),
              else: Keyword.get(watch.opts, :missing_job_polls, @missing_job_polls)

          if count >= limit do
            {:resolve,
             indeterminate(
               attempt,
               "Detached deploy job exited without recording a terminal result."
             )}
          else
            {:continue, %{watch | attempt: attempt, missing_job_count: count}}
          end
        end
    end
  end

  defp do_resolve(
         session_id,
         key,
         hold_key,
         attempt,
         launcher,
         now,
         resumable_fn,
         serving_sha,
         opts
       ) do
    case Repo.get(Session, session_id) do
      %Session{status: status} = row when status != :ended ->
        cond do
          Runtime.lookup(key) != nil ->
            if hold_key, do: release_hold(hold_key)
            :resumed

          thread_archived?(row) ->
            if hold_key, do: release_hold(hold_key)
            Records.end_open_turn!(row, "host_restarted", now)
            Records.end_row!(row, :host_restarted, now)
            :host_restarted

          true ->
            reconciled = reconcile_serving_sha(attempt, serving_sha)

            if reconciled != attempt or reconciled.outcome == "indeterminate" do
              persist_reconciled(reconciled, opts)
            end

            attempt = reconciled
            receipt_text = message(attempt, opts)

            {:ok, _} =
              Repo.transaction(fn ->
                Records.end_open_turn!(row, "host_restarted", now)

                _ =
                  Inbox.put(row.id, %{
                    message_id: receipt_message_id(attempt.deploy_id),
                    by: :system,
                    from: %{
                      via: "deploy",
                      deploy_id: attempt.deploy_id,
                      outcome: attempt.outcome || "indeterminate"
                    },
                    text: receipt_text
                  })

                :ok
              end)

            if attempt.outcome == "verified" do
              clear_superseded_ship_holds(attempt)
            end

            fresh_row = Repo.get!(Session, row.id)

            # Release the hold while still holding Runtime's launch lock so
            # launcher.(fresh_row) is allowed and no third caller can sneak in.
            if hold_key, do: release_hold(hold_key)
            release_pre_hold(key)

            {result, active_row} =
              if launchable_outcome?(attempt) and resumable_fn.(fresh_row) do
                case launcher.(fresh_row) do
                  {:ok, _id} ->
                    {:resumed, fresh_row}

                  {:error, reason} ->
                    Logger.warning(
                      "ShipReceipt could not resume session #{fresh_row.id} after deploy #{attempt.deploy_id}: #{inspect(reason)}"
                    )

                    Records.end_row!(fresh_row, :host_restarted, now)
                    wake_fallback_after_end(fresh_row, attempt, opts)
                end
              else
                Records.end_row!(fresh_row, :host_restarted, now)
                wake_fallback_after_end(fresh_row, attempt, opts)
              end

            broadcast_resolved(fresh_row, active_row, attempt, result)
            result
        end

      _ended_or_missing ->
        if hold_key, do: release_hold(hold_key)
        :host_restarted
    end
  end

  defp wake_fallback_after_end(fresh_row, attempt, opts) do
    fresh_launcher = Keyword.get(opts, :fresh_launcher)

    cond do
      is_function(fresh_launcher, 1) ->
        case fresh_launcher.(fresh_row) do
          {:ok, new_id} ->
            active = Repo.get(Session, new_id) || fresh_row
            if active.id != fresh_row.id, do: broadcast_session_ended(fresh_row)
            {:resumed, active}

          {:error, reason} ->
            Logger.warning(
              "ShipReceipt fresh fallback failed for session #{fresh_row.id} after deploy #{attempt.deploy_id}: #{inspect(reason)}"
            )

            enqueue_notify_marker(attempt, opts)
            {:host_restarted, fresh_row}
        end

      fresh_row.kind == :chat and not thread_archived?(fresh_row) and
          Keyword.get(opts, :start_fresh_on_fallback, Runtime.Recovery.ready?()) ->
        case start_fresh_after_resolve(fresh_row, attempt, opts) do
          {:ok, new_row} ->
            broadcast_session_ended(fresh_row)
            {:resumed, new_row}

          {:error, reason} ->
            Logger.warning(
              "ShipReceipt could not start fresh replacement for session #{fresh_row.id} after deploy #{attempt.deploy_id}: #{inspect(reason)}"
            )

            enqueue_notify_marker(attempt, opts)
            {:host_restarted, fresh_row}
        end

      true ->
        enqueue_notify_marker(attempt, opts)
        {:host_restarted, fresh_row}
    end
  end

  defp start_fresh_after_resolve(%Session{thread_id: tid} = row, attempt, opts)
       when is_binary(tid) do
    case Repo.get(Thread, tid) do
      %Thread{archived_at: nil, agent_id: aid} ->
        start_and_deliver_fresh(
          fn -> Runtime.start_session(aid, kind: :chat, thread_id: tid) end,
          {:thread, tid},
          row,
          attempt,
          opts
        )

      _ ->
        {:error, :archived}
    end
  end

  defp start_fresh_after_resolve(%Session{agent_id: aid} = row, attempt, opts)
       when is_binary(aid) do
    start_and_deliver_fresh(
      fn -> Runtime.start_session(aid, kind: :chat) end,
      {:agent, aid},
      row,
      attempt,
      opts
    )
  end

  defp start_fresh_after_resolve(_row, _attempt, _opts), do: {:error, :unsupported}

  defp start_and_deliver_fresh(starter, target, _prev_row, attempt, opts) do
    with {:ok, new_id} <- starter.(),
         %Session{} = new_row <- Repo.get(Session, new_id),
         mid = receipt_message_id(attempt.deploy_id),
         text = message(attempt, opts),
         :ok <- Runtime.send_system(new_row.id, text, "deploy", mid) do
      if match?({:thread, _}, target) do
        {:thread, tid} = target
        _ = Threads.message_in(tid)
      end

      {:ok, new_row}
    else
      nil -> {:error, :not_live}
      {:error, reason} -> {:error, reason}
    end
  end

  defp enqueue_notify_marker(%{deploy_id: deploy_id}, opts) when is_binary(deploy_id) do
    dir = ship_dir(opts)
    _ = File.mkdir_p(dir)
    _ = File.touch(Path.join(dir, "notify-" <> deploy_id))
    :ok
  end

  defp enqueue_notify_marker(_, _opts), do: :ok

  defp broadcast_session_ended(%Session{id: id}) do
    Phoenix.PubSub.broadcast(Ontic.PubSub, Runtime.topic(id), {:session, id, {:status, :ended}})
    :ok
  rescue
    _ -> :ok
  end

  defp launchable_outcome?(%{phase: "finished", outcome: outcome})
       when outcome in ["verified", "rolled_back", "failed", "migration_failed"],
       do: true

  defp launchable_outcome?(_), do: false

  defp clear_superseded_ship_holds(%{outcome: "verified"} = attempt) do
    case attempt.running_sha || attempt.target_sha do
      sha when is_binary(sha) and sha != "" ->
        Asks.withdraw_superseded_ship_holds(serving_sha: sha)

      _ ->
        []
    end
  rescue
    error ->
      Logger.warning(
        "ShipReceipt could not clear superseded ship holds after deploy #{attempt.deploy_id}: #{Exception.message(error)}"
      )

      []
  catch
    kind, reason ->
      Logger.warning(
        "ShipReceipt caught #{kind} clearing superseded ship holds after deploy #{attempt.deploy_id}: #{inspect(reason)}"
      )

      []
  end

  defp clear_superseded_ship_holds(_attempt), do: []

  # When running from a release (RELEASE_ROOT set), ensure the terminal receipt's
  # claimed serving SHA is present, at least 7 chars, and matches this BEAM's SHA.
  defp reconcile_serving_sha(%{outcome: outcome, running_sha: running} = attempt, serving_sha)
       when outcome in ["verified", "rolled_back"] and is_binary(serving_sha) and
              serving_sha not in ["", "dev"] do
    cond do
      not is_binary(running) or byte_size(running) < 7 ->
        indeterminate(
          attempt,
          "Receipt omitted a valid serving SHA while this running release is #{serving_sha}."
        )

      String.starts_with?(running, serving_sha) or String.starts_with?(serving_sha, running) ->
        attempt

      true ->
        indeterminate(
          attempt,
          "Receipt reports serving #{running}, but this running release is #{serving_sha}."
        )
    end
  end

  defp reconcile_serving_sha(attempt, _serving_sha), do: attempt

  defp receipt_message_id(deploy_id), do: "ship-" <> deploy_id

  defp restart_attempt?(%{phase: "abandoned"}), do: false
  defp restart_attempt?(%{outcome: "migration_failed"}), do: false
  defp restart_attempt?(%{code: code}) when code in [1, 2, 75], do: false
  defp restart_attempt?(_), do: true

  defp strip_system_header("[Ontic: " <> rest) do
    case String.split(rest, "]\n\n", parts: 2) do
      [_header, body] -> body
      _ -> "[Ontic: " <> rest
    end
  end

  defp strip_system_header(text), do: text

  defp indeterminate(attempt, reason) do
    %{
      attempt
      | phase: "finished",
        outcome: "indeterminate",
        code: attempt.code || 4,
        message: reason,
        finished_at: attempt.finished_at || DateTime.utc_now()
    }
  end

  defp thread_archived?(%Session{thread_id: thread_id}) when is_binary(thread_id) do
    case Repo.get(Thread, thread_id) do
      %Thread{archived_at: %DateTime{}} -> true
      _ -> false
    end
  end

  defp thread_archived?(_), do: false

  defp default_resumable?(%Session{} = row) do
    row.harness_session_id != nil and Ontic.Harness.module(row.harness).resumable?(row.pointer)
  end

  defp remaining_deadline_ms(attempt, now) do
    deadline =
      attempt.deadline_at ||
        case attempt.started_at do
          %DateTime{} = started -> DateTime.add(started, @default_deadline_seconds, :second)
          _ -> DateTime.add(now, @default_deadline_seconds, :second)
        end

    max(DateTime.diff(deadline, now, :millisecond), 0)
  end

  defp classify_attempt(nil, _now), do: :none
  defp classify_attempt(%{phase: "finished"} = attempt, _now), do: {:terminal, attempt}

  defp classify_attempt(%{phase: phase} = attempt, now) when phase in @nonterminal_phases do
    if remaining_deadline_ms(attempt, now) <= 0 do
      {:expired,
       indeterminate(
         attempt,
         "Deployment deadline passed before a terminal result was recorded."
       )}
    else
      {:pending, attempt}
    end
  end

  defp classify_attempt(_other, _now), do: :none

  defp session_turn_seq(session_id) do
    case Records.open_turn(session_id) do
      %{seq: seq} ->
        seq

      nil ->
        case Records.last_turn(session_id) do
          %{seq: seq, stop_reason: "host_restarted"} -> seq
          %{seq: seq, ended_at: nil} -> seq
          _ -> nil
        end
    end
  end

  defp local_instance_id do
    case Instances.Config.get(:id) do
      id when is_binary(id) and id != "" ->
        id

      _ ->
        try do
          case Instances.local!() do
            %{id: id} when is_binary(id) -> id
            _ -> nil
          end
        rescue
          _ -> nil
        end
    end
  end

  defp instance_matches?(nil, _local), do: true
  defp instance_matches?(_attempt_id, nil), do: true
  defp instance_matches?(id, id), do: true
  defp instance_matches?(_, _), do: false

  defp serving_release_sha do
    with root when is_binary(root) <- System.get_env("RELEASE_ROOT"),
         {:ok, json} <- :file.read_file(Path.join(root, "share/release.json"), [:raw]),
         {:ok, %{"sha" => sha}} when is_binary(sha) <- Jason.decode(json) do
      sha
    else
      _ -> nil
    end
  end

  defp default_job_alive?(attempt) do
    cond do
      is_integer(attempt.job_pid) and attempt.job_pid > 0 ->
        match?(
          {:ok, {_out, 0}},
          Cmd.run_leaf("kill", ["-0", Integer.to_string(attempt.job_pid)],
            timeout: 2_000,
            stderr_to_stdout: true
          )
        )

      true ->
        # Check launchctl only when job_pid has not been written yet (PREPARED).
        uid =
          case Cmd.run_leaf("id", ["-u"], timeout: 2_000, stderr_to_stdout: true) do
            {:ok, {out, 0}} -> String.trim(out)
            _ -> ""
          end

        if uid != "" do
          case Cmd.run_leaf(
                 "launchctl",
                 ["print", "gui/#{uid}/#{Ontic.Compat.HostDefaults.ship_label()}"],
                 timeout: 2_000,
                 stderr_to_stdout: true
               ) do
            {:ok, {out, 0}} -> out =~ ~r/\bpid\s*=\s*\d+/
            _ -> false
          end
        else
          false
        end
    end
  rescue
    _ -> false
  end

  defp do_preload_holds(tid, opts) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

    rows =
      Repo.all(
        from s in Session,
          where: s.status != :ended and s.kind in [:chat, :worker]
      )

    Enum.reduce(rows, 0, fn row, count ->
      case match_session(row, Keyword.put_new(opts, :now, now)) do
        {state, attempt} when state in [:pending, :terminal, :expired] ->
          key = logical_key(row)

          meta = %{
            deploy_id: attempt.deploy_id,
            session_id: row.id,
            turn_seq: attempt.caller_turn_seq,
            release: attempt.release,
            target_sha: attempt.target_short_sha || attempt.target_sha,
            started_at: attempt.started_at || now,
            deadline_mono:
              System.monotonic_time(:millisecond) + remaining_deadline_ms(attempt, now),
            pre_recovery: true
          }

          :ets.insert_new(tid, {key, meta})
          count + 1

        :none ->
          count
      end
    end)
  end

  defp release_pre_hold(key) do
    case :ets.whereis(@table) do
      :undefined ->
        :ok

      tid ->
        case :ets.lookup(tid, key) do
          [{^key, %{pre_recovery: true}}] -> :ets.delete(tid, key)
          _ -> :ok
        end
    end

    :ok
  end

  defp broadcast_resolved(%Session{} = session, attempt, result),
    do: broadcast_resolved(session, session, attempt, result)

  defp broadcast_resolved(%Session{} = session, %Session{} = active_session, attempt, result) do
    Phoenix.PubSub.broadcast(
      Ontic.PubSub,
      topic(session.id),
      {:ship_receipt, session.id, attempt, result}
    )

    case result do
      :host_restarted ->
        # Notify Workers.Server and any session listeners that the held row ended.
        Phoenix.PubSub.broadcast(
          Ontic.PubSub,
          Runtime.topic(session.id),
          {:session, session.id, {:status, :ended}}
        )

      :resumed ->
        # Notify open ThreadLive tabs waiting on the thread topic to attach.
        if t = thread_topic(active_session) do
          Phoenix.PubSub.broadcast(Ontic.PubSub, t, {:thread, t, {:session, active_session.id}})
        end
    end

    :ok
  rescue
    _ -> :ok
  end

  defp thread_topic(%Session{kind: :worker, ticket_ref: ref}) when is_binary(ref),
    do: Ontic.Env.test_topic("thread:worker:" <> ref)

  defp thread_topic(%Session{kind: :chat, thread_id: tid}) when is_binary(tid),
    do: Ontic.Env.test_topic("thread:project:" <> tid)

  defp thread_topic(%Session{kind: :chat, agent_id: aid}) when is_binary(aid),
    do: Ontic.Env.test_topic("thread:chat:" <> aid)

  defp thread_topic(_), do: nil

  defp ensure_real_dir(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} -> :ok
      {:ok, %File.Stat{}} -> {:error, :not_a_directory}
      {:error, reason} -> {:error, reason}
    end
  end

  defp persist_reconciled(attempt, opts) do
    attempts_dir = Path.join(ship_dir(opts), "attempts")
    attempt_dir = Path.join(attempts_dir, attempt.deploy_id)

    with {:ok, _uuid} <- Ecto.UUID.cast(attempt.deploy_id),
         :ok <- ensure_real_dir(attempts_dir),
         :ok <- ensure_real_dir(attempt_dir) do
      payload = %{
        "version" => 1,
        "deploy_id" => attempt.deploy_id,
        "phase" => "finished",
        "outcome" => attempt.outcome || "indeterminate",
        "code" => attempt.code || 4,
        "message" => attempt.message,
        "finished_at" => DateTime.to_iso8601(attempt.finished_at || DateTime.utc_now())
      }

      tmp = Path.join(attempt_dir, ".reconciled.json.tmp.#{System.unique_integer([:positive])}")
      dest = Path.join(attempt_dir, "reconciled.json")

      with :ok <- File.write(tmp, Jason.encode!(payload) <> "\n"),
           :ok <- File.chmod(tmp, 0o600),
           :ok <- File.rename(tmp, dest) do
        :ok
      else
        err ->
          _ = File.rm(tmp)
          err
      end
    else
      _ -> :ok
    end
  end

  ## JSON reading & strict validation

  defp read_and_validate(path, expected_deploy_id) do
    with {:ok, %File.Stat{type: :regular}} <- File.lstat(path),
         {:ok, bytes} <- Disk.read_bounded(path, @max_state_bytes),
         {:ok, %{} = map} <- decode_json(bytes),
         {:ok, attempt} <- validate_record(map, expected_deploy_id) do
      {:ok, path |> overlay_reconciled(attempt) |> then(&overlay_promotion(path, &1))}
    else
      {:ok, %File.Stat{}} -> {:error, :not_regular}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_record}
    end
  end

  defp decode_json(bytes) do
    case Jason.decode(bytes) do
      {:ok, %{} = map} -> {:ok, map}
      _ -> {:error, :invalid_json}
    end
  end

  defp overlay_reconciled(state_path, attempt) do
    rec_path = Path.join(Path.dirname(state_path), "reconciled.json")

    with {:ok, %File.Stat{type: :regular}} <- File.lstat(rec_path),
         {:ok, bytes} <- Disk.read_bounded(rec_path, 4_096),
         {:ok, %{"version" => 1, "deploy_id" => deploy_id} = map}
         when deploy_id == attempt.deploy_id <- decode_json(bytes),
         {:ok, outcome} when is_binary(outcome) <- optional_outcome(map["outcome"]),
         {:ok, finished_at} <- optional_datetime(map["finished_at"]) do
      %{
        attempt
        | phase: "finished",
          outcome: outcome,
          code: optional_int(map["code"]) || attempt.code || 4,
          message: sanitize_message(map["message"]) || attempt.message,
          finished_at: finished_at || attempt.finished_at,
          rolled_back_to: if(outcome == "rolled_back", do: attempt.rolled_back_to, else: nil),
          promotion: if(outcome == "verified", do: attempt.promotion, else: nil)
      }
    else
      _ -> attempt
    end
  end

  defp overlay_promotion(state_path, %{outcome: "verified"} = attempt) do
    promo_path = Path.join(Path.dirname(state_path), "promotion.json")

    with {:ok, %File.Stat{type: :regular}} <- File.lstat(promo_path),
         {:ok, bytes} <- Disk.read_bounded(promo_path, 4_096),
         {:ok, %{"status" => status}} when is_binary(status) <- decode_json(bytes) do
      %{attempt | promotion: optional_short_string(status, 32)}
    else
      _ -> attempt
    end
  end

  defp overlay_promotion(_state_path, attempt), do: attempt

  defp validate_record(map, expected_deploy_id) do
    with 1 <- map["version"],
         ^expected_deploy_id <- map["deploy_id"],
         phase when phase in @valid_phases <- map["phase"],
         mode when mode in @valid_modes <- map["mode"] || "ship",
         {:ok, caller_session} <- optional_uuid(map["caller_session"]),
         {:ok, instance_id} <- optional_uuid(map["instance_id"]),
         {:ok, caller_turn_seq} <- optional_pos_int(map["caller_turn_seq"]),
         {:ok, outcome} <- optional_outcome(map["outcome"]),
         {:ok, started_at} <- optional_datetime(map["started_at"]),
         {:ok, deadline_at} <- optional_datetime(map["deadline_at"]),
         {:ok, finished_at} <- optional_datetime(map["finished_at"]) do
      {:ok,
       %{
         deploy_id: expected_deploy_id,
         version: 1,
         mode: mode,
         phase: phase,
         deploy_hold_check: optional_short_string(map["deploy_hold_check"], 16),
         instance_id: instance_id,
         source_boot_id: optional_short_string(map["source_boot_id"], 128),
         caller_session: caller_session,
         caller_turn_seq: caller_turn_seq,
         release: optional_short_string(map["release"], 64),
         target_sha: optional_short_string(map["target_sha"], 64),
         target_short_sha: optional_short_string(map["target_short_sha"], 32),
         prev_release: optional_short_string(map["prev_release"], 64),
         prev_sha: optional_short_string(map["prev_sha"], 64),
         old_pid: optional_int(map["old_pid"]),
         controller_managed: map["controller_managed"] == true,
         job_pid: optional_int(map["job_pid"]),
         running_sha: optional_short_string(map["running_sha"], 64),
         verified_pid: optional_int(map["verified_pid"]),
         code: optional_int(map["code"]),
         outcome: outcome,
         rolled_back_to: optional_short_string(map["rolled_back_to"], 64),
         rollback_attempted_to: optional_short_string(map["rollback_attempted_to"], 64),
         protocol_canary: optional_short_string(map["protocol_canary"], 160),
         tailnet_smoke: optional_short_string(map["tailnet_smoke"], 200),
         promotion: optional_short_string(map["promotion"], 32),
         message: sanitize_message(map["base_message"] || map["message"]),
         reruns: rerun_records(map["reruns"]),
         started_at: started_at,
         deadline_at: deadline_at,
         finished_at: finished_at
       }}
    else
      _ -> {:error, :invalid_record}
    end
  end

  defp optional_uuid(nil), do: {:ok, nil}
  defp optional_uuid(""), do: {:ok, nil}

  defp optional_uuid(val) when is_binary(val) do
    case Ecto.UUID.cast(val) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :invalid_uuid}
    end
  end

  defp optional_uuid(_), do: {:error, :invalid_uuid}

  defp optional_pos_int(nil), do: {:ok, nil}
  defp optional_pos_int(n) when is_integer(n) and n > 0, do: {:ok, n}
  defp optional_pos_int(_), do: {:error, :invalid_int}

  defp optional_int(n) when is_integer(n), do: n
  defp optional_int(_), do: nil

  defp optional_outcome(nil), do: {:ok, nil}
  defp optional_outcome(val) when val in @valid_outcomes, do: {:ok, val}
  defp optional_outcome(_), do: {:error, :invalid_outcome}

  defp optional_datetime(nil), do: {:ok, nil}
  defp optional_datetime(""), do: {:ok, nil}

  defp optional_datetime(val) when is_binary(val) do
    case DateTime.from_iso8601(val) do
      {:ok, dt, _offset} -> {:ok, dt}
      _ -> {:error, :invalid_datetime}
    end
  end

  defp optional_datetime(_), do: {:error, :invalid_datetime}

  defp optional_short_string(val, max) when is_binary(val) do
    trimmed = val |> String.replace(~r/[\x00-\x1f\x7f]/u, " ") |> String.trim()
    if trimmed == "", do: nil, else: String.slice(trimmed, 0, max)
  end

  defp optional_short_string(_, _max), do: nil

  defp rerun_records(records) when is_list(records) and length(records) <= 5 do
    for %{"passed" => passed, "module" => mod, "name" => name, "at" => at} <- records,
        is_boolean(passed) and is_binary(mod) and is_binary(name) and is_binary(at) do
      %{
        "passed" => passed,
        "module" => clean_label(mod),
        "name" => clean_label(name),
        "at" => clean_label(at)
      }
    end
  end

  defp rerun_records(_), do: []

  defp clean_label(label), do: String.replace(label, ~r/[\x00-\x1f\x7f]/u, " ")

  defp sanitize_message(val), do: optional_short_string(val, @max_message_chars)
end
