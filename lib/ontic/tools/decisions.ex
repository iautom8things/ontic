defmodule Ontic.Tools.Decisions do
  @moduledoc """
  The decisions family: `decisions.ask`, a non-blocking structured decision ask
  wired directly to `Ontic.Holds` and `Ontic.Ontology`.

  The tool opens a durable `:decision_ask` hold and returns immediately with its
  `hold_id` and `hold` ref so the agent/PM keeps independent work moving. When
  the owner picks an option via `Ontic.Holds.answer_decision/4`, Ontic
  atomically writes a confirmed `decision` node + `agreement` fact and wakes the
  asking thread with its `[[f-...]]` ref.
  """
  @behaviour Ontic.Tools

  import Ontic.Tools.Schema

  alias Ontic.{Holds, Projects}
  alias Ontic.Ontology.DecisionAsk
  alias Ontic.Tools.Context

  @impl Ontic.Tools
  def tools do
    [
      tool(
        "decisions.ask",
        "Ask #{Ontic.Identity.display_name()} for a structured decision without blocking your turn. Opens a durable decision card on Home and in thread chrome, and returns immediately so you can keep independent work moving. When #{Ontic.Identity.display_name()} answers, Ontic records a confirmed decision agreement in the ontology and wakes you with its [[f-...]] ref. Never bury owner decisions in chat prose.",
        %{
          "topic" =>
            str(
              "Short title of the decision topic (becomes the decision node name in the ontology)."
            ),
          "question" => str("The exact question for the owner to decide."),
          "options" =>
            objects(
              %{
                "label" => str("Short choice label shown on the option button."),
                "summary" => str("One-line consequence or trade-off of this choice.")
              },
              "Choices to offer the owner (each with label and optional summary).",
              ["label"]
            ),
          "recommendation" =>
            str("Optional: the option label you recommend and one short sentence on why."),
          "project_slug" =>
            str(
              "Optional: project slug this decision belongs to. Defaults to your session's project."
            ),
          "impact" =>
            str("Optional: what depends on or changes with this decision (tickets, PRs, scope).")
        },
        ["topic", "question", "options"]
      )
    ]
  end

  @impl Ontic.Tools
  def call("decisions.ask", args, %Context{} = ctx) do
    with {:ok, topic} <- required(args, "topic"),
         {:ok, question} <- required(args, "question"),
         {:ok, options} <- DecisionAsk.normalize_options(args["options"]),
         {:ok, project} <- resolve_project(args, ctx),
         {:ok, hold} <-
           Holds.open_decision_ask(ctx, %{
             topic: topic,
             question: question,
             options: options,
             recommendation: optional(args, "recommendation"),
             impact: optional(args, "impact"),
             project: project
           }) do
      {:ok,
       %{
         hold_id: hold.id,
         hold: hold.ref,
         status: "pending",
         topic: topic,
         project: project && project.slug,
         message:
           "Opened decision ask #{hold.ref} for #{Ontic.Identity.display_name()} on \"#{topic}\". " <>
             "Keep independent work moving; Ontic will wake you with the confirmed [[f-...]] agreement when they decide."
       }}
    else
      {:error, {:screen_unfinished, _fields, _why}} ->
        {:error, "Ontic could not screen that decision ask for secrets. Try again."}

      {:error, message} when is_binary(message) ->
        {:error, message}

      {:error, reason} ->
        {:error, "Could not open decision ask (#{inspect(reason)})."}
    end
  end

  defp resolve_project(args, ctx) do
    case optional(args, "project_slug") do
      nil ->
        case ctx.session.project_id do
          nil -> {:ok, nil}
          id -> {:ok, Projects.get(id, as: Context.read_scope(ctx))}
        end

      slug ->
        case Projects.get_by_id_or_slug(slug, as: Context.read_scope(ctx)) do
          nil -> {:error, "Unknown or inaccessible project #{slug}."}
          project -> {:ok, project}
        end
    end
  end
end
