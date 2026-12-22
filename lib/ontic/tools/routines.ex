defmodule Ontic.Tools.Routines do
  @moduledoc """
  The routines family: `routines.propose`, allowing PMs and agents to propose
  long-lived recurring schedules (>7 days, such as daily or hourly Jira/Slack/CI
  sweeps).

  When the project or agent has `routines_auto` autonomy enabled, the routine
  activates immediately as a live `Ontic.Schedules.Schedule`. Otherwise it
  stages a durable `:routine_proposal` hold for the owner to approve
  (`Ontic.Holds.approve/3`), which creates the schedule and wakes the proposing
  session.
  """
  @behaviour Ontic.Tools

  import Ontic.Tools.Schema

  alias Ontic.{Agents, Autonomy, Domains, Holds, Ledger, Projects, Schedules}
  alias Ontic.Agents.Agent
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Schedules.Cadence
  alias Ontic.Tools.Context

  @impl Ontic.Tools
  def tools do
    [
      tool(
        "routines.propose",
        "Propose a recurring scheduled routine (for ongoing sweeps longer than 7 days, such as daily or hourly Jira, Slack, or CI checks). Pass either a 5-field cron expression or interval_hours (1 to 24). When the project or agent has routines_auto autonomy enabled, Ontic activates the routine immediately; otherwise it stages a proposal for #{Ontic.Identity.display_name()}'s approval and creates the routine and wakes you once approved.",
        %{
          "name" => str("Short name of the routine (e.g. \"Daily Jira and Slack sweep\")."),
          "prompt" => str("Exact instruction the target agent should execute on each run."),
          "cron" =>
            str(
              "5-field wall-clock cron expression (at most once per hour), e.g. \"0 9 * * 1-5\" or \"0 */2 * * *\"."
            ),
          "interval_hours" =>
            int(
              "Convenience alternative to cron: run every N hours (1, 2, 3, 4, 6, 8, 12, or 24)."
            ),
          "delivery" =>
            enum(
              ~w(own_thread main_chat),
              "Where each run lands: own_thread (dedicated routine thread, default) or main_chat."
            ),
          "agent_slug" =>
            str(
              "Optional target chat agent slug (defaults to you if you are a chat agent, else your project's PM)."
            ),
          "reason" =>
            str("Optional: one sentence explaining why this recurring routine is worth running.")
        },
        ["name", "prompt"]
      )
    ]
  end

  @impl Ontic.Tools
  def call("routines.propose", args, %Context{} = ctx) do
    with {:ok, name} <- required(args, "name"),
         {:ok, prompt} <- required(args, "prompt"),
         {:ok, cron} <- resolve_cron(args, ctx.now),
         {:ok, delivery} <- resolve_delivery(args["delivery"]),
         {:ok, target_agent} <- resolve_agent(args, ctx),
         :ok <- check_domain(ctx, target_agent),
         {:ok, _place} <- Schedules.place(target_agent.id) do
      if routines_auto?(ctx) do
        activate_routine(ctx, name, prompt, cron, delivery, target_agent)
      else
        propose_routine(ctx, args, name, prompt, cron, delivery, target_agent)
      end
    else
      {:error, {:refused, message}} ->
        {:error, message}

      {:error, {:screen_unfinished, _fields, _why}} ->
        {:error, "Ontic could not screen that routine proposal for secrets. Try again."}

      {:error, message} when is_binary(message) ->
        {:error, message}

      {:error, reason} ->
        {:error, "Could not propose routine (#{inspect(reason)})."}
    end
  end

  defp routines_auto?(%Context{session: session}) do
    autonomy = Rows.autonomy(session.id) || Autonomy.for_session(session)
    autonomy["routines_auto"] == true
  end

  defp activate_routine(ctx, name, prompt, cron, delivery, target_agent) do
    attrs = %{
      "name" => name,
      "prompt" => prompt,
      "agent_id" => target_agent.id,
      "cron" => cron,
      "delivery" => delivery
    }

    case Schedules.create(attrs, ctx.now) do
      {:ok, schedule} ->
        _ =
          Ledger.transact(
            ctx.actor,
            "Activated routine \"#{schedule.name}\" via autonomy",
            fn _ -> {:ok, :ok} end,
            screen_reason: false
          )

        {:ok,
         %{
           schedule_id: schedule.id,
           status: "active",
           auto_activated: true,
           name: schedule.name,
           cron: schedule.cron,
           cadence: Cadence.phrase(schedule.cron),
           agent: target_agent.slug,
           delivery: delivery,
           next_run_at: schedule.next_run_at && DateTime.to_iso8601(schedule.next_run_at),
           message:
             "Activated routine \"#{schedule.name}\" (#{Cadence.phrase(schedule.cron)}) for #{target_agent.name} via autonomy."
         }}

      {:error, {:refused, message}} ->
        {:error, message}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:error, Ontic.Tools.Render.error(changeset)}

      {:error, reason} ->
        {:error, "Could not activate routine (#{inspect(reason)})."}
    end
  end

  defp propose_routine(ctx, args, name, prompt, cron, delivery, target_agent) do
    case Holds.open_routine_proposal(ctx, %{
           name: name,
           prompt: prompt,
           cron: cron,
           cadence: Cadence.phrase(cron),
           delivery: delivery,
           target_agent: target_agent,
           reason: optional(args, "reason")
         }) do
      {:ok, hold} ->
        {:ok,
         %{
           hold_id: hold.id,
           hold: hold.ref,
           status: "pending",
           name: name,
           cron: cron,
           cadence: Cadence.phrase(cron),
           agent: target_agent.slug,
           delivery: delivery,
           message:
             "Proposed routine \"#{name}\" (#{Cadence.phrase(cron)}) for #{target_agent.name} as hold #{hold.ref}. " <>
               "Waiting for #{Ontic.Identity.display_name()} to approve."
         }}

      {:error, {:screen_unfinished, _fields, _why}} ->
        {:error, "Ontic could not screen that routine proposal for secrets. Try again."}

      {:error, reason} ->
        {:error, "Could not propose routine (#{inspect(reason)})."}
    end
  end

  defp resolve_cron(args, now) do
    case {optional(args, "cron"), integer(args, "interval_hours")} do
      {cron, _} when is_binary(cron) ->
        normalized = Cadence.normalize(cron)

        case Cadence.check(normalized, now) do
          :ok -> {:ok, normalized}
          {:error, msg} -> {:error, msg}
        end

      {nil, hours} when is_integer(hours) ->
        cron_for_hours(hours)

      {nil, nil} ->
        {:error, "Pass either cron (5-field expression) or interval_hours (1 to 24)."}
    end
  end

  defp cron_for_hours(1), do: {:ok, "0 * * * *"}
  defp cron_for_hours(24), do: {:ok, "0 9 * * *"}

  defp cron_for_hours(n) when n in [2, 3, 4, 6, 8, 12],
    do: {:ok, "0 */#{n} * * *"}

  defp cron_for_hours(_other),
    do:
      {:error,
       "interval_hours must be 1, 2, 3, 4, 6, 8, 12, or 24 (or pass an explicit cron expression)."}

  defp resolve_delivery(nil), do: {:ok, "own_thread"}
  defp resolve_delivery(val) when val in ["own_thread", "main_chat"], do: {:ok, val}
  defp resolve_delivery(_), do: {:error, "delivery must be own_thread or main_chat."}

  defp resolve_agent(args, ctx) do
    case optional(args, "agent_slug") do
      nil ->
        default_target_agent(ctx)

      slug ->
        case Agents.get(slug) do
          %Agent{kind: :chat} = agent -> {:ok, agent}
          _ -> {:error, "Target agent #{slug} must be an existing chat agent."}
        end
    end
  end

  defp default_target_agent(%Context{agent: %Agent{kind: :chat} = agent}), do: {:ok, agent}

  defp default_target_agent(%Context{session: %{project_id: pid}}) when is_binary(pid) do
    with %{lead_agent_id: lead_id} when is_binary(lead_id) <- Projects.get(pid, as: :owner),
         %Agent{kind: :chat} = lead <- Agents.get(lead_id) do
      {:ok, lead}
    else
      _ -> {:error, "Specify agent_slug for the chat agent that should run this routine."}
    end
  end

  defp default_target_agent(_ctx),
    do: {:error, "Specify agent_slug for the chat agent that should run this routine."}

  # Work sessions cannot propose routines targeting personal agents or projects.
  defp check_domain(ctx, target_agent) do
    if Context.work?(ctx) do
      case Schedules.place(target_agent.id) do
        {:ok, %{domain: :work}} ->
          :ok

        {:ok, %{domain: :personal}} ->
          {:error, "A work session cannot propose a routine in the personal domain."}

        {:error, _} = error ->
          error
      end
    else
      # Verify the calling session's profile is allowed for its own domain too.
      if Domains.allowed?(
           ctx.session.domain || :personal,
           {ctx.session.harness, ctx.session.profile}
         ) do
        :ok
      else
        {:error, "This profile cannot propose a routine in this domain."}
      end
    end
  end
end
