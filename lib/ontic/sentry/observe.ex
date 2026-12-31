defmodule Ontic.Sentry.Observe do
  @moduledoc """
  Takes the states of a watched Sentry project into its rows (ontic.sentry.observe): the first one
  as the baseline, then each issue that is new since then and big enough. It runs in the
  transaction that notes the states as taken, so none is lost and none counts twice.
  """
  import Ecto.Query

  require Logger

  alias Ontic.{Repo, Sentry}
  alias Ontic.Events.Sentry.Places
  alias Ontic.Jobs.{SentryClock, SentryNames}
  alias Ontic.Sentry.{Days, Effects, Facts, Incident, Link, Place, State}

  # What both databases and JSON keep exactly.
  @most 9_007_199_254_740_991
  # How things stand comes every ten minutes, so this long without it somebody slept.
  @away_minutes 30

  @doc """
  Saves what `states` change for the link, as of `at`, and answers for each incident what is to do
  then. A state that is not whole is left out, and the log says so. A machine that is not its Home
  under `home_gen` saves nothing.
  """
  @spec take(String.t(), pos_integer(), [map()], DateTime.t()) ::
          {:ok, [{incident_id :: String.t(), [State.effect()]}]} | {:error, :not_home}
  def take(link_id, home_gen, states, at \\ DateTime.utc_now()) do
    {whole, broken} = Enum.split_with(states, &whole?/1)

    # Its names stay out of the log, since whoever sends an error can choose them.
    if broken != [],
      do: Logger.warning("Left out #{length(broken)} broken states of the Sentry link #{link_id}")

    Sentry.write(link_id, home_gen, fn link ->
      {place, taken} = Place.take(place(link), whole)

      {link, todo} =
        Enum.reduce(taken, {link, []}, fn state, {link, todo} ->
          {link, more} = state!(state["kind"], state["facts"], link, place, at)
          {link, todo ++ more}
        end)

      link = Repo.update!(Ecto.Changeset.change(link, taken(link, place, at)))
      count!(link, place, taken, at)
      for {id, effects} <- todo, do: Effects.put!(link, id, effects, at)
      SentryClock.set!(link)
      for {id, [_ | _] = effects} <- todo, do: {id, effects}
    end)
  end

  defp count!(_link, _place, [], _at), do: :ok

  defp count!(link, place, taken, at) do
    issues = for %{"kind" => "issue.state", "facts" => facts} <- taken, do: facts
    ids = for facts <- issues, do: facts["id"]

    known =
      Repo.all(
        from i in Incident,
          where: i.link_id == ^link.id and i.sentry_issue_id in ^ids,
          select: i.sentry_issue_id
      )

    settings = Sentry.settings(link)

    small =
      for facts <- issues,
          facts["id"] not in known and State.small?(place, facts, settings),
          do: facts["id"]

    Sentry.count!(link, fn days ->
      days |> Days.add(at, %{"states" => length(taken)}) |> Days.small(at, small, known)
    end)
  end

  # Another machine sent it, perhaps with another Ontic. One that could not be saved would keep the
  # whole page back, and with it every watch on the same login.
  defp whole?(%{"kind" => kind, "resource" => "" <> _, "facts" => %{} = facts}),
    do: whole?(kind, facts)

  defp whole?(_state), do: false

  defp whole?("issue.state", facts) do
    Enum.all?(~w(id short_id), &(text?(facts[&1]) and facts[&1] != "")) and
      Enum.all?(~w(url level exception_type file), &(facts[&1] == nil or text?(facts[&1]))) and
      Enum.all?(~w(count users), &(facts[&1] in 0..@most)) and
      Enum.all?(~w(first_seen last_seen), &time?(facts[&1]))
  end

  defp whole?("place.state", %{"newest_ids" => ids} = facts) when is_list(ids) do
    Enum.all?(ids, &text?/1) and
      Enum.all?(~w(newest_at since), &(facts[&1] == nil or time?(facts[&1])))
  end

  defp whole?(kind, _facts), do: kind != "place.state"

  defp text?(value), do: is_binary(value) and not String.contains?(value, <<0>>)
  defp time?(value), do: is_binary(value) and Places.time(value) != nil

  @doc "The link's part of `Ontic.Sentry.Place`."
  @spec place(Link.t()) :: Place.t()
  def place(link) do
    %{
      resource: link.sentry_project_id <> "/" <> link.environment,
      wish_gen: link.wish_gen,
      last_obs: link.last_obs,
      baseline:
        link.baseline_obs &&
          %{at: link.baseline_at, ids: link.baseline_ids, obs: link.baseline_obs}
    }
  end

  defp taken(link, %{last_obs: obs, baseline: nil}, _at),
    do: %{last_obs: obs, status: link.status}

  defp taken(link, %{last_obs: obs, baseline: baseline}, at) do
    begun = if link.status == :seeding, do: %{status: :shadow, shadow_at: at}, else: %{}

    Map.merge(begun, %{
      last_obs: obs,
      baseline_at: baseline.at,
      baseline_ids: baseline.ids,
      baseline_obs: baseline.obs
    })
  end

  # Sentry knows no deploy of most projects. The first event that was seen of a release is a time at
  # which it ran, later than the deploy and never before it. A release that ran before the first
  # read has no such time, since nobody saw when it began.
  defp first_events(%{"releases" => releases} = facts, %{"releases" => before})
       when is_list(releases) and is_list(before) do
    known =
      for %{"version" => version, "last_event" => "" <> _} = release <- before,
          into: %{},
          do: {version, release["first_event"]}

    releases =
      for release <- releases do
        first = Map.get(known, release["version"], release["last_event"])
        Map.put(release, "first_event", first)
      end

    %{facts | "releases" => releases}
  end

  defp first_events(facts, _before), do: facts

  # A time that nobody read is a gap. What was counted as quiet in it proves nothing.
  defp state!("place.state", facts, link, _place, at) do
    facts = first_events(facts, link.place)
    since = Places.time(facts["since"])
    before = link.last_state_at
    gap? = before != nil and since != nil and DateTime.after?(since, before)
    gap = if gap?, do: %{gap_since: before}, else: %{}
    away? = before != nil and DateTime.diff(at, before, :minute) > @away_minutes
    gap = if away?, do: Map.put(gap, :away_since, link.away_since || before), else: gap

    link =
      Repo.update!(
        Ecto.Changeset.change(link, Map.merge(gap, %{place: facts, last_state_at: at}))
      )

    watching = from i in Incident, where: i.link_id == ^link.id and i.state == :watching

    todo =
      if gap?,
        do:
          for(row <- Repo.all(watching), do: {row.id, Sentry.move!(link, row, {:gap, %{at: at}})}),
        else: []

    {link, todo ++ released!(link, facts, at)}
  end

  defp state!("issue.state", facts, link, place, at) do
    row = Repo.get_by(Incident, link_id: link.id, sentry_issue_id: facts["id"])
    settings = Sentry.settings(link)

    cond do
      row ->
        {link, [{row.id, Sentry.move!(link, row, {:seen, %{at: at, facts: facts}})}]}

      State.opens?(place, facts, settings) ->
        {fields, effects} = State.open(place, facts, at, settings)
        n = link.last_n + 1
        row = Repo.insert!(struct!(%Incident{link_id: link.id, n: n}, fields))
        SentryNames.look!(link, row, facts)
        {Repo.update!(Ecto.Changeset.change(link, last_n: n)), [{row.id, effects}]}

      true ->
        {link, []}
    end
  end

  # What a proof says about a fix is for the part that follows fixes.
  defp state!(_kind, _facts, link, _place, _at), do: {link, []}

  # Who said "after the next release" is asked again once another one runs.
  defp released!(link, facts, at) do
    waiting =
      from i in Incident,
        where: i.link_id == ^link.id and i.state == :asked and not is_nil(i.snooze_release)

    case Facts.ran(facts) do
      %{"version" => version} ->
        for row <- Repo.all(waiting),
            do: {row.id, Sentry.move!(link, row, {:release, %{at: at, version: version}})}

      nil ->
        []
    end
  end
end
