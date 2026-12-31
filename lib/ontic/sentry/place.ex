defmodule Ontic.Sentry.Place do
  @moduledoc """
  What the machine that watches a Sentry project makes of the states it gets
  (ontic.events.sentry_states). It is pure: whoever keeps the watch saves `t:t/0` in the
  transaction that takes the states.

  A state counts once and only for the watch as it is now. The first state of the place is the
  baseline: what was there then is not new. Nothing read later moves it.
  """
  alias Ontic.Events.Sentry.Places

  @type baseline :: %{at: DateTime.t() | nil, ids: [String.t()], obs: pos_integer()}
  @type t :: %{
          resource: String.t(),
          wish_gen: pos_integer(),
          last_obs: non_neg_integer(),
          baseline: baseline() | nil
        }

  @doc """
  The place after `states`, as `Ontic.Events.Linked.page/2` brings them, and those that count, in
  the order they were read.
  """
  @spec take(t(), [map()]) :: {t(), [map()]}
  def take(place, states) do
    {place, taken} =
      states
      |> Enum.sort_by(& &1["obs"])
      |> Enum.reduce({place, []}, fn state, {place, taken} ->
        if counts?(place, state),
          do: {place |> based(state) |> Map.put(:last_obs, state["obs"]), [state | taken]},
          else: {place, taken}
      end)

    {place, Enum.reverse(taken)}
  end

  defp counts?(place, state) do
    state["wish_gen"] == place.wish_gen and state["obs"] > place.last_obs and
      (state["resource"] == place.resource or
         String.starts_with?(state["resource"], place.resource <> "/"))
  end

  defp based(%{baseline: nil} = place, %{"initial" => true, "facts" => facts} = state) do
    at = Places.time(facts["newest_at"])
    %{place | baseline: %{at: at, ids: facts["newest_ids"], obs: state["obs"]}}
  end

  defp based(place, _state), do: place

  @doc """
  Whether the issue of `facts` came after the baseline. In a project that had no issue then, every
  one is new.
  """
  @spec new?(t(), map()) :: boolean()
  def new?(%{baseline: nil}, _facts), do: false
  def new?(%{baseline: %{at: nil}}, _facts), do: true

  def new?(%{baseline: %{at: at, ids: ids}}, facts) do
    first_seen = Places.time(facts["first_seen"])
    facts["id"] not in ids and not DateTime.before?(first_seen, Places.overlap(at))
  end
end
