defmodule Ontic.Terminals.Fence do
  @moduledoc """
  The code of a fence in a message as a command for a terminal (ontic.terminals.page_chat). An
  agent wrote it, so it is text that the owner reads first.
  """

  alias Ontic.Runtime.Gate
  alias Ontic.Runtime.Gate.{Normalize, Shell}
  alias Ontic.Terminals.Policy

  @shells ~w(sh bash zsh shell console)
  # What takes work away for good, and what runs text that nobody here has read.
  @careful ~w(rm dd eval source . --force --hard)
  @interpreters ~w(sh bash zsh dash ksh mksh csh tcsh fish python perl ruby node deno bun php lua
                   osascript pwsh)
  @fetchers ~w(curl wget)
  @most 8_000

  @doc "Whom the Hub names for a command that comes from a message."
  def from, do: "From the chat"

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

  @doc """
  Whether a click may run `command` at once: one line that a shell reads as it stands here and
  that asks for no password, takes nothing away for good and runs no text from elsewhere. Else
  they read it in the terminal first.
  """
  @spec now?(String.t()) :: boolean()
  def now?(command) do
    # <(...) and =(...) hand a program the output of another as a file.
    with false <- command =~ ~r/\n|[<>=]\(/,
         true <- Policy.literal?(command),
         {:ok, [_ | _] = commands} <- Shell.parse(command) do
      commands |> Enum.flat_map(& &1.words) |> Enum.all?(&plain?/1) and
        not Enum.any?(tl(commands), &interprets?/1) and
        not (Enum.any?(commands, & &1.piped?) and Enum.any?(commands, &fetches?/1))
    else
      _other -> false
    end
  end

  # In a pipe the interpreter can stand behind another program, as in env bash.
  defp interprets?(%{words: []}), do: true
  defp interprets?(%{piped?: true, words: words}), do: Enum.any?(words, &interpreter?/1)
  defp interprets?(%{words: [first | _]}), do: interpreter?(first)

  # python3.12 is python.
  defp interpreter?(%{text: text}),
    do: text |> Path.basename() |> String.replace(~r/[\d.]+\z/, "") |> Kernel.in(@interpreters)

  defp fetches?(%{words: words}), do: Enum.any?(words, &(Path.basename(&1.text) in @fetchers))

  defp plain?(%{text: text, dynamic?: dynamic?}),
    do: not (dynamic? or text in @careful or Policy.asks_secret?(text))

  @doc "Whether `command` also passes the floor of an agent's shell call in the folder `cwd`."
  @spec safe?(String.t(), String.t()) :: boolean()
  def safe?(command, cwd) do
    context = %{cwd: cwd, roots: [cwd]}
    call = Normalize.call(%{"tool" => "Bash", "command" => command, "cwd" => cwd}, context)
    now?(command) and Gate.classify(call, context) == :allow
  end

  @doc "What a terminal is called that opens for `command`: how the command begins."
  @spec title(String.t()) :: String.t()
  def title(command) do
    command |> String.split() |> Enum.take(2) |> Enum.join(" ") |> String.slice(0, 24)
  end
end
