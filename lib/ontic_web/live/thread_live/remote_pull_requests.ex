defmodule OnticWeb.ThreadLive.RemotePullRequests do
  @moduledoc """
  The cards of the pull requests that a thread on another machine watches, at their place in its
  page here (ontic.web.threads.req.linked_pull_requests).

  That machine says where a card stands (`RemoteLines.pull_requests/2`). What the card shows comes
  from its snapshot, so it changes here as the checks do. A pull request has one card, at the
  first place the page drew.
  """
  alias OnticWeb.PrWatchView

  @doc "`entries` with what each card shows, and one card for each pull request."
  @spec fill([map()], map(), atom()) :: [map()]
  def fill(entries, remote, focus) do
    cond do
      not Enum.any?(entries, &card?/1) -> entries
      remote.thread.kind == :worker -> Enum.reject(entries, &card?/1)
      true -> entries |> filled(remote, focus) |> Enum.uniq_by(&(key(&1) || &1.id))
    end
  end

  @doc "Whether another card of the page, in `cards` by its id, shows this one's pull request."
  @spec twice?(%{String.t() => map()}, map()) :: boolean()
  def twice?(cards, entry) do
    key = key(entry)
    key != nil and Enum.any?(cards, fn {id, card} -> id != entry.id and key(card) == key end)
  end

  @doc "Adds the cards among `entries` to those of the page."
  @spec keep(%{String.t() => map()}, [map()]) :: %{String.t() => map()}
  def keep(cards, entries) do
    entries
    |> Enum.filter(&card?/1)
    |> Enum.reduce(cards, &if(twice?(&2, &1), do: &2, else: Map.put(&2, &1.id, &1)))
  end

  @doc "Those of the page's cards that show something else now."
  @spec changed(map(), atom()) :: [map()]
  def changed(%{cards: cards}, _focus) when cards == %{}, do: []

  def changed(%{cards: cards} = remote, focus) do
    for card <- cards |> Map.values() |> filled(remote, focus),
        card != cards[card.id] and not twice?(cards, card),
        do: card
  end

  defp filled(entries, remote, focus) do
    groups = PrWatchView.linked(remote.instance, focus)
    Enum.map(entries, &if(card?(&1), do: %{&1 | group: Enum.find(groups, shows?(&1))}, else: &1))
  end

  defp shows?(%{watch: nil, pull_request: key}), do: &(&1.key == key)

  defp shows?(%{watch: id}),
    do: &Enum.any?(&1.watchers, fn watcher -> watcher.remote_id == id end)

  defp card?(entry), do: entry.type == :pull_request

  defp key(%{type: :pull_request, group: %{key: key}}), do: key
  defp key(_entry), do: nil
end
