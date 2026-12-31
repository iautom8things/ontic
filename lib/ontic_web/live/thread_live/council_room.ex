defmodule OnticWeb.ThreadLive.CouncilRoom do
  @moduledoc false
  require Phoenix.LiveView
  alias Ontic.{Activity, Runtime}
  alias OnticWeb.ThreadLive.Entries

  @pending_limit 256
  @call_limit 10
  defstruct [
    :ref,
    :draft,
    pending: :queue.new(),
    pending_count: 0,
    first_dropped: nil,
    dropped: nil,
    incomplete?: false,
    state: Entries.new(),
    calls: [],
    earlier: 0
  ]

  # Subscribe before replay. Entries.step ignores events already in the ring.
  def sync(socket, previous, members) do
    # One on another machine writes nothing here.
    ids = for %{outcome: :running, id: id} = member <- members, !member[:away], do: id
    unsubscribe(previous, ids)

    initial = {socket, Map.take(previous, ids)}

    Enum.reduce(ids -- Map.keys(previous), initial, fn id, {socket, panes} ->
      Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
      ref = make_ref()

      socket =
        Phoenix.LiveView.start_async(socket, {:seat_snapshot, id, ref}, fn -> snapshot(id) end)

      pane = %__MODULE__{ref: ref}
      {socket, Map.put(panes, id, pane)}
    end)
  end

  defp snapshot(id) do
    case Runtime.info(id) do
      {:error, :not_live} -> Runtime.info(id)
      info -> info
    end
  end

  def unsubscribe(previous, keep) do
    for id <- Map.keys(previous) -- keep do
      Phoenix.PubSub.unsubscribe(Ontic.PubSub, Runtime.topic(id))
    end
  end

  def replay(pane, {:ok, %{ring: events}}) do
    pending = :queue.to_list(pane.pending)
    pane = Enum.reduce(events, %{pane | pending: nil, ref: nil}, &step/2)
    missing? = missing_dropped?(pane, events)
    Enum.reduce(pending, %{pane | incomplete?: missing?}, &step/2)
  end

  def replay(pane, _failure) do
    pending = :queue.to_list(pane.pending)
    Enum.reduce(pending, %{pane | pending: nil, ref: nil, incomplete?: true}, &step/2)
  end

  defp missing_dropped?(%{first_dropped: nil}, _events), do: false

  defp missing_dropped?(pane, events) do
    next =
      Enum.reduce(events, pane.first_dropped, fn %{seq: seq}, expected ->
        if seq == expected, do: expected + 1, else: expected
      end)

    next <= pane.dropped
  end

  def step(event, %{pending: pending, pending_count: @pending_limit} = pane)
      when pending != nil do
    {{:value, oldest}, rest} = :queue.out(pending)

    %{
      pane
      | pending: :queue.in(event, rest),
        first_dropped: pane.first_dropped || oldest.seq,
        dropped: oldest.seq
    }
  end

  def step(event, %{pending: pending} = pane) when pending != nil,
    do: %{pane | pending: :queue.in(event, pending), pending_count: pane.pending_count + 1}

  def step(event, pane) do
    {state, changed} = Entries.step(pane.state, event)
    draft = Enum.find(Enum.reverse(changed), &(&1.type == :agent)) || pane.draft
    run = Entries.open_run(state) || Enum.find(changed, &(&1.type == :run))
    previous = Entries.open_run(pane.state)
    pane = %{pane | state: state, draft: draft}

    if run && run != previous do
      calls = Entries.visible_calls(run)
      earlier = max(length(calls) - @call_limit, 0)
      %{pane | calls: Enum.drop(calls, earlier), earlier: earlier}
    else
      pane
    end
  end

  @doc """
  What a pane shows of a member at work: how many steps came before the last ones, their words,
  what it writes and what it does now. `incomplete?` says that some of it is lost.
  """
  def shown(%__MODULE__{} = pane) do
    live = Entries.live(pane.state)

    %{
      incomplete?: pane.incomplete?,
      earlier: pane.earlier,
      steps: Enum.map(pane.calls, &Activity.words/1),
      draft: pane.draft && pane.draft.text,
      text: live.text,
      # A step that runs says itself what happens now.
      acting?: live.call != nil,
      waiting?: live.waiting?
    }
  end

  # A pane that a linked machine sent is ready to draw (`OnticWeb.ThreadLive.RemoteCouncil`).
  def shown(%{} = shown), do: shown
end
