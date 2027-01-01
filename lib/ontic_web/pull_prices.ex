defmodule OnticWeb.PullPrices do
  @moduledoc """
  Reads what pull requests used at API prices (ontic.usage.pulls) for the groups of
  `OnticWeb.PrWatchView`, here and from each machine that watches them.

  Such a machine is asked once for all of them (`GET /peer/v1/operator/pull_usage`). What every
  other machine did counts from the copy that is here (`Ontic.Usage.Linked`), so the price is the
  same when it is away or gone.
  """
  alias Ontic.Fleet.Remote
  alias Ontic.Instances
  alias Ontic.Usage.{Breakdown, Pulls}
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

    copies = groups |> Enum.map(&pull/1) |> Enum.uniq() |> copies()

    for group <- groups,
        pull = pull(group),
        # A machine that gave its own answer needs no copy.
        asked = for(machine <- machines(group), is_map(answers[machine]), do: machine),
        told = for(machine <- asked, price = answers[machine][pull], do: price),
        kept = for({^pull, machine, price} <- copies, machine not in asked, do: price),
        [first | more] <- [told ++ kept],
        into: %{},
        do: {group.id, more |> Enum.reduce(first, &Pulls.join/2) |> without_opened(kept)}
  end

  # A copy does not say what was used up to the opening, so the sum does not know it either.
  defp without_opened(price, []), do: price
  defp without_opened(price, _kept), do: %{price | opened: nil}

  # What linked machines told earlier, by pull request, each with the machine's name.
  defp copies(pulls) do
    %{rows: rows, names: names} = Breakdown.read(nil, nil, pulls: pulls)

    for {{pull, machine}, rows} <- Enum.group_by(rows, &{&1.pull, &1.machine}),
        pull in pulls,
        %{usd: usd, unpriced: unpriced} when usd > 0 <- [Breakdown.total(rows)] do
      {pull, names.machine[machine], %{usd: usd, opened: nil, unpriced: unpriced, away: 0}}
    end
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

  # nil unless it answered for all of them.
  defp ask(machine, pulls) do
    answers = for some <- Enum.chunk_every(pulls, @most), do: Remote.get_pull_usage(machine, some)

    if Enum.all?(answers, &match?({:ok, %{"usage" => rows}} when is_list(rows), &1)) do
      for {:ok, %{"usage" => rows}} <- answers,
          price <- Enum.flat_map(rows, &from_json/1),
          into: %{},
          do: price
    end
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
