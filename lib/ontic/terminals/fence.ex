defmodule Ontic.Terminals.Fence do
  @moduledoc """
  The code of a fence in a message as a command for a terminal (ontic.terminals.page_chat). An
  agent wrote it, so it is text that the owner reads first.
  """

  @shells ~w(sh bash zsh shell console)
  @most 8_000

  @doc "Whether a fence in `lang` holds commands."
  @spec shell?(String.t()) :: boolean()
  def shell?(lang), do: lang in @shells

  @doc """
  What of `text` a shell gets. In a console fence those are the lines after a prompt, without it,
  where there are any. A character that a screen does not show is left out.
  """
  @spec command(String.t(), String.t()) :: {:ok, String.t()} | :error
  def command(text, lang) do
    with true <- shell?(lang) and String.valid?(text),
         command = text |> String.replace(~r/[^\P{C}\n\t]/u, "") |> typed(lang) |> String.trim(),
         true <- command != "" and byte_size(command) <= @most,
         do: {:ok, command},
         else: (_ -> :error)
  end

  defp typed(text, "console") do
    case Regex.scan(~r/^\s*[$%] (.+)$/m, text, capture: :all_but_first) do
      [] -> text
      lines -> Enum.map_join(lines, "\n", &hd/1)
    end
  end

  defp typed(text, _lang), do: text

  @doc "What a terminal is called that opens for `command`: how the command begins."
  @spec title(String.t()) :: String.t()
  def title(command) do
    command |> String.split() |> Enum.take(2) |> Enum.join(" ") |> String.slice(0, 24)
  end
end
