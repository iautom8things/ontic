defmodule Ontic.Flows.Reducer do
  @moduledoc """
  Pure deterministic state-machine reducer for `Ontic.Flows`.

  Performs zero database, clock, process, or network IO. Given a `%Run{}` and
  its `%Step{}` rows, `plan/2` computes the exact next state and transition
  commands (steps to dispatch or retry with rendered prior-stage handoff
  prompts, steps to cancel, updated accumulated context, and whether to wake
  the parent thread/session). Calling `plan/2` twice on the same state yields
  an identical plan and reaches a fixed point once dispatched steps are marked
  `:running`.
  """

  alias Ontic.Flows.{Run, Step}

  # copy: agent
  @answer "How to answer: open with one plain sentence that says what you found or did. " <>
            "The owner sees only that sentence on the flow's card, so name the verdict, the " <>
            "number or the file, such as \"Two of 14 login tests never run, both in " <>
            "session_test.exs.\" Put no heading or greeting before it. Details come after it. " <>
            "If the task asks for an exact format, such as JSON, answer in that format alone."

  defmodule Plan do
    @moduledoc "Pure transition plan computed by `Ontic.Flows.Reducer`."

    @type dispatch_item :: %{
            step: Step.t(),
            attempt: pos_integer(),
            retry?: boolean(),
            prompt: String.t()
          }

    @type t :: %__MODULE__{
            run_status: Run.status(),
            current_stage: non_neg_integer(),
            context: map(),
            error: String.t() | nil,
            dispatch: [dispatch_item()],
            cancel_step_ids: [String.t()],
            stop_session_ids: [String.t()],
            notify_parent: boolean(),
            terminal?: boolean(),
            changed?: boolean()
          }

    defstruct run_status: :queued,
              current_stage: 0,
              context: %{},
              error: nil,
              dispatch: [],
              cancel_step_ids: [],
              stop_session_ids: [],
              notify_parent: false,
              terminal?: false,
              changed?: false
  end

  @doc """
  Computes the next transition plan for `run` and `steps`.

  Modes:
    * `:sequential` — runs one step at a time in stage/definition order,
      passing all completed prior step outputs into the next step's prompt.
    * `:parallel` — dispatches all pending/retryable steps immediately and
      completes once every step has completed.
    * `:fan_out_join` — dispatches all pending/retryable steps in the earliest
      incomplete `stage_index` in parallel, holds at the stage barrier until
      every step in that stage completes, then feeds their combined outputs
      into the next stage.

  A failed step retries while `attempt < max_attempts`. Once any step exhausts
  its retry budget (`attempt >= max_attempts`), the run transitions to
  `:failed`, cancels remaining pending/running steps, and wakes the parent.
  """
  @spec plan(Run.t(), [Step.t()]) :: Plan.t()
  def plan(%Run{status: status} = run, _steps) when status in [:completed, :failed, :cancelled] do
    %Plan{
      run_status: status,
      current_stage: run.current_stage || 0,
      context: run.context || %{},
      error: run.error,
      terminal?: true,
      changed?: false
    }
  end

  def plan(%Run{} = run, steps) when is_list(steps) do
    sorted = sort_steps(steps)
    context = build_context(run, sorted)

    cond do
      sorted == [] ->
        %Plan{
          run_status: :completed,
          current_stage: 0,
          context: context,
          notify_parent: true,
          terminal?: true,
          changed?: true
        }

      exhausted = Enum.find(sorted, &Step.exhausted?/1) ->
        fail_plan(run, sorted, context, exhausted)

      Enum.all?(sorted, &(&1.status == :completed)) ->
        last_stage = sorted |> Enum.map(& &1.stage_index) |> Enum.max(fn -> 0 end)

        %Plan{
          run_status: :completed,
          current_stage: last_stage,
          context: context,
          notify_parent: true,
          terminal?: true,
          changed?: true
        }

      true ->
        plan_mode(run, sorted, context)
    end
  end

  @doc """
  Computes the cancellation plan for an active `run` and `steps`.
  Terminal runs return a no-op plan (`changed?: false`).
  """
  @spec cancel(Run.t(), [Step.t()], String.t() | nil) :: Plan.t()
  def cancel(%Run{status: status} = run, _steps, _reason)
      when status in [:completed, :failed, :cancelled] do
    %Plan{
      run_status: status,
      current_stage: run.current_stage || 0,
      context: run.context || %{},
      error: run.error,
      terminal?: true,
      changed?: false
    }
  end

  def cancel(%Run{} = run, steps, reason) when is_list(steps) do
    sorted = sort_steps(steps)
    context = build_context(run, sorted)
    cancellable = Enum.filter(sorted, &(&1.status in [:pending, :running]))

    stop_sessions =
      for %Step{status: :running, session_id: sid} when is_binary(sid) <- cancellable, do: sid

    error =
      case reason do
        text when is_binary(text) ->
          trimmed = String.trim(text)
          if trimmed == "", do: "Cancelled", else: trimmed

        _ ->
          "Cancelled"
      end

    %Plan{
      run_status: :cancelled,
      current_stage: run.current_stage || 0,
      context: context,
      error: error,
      cancel_step_ids: Enum.map(cancellable, & &1.id),
      stop_session_ids: stop_sessions,
      notify_parent: false,
      terminal?: true,
      changed?: true
    }
  end

  @doc """
  Accumulates completed step outputs into a JSON-safe context map keyed by
  stage index (`"stages"`) and step name (`"steps"`), preserving any initial
  caller-provided context keys.
  """
  @spec build_context(Run.t(), [Step.t()]) :: map()
  def build_context(%Run{context: base}, steps) do
    completed = Enum.filter(steps, &(&1.status == :completed))

    stages =
      Enum.reduce(completed, %{}, fn step, acc ->
        stage_key = Integer.to_string(step.stage_index)
        stage_map = Map.get(acc, stage_key, %{})
        Map.put(acc, stage_key, Map.put(stage_map, step.name, step.output || ""))
      end)

    step_entries =
      Map.new(completed, fn step ->
        entry = %{
          "stage" => step.stage_index,
          "status" => "completed",
          "output" => step.output || ""
        }

        entry =
          if is_binary(step.role) and step.role != "",
            do: Map.put(entry, "role", step.role),
            else: entry

        {step.name, entry}
      end)

    (base || %{})
    |> Map.put("stages", stages)
    |> Map.put("steps", step_entries)
  end

  @doc """
  Renders `step`'s dispatch prompt by substituting explicit `{{steps.<name>.output}}`
  and `{{stage.<n>}}` placeholders, appending structured handoff outputs from
  `prior_steps`, and asking for an answer whose first sentence stands alone. A
  flow's card shows that sentence (`Ontic.Flows.Gist.takeaway/1`).
  """
  @spec render_prompt(Step.t(), [Step.t()], map()) :: String.t()
  def render_prompt(%Step{} = step, prior_steps, context) do
    base = interpolate(step.prompt || "", context)

    framed =
      if is_binary(step.role) and String.trim(step.role) != "" and
           not String.starts_with?(base, "Role:") do
        "Role: #{String.trim(step.role)}\n\n" <> base
      else
        base
      end

    handed =
      case prior_steps do
        [] ->
          framed

        completed ->
          sections = Enum.map_join(completed, "\n\n", &format_prior_step/1)
          framed <> "\n\n---\nPrior stage results:\n\n" <> sections
      end

    handed <> "\n\n---\n" <> @answer
  end

  # -- Private mode reducers --

  defp plan_mode(%Run{mode: :sequential} = run, sorted, context) do
    case Enum.find(sorted, &(&1.status == :running)) do
      %Step{stage_index: stage} ->
        waiting_plan(run, stage, context)

      nil ->
        case Enum.find(sorted, &ready_to_dispatch?/1) do
          nil ->
            waiting_plan(run, run.current_stage || 0, context)

          next_step ->
            prior =
              sorted
              |> Enum.take_while(&(&1.id != next_step.id))
              |> Enum.filter(&(&1.status == :completed))

            dispatch = [dispatch_item(next_step, prior, context)]

            %Plan{
              run_status: :running,
              current_stage: next_step.stage_index,
              context: context,
              dispatch: dispatch,
              changed?: true
            }
        end
    end
  end

  defp plan_mode(%Run{mode: :parallel} = run, sorted, context) do
    to_dispatch = Enum.filter(sorted, &ready_to_dispatch?/1)

    active_stage =
      sorted
      |> Enum.reject(&(&1.status == :completed))
      |> Enum.map(& &1.stage_index)
      |> Enum.min(fn -> 0 end)

    if to_dispatch == [] do
      waiting_plan(run, active_stage, context)
    else
      dispatch = Enum.map(to_dispatch, &dispatch_item(&1, [], context))

      %Plan{
        run_status: :running,
        current_stage: active_stage,
        context: context,
        dispatch: dispatch,
        changed?: true
      }
    end
  end

  defp plan_mode(%Run{mode: :fan_out_join} = run, sorted, context) do
    stages =
      sorted
      |> Enum.group_by(& &1.stage_index)
      |> Enum.sort_by(fn {stage_index, _} -> stage_index end)

    case Enum.find(stages, fn {_idx, stage_steps} ->
           not Enum.all?(stage_steps, &(&1.status == :completed))
         end) do
      nil ->
        last_stage = sorted |> Enum.map(& &1.stage_index) |> Enum.max(fn -> 0 end)

        %Plan{
          run_status: :completed,
          current_stage: last_stage,
          context: context,
          notify_parent: true,
          terminal?: true,
          changed?: true
        }

      {stage_index, stage_steps} ->
        to_dispatch = Enum.filter(stage_steps, &ready_to_dispatch?/1)

        if to_dispatch == [] do
          # Stage barrier: at least one step in this stage is still :running;
          # do not dispatch stage_index + 1 until every step here completes.
          waiting_plan(run, stage_index, context)
        else
          prior =
            Enum.filter(sorted, fn step ->
              step.status == :completed and step.stage_index < stage_index
            end)

          dispatch = Enum.map(to_dispatch, &dispatch_item(&1, prior, context))

          %Plan{
            run_status: :running,
            current_stage: stage_index,
            context: context,
            dispatch: dispatch,
            changed?: true
          }
        end
    end
  end

  defp fail_plan(run, sorted, context, %Step{} = failed_step) do
    cancellable = Enum.filter(sorted, &(&1.status in [:pending, :running]))

    stop_sessions =
      for %Step{status: :running, session_id: sid} when is_binary(sid) <- cancellable, do: sid

    detail =
      if is_binary(failed_step.error) and String.trim(failed_step.error) != "" do
        ": #{String.trim(failed_step.error)}"
      else
        ""
      end

    error =
      "Step #{failed_step.name} failed after #{failed_step.attempt} attempt(s)#{detail}"

    %Plan{
      run_status: :failed,
      current_stage: failed_step.stage_index,
      context: context,
      error: error,
      cancel_step_ids: Enum.map(cancellable, & &1.id),
      stop_session_ids: stop_sessions,
      notify_parent: true,
      terminal?: true,
      changed?: run.status != :failed or cancellable != []
    }
  end

  defp waiting_plan(run, stage_index, context) do
    changed? =
      run.status != :running or (run.current_stage || 0) != stage_index or
        (run.context || %{}) != context

    %Plan{
      run_status: :running,
      current_stage: stage_index,
      context: context,
      dispatch: [],
      changed?: changed?
    }
  end

  defp dispatch_item(%Step{} = step, prior_steps, context) do
    %{
      step: step,
      attempt: (step.attempt || 0) + 1,
      retry?: step.status == :failed,
      prompt: render_prompt(step, prior_steps, context)
    }
  end

  defp ready_to_dispatch?(%Step{status: :pending}), do: true
  defp ready_to_dispatch?(%Step{} = step), do: Step.retryable?(step)

  defp sort_steps(steps) do
    steps
    |> Enum.with_index()
    |> Enum.sort_by(fn {step, idx} -> {step.stage_index || 0, idx} end)
    |> Enum.map(&elem(&1, 0))
  end

  defp interpolate(text, context) do
    steps_map = Map.get(context, "steps", %{})
    stages_map = Map.get(context, "stages", %{})

    text
    |> then(fn s ->
      Regex.replace(~r/\{\{\s*steps\.([a-zA-Z0-9_.-]+)\.output\s*\}\}/, s, fn full, name ->
        case Map.get(steps_map, name) do
          %{"output" => output} when is_binary(output) -> output
          _ -> full
        end
      end)
    end)
    |> then(fn s ->
      Regex.replace(~r/\{\{\s*stage\.(\d+)\s*\}\}/, s, fn full, stage_key ->
        case Map.get(stages_map, stage_key) do
          %{} = stage_outputs when map_size(stage_outputs) > 0 ->
            stage_outputs
            |> Enum.sort_by(&elem(&1, 0))
            |> Enum.map_join("\n\n", fn {name, output} -> "#{name}:\n#{output}" end)

          _ ->
            full
        end
      end)
    end)
  end

  defp format_prior_step(%Step{} = step) do
    role_tag =
      if is_binary(step.role) and String.trim(step.role) != "",
        do: " (#{String.trim(step.role)})",
        else: ""

    "### Stage #{step.stage_index} — #{step.name}#{role_tag}\n#{step.output || ""}"
  end
end
