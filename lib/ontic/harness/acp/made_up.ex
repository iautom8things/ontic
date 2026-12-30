defmodule Ontic.Harness.ACP.MadeUp do
  @moduledoc """
  Finds where a reply stops and the model goes on with made-up messages. agy
  gives its model each prompt between role marks, and a model that does not
  stop at the end of its reply can write the next marks itself: a line that
  says only `user`, and a `<USER_REQUEST>` or a `<SYSTEM_MESSAGE>` on the next.
  Nobody sent what follows.

  A reply can also quote those marks. One in the middle of a line or in a
  fenced code block is a quote, unless the blank lines a runaway reply writes
  come right before it.
  """

  @marks ["user\n<USER_REQUEST>", "user\nThe following is a <SYSTEM_MESSAGE>"]
  @longest @marks |> Enum.map(&byte_size/1) |> Enum.max()
  @runaway String.duplicate("\n", 20)
  @fence ~r/^ {0,3}(`{3,}|~{3,})(.*)$/m

  @doc "A whole reply as what it says and the made-up part after it, or nil."
  @spec split(String.t()) :: {String.t(), String.t() | nil}
  def split(text) do
    case feed("", text) do
      {:made_up, said, made_up} -> {String.trim_trailing(said), made_up}
      {:said, said, held} -> {said <> held, nil}
    end
  end

  @doc """
  The next piece `new` of a reply that already says `before`. `{:said, text,
  held}` holds back an end that may still become a mark, for the caller to put
  before the next piece. `{:made_up, text, rest}` found the mark `rest` starts with.
  """
  @spec feed(String.t(), String.t()) ::
          {:said, String.t(), String.t()} | {:made_up, String.t(), String.t()}
  def feed(before, new) do
    leak =
      new
      |> :binary.matches(@marks)
      |> Enum.find(fn {at, _size} ->
        said = before <> binary_part(new, 0, at)
        line_start?(said) and (String.ends_with?(said, @runaway) or not fenced?(said))
      end)

    case leak do
      {at, _size} ->
        {:made_up, binary_part(new, 0, at), binary_part(new, at, byte_size(new) - at)}

      nil ->
        hold(before, new)
    end
  end

  defp hold(before, new) do
    size = byte_size(new)

    held =
      Enum.find(min(size, @longest - 1)..1//-1, 0, fn n ->
        tail = binary_part(new, size - n, n)

        Enum.any?(@marks, &String.starts_with?(&1, tail)) and
          line_start?(before, new, size - n)
      end)

    {:said, binary_part(new, 0, size - held), binary_part(new, size - held, held)}
  end

  defp line_start?(before, _new, 0), do: line_start?(before)
  defp line_start?(_before, new, at), do: :binary.at(new, at - 1) == ?\n

  defp line_start?(""), do: true
  defp line_start?(said), do: String.ends_with?(said, "\n")

  # Whether `said` ends inside a code block: its last fence opened one.
  defp fenced?(said) do
    @fence
    |> Regex.scan(said, capture: :all_but_first)
    |> Enum.reduce(nil, fn
      [mark, _info], nil -> mark
      [mark, info], open -> if closes?(mark, info, open), do: nil, else: open
    end) != nil
  end

  defp closes?(mark, info, open),
    do: String.starts_with?(mark, open) and String.trim(info) == ""
end
