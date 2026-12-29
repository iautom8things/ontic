defmodule Ontic.Holds.Words do
  @moduledoc """
  What the owner writes on a card that waits for them (ontic.attention.own_words): a note with
  a choice, or an answer that is none of the choices.

  It is one text. A picture or a file they put into the field is a line of its own at its end,
  `Attached: name (id)`, with the id of the copy the machine of the card keeps
  (`Ontic.Attachments`). So it goes over a link and into every kind of card as it is.
  """
  alias Ontic.Attachments

  @attached ~r/^Attached: (.+) \(((?:work|personal)-[a-f0-9-]{36}-[a-f0-9]{64}\.[a-z0-9]{1,16})\)$/m
  @only_files "See what is attached."

  @doc "The text with its blank ends cut, or nil when nothing is left."
  @spec clean(term()) :: String.t() | nil
  def clean(text) when is_binary(text) do
    case String.trim(text) do
      "" -> nil
      text -> text
    end
  end

  def clean(_none), do: nil

  @doc "The words alone, without the lines of what is attached, or nil."
  @spec said(String.t() | nil) :: String.t() | nil
  def said(nil), do: nil
  def said(text), do: @attached |> Regex.replace(text, "") |> clean()

  @doc "The words with the names of what is attached, for a receipt."
  @spec shown(String.t()) :: String.t()
  def shown(text) do
    names = files(text)
    with_files = if names != [], do: "with #{Enum.join(names, ", ")}"

    if said = said(text),
      do: Enum.join([said | List.wrap(with_files)], ", "),
      else: with_files
  end

  @doc "What `text` adds to the `sent` text it grew from, or nil when it adds nothing."
  @spec later(String.t() | nil, String.t() | nil) :: String.t() | nil
  def later(text, sent) do
    words = String.replace_prefix(said(text) || "", said(sent) || "", "")
    lines = attached_lines(text) -- attached_lines(sent)

    [String.trim(words), Enum.join(lines, "\n")]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
    |> clean()
  end

  @doc "The names of what is attached."
  @spec files(String.t() | nil) :: [String.t()]
  def files(nil), do: []
  def files(text), do: for([_line, name, _id] <- Regex.scan(@attached, text), do: name)

  @doc "What is attached, as `Ontic.Attachments.taken/2` takes it."
  @spec refs(String.t()) :: [map()]
  def refs(text),
    do: for([_line, name, id] <- Regex.scan(@attached, text), do: %{"id" => id, "name" => name})

  @doc "The line that stands for the attachment `id` named `name`."
  @spec attached_line(String.t(), String.t()) :: String.t()
  def attached_line(name, id), do: "Attached: #{String.replace(name, ~r/\s+/u, " ")} (#{id})"

  @doc """
  A choice and a note as an answer keeps them: `{choice, note, own?}`. With no choice the words
  are the answer, and the note holds only what is attached.
  """
  @spec answer(term(), term()) :: {String.t() | nil, String.t() | nil, boolean()}
  def answer(choice, note) do
    note = clean(note)

    case clean(choice) do
      nil when note == nil -> {nil, nil, false}
      nil -> {said(note) || @only_files, attached(note), true}
      choice -> {choice, note, false}
    end
  end

  @doc "The answer a hold keeps of a choice and a note (`Ontic.Holds.answer_decision/4`)."
  @spec kept(term(), term()) :: map()
  def kept(choice, note) do
    {choice, note, own?} = answer(choice, note)

    Map.reject(
      %{"choice" => choice, "note" => note, "own" => if(own?, do: true)},
      fn {_key, value} -> is_nil(value) end
    )
  end

  @doc "What the owner typed, from an answer they take back: the field shows it again."
  @spec typed(map() | nil) :: String.t() | nil
  def typed(%{"own" => true, "choice" => words} = answer) do
    [if(words != @only_files, do: words), answer["note"]]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
    |> clean()
  end

  def typed(%{"note" => note}), do: note
  def typed(_none), do: nil

  defp attached(note), do: note |> attached_lines() |> Enum.join("\n") |> clean()

  defp attached_lines(nil), do: []
  defp attached_lines(text), do: @attached |> Regex.scan(text, capture: :first) |> List.flatten()

  @doc "The text for an agent, which reads what is attached from its path on disk."
  @spec for_agent(String.t() | nil) :: String.t() | nil
  def for_agent(nil), do: nil

  def for_agent(text) do
    Regex.replace(@attached, text, fn line, name, id ->
      case Attachments.locate(id, false) do
        {:ok, path, _mime} -> "Attached: #{name}, at `#{path}`"
        _gone -> line
      end
    end)
  end
end
