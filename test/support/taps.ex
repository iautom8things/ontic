defmodule OnticWeb.Taps do
  @moduledoc "What a tap on each button of a page sends to the page itself, components aside."

  @spec taps(String.t()) :: [{String.t(), map()}]
  def taps(html) do
    for node <- html |> LazyHTML.from_fragment() |> LazyHTML.query("[phx-click]"),
        [] == LazyHTML.attribute(node, "phx-target"),
        [click] = LazyHTML.attribute(node, "phx-click"),
        {event, params} <- sent(click),
        do: {event, Map.merge(values(node), params)}
  end

  defp sent("[" <> _ = js) do
    for ["push", %{"event" => event} = push] <- Jason.decode!(js),
        not is_map_key(push, "target"),
        do: {event, push["value"] || %{}}
  end

  defp sent(event), do: [{event, %{}}]

  defp values(node) do
    [attributes] = LazyHTML.attributes(node)
    for {"phx-value-" <> key, value} <- attributes, into: %{}, do: {key, value}
  end
end
