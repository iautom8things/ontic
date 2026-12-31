defmodule Ontic.Events.Filter do
  @moduledoc """
  What a subscription wants (ontic.events.filter): a map of field to a list of values. An event
  matches when every field that is set holds one of its values. `text_any` looks for its words
  anywhere in the text, and fits every event whose text the service may not pass on (`withheld?`),
  since nobody can look there. `actors` looks for a whole name. Both take any letter case, and
  there are no patterns. An event can be in several places, and one of them is enough. The resource `@direct`
  stands for all direct messages, whatever their conversation.
  """

  alias Ontic.Events.Provider

  @type t :: %{String.t() => [String.t()]}

  @exact %{"kinds" => :kind, "resources" => :resource, "subjects" => :subject}
  @fields Map.keys(@exact) ++ ["actors", "text_any"]
  @direct "@direct"

  @doc "Every field a filter can have."
  @spec fields() :: [String.t()]
  def fields, do: @fields

  @doc "The resource that stands for all direct messages."
  @spec direct() :: String.t()
  def direct, do: @direct

  @doc "Whether `filter` asks for all direct messages."
  @spec all_direct?(t()) :: boolean()
  def all_direct?(filter), do: @direct in (filter["resources"] || [])

  @doc "The filter of `given`, or why a provider that answers `known` cannot take it."
  @spec new(term(), [String.t()]) :: {:ok, t()} | {:error, String.t()}
  def new(given, known) when is_map(given) do
    Enum.reduce_while(given, {:ok, %{}}, fn {field, values}, {:ok, filter} ->
      cond do
        field not in known ->
          {:halt,
           {:error,
            "This source has no filter #{inspect(field)}. It has #{Enum.join(known, ", ")}."}}

        not values?(values) ->
          {:halt, {:error, "#{field} takes a list of texts that are not empty."}}

        true ->
          {:cont, {:ok, Map.put(filter, field, values |> Enum.uniq() |> Enum.sort())}}
      end
    end)
  end

  def new(_given, _known), do: {:error, "A filter is a map of field to a list of texts."}

  defp values?([_ | _] = values),
    do: Enum.all?(values, &(is_binary(&1) and String.trim(&1) != ""))

  defp values?(_values), do: false

  @doc "Whether `event` is one that `filter` wants."
  @spec match?(t(), Provider.event()) :: boolean()
  def match?(filter, event) do
    (event[:asked_only?] != true or is_map_key(filter, "kinds")) and
      Enum.all?(filter, &holds?(&1, event))
  end

  # Nobody can look for words in a text that stays with the service, so the event is told.
  defp holds?({"text_any", _words}, %{withheld?: true}), do: true

  defp holds?({"text_any", words}, event) do
    text = fold(event[:text] || "")
    Enum.any?(words, &String.contains?(text, fold(&1)))
  end

  defp holds?({"actors", names}, event),
    do: event[:actor] != nil and fold(event.actor) in Enum.map(names, &fold/1)

  defp holds?({"resources", values}, event) do
    event[:resource] in values or Enum.any?(event[:places] || [], &(&1 in values)) or
      (event[:direct?] == true and @direct in values)
  end

  defp holds?({field, values}, event), do: event[Map.fetch!(@exact, field)] in values

  defp fold(text), do: text |> String.normalize(:nfkc) |> String.downcase()
end
