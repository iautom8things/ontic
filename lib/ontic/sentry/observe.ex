defmodule Ontic.Sentry.Observe do
  @moduledoc """
  Takes the states of a watched Sentry project into its rows (ontic.sentry.observe): the first one
  as the baseline, then each issue that is new since then and big enough. It runs in the
  transaction that notes the states as taken, so none is lost and none counts twice.
  """
  import Ecto.Query

  alias Ontic.{Repo, Sentry}
  alias Ontic.Events.Sentry.Places
  alias Ontic.Sentry.{Incident, Link, Place, State}

  @doc """
  Saves what `states` change for the link, as of `at`, and answers for each incident what is to do
  then. A machine that is not its Home under `home_gen` saves nothing.
  """
  @spec take(String.t(), pos_integer(), [map()], DateTime.t()) ::
          {:ok, [{incident_id :: String.t(), [State.effect()]}]} | {:error, :not_home}
  def take(link_id, home_gen, states, at \\ DateTime.utc_now()) do
    Sentry.write(link_id, home_gen, fn link ->
      {place, taken} = Place.take(place(link), states)

      {link, todo} =
        Enum.reduce(taken, {link, []}, fn state, {link, todo} ->
          {link, more} = state!(state["kind"], state["facts"], link, place, at)
          {link, todo ++ more}
        end)

      Repo.update!(Ecto.Changeset.change(link, taken(link, place)))
      for {id, [_ | _] = effects} <- todo, do: {id, effects}
    end)
  end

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

  defp taken(link, %{last_obs: obs, baseline: nil}), do: %{last_obs: obs, status: link.status}

  defp taken(link, %{last_obs: obs, baseline: baseline}) do
    %{
      last_obs: obs,
      baseline_at: baseline.at,
      baseline_ids: baseline.ids,
      baseline_obs: baseline.obs,
      status: if(link.status == :seeding, do: :shadow, else: link.status)
    }
  end

  # A time that nobody read is a gap. What was counted as quiet in it proves nothing.
  defp state!("place.state", facts, link, _place, at) do
    since = Places.time(facts["since"])
    before = link.last_state_at
    gap? = before != nil and since != nil and DateTime.after?(since, before)
    gap = if gap?, do: %{gap_since: before}, else: %{}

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

    {link, todo}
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
        {Repo.update!(Ecto.Changeset.change(link, last_n: n)), [{row.id, effects}]}

      true ->
        {link, []}
    end
  end

  # What a proof says about a fix is for the part that follows fixes.
  defp state!(_kind, _facts, link, _place, _at), do: {link, []}
end
