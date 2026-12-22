defmodule Ontic.Tools.Commitments do
  @moduledoc """
  The commitments family: `commitments.track` and `commitments.resolve`, for
  durable follow-up promises ("I'll verify CI after deploy", "I'll follow up on
  Jira X") that survive scrollback and session restarts and surface in the
  thread Ledger bar and Home exceptions when blocked.
  """
  @behaviour Ontic.Tools

  import Ontic.Tools.Schema

  alias Ontic.Projects
  alias Ontic.Tools.Context
  alias Ontic.Workers.Commitment

  @triggers ~w(worker_done pr_event decision_answered watch manual)
  @trigger_map %{
    "worker_done" => :worker_done,
    "pr_event" => :pr_event,
    "decision_answered" => :decision_answered,
    "watch" => :watch,
    "manual" => :manual
  }
  @track_statuses ~w(open blocked)
  @track_status_map %{"open" => :open, "blocked" => :blocked}
  @resolve_statuses ~w(done cancelled blocked open)
  @resolve_status_map %{
    "done" => :done,
    "cancelled" => :cancelled,
    "blocked" => :blocked,
    "open" => :open
  }

  @impl Ontic.Tools
  def tools do
    [
      tool(
        "commitments.track",
        "Record a durable follow-up promise so it survives scrollback and session restarts and stays visible in the thread Ledger bar until resolved. Use whenever you tell #{Ontic.Identity.display_name()} you will follow up on something, verify a deploy, watch a ticket/PR, or take a next step after a trigger.",
        %{
          "summary" =>
            str("What you promised to do (e.g. \"Verify CI green on app#412 after deploy\")."),
          "next_action" => str("Optional: concrete next step to take when woken."),
          "wake_trigger" =>
            enum(
              @triggers,
              "What should wake or prompt completion: worker_done, pr_event, decision_answered, watch, or manual. Default: manual."
            ),
          "status" => enum(@track_statuses, "Initial status: open or blocked. Default: open."),
          "due_at" => str("Optional ISO 8601 target time for follow-up."),
          "project_slug" =>
            str(
              "Optional: project slug this commitment belongs to. Defaults to your session's project."
            )
        },
        ["summary"]
      ),
      tool(
        "commitments.resolve",
        "Mark a tracked promise done, cancelled, blocked, or reopened once completed or superseded.",
        %{
          "id" => str("The commitment id returned by commitments.track."),
          "status" =>
            enum(
              @resolve_statuses,
              "New status: done, cancelled, blocked, or open. Default: done."
            ),
          "resolution" =>
            str("Optional: short note or evidence of how it was resolved or why blocked.")
        },
        ["id"]
      )
    ]
  end

  @impl Ontic.Tools
  def call("commitments.track", args, %Context{} = ctx) do
    with {:ok, summary} <- required(args, "summary"),
         {:ok, due_at} <- time(args, "due_at"),
         {:ok, wake_trigger} <-
           parse_enum(args["wake_trigger"], @trigger_map, :manual, "wake_trigger"),
         {:ok, status} <- parse_enum(args["status"], @track_status_map, :open, "status"),
         {:ok, project} <- resolve_project(args, ctx),
         {:ok, promise} <-
           Commitment.track_promise(ctx.session, %{
             summary: summary,
             next_action: optional(args, "next_action"),
             wake_trigger: wake_trigger,
             status: status,
             due_at: due_at,
             project_id: (project && project.id) || ctx.session.project_id,
             domain: if(Context.work?(ctx), do: :work, else: ctx.session.domain || :personal)
           }) do
      {:ok,
       %{
         id: promise.id,
         summary: promise.summary,
         next_action: promise.next_action,
         wake_trigger: Atom.to_string(promise.wake_trigger),
         status: Atom.to_string(promise.status),
         due_at: promise.due_at,
         message: "Tracked commitment #{promise.id}: #{promise.summary}."
       }}
    end
  end

  def call("commitments.resolve", args, %Context{} = ctx) do
    with {:ok, id} <- required(args, "id"),
         {:ok, status} <- parse_enum(args["status"], @resolve_status_map, :done, "status"),
         {:ok, promise} <-
           Commitment.resolve_promise(id,
             status: status,
             resolution: optional(args, "resolution"),
             work_only: Context.work?(ctx)
           ) do
      {:ok,
       %{
         id: promise.id,
         status: Atom.to_string(promise.status),
         resolution: promise.resolution,
         resolved_at: promise.resolved_at,
         message: "Commitment #{promise.id} marked #{promise.status}."
       }}
    end
  end

  defp parse_enum(nil, _allowed, default, _field), do: {:ok, default}

  defp parse_enum(val, allowed, _default, field) when is_binary(val) do
    trimmed = String.trim(val)

    case Map.fetch(allowed, trimmed) do
      {:ok, atom} ->
        {:ok, atom}

      :error ->
        {:error, "#{field} must be one of #{Enum.join(Map.keys(allowed), ", ")}."}
    end
  end

  defp parse_enum(_val, allowed, _default, field),
    do: {:error, "#{field} must be one of #{Enum.join(Map.keys(allowed), ", ")}."}

  defp resolve_project(args, ctx) do
    case optional(args, "project_slug") do
      nil ->
        {:ok, nil}

      slug ->
        case Projects.get_by_id_or_slug(slug, as: Context.read_scope(ctx)) do
          nil -> {:error, "Unknown or inaccessible project #{slug}."}
          project -> {:ok, project}
        end
    end
  end
end
