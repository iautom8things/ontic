defmodule Ontic.Flows do
  @moduledoc """
  Durable, crash-proof, Oban-backed multi-stage orchestration engine.

  Postgres (`flow_runs` and `flow_steps`) is the single source of truth;
  `Ontic.Flows.Reducer` computes transitions purely with zero IO; short
  transactional `Ontic.Jobs.FlowAdvance` jobs on `:orchestration` serialize
  transitions per run via `Ontic.Repo.advisory_lock!("flow_run:" <> run_id)`
  and dispatch steps outside the lock; `reconcile_stuck/1` (wired into
  `Ontic.Jobs.ReliabilitySweep`) heals stranded runs and harvests completed
  helper sessions (`sessions.council_answer_text` or harness history) after
  crashes or restarts.
  """

  import Ecto.Query, only: [dynamic: 2, from: 2]

  require Logger

  alias Ontic.{Agents, Domains, Helpers, Pending, Repo, Runtime}
  alias Ontic.Flows.{Reducer, Run, Step}
  alias Ontic.Harness.Models
  alias Ontic.Helpers.Open
  alias Ontic.Jobs.FlowAdvance
  alias Ontic.Projects.Project
  alias Ontic.Runtime.{Inbox, Records}
  alias Ontic.Safety.AskFirst
  alias Ontic.Sessions.Session
  alias Ontic.Watches.Deliver

  @max_steps 40
  @max_summary_output 4_000
  @incomplete_job_states ~w(available scheduled executing retryable)
  @topic "flows"
  @live_topic "flows:live"
  @live Ontic.Flows.Live
  @max_goal 140

  @doc "PubSub topic for live flow run and step changes (`{:flow_changed, run_id}`)."
  @spec topic() :: String.t()
  def topic, do: Ontic.Env.test_topic(@topic)

  @doc """
  PubSub topic for what running steps do (`{:flow_activity, run_id}`), at most
  one message a second for each step. Nothing in the database changed, so a
  reader calls `activity/1` and queries nothing.
  """
  @spec live_topic() :: String.t()
  def live_topic, do: Ontic.Env.test_topic(@live_topic)

  @doc """
  What the running steps of `flows` do now, by session id: the bare name of the
  step's latest tool and how many it used since its watcher started. Never a
  tool's input. A step whose watcher is gone has no entry.
  """
  @spec activity([map()]) :: %{
          String.t() => %{tool: String.t() | nil, tools: non_neg_integer()}
        }
  def activity(flows) do
    for %{steps: steps} when is_list(steps) <- flows,
        %{status: :running, session_id: id} when is_binary(id) <- steps,
        {_watcher, doing} <- Registry.lookup(@live, id),
        into: %{},
        do: {id, doing}
  end

  @doc "Deterministic inbox message id for a flow's completion/failure wake."
  @spec completion_message_id(String.t()) :: String.t()
  def completion_message_id(run_id) when is_binary(run_id), do: "flow-done:" <> run_id

  @doc """
  Creates a flow run, its steps, and its initial `Ontic.Jobs.FlowAdvance` job
  inside a single Postgres transaction.
  """
  @spec start_run(map(), keyword()) :: {:ok, Run.t()} | {:error, term()}
  def start_run(attrs, _opts \\ []) when is_map(attrs) do
    with {:ok, title} <- validate_title(fetch_attr(attrs, :title)),
         {:ok, goal} <- validate_goal(fetch_attr(attrs, :goal), "goal"),
         {:ok, mode} <- validate_mode(fetch_attr(attrs, :mode)),
         {:ok, domain} <- validate_domain(fetch_attr(attrs, :domain)),
         {:ok, raw_steps} <- validate_steps(fetch_attr(attrs, :steps), mode),
         {:ok, project_id} <- validate_optional_uuid(fetch_attr(attrs, :project_id), "project_id"),
         {:ok, parent_thread_id} <-
           validate_optional_uuid(fetch_attr(attrs, :parent_thread_id), "parent_thread_id"),
         {:ok, parent_session_id} <-
           validate_optional_uuid(fetch_attr(attrs, :parent_session_id), "parent_session_id"),
         {:ok, initial_context} <- validate_context(fetch_attr(attrs, :context)),
         {:ok, screened_title} <- screen_text(title),
         {:ok, screened_goal} <- screen_text(goal),
         {:ok, screened_steps} <- screen_step_inputs(raw_steps) do
      definition = %{
        "goal" => screened_goal,
        "mode" => Atom.to_string(mode),
        "steps" =>
          Enum.map(screened_steps, fn s ->
            %{
              "name" => s.name,
              "goal" => s.goal,
              "stage_index" => s.stage_index,
              "role" => s.role,
              "harness" => s.harness,
              "max_attempts" => s.max_attempts
            }
          end)
      }

      run_attrs = %{
        project_id: project_id,
        parent_thread_id: parent_thread_id,
        parent_session_id: parent_session_id,
        domain: domain,
        title: screened_title,
        mode: mode,
        status: :queued,
        definition: definition,
        context: initial_context,
        current_stage: 0
      }

      case Repo.transaction(fn ->
             run =
               %Run{}
               |> Run.changeset(run_attrs)
               |> Repo.insert!()

             steps =
               Enum.map(screened_steps, fn step_attrs ->
                 %Step{}
                 |> Step.changeset(
                   Map.merge(step_attrs, %{flow_run_id: run.id, status: :pending})
                 )
                 |> Repo.insert!()
               end)

             FlowAdvance.enqueue!(run.id)
             %{run | steps: steps}
           end) do
        {:ok, %Run{} = run} ->
          broadcast_change(run.id)
          {:ok, run}

        error ->
          error
      end
    end
  end

  @doc "Fetches a flow run with its steps ordered deterministically, or `nil`."
  @spec get_run(String.t() | term()) :: Run.t() | nil
  def get_run(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        case Repo.get(Run, uuid) do
          nil -> nil
          run -> %{run | steps: ordered_steps(run.id)}
        end

      :error ->
        nil
    end
  end

  def get_run(_other), do: nil

  @doc """
  Lists flow runs filtered by `:status` (`:active`, status atom/string, or list),
  `:parent_thread_id`, `:parent_session_id`, `:project_id`, `:domain`, and
  `:limit` (1..100, default 20).
  """
  @spec list_runs(keyword() | map()) :: [Run.t()]
  def list_runs(filters \\ []) do
    filters = if is_map(filters), do: Map.to_list(filters), else: filters
    limit = filters |> Keyword.get(:limit, 20) |> normalize_limit(20, 100)

    query =
      from(r in Run,
        order_by: [desc: r.inserted_at, asc: r.title],
        limit: ^limit
      )
      |> apply_status_filter(Keyword.get(filters, :status))
      |> apply_uuid_filter(:parent_thread_id, Keyword.get(filters, :parent_thread_id))
      |> apply_uuid_filter(:parent_session_id, Keyword.get(filters, :parent_session_id))
      |> apply_uuid_filter(:project_id, Keyword.get(filters, :project_id))
      |> apply_domain_filter(Keyword.get(filters, :domain))

    runs = Repo.all(query)
    preload_ordered_steps(runs)
  end

  @doc """
  Lists active and recent flow runs associated with `thread_id` (and optional
  `:session_ids` / `:project_id` fallbacks for canonical PM chats without a
  thread record), ordered active-first then newest-first with ordered steps
  preloaded.
  """
  @spec for_thread(String.t() | nil, keyword()) :: [Run.t()]
  def for_thread(thread_id, opts \\ []) do
    limit = opts |> Keyword.get(:limit, 10) |> normalize_limit(10, 50)
    status = Keyword.get(opts, :status)
    session_ids = opts |> Keyword.get(:session_ids, []) |> cast_uuid_list()
    project_id = cast_optional_uuid(Keyword.get(opts, :project_id))

    thread_uuid =
      case thread_id do
        nil -> :none
        id when is_binary(id) -> cast_uuid(id, :invalid)
        _ -> {:error, :invalid}
      end

    case {thread_uuid, session_ids, project_id} do
      {{:error, :invalid}, [], nil} ->
        []

      {:none, [], nil} ->
        []

      {tid_res, sids, pid} ->
        tid =
          case tid_res do
            {:ok, uuid} -> uuid
            _ -> nil
          end

        scope = thread_scope_dynamic(tid, sids, pid)

        if is_nil(scope) do
          []
        else
          from(r in Run,
            where: ^scope,
            order_by: [
              asc: fragment("CASE WHEN ? IN ('running', 'queued') THEN 0 ELSE 1 END", r.status),
              desc: r.inserted_at,
              asc: r.title
            ],
            limit: ^limit
          )
          |> apply_status_filter(status)
          |> Repo.all()
          |> preload_ordered_steps()
        end
    end
  end

  @doc """
  Returns active (`:queued` / `:running`) flow run counts, optionally scoped by
  `:domain` (`:work`, `:personal`, `:all`) and `:project_id`.
  """
  @spec active_counts(keyword() | map()) :: %{
          total: non_neg_integer(),
          queued: non_neg_integer(),
          running: non_neg_integer(),
          by_project: %{String.t() => non_neg_integer()},
          by_thread: %{String.t() => non_neg_integer()}
        }
  def active_counts(opts \\ []) do
    opts = if is_map(opts), do: Map.to_list(opts), else: opts

    rows =
      from(r in Run,
        where: r.status in ^Run.active_statuses(),
        select: {r.status, r.project_id, r.parent_thread_id}
      )
      |> apply_domain_filter(Keyword.get(opts, :domain))
      |> apply_uuid_filter(:project_id, Keyword.get(opts, :project_id))
      |> Repo.all()

    Enum.reduce(
      rows,
      %{total: 0, queued: 0, running: 0, by_project: %{}, by_thread: %{}},
      fn {status, project_id, thread_id}, acc ->
        acc =
          acc
          |> Map.update!(:total, &(&1 + 1))
          |> Map.update!(status, &(&1 + 1))

        acc =
          if is_binary(project_id),
            do: update_in(acc, [:by_project, project_id], &((&1 || 0) + 1)),
            else: acc

        if is_binary(thread_id),
          do: update_in(acc, [:by_thread, thread_id], &((&1 || 0) + 1)),
          else: acc
      end
    )
  end

  @doc "The reason on a flow run that the owner stopped."
  @spec owner_reason() :: String.t()
  def owner_reason, do: "Cancelled by owner"

  @doc """
  Cancels an active flow run, marking pending and running steps `:cancelled`
  under the run's advisory lock and best-effort stopping any live step sessions.
  """
  @spec cancel_run(String.t(), String.t() | nil) :: {:ok, Run.t()} | {:error, term()}
  def cancel_run(run_id, reason \\ nil) when is_binary(run_id) do
    with {:ok, uuid} <- cast_uuid(run_id, :not_found),
         {:ok, screened_reason} <- screen_text(reason) do
      result =
        Repo.transaction(fn ->
          Repo.advisory_lock!("flow_run:" <> uuid)

          case Repo.get(Run, uuid) do
            nil ->
              Repo.rollback(:not_found)

            %Run{} = run ->
              steps = ordered_steps(run.id)
              plan = Reducer.cancel(run, steps, screened_reason)

              cond do
                not plan.changed? and run.status == :cancelled ->
                  {%{run | steps: steps}, [], false}

                not plan.changed? ->
                  Repo.rollback({:already_finished, run.status})

                true ->
                  now = DateTime.utc_now()

                  if plan.cancel_step_ids != [] do
                    Repo.update_all(
                      from(s in Step, where: s.id in ^plan.cancel_step_ids),
                      set: [status: :cancelled, finished_at: now, updated_at: now]
                    )
                  end

                  updated_run =
                    run
                    |> Run.changeset(%{
                      status: :cancelled,
                      context: plan.context,
                      error: plan.error,
                      finished_at: run.finished_at || now
                    })
                    |> Repo.update!()

                  {%{updated_run | steps: ordered_steps(run.id)}, plan.stop_session_ids, true}
              end
          end
        end)

      case result do
        {:ok, {run, stop_session_ids, changed?}} ->
          stop_sessions(stop_session_ids)
          if changed?, do: broadcast_change(run.id)
          {:ok, run}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Secret-screens and persists a step's result (`{:ok, output}` or
  `{:error, reason}`) under the run's advisory lock, then enqueues
  `Ontic.Jobs.FlowAdvance` inside the same transaction.
  """
  @spec record_step_result(String.t(), {:ok, String.t()} | {:error, term()}, keyword()) ::
          {:ok, Step.t()} | {:error, term()}
  def record_step_result(step_id, outcome, opts \\ []) when is_binary(step_id) do
    with {:ok, uuid} <- cast_uuid(step_id, :not_found),
         {:ok, screened_outcome} <- screen_outcome(outcome) do
      enqueue? = Keyword.get(opts, :enqueue, true)
      expected_attempt = Keyword.get(opts, :attempt)

      case Repo.transaction(fn ->
             case Repo.get(Step, uuid) do
               nil ->
                 Repo.rollback(:not_found)

               %Step{flow_run_id: run_id} ->
                 Repo.advisory_lock!("flow_run:" <> run_id)

                 run = Repo.get!(Run, run_id)
                 step = Repo.get!(Step, uuid)

                 cond do
                   Run.terminal?(run) ->
                     {step, false}

                   Step.terminal?(step) ->
                     {step, false}

                   is_integer(expected_attempt) and step.attempt != expected_attempt ->
                     {step, false}

                   true ->
                     now = DateTime.utc_now()

                     attrs =
                       case screened_outcome do
                         {:ok, output} ->
                           %{status: :completed, output: output, error: nil, finished_at: now}

                         {:error, err_text} ->
                           %{status: :failed, error: err_text, finished_at: now}
                       end

                     updated =
                       step
                       |> Step.changeset(attrs)
                       |> Repo.update!()

                     if enqueue?, do: FlowAdvance.enqueue!(run_id)
                     {updated, true}
                 end
             end
           end) do
        {:ok, {step, changed?}} ->
          if changed?, do: broadcast_change(step.flow_run_id)
          {:ok, step}

        error ->
          error
      end
    end
  end

  @doc """
  Advances a flow run by one state-machine step:

    1. Harvests any `:running` steps whose backing Ontic session already
       finished (crash/restart survival).
    2. Under `Repo.advisory_lock!("flow_run:" <> run_id)`, runs pure
       `Reducer.plan/2` and commits step/run state transitions atomically.
    3. Outside the lock, dispatches newly started steps and delivers the
       idempotent completion/failure wake to the parent thread or session.
  """
  @spec advance(String.t(), keyword()) :: {:ok, Run.t()} | {:error, term()}
  def advance(run_id, opts \\ []) when is_binary(run_id) do
    with {:ok, uuid} <- cast_uuid(run_id, :not_found) do
      _ = harvest_running_steps(uuid)

      tx_result =
        Repo.transaction(fn ->
          Repo.advisory_lock!("flow_run:" <> uuid)

          case Repo.get(Run, uuid) do
            nil ->
              Repo.rollback(:not_found)

            %Run{} = run ->
              steps = ordered_steps(run.id)
              plan = Reducer.plan(run, steps)
              now = DateTime.utc_now()

              if plan.cancel_step_ids != [] do
                Repo.update_all(
                  from(s in Step, where: s.id in ^plan.cancel_step_ids),
                  set: [status: :cancelled, finished_at: now, updated_at: now]
                )
              end

              for %{step: step, attempt: attempt} <- plan.dispatch do
                Repo.update_all(
                  from(s in Step, where: s.id == ^step.id),
                  set: [
                    status: :running,
                    attempt: attempt,
                    session_id: nil,
                    thread_id: nil,
                    error: nil,
                    started_at: now,
                    finished_at: nil,
                    updated_at: now
                  ]
                )
              end

              updated_run =
                if plan.changed? do
                  run
                  |> Run.changeset(%{
                    status: plan.run_status,
                    current_stage: plan.current_stage,
                    context: plan.context,
                    error: plan.error,
                    started_at:
                      run.started_at || if(plan.run_status != :queued, do: now, else: nil),
                    finished_at: if(plan.terminal?, do: run.finished_at || now, else: nil)
                  })
                  |> Repo.update!()
                else
                  run
                end

              # Told right after the commit. If Ontic stops in between, this
              # job finds the notice missing and sends it.
              if plan.notify_parent, do: FlowAdvance.enqueue!(run.id, schedule_in: 30)

              {%{updated_run | steps: ordered_steps(run.id)}, plan}
          end
        end)

      case tx_result do
        {:ok, {run, plan}} ->
          stop_sessions(plan.stop_session_ids)
          Enum.each(plan.dispatch, &dispatch_step(run, &1, opts))
          if run.status in [:completed, :failed], do: notify_parent(run, opts)

          if plan.changed? or plan.dispatch != [] or plan.cancel_step_ids != [] do
            broadcast_change(uuid)
          end

          {:ok, get_run(uuid) || run}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Reconciles stuck or interrupted `:queued`/`:running` flow runs (called by
  `Ontic.Jobs.ReliabilitySweep`).

  For every active run:
    * inspects any `:running` step whose `session_id` has ended or persisted
      `sessions.council_answer_text` and records its screened result;
    * fails any `:running` step with `session_id: nil` whose dispatch was
      interrupted before starting a session (older than `:stale_seconds`,
      default 120s) when no `FlowAdvance` job is active;
    * enqueues `Ontic.Jobs.FlowAdvance` for any run missing an incomplete job
      that is `:queued`, had a step harvested, has pending/retryable/exhausted
      steps, or has no remaining `:running` steps.
  """
  @spec reconcile_stuck(keyword()) :: %{harvested: [String.t()], enqueued: [String.t()]}
  def reconcile_stuck(opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    stale_seconds = Keyword.get(opts, :stale_seconds, 120)

    active_runs =
      Repo.all(
        from r in Run,
          where: r.status in [:queued, :running],
          order_by: [asc: r.inserted_at, asc: r.title]
      )
      |> preload_ordered_steps()

    if active_runs == [] do
      %{harvested: [], enqueued: []}
    else
      active_job_run_ids =
        Repo.all(
          from j in Oban.Job,
            where: j.worker == ^inspect(FlowAdvance) and j.state in @incomplete_job_states,
            select: fragment("?->>'flow_run_id'", j.args)
        )
        |> MapSet.new()

      {harvested, enqueued} =
        Enum.reduce(active_runs, {[], []}, fn run, {h_acc, e_acc} ->
          has_job? = MapSet.member?(active_job_run_ids, run.id)
          run_harvested = reconcile_run_steps(run, has_job?, now, stale_seconds)
          steps_now = if run_harvested == [], do: run.steps, else: ordered_steps(run.id)

          needs_advance? =
            not has_job? and
              (run.status == :queued or run_harvested != [] or
                 Enum.any?(
                   steps_now,
                   &(&1.status == :pending or Step.retryable?(&1) or Step.exhausted?(&1))
                 ) or not Enum.any?(steps_now, &(&1.status == :running)))

          e_acc =
            if needs_advance? do
              case FlowAdvance.enqueue(run.id) do
                {:ok, _job} -> [run.id | e_acc]
                _ -> e_acc
              end
            else
              e_acc
            end

          {Enum.reverse(run_harvested) ++ h_acc, e_acc}
        end)

      %{harvested: Enum.reverse(harvested), enqueued: Enum.reverse(enqueued)}
    end
  end

  @doc """
  Formats a concise, secret-screened summary of a finished flow run for the
  parent thread or session.
  """
  @spec format_completion_summary(Run.t()) :: String.t()
  def format_completion_summary(%Run{} = run) do
    steps = if is_list(run.steps), do: run.steps, else: ordered_steps(run.id)
    completed_count = Enum.count(steps, &(&1.status == :completed))
    total_count = length(steps)

    header =
      case run.status do
        :completed ->
          "Flow completed: #{run.title} (#{run.mode}, #{completed_count}/#{total_count} steps)."

        :failed ->
          err = if is_binary(run.error) and run.error != "", do: " #{run.error}", else: ""

          "Flow failed: #{run.title} (#{run.mode}, #{completed_count}/#{total_count} steps).#{err}"

        other ->
          "Flow #{other}: #{run.title} (#{run.mode}, #{completed_count}/#{total_count} steps)."
      end

    body =
      steps
      |> Enum.map_join("\n\n", fn step ->
        role_suffix =
          if is_binary(step.role) and step.role != "", do: " (#{step.role})", else: ""

        detail =
          cond do
            is_binary(step.output) and String.trim(step.output) != "" ->
              truncate(String.trim(step.output), @max_summary_output)

            is_binary(step.error) and String.trim(step.error) != "" ->
              "Error: #{truncate(String.trim(step.error), 500)}"

            true ->
              "(no output)"
          end

        "Stage #{step.stage_index} — #{step.name}#{role_suffix} [#{step.status}]:\n#{detail}"
      end)

    if body == "", do: header, else: header <> "\n\n" <> body
  end

  @doc "Screens `text` through `Ontic.Secrets`, redacting any detected findings."
  @spec screen_text(String.t() | nil) :: {:ok, String.t() | nil} | {:error, term()}
  def screen_text(nil), do: {:ok, nil}

  def screen_text(text) when is_binary(text) do
    case Ontic.Secrets.screen(text) do
      :clean -> {:ok, text}
      {:found, findings} -> {:ok, Ontic.Secrets.redact(text, findings)}
      {:error, reason} -> {:error, {:secret_scan_unavailable, reason}}
    end
  end

  # -- Step harvesting & reconciliation --

  defp harvest_running_steps(run_id) do
    running =
      Repo.all(
        from s in Step,
          where: s.flow_run_id == ^run_id and s.status == :running and not is_nil(s.session_id),
          order_by: [asc: s.stage_index, asc: s.inserted_at, asc: s.name]
      )

    Enum.reduce(running, [], fn step, acc ->
      case harvest_step_session(step) do
        :still_running ->
          acc

        outcome ->
          case record_step_result(step.id, outcome, attempt: step.attempt, enqueue: false) do
            {:ok, _} -> [step.id | acc]
            {:error, _} -> acc
          end
      end
    end)
  end

  defp reconcile_run_steps(%Run{} = run, has_job?, now, stale_seconds) do
    running_steps = Enum.filter(run.steps, &(&1.status == :running))

    Enum.reduce(running_steps, [], fn step, acc ->
      cond do
        is_binary(step.session_id) ->
          case harvest_step_session(step) do
            :still_running ->
              acc

            outcome ->
              case record_step_result(step.id, outcome, attempt: step.attempt, enqueue: false) do
                {:ok, _} -> [step.id | acc]
                {:error, _} -> acc
              end
          end

        not has_job? and stale_unstarted?(step, now, stale_seconds) ->
          case record_step_result(
                 step.id,
                 {:error, "Step dispatch interrupted before session started"},
                 attempt: step.attempt,
                 enqueue: false
               ) do
            {:ok, _} -> [step.id | acc]
            {:error, _} -> acc
          end

        true ->
          acc
      end
    end)
  end

  defp stale_unstarted?(%Step{started_at: %DateTime{} = started_at}, now, stale_seconds) do
    DateTime.diff(now, started_at, :second) >= stale_seconds
  end

  defp stale_unstarted?(_step, _now, _stale_seconds), do: false

  defp harvest_step_session(%Step{session_id: sid}) when is_binary(sid) do
    case Repo.get(Session, sid) do
      nil ->
        {:error, "Step session #{sid} not found"}

      %Session{council_answer_text: text, status: status, council_outcome: outcome}
      when is_binary(text) and (status in [:idle, :ended] or outcome == :answered) ->
        trimmed = String.trim(text)

        if trimmed != "" do
          {:ok, trimmed}
        else
          harvest_without_cached_answer(Repo.get(Session, sid))
        end

      %Session{} = session ->
        harvest_without_cached_answer(session)
    end
  end

  defp harvest_without_cached_answer(%Session{status: :ended} = session) do
    if session.end_reason in [:finished, :idle] do
      case history_answer(session) do
        {:ok, text} -> {:ok, text}
        :none -> {:error, "Step session ended (#{session.end_reason})"}
      end
    else
      {:error, "Step session ended (#{session.end_reason || :error})"}
    end
  end

  defp harvest_without_cached_answer(%Session{status: :idle} = session) do
    with %{ended_at: %DateTime{}} <- Records.last_turn(session.id),
         nil <- Records.open_turn(session.id),
         [] <- Inbox.waiting(session.id),
         [] <- Open.list(session.id) do
      case history_answer(session) do
        {:ok, text} ->
          {:ok, text}

        :none ->
          if is_nil(Runtime.whereis(session.id)) do
            {:error, "Step session finished without an answer"}
          else
            :still_running
          end
      end
    else
      _ -> :still_running
    end
  end

  defp harvest_without_cached_answer(_session), do: :still_running

  defp history_answer(%Session{harness: harness, pointer: pointer})
       when not is_nil(harness) and is_map(pointer) do
    with {:ok, messages} <- Ontic.Harness.module(harness).history(pointer) do
      answer =
        messages
        |> Enum.reverse()
        |> Enum.find_value(fn
          %{role: :assistant, stopped: true} ->
            nil

          %{role: :assistant, text: text} when is_binary(text) ->
            trimmed = String.trim(text)
            if trimmed != "", do: trimmed

          _ ->
            nil
        end)

      if answer, do: {:ok, answer}, else: :none
    else
      _ -> :none
    end
  rescue
    _ -> :none
  end

  defp history_answer(_session), do: :none

  # -- Step dispatch --

  defp dispatch_step(%Run{} = run, %{step: step, attempt: attempt, prompt: prompt}, opts) do
    dispatcher =
      opts[:dispatcher] ||
        Keyword.get(Ontic.Env.get(__MODULE__, []), :dispatcher) ||
        (&default_dispatch/3)

    step_for_dispatch = %{step | attempt: attempt}

    result =
      try do
        dispatcher.(run, step_for_dispatch, prompt)
      rescue
        error -> {:error, Exception.message(error)}
      catch
        _kind, reason -> {:error, Ontic.Reason.words(reason, "A flow step")}
      end

    case result do
      {:ok, %{output: output} = meta} when is_binary(output) ->
        attach_step_session(step.id, attempt, meta[:session_id], meta[:thread_id])
        _ = record_step_result(step.id, {:ok, output}, attempt: attempt)
        :ok

      {:ok, %{session_id: sid} = meta} when is_binary(sid) ->
        attach_step_session(step.id, attempt, sid, meta[:thread_id])
        :ok

      {:ok, sid} when is_binary(sid) ->
        attach_step_session(step.id, attempt, sid, nil)
        :ok

      {:error, reason} ->
        _ = record_step_result(step.id, {:error, format_error(reason)}, attempt: attempt)
        :ok

      other ->
        _ =
          record_step_result(
            step.id,
            {:error, "Unexpected step dispatcher return: #{inspect(other)}"},
            attempt: attempt
          )

        :ok
    end
  end

  defp attach_step_session(step_id, attempt, session_id, thread_id) do
    updates =
      []
      |> then(fn u -> if is_binary(session_id), do: [{:session_id, session_id} | u], else: u end)
      |> then(fn u -> if is_binary(thread_id), do: [{:thread_id, thread_id} | u], else: u end)

    if updates != [] do
      Repo.update_all(
        from(s in Step,
          where: s.id == ^step_id and s.attempt == ^attempt and s.status == :running
        ),
        set: [{:updated_at, DateTime.utc_now()} | updates]
      )
    end

    :ok
  end

  defp default_dispatch(%Run{} = run, %Step{} = step, prompt) do
    parent = run.parent_session_id && Repo.get(Session, run.parent_session_id)
    project = run.project_id && Repo.get(Project, run.project_id)

    with {:ok, template} <- helper_template(),
         {:ok, harness} <- resolve_harness(step.harness, parent, project || run.domain),
         {:ok, profile} <- resolve_profile(parent, project, run.domain, harness),
         {:ok, model, effort} <- Models.check(harness, profile, nil, nil) do
      permission = if parent, do: Helpers.permission(parent), else: AskFirst.default(:run_free)

      launch_opts = [
        kind: :helper,
        project: project,
        parent_session_id: run.parent_session_id,
        harness: harness,
        profile: profile,
        model: model,
        effort: effort,
        title: step_session_title(run, step),
        permission: permission
      ]

      case Helpers.open(template, launch_opts) do
        {:ok, session_id, place} ->
          # Before the prompt goes out, so a restart knows whose session it is.
          attach_step_session(step.id, step.attempt, session_id, run.parent_thread_id)
          _ = start_step_watcher(step, session_id)

          from = %{session_id: run.parent_session_id, via: "flows.step"}

          case Helpers.give_brief(session_id, prompt, from, place) do
            :ok ->
              {:ok, %{session_id: session_id, thread_id: run.parent_thread_id}}

            {:error, reason} ->
              _ = Runtime.end_session(session_id, :error)

              {:error,
               "The step's session did not take its prompt. " <>
                 Ontic.Reason.words(reason, "The prompt of a flow step")}
          end

        {:error, {:refused, why}} ->
          {:error, why}

        {:error, reason} ->
          {:error,
           "The step's session did not start. " <>
             Ontic.Reason.words(reason, "The start of a flow step")}
      end
    end
  end

  defp helper_template do
    case Agents.get(Helpers.template_slug()) do
      nil -> {:error, "Helper template agent is not configured."}
      template -> {:ok, template}
    end
  end

  defp resolve_harness(nil, %Session{harness: harness}, _target) when not is_nil(harness),
    do: {:ok, harness}

  # A Claude that a scan found does not come before the program this machine used so far.
  defp resolve_harness(nil, _parent, target) do
    with true <- Ontic.Instances.Harnesses.found?(:claude),
         {:ok, %{harness: harness}} <- Domains.default_runtime(target) do
      {:ok, harness}
    else
      false -> {:ok, :claude}
      {:error, _} -> {:error, "No login on this machine starts by itself. Name a harness."}
    end
  end

  defp resolve_harness(name, _parent, _target) when is_binary(name) do
    case Enum.find(Models.harnesses(), &(Atom.to_string(&1) == String.downcase(name))) do
      nil -> {:error, "Unknown harness #{name}."}
      harness -> {:ok, harness}
    end
  end

  defp resolve_profile(parent, project, domain, harness) do
    target = project || domain || :work

    cond do
      parent && parent.harness == harness && is_binary(parent.profile) &&
          Domains.enabled?({harness, parent.profile}) ->
        {:ok, parent.profile}

      true ->
        profile = Domains.default_profile(harness, target)

        cond do
          off = Ontic.Instances.Harnesses.refusal(harness) -> {:error, off}
          profile == nil -> {:error, "This machine has no #{Models.name(harness)} login."}
          reason = Domains.Crossing.login(parent, target, {harness, profile}) -> {:error, reason}
          true -> {:ok, profile}
        end
    end
  end

  defp step_session_title(%Run{title: title}, %Step{name: name, stage_index: stage}) do
    truncate("#{title} · S#{stage} #{name}", 120)
  end

  @doc "Whether session `id` runs a flow's step. Its answer goes to the flow, never to the parent."
  @spec step_session?(String.t()) :: boolean()
  def step_session?(id) do
    Repo.exists?(from s in Step, where: s.session_id == ^id) or
      Repo.exists?(from r in Inbox.Row, where: r.session_id == ^id and r.via == "flows.step")
  end

  @doc "Follows a step's session again after a restart."
  @spec watch_step(String.t()) :: :ok
  def watch_step(session_id) do
    step =
      Repo.one(
        from s in Step, where: s.session_id == ^session_id and s.status == :running, limit: 1
      )

    if step, do: start_step_watcher(step, session_id)
    :ok
  end

  @doc "The session that started the flow of step `step_id`, or nil."
  @spec step_parent(String.t()) :: String.t() | nil
  def step_parent(step_id) do
    Repo.one(
      from s in Step,
        join: r in Run,
        on: r.id == s.flow_run_id,
        where: s.id == ^step_id,
        select: r.parent_session_id
    )
  end

  defp start_step_watcher(%Step{} = step, session_id) do
    args = %{
      run_id: step.flow_run_id,
      step_id: step.id,
      attempt: step.attempt,
      session_id: session_id,
      test_callers: Ontic.Env.test_callers()
    }

    DynamicSupervisor.start_child(Ontic.Helpers.Watchers, {Ontic.Flows.StepWatcher, args})
  end

  # -- Parent wake delivery --

  defp notify_parent(%Run{} = run, opts) do
    message_id = completion_message_id(run.id)

    if Repo.exists?(from r in Inbox.Row, where: r.message_id == ^message_id) do
      :ok
    else
      summary = format_completion_summary(run)

      case opts[:notifier] || Keyword.get(Ontic.Env.get(__MODULE__, []), :notifier) do
        fun when is_function(fun, 3) ->
          fun.(run, summary, message_id)
          :ok

        _ ->
          deliver_parent_wake(run, summary, message_id)
      end
    end
  end

  defp deliver_parent_wake(%Run{parent_thread_id: tid} = run, summary, message_id)
       when is_binary(tid) do
    from = %{
      via: "flows",
      session_id: run.parent_session_id,
      watch_domain: run.domain,
      watch_label: run.title
    }

    case Deliver.to_target({:thread, tid}, summary, from, message_id) do
      :ok ->
        :ok

      {:error, reason} ->
        fallback_session_id =
          run.parent_session_id ||
            case Deliver.newest({:thread, tid}) do
              %Session{id: sid} -> sid
              nil -> nil
            end

        if is_binary(fallback_session_id) do
          tell_session(fallback_session_id, run, summary, message_id)
        else
          Logger.warning(
            "Flow #{run.id} completion wake for thread #{tid} failed: #{inspect(reason)}"
          )

          Pending.undelivered(
            message_id,
            "The flow \"#{run.title}\" ended. The thread that asked could not take it.",
            nil
          )
        end
    end
  end

  defp deliver_parent_wake(%Run{parent_session_id: sid} = run, summary, message_id)
       when is_binary(sid),
       do: tell_session(sid, run, summary, message_id)

  defp deliver_parent_wake(_run, _summary, _message_id), do: :ok

  # Kept and tried again like a helper's answer (`Ontic.Jobs.HelperDeliver`).
  defp tell_session(sid, run, summary, message_id) do
    from = %{session_id: run.parent_session_id, via: "flows", message_id: message_id}
    _ = Helpers.deliver_with_retry(sid, summary, from)
    :ok
  end

  # -- Helpers --

  defp broadcast_change(run_id) when is_binary(run_id) do
    Phoenix.PubSub.broadcast(Ontic.PubSub, topic(), {:flow_changed, run_id})
  end

  defp thread_scope_dynamic(tid, sids, pid) do
    clauses =
      []
      |> then(fn acc ->
        if is_binary(tid), do: [dynamic([r], r.parent_thread_id == ^tid) | acc], else: acc
      end)
      |> then(fn acc ->
        if sids != [], do: [dynamic([r], r.parent_session_id in ^sids) | acc], else: acc
      end)
      |> then(fn acc ->
        if is_binary(pid),
          do: [dynamic([r], r.project_id == ^pid and is_nil(r.parent_thread_id)) | acc],
          else: acc
      end)

    case clauses do
      [] -> nil
      [only] -> only
      [first | rest] -> Enum.reduce(rest, first, fn c, acc -> dynamic([r], ^acc or ^c) end)
    end
  end

  defp cast_uuid_list(list) when is_list(list) do
    list
    |> Enum.flat_map(fn
      id when is_binary(id) ->
        case Ecto.UUID.cast(id) do
          {:ok, uuid} -> [uuid]
          :error -> []
        end

      _ ->
        []
    end)
    |> Enum.uniq()
  end

  defp cast_uuid_list(_), do: []

  defp cast_optional_uuid(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  defp cast_optional_uuid(_), do: nil

  defp stop_sessions([]), do: :ok

  defp stop_sessions(session_ids) do
    Enum.each(session_ids, fn sid ->
      _ = Runtime.end_session(sid, :ended_by_owner)
    end)

    :ok
  end

  defp ordered_steps(run_id) do
    Repo.all(
      from s in Step,
        where: s.flow_run_id == ^run_id,
        order_by: [asc: s.stage_index, asc: s.inserted_at, asc: s.name]
    )
  end

  defp preload_ordered_steps([]), do: []

  defp preload_ordered_steps(runs) do
    run_ids = Enum.map(runs, & &1.id)

    steps_by_run =
      Repo.all(
        from s in Step,
          where: s.flow_run_id in ^run_ids,
          order_by: [asc: s.stage_index, asc: s.inserted_at, asc: s.name]
      )
      |> Enum.group_by(& &1.flow_run_id)

    Enum.map(runs, fn run -> %{run | steps: Map.get(steps_by_run, run.id, [])} end)
  end

  defp apply_status_filter(query, nil), do: query

  defp apply_status_filter(query, status) when status in [:active, "active"] do
    from r in query, where: r.status in ^Run.active_statuses()
  end

  defp apply_status_filter(query, statuses) when is_list(statuses) do
    atoms = Enum.flat_map(statuses, &cast_status_list/1)
    if atoms == [], do: query, else: from(r in query, where: r.status in ^atoms)
  end

  defp apply_status_filter(query, status) do
    case cast_status_list(status) do
      [] -> query
      atoms -> from r in query, where: r.status in ^atoms
    end
  end

  defp cast_status_list(val) when is_atom(val) do
    if val in Run.statuses(), do: [val], else: []
  end

  defp cast_status_list(val) when is_binary(val) do
    case Enum.find(Run.statuses(), &(Atom.to_string(&1) == val)) do
      nil -> []
      atom -> [atom]
    end
  end

  defp cast_status_list(_), do: []

  defp apply_uuid_filter(query, _field, nil), do: query

  defp apply_uuid_filter(query, field, value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> from r in query, where: field(r, ^field) == ^uuid
      :error -> from r in query, where: false
    end
  end

  defp apply_uuid_filter(query, _field, _other), do: from(r in query, where: false)

  defp apply_domain_filter(query, nil), do: query
  defp apply_domain_filter(query, :all), do: query
  defp apply_domain_filter(query, "all"), do: query

  defp apply_domain_filter(query, domain) when domain in [:work, :personal] do
    from r in query, where: r.domain == ^domain
  end

  defp apply_domain_filter(query, "work"), do: from(r in query, where: r.domain == :work)
  defp apply_domain_filter(query, "personal"), do: from(r in query, where: r.domain == :personal)
  defp apply_domain_filter(query, _other), do: from(r in query, where: false)

  # -- Input validation --

  defp fetch_attr(map, atom_key) do
    case Map.fetch(map, atom_key) do
      {:ok, val} -> val
      :error -> Map.get(map, Atom.to_string(atom_key))
    end
  end

  defp validate_title(title) when is_binary(title) do
    trimmed = String.trim(title)

    cond do
      trimmed == "" -> {:error, "title is required."}
      String.length(trimmed) > 200 -> {:error, "title must be at most 200 characters."}
      true -> {:ok, trimmed}
    end
  end

  defp validate_title(_), do: {:error, "title is required."}

  defp validate_goal(goal, field) do
    with {:ok, goal} <- validate_optional_string(goal) do
      if goal && String.length(goal) > @max_goal,
        do: {:error, "#{field} must be at most #{@max_goal} characters."},
        else: {:ok, goal}
    end
  end

  defp validate_mode(mode) when mode in [:sequential, :parallel, :fan_out_join], do: {:ok, mode}
  defp validate_mode("sequential"), do: {:ok, :sequential}
  defp validate_mode("parallel"), do: {:ok, :parallel}
  defp validate_mode("fan_out_join"), do: {:ok, :fan_out_join}

  defp validate_mode(_),
    do: {:error, "mode must be sequential, parallel, or fan_out_join."}

  defp validate_domain(nil), do: {:ok, :work}
  defp validate_domain(d) when d in [:work, :personal], do: {:ok, d}
  defp validate_domain("work"), do: {:ok, :work}
  defp validate_domain("personal"), do: {:ok, :personal}
  defp validate_domain(_), do: {:error, "domain must be work or personal."}

  defp validate_optional_uuid(nil, _field), do: {:ok, nil}
  defp validate_optional_uuid("", _field), do: {:ok, nil}

  defp validate_optional_uuid(val, field) when is_binary(val) do
    case Ecto.UUID.cast(String.trim(val)) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, "#{field} must be a valid UUID."}
    end
  end

  defp validate_optional_uuid(_val, field), do: {:error, "#{field} must be a valid UUID."}

  defp validate_context(nil), do: {:ok, %{}}
  defp validate_context(ctx) when is_map(ctx), do: {:ok, ctx}
  defp validate_context(_), do: {:error, "context must be a map."}

  defp validate_steps(steps, _mode) when not is_list(steps) or steps == [] do
    {:error, "steps must be a non-empty list of step definitions."}
  end

  defp validate_steps(steps, _mode) when length(steps) > @max_steps do
    {:error, "A flow can define at most #{@max_steps} steps."}
  end

  defp validate_steps(steps, mode) do
    steps
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, [], MapSet.new()}, fn {raw, idx}, {:ok, acc, seen} ->
      case normalize_step(raw, idx, mode, seen) do
        {:ok, step, next_seen} -> {:cont, {:ok, [step | acc], next_seen}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, acc, _seen} -> {:ok, Enum.reverse(acc)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp normalize_step(%{} = raw, idx, mode, seen) do
    default_stage = if mode == :sequential, do: idx, else: 0

    with {:ok, name} <- validate_step_name(fetch_attr(raw, :name), idx, seen),
         {:ok, goal} <- validate_goal(fetch_attr(raw, :goal), "Step #{name} goal"),
         {:ok, prompt} <- validate_step_prompt(fetch_attr(raw, :prompt), name),
         {:ok, stage_index} <-
           validate_stage_index(
             fetch_attr(raw, :stage_index) || fetch_attr(raw, :stage),
             default_stage,
             name
           ),
         {:ok, role} <- validate_optional_string(fetch_attr(raw, :role)),
         {:ok, harness} <- validate_step_harness(fetch_attr(raw, :harness), name),
         {:ok, max_attempts} <- validate_max_attempts(fetch_attr(raw, :max_attempts), name) do
      {:ok,
       %{
         name: name,
         goal: goal,
         prompt: prompt,
         stage_index: stage_index,
         role: role,
         harness: harness,
         max_attempts: max_attempts
       }, MapSet.put(seen, name)}
    end
  end

  defp normalize_step(_raw, idx, _mode, _seen),
    do: {:error, "Step #{idx + 1} must be an object with name and prompt."}

  defp validate_step_name(name, idx, seen) when is_binary(name) do
    trimmed = String.trim(name)

    cond do
      trimmed == "" -> {:error, "Step #{idx + 1} name is required."}
      String.length(trimmed) > 120 -> {:error, "Step #{trimmed} name is too long."}
      MapSet.member?(seen, trimmed) -> {:error, "Duplicate step name #{trimmed}."}
      true -> {:ok, trimmed}
    end
  end

  defp validate_step_name(_name, idx, _seen),
    do: {:error, "Step #{idx + 1} name is required."}

  defp validate_step_prompt(prompt, name) when is_binary(prompt) do
    trimmed = String.trim(prompt)
    if trimmed == "", do: {:error, "Step #{name} prompt is required."}, else: {:ok, trimmed}
  end

  defp validate_step_prompt(_prompt, name), do: {:error, "Step #{name} prompt is required."}

  defp validate_stage_index(nil, default, _name), do: {:ok, default}

  defp validate_stage_index(n, _default, _name) when is_integer(n) and n >= 0, do: {:ok, n}

  defp validate_stage_index(s, _default, name) when is_binary(s) do
    case Integer.parse(String.trim(s)) do
      {n, ""} when n >= 0 -> {:ok, n}
      _ -> {:error, "Step #{name} stage must be a non-negative integer."}
    end
  end

  defp validate_stage_index(_other, _default, name),
    do: {:error, "Step #{name} stage must be a non-negative integer."}

  defp validate_optional_string(nil), do: {:ok, nil}

  defp validate_optional_string(s) when is_binary(s) do
    trimmed = String.trim(s)
    {:ok, if(trimmed == "", do: nil, else: trimmed)}
  end

  defp validate_optional_string(_), do: {:ok, nil}

  defp validate_step_harness(nil, _name), do: {:ok, nil}
  defp validate_step_harness("", _name), do: {:ok, nil}

  defp validate_step_harness(val, name) when is_atom(val) do
    validate_step_harness(Atom.to_string(val), name)
  end

  defp validate_step_harness(val, name) when is_binary(val) do
    trimmed = val |> String.trim() |> String.downcase()
    allowed = Enum.map(Models.harnesses(), &Atom.to_string/1)

    cond do
      trimmed == "" -> {:ok, nil}
      trimmed in allowed -> {:ok, trimmed}
      true -> {:error, "Step #{name} harness must be one of #{Enum.join(allowed, ", ")}."}
    end
  end

  defp validate_step_harness(_other, name), do: {:error, "Step #{name} harness must be a string."}

  defp validate_max_attempts(nil, _name), do: {:ok, 2}

  defp validate_max_attempts(n, _name) when is_integer(n) and n >= 1 and n <= 10, do: {:ok, n}

  defp validate_max_attempts(_other, name),
    do: {:error, "Step #{name} max_attempts must be an integer between 1 and 10."}

  defp screen_step_inputs(steps) do
    Enum.reduce_while(steps, {:ok, []}, fn step, {:ok, acc} ->
      with {:ok, name} <- screen_text(step.name),
           {:ok, role} <- screen_text(step.role),
           {:ok, goal} <- screen_text(step.goal),
           {:ok, prompt} <- screen_text(step.prompt) do
        {:cont, {:ok, [%{step | name: name, role: role, goal: goal, prompt: prompt} | acc]}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, acc} -> acc |> Enum.reverse() |> still_named_apart()
      {:error, reason} -> {:error, reason}
    end
  end

  # Two names can read the same once their secrets are gone, and answers are kept by name.
  defp still_named_apart(steps) do
    case steps -- Enum.uniq_by(steps, & &1.name) do
      [] -> {:ok, steps}
      [step | _] -> {:error, "Duplicate step name #{step.name}."}
    end
  end

  defp screen_outcome({:ok, output}) when is_binary(output) do
    with {:ok, screened} <- screen_text(output), do: {:ok, {:ok, screened}}
  end

  defp screen_outcome({:ok, output}) do
    screen_outcome({:ok, to_string(output)})
  end

  defp screen_outcome({:error, reason}) do
    with {:ok, screened} <- screen_text(format_error(reason)), do: {:ok, {:error, screened}}
  end

  defp screen_outcome(_other), do: {:error, :invalid_outcome}

  defp format_error(reason) when is_binary(reason), do: String.trim(reason)
  defp format_error(reason), do: Ontic.Reason.words(reason, "A flow step")

  defp cast_uuid(id, error_reason) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, error_reason}
    end
  end

  defp normalize_limit(n, _default, max) when is_integer(n) and n >= 1, do: min(n, max)
  defp normalize_limit(_other, default, _max), do: default

  defp truncate(text, max) when byte_size(text) <= max, do: text

  defp truncate(text, max) do
    String.slice(text, 0, max) <> "..."
  end
end

defmodule Ontic.Flows.StepWatcher do
  @moduledoc false
  # Lightweight temporary GenServer under `Ontic.Helpers.Watchers` that watches
  # a live helper session spawned by `Ontic.Flows`, persists its secret-screened
  # answer into `sessions.council_answer_text`, and reports completion to
  # `Ontic.Flows.record_step_result/3` immediately. If this process dies during
  # a crash or restart, `Ontic.Flows.reconcile_stuck/0` recovers from Postgres.
  #
  # Its entry in `Ontic.Flows.Live` says what the step does now
  # (`Ontic.Flows.activity/1`) and goes when it does.
  use GenServer, restart: :temporary

  alias Ontic.{Flows, Helpers, Repo, Runtime}
  alias Ontic.Helpers.Open
  alias Ontic.Sessions.Session

  @live Ontic.Flows.Live
  # A step that calls ten tools a second still says so once.
  @tell_every to_timeout(second: 1)

  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  @impl GenServer
  def init(%{step_id: step_id, attempt: attempt, session_id: session_id} = args) do
    Ontic.Env.adopt_callers(args[:test_callers])
    :ok = Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(session_id))
    _ = Registry.register(@live, session_id, %{tool: nil, tools: 0})

    monitor =
      case Runtime.whereis(session_id) do
        pid when is_pid(pid) -> {pid, Process.monitor(pid)}
        nil -> nil
      end

    state = %{
      run_id: args.run_id,
      step_id: step_id,
      attempt: attempt,
      session_id: session_id,
      calls: MapSet.new(),
      telling: :idle,
      monitor: monitor,
      parent_id: Flows.step_parent(step_id),
      held: nil,
      texts: %{},
      order: []
    }

    {:ok, state, {:continue, :check}}
  end

  @impl GenServer
  def handle_continue(:check, state) do
    case Repo.get(Session, state.session_id) do
      %Session{status: :ended} = session ->
        settle_from_session(state, session)

      _ ->
        {:noreply, state}
    end
  end

  @impl GenServer
  def handle_info({:DOWN, mon, :process, pid, reason}, %{monitor: {pid, mon}} = state) do
    if reason == :shutdown or match?({:shutdown, _}, reason) do
      {:stop, :normal, %{state | monitor: nil}}
    else
      case Repo.get(Session, state.session_id) do
        %Session{} = session -> settle_from_session(%{state | monitor: nil}, session)
        nil -> {:stop, :normal, %{state | monitor: nil}}
      end
    end
  end

  def handle_info({:session, id, {:event, %{event: event}}}, %{session_id: id} = state) do
    handle_event(event, state)
  end

  def handle_info({:session, id, {:status, :ended}}, %{session_id: id} = state) do
    case Repo.get(Session, id) do
      %Session{} = session -> settle_from_session(state, session)
      nil -> {:stop, :normal, state}
    end
  end

  # What the step started has all answered (`Ontic.Helpers.Open`).
  def handle_info(:look_again, %{held: held} = state) do
    case Open.look(held, state.session_id) do
      {:final, text} ->
        deliver_turn_answer(state, text)

      {:open, held, open} ->
        :ok = Open.tell(state.session_id, state.parent_id, held, open)
        {:noreply, %{state | held: held}}
    end
  end

  def handle_info(:tell, %{telling: :due} = state),
    do: {:noreply, tell(%{state | telling: :idle})}

  def handle_info(:tell, state), do: {:noreply, %{state | telling: :idle}}

  def handle_info(_msg, state), do: {:noreply, state}

  defp handle_event({:tool_started, %{call_id: call, name: name}}, state) do
    calls = MapSet.put(state.calls, call)
    doing = %{tool: name, tools: MapSet.size(calls)}
    _ = Registry.update_value(@live, state.session_id, fn _was -> doing end)
    {:noreply, tell(%{state | calls: calls})}
  end

  defp handle_event({:text_delta, %{message_id: mid, text: text}}, state) when is_binary(text) do
    order = if Map.has_key?(state.texts, mid), do: state.order, else: [mid | state.order]
    texts = Map.update(state.texts, mid, text, &(&1 <> text))
    {:noreply, %{state | texts: texts, order: order}}
  end

  defp handle_event({:message_dropped, %{message_id: mid}}, state),
    do: {:noreply, %{state | texts: Map.delete(state.texts, mid)}}

  defp handle_event({:message_done, %{message_id: mid, text: text}}, state)
       when is_binary(text) and text != "" do
    if String.trim(Map.get(state.texts, mid, "")) == "" do
      order = if Map.has_key?(state.texts, mid), do: state.order, else: [mid | state.order]
      {:noreply, %{state | texts: Map.put(state.texts, mid, text), order: order}}
    else
      {:noreply, state}
    end
  end

  defp handle_event({:turn_done, %{turn: seq}}, state) do
    _ = Runtime.info(state.session_id)

    case Helpers.single_stop(state.session_id, seq) do
      :superseded ->
        {:noreply, %{state | texts: %{}, order: []}}

      :completed ->
        turn_answer(state, seq, latest_answer(state))

      :no_text ->
        turn_answer(state, seq, nil)

      reason ->
        finish(state, {:error, "Step session ended without an answer (#{reason})"})
    end
  end

  defp handle_event({:turn_done, _info}, state),
    do: deliver_turn_answer(state, latest_answer(state))

  defp handle_event({:turn_failed, info}, state) do
    finish(
      state,
      {:error,
       "The step's turn failed. " <>
         Ontic.Reason.words(Map.get(info, :reason), "The turn of a flow step")}
    )
  end

  defp handle_event(_event, state), do: {:noreply, state}

  defp tell(%{telling: :idle} = state) do
    Phoenix.PubSub.broadcast(Ontic.PubSub, Flows.live_topic(), {:flow_activity, state.run_id})
    Process.send_after(self(), :tell, @tell_every)
    %{state | telling: :told}
  end

  defp tell(state), do: %{state | telling: :due}

  defp turn_answer(state, seq, text) do
    if Open.list(state.session_id) == [],
      do: deliver_turn_answer(state, text),
      else: {:noreply, %{state | held: Open.hold(state.held, seq, text), texts: %{}, order: []}}
  end

  defp deliver_turn_answer(state, text) do
    case text do
      nil ->
        finish(state, {:error, "Step session finished without an answer"})

      text ->
        text = Open.with_left(text, state.session_id)
        _ = Helpers.save_council_answer(state.session_id, text)
        finish(state, {:ok, text})
    end
  end

  defp settle_from_session(state, %Session{council_answer_text: text})
       when is_binary(text) and text != "" do
    finish(state, {:ok, String.trim(text)})
  end

  defp settle_from_session(state, %Session{end_reason: reason}) do
    finish(state, {:error, "Step session ended (#{reason || :error})"})
  end

  defp latest_answer(state) do
    Enum.find_value(state.order, fn mid ->
      text = String.trim(state.texts[mid] || "")
      if text != "", do: text
    end)
  end

  defp finish(state, outcome) do
    if state.monitor do
      {_pid, mon} = state.monitor
      Process.demonitor(mon, [:flush])
    end

    Phoenix.PubSub.unsubscribe(Ontic.PubSub, Runtime.topic(state.session_id))
    _ = Flows.record_step_result(state.step_id, outcome, attempt: state.attempt)

    if match?({:ok, _}, outcome) do
      if pid = Runtime.whereis(state.session_id), do: GenServer.cast(pid, :helper_answered)
    end

    {:stop, :normal, state}
  end
end
