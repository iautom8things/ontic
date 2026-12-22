defmodule Ontic.Tools.Look do
  @moduledoc """
  The look family. `look.tokens` is listed for every agent.
  `look.set_tokens` ("Change the look") is listed only where the
  definition grants it, the chief of staff's by default. There is no
  `look.propose`.

  A set commits through `Ontic.Look.set/4` as the calling turn, and every
  open page updates through the ledger listener. Its answer is a change
  card: the version, what changed, Undo, and every warning `Ontic.Look`
  returns: bounds, and each declared color pair (`Ontic.Look.Pairs`) the
  change left under its floor. A warning never stops a change. A change
  that breaks a token's grammar, or names an unknown or seed-only token,
  commits nothing and says which tokens failed.
  """
  @behaviour Ontic.Tools

  import Ontic.Tools.Schema

  alias Ontic.Look

  @impl Ontic.Tools
  def tools do
    [
      tool(
        "look.tokens",
        "The look as data: the current version and every --o- token with its group, type, use, and its day (light) and night (dark) values or one shared value.",
        %{}
      ),
      tool(
        "look.set_tokens",
        "Change the look. Sets token values as a new version that every open page shows within seconds, with Undo on the change card. Low contrast, crowded agent hues and out-of-bounds sizes still commit and come back as warnings; a value that breaks its token's type commits nothing.",
        %{
          "changes" =>
            objects(
              %{
                "token" => str("The token's name without --o-, such as accent or sp-4."),
                "light" => str("The day value."),
                "dark" => str("The night value."),
                "value" => str("The one value, for a token with no day and night values.")
              },
              "The tokens to set.",
              ["token"]
            ),
          "what" => str("What the change does, in a few words, for the change card."),
          "ask" =>
            str("#{Ontic.Identity.display_name()}'s words that asked for it, if they asked."),
          "expected_version" => int("The look version you last read. Default: the current one.")
        },
        ["changes"]
      )
    ]
  end

  @impl Ontic.Tools
  def call("look.tokens", _args, _ctx) do
    {version, tokens} = Look.snapshot()

    {:ok,
     %{
       version: version,
       tokens:
         for t <- tokens do
           %{
             name: t.name,
             group: t.group,
             type: t.type,
             use: t.use,
             light: t.light,
             dark: t.dark,
             value: t.value
           }
           |> Map.reject(fn {_k, v} -> is_nil(v) end)
         end
     }}
  end

  def call("look.set_tokens", args, ctx) do
    changes = if is_list(args["changes"]), do: args["changes"], else: []
    expected = integer(args, "expected_version") || Look.version()
    meta = %{what: optional(args, "what"), ask: optional(args, "ask"), via: "look.set_tokens"}

    case Look.set(ctx.actor, changes, meta, expected) do
      {:ok, %{version: version, warnings: warnings}} ->
        card = card(version, warnings, ctx)
        {:ok, %{change_card: card, message: message(card)}}

      {:error, {:invalid, problems}} ->
        tokens = problems |> Enum.map(& &1.token) |> Enum.reject(&is_nil/1) |> Enum.uniq()

        {:error,
         "Nothing changed. " <>
           Enum.map_join(problems, " ", & &1.reason) <>
           if(tokens == [], do: "", else: " Failing tokens: #{Enum.join(tokens, ", ")}.")}

      {:error, reason} ->
        {:error, Look.message(reason, expected) |> then(&("Nothing changed. " <> &1))}
    end
  end

  # The change card: the version, its changes, Undo and every warning.
  defp card(version, warnings, ctx) do
    %{
      version: version.n,
      who: ctx.agent.name,
      what: version.what,
      changes: version.diff,
      undo: %{label: "Undo", version: version.n},
      warnings: warnings
    }
  end

  defp message(%{version: n, warnings: []}),
    do: "Committed v#{n}. Every open page shows it, with Undo on the change card."

  defp message(%{version: n, warnings: warnings}) do
    "Committed v#{n}. Every open page shows it, with Undo on the change card. Warnings: " <>
      Enum.map_join(warnings, " ", & &1.message)
  end
end
