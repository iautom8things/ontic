defmodule OnticWeb.PullPrices do
  @moduledoc """
  Reads what pull requests used at API prices (ontic.usage.pulls) for the groups of
  `OnticWeb.PrWatchView`, here and from each machine that watches them.

  Such a machine is asked once for all of them (`GET /peer/v1/operator/pull_usage`). What one that
  is away or on an older Ontic knows is not in the price.
  """
  alias Ontic.Fleet.Remote
  alias Ontic.Instances
  alias Ontic.Usage.Pulls
  alias OnticWeb.Peer.Scope

  # As many as one request names.
  @most 50

  @doc "The price of each of `groups` by its id, without those that have none."
  @spec read([map()]) :: %{String.t() => Pulls.t()}
  def read(groups) do
    answers =
      for(group <- groups, machine <- machines(group), do: {machine, pull(group)})
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Task.async_stream(fn {machine, pulls} -> {machine, ask(machine, pulls)} end,
        timeout: :infinity
      )
      |> Map.new(fn {:ok, answer} -> answer end)

    for group <- groups,
        [first | more] <- [
          for(machine <- machines(group), price = answers[machine][pull(group)], do: price)
        ],
        into: %{},
        do: {group.id, Enum.reduce(more, first, &Pulls.join/2)}
  end

  defp pull(group), do: {group.repo_slug, group.pr_number}

  # nil is this one.
  defp machines(group) do
    here = Instances.name()

    case group[:machines] || [] do
      [] -> [nil]
      names -> for name <- names, do: if(name != here, do: name)
    end
  end

  defp ask(nil, pulls), do: Pulls.prices(pulls)

  defp ask(machine, pulls) do
    for some <- Enum.chunk_every(pulls, @most),
        {:ok, %{"usage" => rows}} when is_list(rows) <- [Remote.get_pull_usage(machine, some)],
        {pull, price} <- Enum.flat_map(rows, &from_json/1),
        into: %{},
        do: {pull, price}
  end

  ## Over a link

  @doc "What a link that reads by `only` hears of `pulls`, each written `owner/repo#1`."
  @spec to_json([String.t()], Scope.reach()) :: map()
  def to_json(pulls, only) do
    pulls =
      for name <- Enum.take(pulls, @most),
          [_, repo, number] <- [Regex.run(~r/\A([^#\s]+)#([1-9]\d{0,8})\z/, name)],
          do: {repo, String.to_integer(number)}

    rows =
      for {{repo, number}, price} <- Pulls.prices(pulls, only: only || :all, linked: true),
          do: Map.merge(price, %{repo: repo, number: number})

    %{"usage" => rows}
  end

  defp from_json(%{"repo" => "" <> _ = repo, "number" => number, "usd" => usd} = row)
       when is_integer(number) and is_number(usd) and usd > 0 do
    opened = row["opened"]

    [
      {{repo, number},
       %{
         usd: usd,
         opened: if(is_number(opened) and opened >= 0, do: opened),
         unpriced: whole(row["unpriced"]),
         away: whole(row["away"])
       }}
    ]
  end

  defp from_json(_odd), do: []

  defp whole(n), do: if(is_integer(n) and n > 0, do: n, else: 0)
end
