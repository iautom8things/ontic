defmodule Ontic.Tools.Helpers do
  @moduledoc """
  `helpers.ask` and `helpers.council` start helpers. `helpers.settle` ends one.
  The Triage PM grants all three through `helpers.*`.
  Each call goes through `Ontic.Helpers` with the calling
  session as the helper's parent. The description lists each harness's
  fallback models and effort levels from `Ontic.Harness.Models`.
  """
  @behaviour Ontic.Tools

  import Ontic.Tools.Schema

  alias Ontic.Domains.Crossing
  alias Ontic.Harness.Models
  alias Ontic.Helpers
  alias Ontic.Helpers.Away

  @impl Ontic.Tools
  def tools do
    model =
      str(
        "Defaults to the profile's first visible model. If the profile lists none, the harness's first fallback model is the default."
      )

    effort = enum(Models.levels(), "Pick a level the model supports or omit for its default.")

    [
      tool(
        "helpers.settle",
        "End a helper you started, here or on another machine, even before it answers. Its transcript stays available.",
        %{
          "session_id" => str("The helper session id returned by helpers.ask or helpers.council.")
        },
        ["session_id"]
      ),
      tool(
        "helpers.ask",
        "Spin up, launch or start another agent for a check, a review, a critique or a second opinion, on any harness, model and effort level. Use it whenever #{Ontic.Identity.display_name()} asks for another agent or another model's view. It runs as its own Ontic session on your project, reads your thread with conversations.read when the brief says so, and answers once: its answer comes back to you as a message when it finishes, so end your turn after you ask. It can write files: name the ones you want in the brief. It leaves a repo's own files alone unless the brief tells it to change them. Prefer workers.start for code work on a bw ticket; use helpers.ask as a fallback for focused unblocking when workers.start is broken or blocked. With instance it runs on another of #{Ontic.Identity.display_name()}'s machines, on a login of that machine, which the answer names. It sees none of your files and your thread only if it may read here, so write a brief that stands alone. A path of this machine means nothing there, and no file or picture goes along. #{choices()}.",
        %{
          "instance" => str("The machine it runs on, by its peers.json name, when not this one."),
          "topic" =>
            str(
              "Give the helper a short topic such as PR 310 Round 1 review so its thread stands out in the sidebar. Optional, one line. Omit it to show the model and effort. Keep secrets and brief text out of the topic."
            ),
          "brief" =>
            str(
              "What to check or answer, and what to send back: the claims, the files or the question, the files to write, if any, and the shape of the answer."
            ),
          "harness" => enum(Enum.map(Models.harnesses(), &Atom.to_string/1), "Where it runs."),
          "model" => model,
          "effort" => effort,
          "profile" =>
            str(
              "The login it runs on. Leave it out unless #{Ontic.Identity.display_name()} named one: it takes yours when the harness is yours, else the harness's first login that fits your project. A name the harness does not have starts nothing, and the answer lists the ones it has. Antigravity has one, default."
            )
        }
        |> Map.merge(Crossing.argument()),
        ["brief", "harness"]
      ),
      tool(
        "helpers.council",
        "Ask a council: 2 to #{Helpers.council_max()} agents answer one brief side by side, on any mix of harnesses, models and effort levels, each in its own Ontic session. Use it when #{Ontic.Identity.display_name()} asks for several views at once, a panel, a vote or a debate. Their answers come back to you as one message once every member has finished, so end your turn after you ask. Each member can write files, as a helper of helpers.ask can: give each a path of its own. A member can sit on another of #{Ontic.Identity.display_name()}'s machines by instance, as for helpers.ask: then the brief must stand alone. #{choices()}.",
        %{
          "topic" =>
            str(
              "What the council is about, in one line. It shows on each member's thread, so keep secrets out of it."
            ),
          "brief" => str("What every member checks or answers, and the shape of the answer."),
          "instance" => str("The machine of every member that names none, when not this one."),
          "members" =>
            objects(
              %{
                "harness" =>
                  enum(Enum.map(Models.harnesses(), &Atom.to_string/1), "Where it runs."),
                "model" => model,
                "effort" => effort,
                "profile" => str("Default: as for helpers.ask."),
                "instance" =>
                  str(
                    "The machine this member runs on, by its peers.json name, when not this one."
                  ),
                "role" =>
                  str(
                    "Optional: the angle this member takes, in one line, such as skeptic or security reviewer."
                  )
              },
              "2 to #{Helpers.council_max()} members.",
              ["harness"]
            )
        }
        |> Map.merge(Crossing.argument()),
        ["topic", "brief", "members"]
      )
    ]
  end

  defp choices do
    "Each profile can offer other models. Effort levels vary by model. Fallback models: #{models()}. Harness effort levels: #{efforts()}"
  end

  defp models do
    Enum.map_join(Models.harnesses(), "; ", fn h ->
      "#{Models.name(h)} #{Enum.join(Models.models(h), ", ")}"
    end)
  end

  defp efforts do
    Enum.map_join(Models.harnesses(), "; ", fn h ->
      "#{Models.name(h)} #{Models.sentence(Models.efforts(h))}"
    end)
  end

  @impl Ontic.Tools
  def call("helpers.settle", args, ctx) do
    with {:ok, id} <- required(args, "session_id") do
      with {:error, _none} = error <- Helpers.settle(ctx, id), do: Away.settle(ctx, id) || error
    end
  end

  def call("helpers.ask", args, ctx) do
    instance = optional(args, "instance")

    if instance in [nil, Ontic.Instances.name()],
      do: ask_here(args, ctx),
      else: Away.ask(ctx, instance, args)
  end

  def call("helpers.council", args, ctx) do
    Helpers.council(ctx.session, %{
      topic: args["topic"],
      brief: args["brief"],
      members: args["members"],
      instance: optional(args, "instance"),
      ctx: ctx
    })
  end

  defp ask_here(args, ctx) do
    Helpers.ask(ctx.session, %{
      topic: args["topic"],
      brief: args["brief"],
      harness: args["harness"],
      model: optional(args, "model"),
      effort: optional(args, "effort"),
      profile: optional(args, "profile")
    })
  end
end
