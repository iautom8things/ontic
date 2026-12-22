defmodule Ontic.Look.CSS do
  @moduledoc """
  Compiles tokens into the CSS a page renders in `style#ontic-look`:

      :root{--o-<name>:<light or shared value>;...}
      @media (prefers-color-scheme: dark){:root:not([data-theme=light]){--o-<name>:<dark>;...}}
      :root[data-theme=dark]{--o-<name>:<dark>;...}

  The `--o-safe-*` block comes first. Its values come from the seed compiled
  into `Ontic.Look.Seed`, whatever tokens are passed, so it is byte-identical
  in every version's CSS and no look change can reach the controls drawn on
  it.

  Values pass through as written; they are safe in a style element because
  `Ontic.Look.Grammar` refuses <, braces and semicolons. Render the output
  raw, so a quoted font family keeps its quotes.
  """
  alias Ontic.Look.Seed

  @doc "The CSS for `tokens` (maps or structs with name, light, dark and value)."
  @spec compile([map()]) :: String.t()
  def compile(tokens), do: safe_block() <> block(Enum.reject(tokens, &Seed.safe?(&1.name)))

  @doc "The seed-only `--o-safe-*` block that starts every compiled CSS."
  @spec safe_block() :: String.t()
  def safe_block, do: block(Seed.safe_tokens())

  defp block(tokens) do
    light = Enum.map_join(tokens, &decl(&1.name, &1.value || &1.light))
    dark = tokens |> Enum.filter(& &1.dark) |> Enum.map_join(&decl(&1.name, &1.dark))

    ":root{#{light}}\n" <>
      "@media (prefers-color-scheme: dark){:root:not([data-theme=light]){#{dark}}}\n" <>
      ":root[data-theme=dark]{#{dark}}\n"
  end

  defp decl(name, value), do: "--o-#{name}:#{value};"
end
