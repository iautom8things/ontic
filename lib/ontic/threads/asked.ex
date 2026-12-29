defmodule Ontic.Threads.Asked do
  @moduledoc """
  A question from the ask window, read back from its message (ontic.web.shell.req.ask_about).

  `OnticWeb.AskSheet.message/3` puts Ontic's own text behind the person's words: what the
  question is about, its state, what the page showed, and how to answer. The agent needs all of
  it. A reader of the thread wants the question, so this takes the two apart again. It reads the
  text alone, so an old message and one of a linked machine read the same.
  """

  @enforce_keys [:question, :about, :shows, :rest]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          question: String.t(),
          about: String.t(),
          shows: :row | :inside | :page | nil,
          rest: String.t()
        }

  @subject ~r/\A(?<about>About (?:the [^\n]+ page|(?:pull request|worker|artifact|routine|watch|ticket) [^\n]+?))(?:, titled "[^"\n]*")?(?:\n|\z)/u
  @row "\nWhat its row on the page shows, listed by Ontic."
  @inside "\nWhat the artifact shows in view, listed by Ontic."
  @page "\nWhat the page shows now, "

  # A message whose row was gone, or from before rows went along, has only a link or a state.
  # A person can write "About worker 7" too, so without one of these the text stays whole.
  @plain ~r{\A[^\n]+\n(?:https?://|/|(?:State|Kind|Runs): )}

  @doc "The parts of a message of the ask window, or nil for any other text."
  @spec split(String.t()) :: t() | nil
  def split(text) when is_binary(text) do
    # Ontic's part has no second blank line before "About". The person's words can.
    with [_ | _] = found <- :binary.matches(text, "\n\nAbout "),
         {at, _length} = List.last(found),
         rest = binary_part(text, at + 2, byte_size(text) - at - 2),
         %{"about" => about} <- Regex.named_captures(@subject, rest),
         shows = shows(rest),
         true <- shows != nil or rest =~ @plain do
      %__MODULE__{
        question: binary_part(text, 0, at),
        about: about,
        shows: shows,
        rest: String.trim_trailing(rest)
      }
    else
      _other -> nil
    end
  end

  defp shows(rest) do
    cond do
      String.contains?(rest, @row) -> :row
      String.contains?(rest, @inside) -> :inside
      String.contains?(rest, @page) -> :page
      true -> nil
    end
  end

  @doc "What the person asked. Any other text comes back as it is."
  @spec question(String.t()) :: String.t()
  def question(text) do
    case split(text) do
      %{question: question} -> question
      nil -> text
    end
  end

  @doc "What the person asked and, in one line, about what. Any other text comes back as it is."
  @spec words(String.t()) :: String.t()
  def words(text) do
    case split(text) do
      %{question: question, about: about} -> question <> "\n\n" <> about
      nil -> text
    end
  end
end
