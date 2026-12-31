defmodule OnticWeb.ThreadLive.RemoteHolds do
  @moduledoc """
  The asks, questions, decisions, routines and sign-offs of a thread on another of the owner's
  machines, each in its place among the messages (ontic.web.threads.req.linked_answered), both
  ends of it.

  The machine that runs the thread sends each as a `held` entry, waiting or settled, with what
  its snapshot says of one that waits and how a settled one ended. A link that serves one domain
  hears nothing of what it may not see. The machine the owner looks from turns the entry back
  into the row that `OnticWeb.ObjectComponents.brief/1` draws.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Agents.Presence
  alias Ontic.Attention.Row
  alias Ontic.Fleet.Remote, as: Fleet
  alias Ontic.Holds.Hold
  alias Ontic.{Repo, Runtime}
  alias Ontic.Sessions.Session
  alias OnticWeb.DomainFocus
  alias OnticWeb.Peer.{ReadController, Scope}
  alias OnticWeb.ThreadLive.{Entries, Remote, Thread}

  @types [:ask, :question, :hold]

  ## The machine that runs the thread

  @doc "`entries` with the card, as JSON, on each hold that a link for `only` may see."
  @spec with_cards([map()], Thread.t(), Scope.reach()) :: [map()]
  def with_cards(entries, thread, only) do
    cards =
      for(%{type: type, hold: hold} when type in @types <- entries, do: hold)
      |> cards(thread, only)
      |> Map.new(&{&1["id"], &1})

    for entry <- entries,
        do: if(entry.type in @types, do: Map.put(entry, :card, cards[entry.id]), else: entry)
  end

  @doc """
  The holds that wait, and those of the running turn, with no place among `entries` yet. They
  stand after the newest message, as on the thread's own page.
  """
  @spec late([Hold.t()], [map()], Entries.t()) :: [map()]
  def late(holds, entries, state) do
    run = Entries.open_run(state)
    calls = if run, do: run.calls, else: []
    placed = MapSet.new(entries, & &1.id)

    for hold <- holds,
        hold.status == :pending or Entries.owned?(hold, calls),
        entry = Entries.hold_entry(hold),
        entry.id not in placed,
        do: entry
  end

  @doc "The one card `ref` (h-42) of `thread`, or nil when the link may not see it."
  @spec card(Thread.t(), String.t(), Scope.reach()) :: map() | nil
  def card(thread, ref, only) do
    thread |> Thread.hold(ref) |> List.wrap() |> cards(thread, only) |> List.first()
  end

  @doc """
  The decision card `ref` of a `thread` whose project the owner opened to a link for `only`, answered
  or not, or nil when it stays here (`OnticWeb.Peer.Scope.opened_rows/2`).
  """
  @spec opened_card(Thread.t(), String.t(), atom()) :: map() | nil
  def opened_card(thread, ref, only) do
    thread |> Thread.hold(ref) |> List.wrap() |> opened_cards(only) |> List.first()
  end

  @doc "`opened_card/3` for more of them. What is no decision, and what stays here, is left out."
  @spec opened_cards([Hold.t()], atom()) :: [map()]
  def opened_cards(holds, only) do
    holds = Enum.filter(holds, &(&1.kind == :decision_ask))
    items = ReadController.holds_json(holds, {:opened, only})
    for hold <- holds, item = items[hold.id], do: held_json(hold, item)
  end

  @doc "What waits in `thread` now, by id, for `changed/3`."
  @spec open(Thread.t()) :: %{String.t() => Hold.t()}
  def open(thread) do
    for {_key, hold} <- Presence.pending_holds([thread.key], Hold.waiting()),
        into: %{},
        do: {hold.id, hold}
  end

  @doc """
  What waits in `thread` now, and the cards that are new or changed since `was` (`open/1`). A new
  one stands after the newest message. The page may show another one further up, or not at all.
  """
  @spec changed(Thread.t(), %{String.t() => Hold.t()}, Scope.reach()) ::
          {%{String.t() => Hold.t()}, [map()]}
  def changed(thread, was, only) do
    now = open(thread)
    over = Map.keys(was) -- Map.keys(now)

    settled =
      if over == [], do: [], else: Repo.all(from h in Hold, where: h.id in ^over, order_by: h.n)

    waits = for {id, hold} <- now, hold != was[id], do: hold
    new = for hold <- waits, not is_map_key(was, hold.id), do: Entries.hold_entry(hold).id

    cards =
      for card <- cards(settled ++ Enum.sort_by(waits, & &1.n), thread, only),
          do: if(card["id"] in new, do: Map.put(card, "new", true), else: card)

    {now, cards}
  end

  @doc "What each call of `run` that a hold owns waits for or came to, by the call, as JSON."
  @spec of_calls(map(), Thread.t(), DomainFocus.focus() | :none, Scope.reach()) :: map()
  def of_calls(_run, _thread, :none, _only), do: %{}

  def of_calls(run, thread, _focus, only) do
    holds = for {call, %{hold: hold}} <- run[:holds] || %{}, do: {call, hold}
    items = holds |> Enum.map(&elem(&1, 1)) |> items(thread, only)
    for {call, hold} <- holds, item = items[hold.id], into: %{}, do: {call, item}
  end

  # What a conversation that stays here asked stays here with it (`Remote.earlier/5`).
  defp items([], _thread, _only), do: %{}
  defp items(holds, _thread, nil), do: ReadController.holds_json(holds, nil)

  defp items(holds, thread, only) do
    reached = Remote.reached(thread, Remote.session(thread, Runtime.lookup(thread.key)), only)
    ids = for %{session_id: "" <> _ = id} <- holds, uniq: true, do: id

    asked_in =
      from(s in Session, where: s.id in ^ids and s.kind == :helper)
      |> Repo.all()
      |> Map.new(&{&1.id, &1.root_session_id || &1.parent_session_id})

    holds
    |> Enum.filter(&(Map.get(asked_in, &1.session_id, &1.session_id) in reached))
    |> ReadController.holds_json(only)
  end

  @doc "The cards of `holds` of `thread`, without those that a link for `only` may not see."
  @spec cards([Hold.t()], Thread.t(), Scope.reach()) :: [map()]
  def cards(holds, thread, only) do
    items = items(holds, thread, only)

    for hold <- holds, item = items[hold.id], do: held_json(hold, item)
  end

  defp held_json(hold, item) do
    entry = Entries.hold_entry(hold)
    %{"id" => entry.id, "type" => "held", "at" => entry.at, "item" => item}
  end

  ## The machine the owner looks from

  @doc "The entry of a card that `instance` sent, or nil when this Ontic cannot read it."
  @spec decode(map(), String.t()) :: map() | nil
  def decode(%{"id" => id, "item" => %{} = item} = json, instance) when is_binary(id) do
    with %Row{} = row <- Fleet.thread_row(instance, item),
         do: %{
           id: id,
           type: :held,
           at: row.data.hold.inserted_at,
           sent: row,
           row: row,
           new?: json["new"] == true
         }
  end

  def decode(_json, _instance), do: nil

  @doc "What `of_calls/3` said, as the evidence of a turn draws it."
  @spec by_call(term(), String.t()) :: map()
  def by_call(%{} = items, instance) do
    for {call, %{} = item} <- items,
        %Row{} = row <- [Fleet.thread_row(instance, item)],
        into: %{},
        do: {call, %{hold: row.data.hold}}
  end

  def by_call(_older, _instance), do: %{}

  @doc """
  Each card once, as the newest of what this page knows says: how that machine says it ended, else
  the answer given here (`answered`), else the snapshot (`listed`), else what the thread sent.
  """
  @spec merged([Row.t()], [Row.t()], [Row.t()]) :: [Row.t()]
  def merged(listed, answered, sent) do
    {waiting, settled} = Enum.split_with(sent, &(&1.data.hold.status == :pending))
    known = Map.new(waiting ++ listed ++ answered ++ settled, &{&1.id, &1})

    (listed ++ answered ++ sent)
    |> Enum.uniq_by(& &1.id)
    |> Enum.map(&known[&1.id])
  end
end
