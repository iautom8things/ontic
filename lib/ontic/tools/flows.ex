defmodule Ontic.Tools.Flows do
  @moduledoc """
  The flows family: `flows.start`, `flows.status`, and `flows.cancel`, exposing
  Ontic's durable Postgres + Oban multi-stage orchestration engine (`Ontic.Flows`)
  over `/mcp`.

  Every agent has it, like the other tools that start agents
  (`Ontic.Tools.starts/0`).
  """
  @behaviour Ontic.Tools

  import Ontic.Tools.Schema

  alias Ontic.Flows
  alias Ontic.Flows.{Run, Step}
  alias Ontic.Harness.Models
  alias Ontic.Tools.Context
  alias Ontic.Tools.Status.Elsewhere

  @max_preview 600

  @impl Ontic.Tools
  def tools do
    [
      tool(
        "flows.start",
        "Start a durable, crash-proof multi-stage orchestration flow backed by Postgres and Oban. Runs steps in sequential, parallel, or fan_out_join mode (where stage 0 fans out in parallel and stage 1 synthesizes their combined outputs), survives restarts, and wakes this thread with a summary when finished. The owner follows the flow on a card that shows its title, its goal and every step's name and goal, so write them for a reader who never saw the prompts. Good: step \"Audit auth tests\" with goal \"Find login tests that never run.\" Bad: step \"Branch A\" with no goal. Check progress with flows.status or stop early with flows.cancel.",
        %{
          "title" =>
            str("What the flow does, in one short plain line, such as Check the login release."),
          "goal" =>
            str(
              "One plain sentence: what the flow should find out or build, and why. At most 140 characters."
            ),
          "mode" =>
            enum(
              ~w(sequential parallel fan_out_join),
              "Execution mode: sequential (one step after another), parallel (all steps at once), or fan_out_join (parallel stages with barrier joins)."
            ),
          "steps" =>
            objects(
              %{
                "name" =>
                  str(
                    "Unique name that says the step's work, such as Audit auth tests or Synthesize blockers. Never Branch A, Step 1 or Join C."
                  ),
                "goal" =>
                  str(
                    "One plain sentence: what this step checks or builds. At most 140 characters."
                  ),
                "prompt" =>
                  str(
                    "Task instruction for this step. Later stages receive prior stage outputs automatically."
                  ),
                "stage" =>
                  int(
                    "0-based stage index for barrier ordering (required for multi-stage fan_out_join; defaults to step order in sequential and 0 in parallel)."
                  ),
                "role" =>
                  str("Optional persona or angle for this step, such as skeptic or synthesizer."),
                "harness" =>
                  enum(
                    Enum.map(Models.harnesses(), &Atom.to_string/1),
                    "Optional harness override for this step."
                  ),
                "max_attempts" => int("Optional retry budget from 1 to 10 (default 2).")
              },
              "Ordered list of 1 to 40 steps to run.",
              ["name", "prompt"]
            )
        }
        |> Map.merge(Ontic.Domains.Crossing.argument()),
        ["title", "mode", "steps"]
      ),
      tool(
        "flows.status",
        "Inspect the live status, stage progress, and secret-screened step results of a flow run by run_id, or list active flow runs for your current thread or project when run_id is omitted. Name instance for a flow on another of #{Ontic.Identity.display_name()}'s machines, or without run_id for all of them there in your domain.",
        %{
          "instance" => Elsewhere.instance(),
          "run_id" =>
            str("Optional flow run UUID. Omit to list active runs for your thread or project."),
          "status" =>
            enum(
              ~w(active all queued running completed failed cancelled),
              "When listing runs without run_id, filter by status (default active)."
            ),
          "limit" => int("Maximum number of runs to return when listing (1 to 50, default 20).")
        },
        []
      ),
      tool(
        "flows.cancel",
        "Cancel an active flow run, marking pending and running steps cancelled and stopping any live helper sessions started by it.",
        %{
          "run_id" => str("The flow run UUID returned by flows.start."),
          "reason" => str("Optional short reason for cancelling the flow.")
        },
        ["run_id"]
      )
    ]
  end

  @impl Ontic.Tools
  def call("flows.start", args, %Context{} = ctx) do
    attrs = %{
      title: args["title"],
      goal: args["goal"],
      mode: args["mode"],
      steps: args["steps"],
      project_id: ctx.session.project_id,
      parent_thread_id: ctx.session.thread_id,
      parent_session_id: ctx.session.id,
      domain: caller_domain(ctx)
    }

    case Flows.start_run(attrs) do
      {:ok, %Run{} = run} ->
        {:ok,
         %{
           run_id: run.id,
           title: run.title,
           goal: Run.goal(run),
           mode: Atom.to_string(run.mode),
           status: Atom.to_string(run.status),
           current_stage: run.current_stage,
           steps: render_steps(run, run.steps),
           message:
             "Started #{run.mode} flow \"#{run.title}\" (#{length(run.steps)} step(s)). " <>
               "Check progress with flows.status or wait for the completion wake."
         }}

      {:error, {:secret_scan_unavailable, _reason}} ->
        {:error, "Ontic could not screen that flow definition for secrets. Try again."}

      {:error, message} when is_binary(message) ->
        {:error, message}

      {:error, reason} ->
        {:error, "Could not start the flow. " <> Ontic.Reason.words(reason, "flows.run")}
    end
  end

  def call("flows.status", args, %Context{} = ctx),
    do: Elsewhere.read("flows.status", args, ctx, "flows", fn -> flows(args, ctx) end)

  def call("flows.cancel", args, %Context{} = ctx) do
    with {:ok, run_id} <- required(args, "run_id") do
      case Flows.get_run(run_id) do
        %Run{} = run ->
          if visible?(run, ctx) do
            do_cancel(run_id, optional(args, "reason"))
          else
            {:error, "Unknown flow run #{run_id}."}
          end

        nil ->
          {:error, "Unknown flow run #{run_id}."}
      end
    end
  end

  defp flows(args, ctx) do
    case optional(args, "run_id") do
      run_id when is_binary(run_id) ->
        case Flows.get_run(run_id) do
          %Run{} = run ->
            if visible?(run, ctx) do
              {:ok, render_run(run)}
            else
              {:error, "Unknown flow run #{run_id}."}
            end

          nil ->
            {:error, "Unknown flow run #{run_id}."}
        end

      nil ->
        limit =
          case integer(args, "limit") do
            n when is_integer(n) and n >= 1 -> min(n, 50)
            _ -> 20
          end

        filters =
          [status: status(args), limit: limit]
          |> maybe_put_scope(ctx)
          |> maybe_put_domain(ctx)

        runs =
          filters
          |> Flows.list_runs()
          |> Enum.filter(&visible?(&1, ctx))

        {:ok,
         %{
           runs: Enum.map(runs, &render_run/1),
           total: length(runs)
         }}
    end
  end

  defp do_cancel(run_id, reason) do
    case Flows.cancel_run(run_id, reason) do
      {:ok, %Run{} = run} ->
        {:ok,
         run
         |> render_run()
         |> Map.put(:message, "Cancelled flow \"#{run.title}\".")}

      {:error, {:already_finished, status}} ->
        {:error, "Flow run #{run_id} already finished with status #{status}."}

      {:error, :not_found} ->
        {:error, "Unknown flow run #{run_id}."}

      {:error, {:secret_scan_unavailable, _why}} ->
        {:error, "Ontic could not screen that cancellation reason for secrets. Try again."}

      {:error, other} ->
        {:error,
         "Could not cancel flow run #{run_id}. " <> Ontic.Reason.words(other, "flows.cancel")}
    end
  end

  defp caller_domain(%Context{} = ctx) do
    if Context.work?(ctx), do: :work, else: ctx.session.domain || :personal
  end

  defp visible?(%Run{} = run, %Context{} = ctx) do
    if Context.work?(ctx) do
      run.domain != :personal or
        (is_binary(ctx.shared_project_id) and run.project_id == ctx.shared_project_id)
    else
      true
    end
  end

  defp maybe_put_scope(filters, %Context{session: %{thread_id: tid}}) when is_binary(tid),
    do: Keyword.put(filters, :parent_thread_id, tid)

  defp maybe_put_scope(filters, %Context{session: %{project_id: pid}}) when is_binary(pid),
    do: Keyword.put(filters, :project_id, pid)

  defp maybe_put_scope(filters, _ctx), do: filters

  defp maybe_put_domain(filters, %Context{shared_project_id: nil} = ctx) do
    if Context.work?(ctx), do: Keyword.put(filters, :domain, :work), else: filters
  end

  defp maybe_put_domain(filters, _ctx), do: filters

  @doc "The `status` of `args` as `Ontic.Flows.list_runs/1` takes it."
  @spec status(map()) :: :active | String.t() | nil
  def status(args) do
    case optional(args, "status") do
      "all" -> nil
      nil -> :active
      other -> other
    end
  end

  @doc "A flow run as `flows.status` tells of it."
  @spec shown(Run.t()) :: map()
  def shown(run), do: render_run(run)

  defp render_run(%Run{} = run) do
    steps = if is_list(run.steps), do: run.steps, else: []
    total = length(steps)
    completed = Enum.count(steps, &(&1.status == :completed))
    running = Enum.count(steps, &(&1.status == :running))
    failed = Enum.count(steps, &(&1.status == :failed))

    %{
      run_id: run.id,
      title: run.title,
      goal: Run.goal(run),
      mode: Atom.to_string(run.mode),
      status: Atom.to_string(run.status),
      domain: run.domain && Atom.to_string(run.domain),
      current_stage: run.current_stage,
      progress: %{
        total: total,
        completed: completed,
        running: running,
        failed: failed
      },
      error: run.error,
      started_at: iso(run.started_at),
      finished_at: iso(run.finished_at),
      steps: render_steps(run, steps)
    }
  end

  defp render_steps(run, steps) do
    goals = Run.step_goals(run)
    Enum.map(steps, &render_step(&1, goals[&1.name]))
  end

  defp render_step(%Step{} = step, goal) do
    %{
      id: step.id,
      name: step.name,
      goal: goal,
      stage: step.stage_index,
      role: step.role,
      harness: step.harness,
      status: Atom.to_string(step.status),
      attempt: step.attempt,
      max_attempts: step.max_attempts,
      session_id: step.session_id,
      output_summary: preview(step.output),
      error: step.error,
      started_at: iso(step.started_at),
      finished_at: iso(step.finished_at)
    }
  end

  defp preview(nil), do: nil

  defp preview(text) when is_binary(text) do
    trimmed = String.trim(text)

    cond do
      trimmed == "" -> nil
      String.length(trimmed) <= @max_preview -> trimmed
      true -> String.slice(trimmed, 0, @max_preview) <> "..."
    end
  end

  defp iso(nil), do: nil
  defp iso(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
end
