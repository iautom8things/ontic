defmodule Ontic.Events.Adf do
  @moduledoc """
  The plain words of a text in Jira's document format (ontic.events.jira). A mark or a block it
  does not know gives the words inside it.
  """

  @lines ~w(paragraph heading codeBlock blockquote listItem taskItem decisionItem tableRow rule)

  @doc "The words of `document`, a line for each paragraph, or nil without any."
  @spec text(term()) :: String.t() | nil
  def text(document) do
    text = document |> words() |> IO.iodata_to_binary()
    text = text |> String.replace(~r/[ \t]*\n\s*/, "\n") |> String.trim()
    if text != "", do: text
  end

  defp words(text) when is_binary(text), do: text
  defp words(%{"type" => "text", "text" => text}) when is_binary(text), do: text
  defp words(%{"type" => "hardBreak"}), do: "\n"

  defp words(%{"type" => type, "content" => [_ | _] = content}) do
    inside = Enum.map(content, &words/1)

    cond do
      type in ~w(listItem taskItem) ->
        ["\n- ", String.trim_leading(IO.iodata_to_binary(inside)), "\n"]

      type in ~w(tableCell tableHeader) ->
        [String.trim(IO.iodata_to_binary(inside)), " "]

      type in @lines ->
        ["\n", inside, "\n"]

      true ->
        inside
    end
  end

  # A mention, an emoji, a status or a link card holds its words beside the type.
  defp words(%{"attrs" => %{} = attrs}) do
    Enum.find_value(~w(text shortName url), "", &if(is_binary(attrs[&1]), do: attrs[&1]))
  end

  defp words(_other), do: ""
end
