defmodule Ontic.Attention.LeftWaiting do
  @moduledoc """
  A reply that leaves something to the owner in its words alone (ontic.attention.left_waiting).

  A chat or a worker can end its turn with "waiting on you" and open no card, and then nobody
  sees it. Plain words pick the few replies worth a look (`Ontic.Turns.Waits`), and Ontic's own
  model says whether one means it (`Ontic.House.Waits`). That is a guess, so it shows nowhere.
  It goes to an agent as one question: open a card, or say that nothing waits. The agent that
  started a worker is asked about it, since the reply was a report to that agent. Any other
  thread is asked itself.

  The same sentence of a thread brings no second question until the owner writes there. All of it
  runs beside the turn: what breaks here is logged, and holds nothing up.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Attention, House, Identity, Messages, Pending, Repo, Workers}
  alias Ontic.Attention.Row
  alias Ontic.Fleet.Outbox
  alias Ontic.Holds.{Hold, Notify}
  alias Ontic.Pending.Item
  alias Ontic.Runtime.Inbox
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Threads.Starter
  alias Ontic.Turns.Waits

  require Logger

  @about "waits"
  @tasks Ontic.Attention.Tasks
  # How the one question comes to an agent. The turn it starts is never read.
  @via "Waiting on you"
  @id "msg-waits-"
  # Within this many seconds, a card is the answer to the question.
  @soon 600

  @doc "The last message of a turn's `events`, when its words can mean that something waits, or nil."
  @spec said(Session.t(), [map()]) :: String.t() | nil
  def said(%Session{kind: kind}, events) when kind in [:chat, :worker] do
    reply = last_message(events)
    if Waits.hint(reply, Identity.display_name()), do: reply
  end

  def said(_session, _events), do: nil

  defp last_message(events) do
    events
    |> Enum.flat_map(fn
      %{event: {:text_delta, %{message_id: id, text: text}}} -> [{id, text}]
      _other -> []
    end)
    |> Enum.chunk_by(&elem(&1, 0))
    |> List.last([])
    |> Enum.map_join(&elem(&1, 1))
  end

  @doc "Asks an agent about turn `seq` of `session`, when its `reply` leaves something without a card."
  @spec turn_ended(Session.t(), pos_integer(), String.t() | nil) :: :ok
  def turn_ended(_session, _seq, nil), do: :ok
  def turn_ended(session, seq, reply), do: aside(fn -> read(session, seq, reply) end)

  defp read(session, seq, reply) do
    key = Starter.key(session.id)
    turn = Repo.get_by!(Turn, session_id: session.id, seq: seq)
    asker = asker(session, turn)

    with true <- key != nil and turn.via != @via and left?(session, seq, key, reply),
         %{} = said <- judge(session, asker, reply),
         # The model took its time, and the owner or a card can have come meanwhile.
         true <- left?(session, seq, key, reply),
         false <- project_card?(session.project_id, said),
         do: ask(session, asker, message_id(key, said))
  end

  # A worker that answers the owner is asked itself. Else its reply is a report to its starter.
  defp ask(%{kind: :worker} = session, asker, id) when asker != :owner do
    worker = Workers.get(session.ticket_ref)

    case {Workers.starter_session(worker), worker} do
      {"" <> starter, _worker} -> send_once(starter, about(session.ticket_ref), id)
      {nil, %{started_by_remote: %{} = by}} -> ask_away(session, by, id)
      _nobody -> send_once(session.id, reminder(), id)
    end
  end

  defp ask(session, _asker, id), do: send_once(session.id, reminder(), id)

  # An agent on a linked machine started it. Without a way there, the worker is asked.
  defp ask_away(session, %{"peer" => machine, "session_id" => "" <> starter}, id) do
    agent = session.agent_id && Agents.get(session.agent_id)

    with nil <- Outbox.get(machine, id),
         {:error, _reason} <-
           Messages.pass_on(%{
             message_id: id,
             sender_session_id: session.id,
             sender_agent_id: session.agent_id,
             sender_name: Inbox.shown_name(agent && agent.name),
             sender_domain: Messages.session_domain(session),
             target_instance: machine,
             target_ref: starter,
             via: @via,
             body: about(session.ticket_ref)
           }),
         do: send_once(session.id, reminder(), id)
  end

  defp ask_away(session, _by, id), do: send_once(session.id, reminder(), id)

  # A session that ended meanwhile is resumed for it, as for the answer to a card.
  defp send_once(session_id, text, id) do
    if not Repo.exists?(from r in Inbox.Row, where: r.message_id == ^id),
      do: Notify.deliver_or_enqueue(session_id, text, @via, id)
  end

  # The same words are the same question until the owner writes in the thread.
  defp message_id(key, said) do
    wrote =
      Repo.one(
        from t in Turn,
          where: t.session_id in subquery(sessions(key)) and t.by == :owner,
          select: max(t.started_at)
      )

    hash = :crypto.hash(:sha256, :erlang.term_to_binary({key, said.says, said.more, wrote}))
    @id <> (hash |> Base.encode16(case: :lower) |> binary_part(0, 48))
  end

  # copy: agent
  defp reminder do
    name = Identity.display_name()

    "Your last reply says that something waits on #{name}, and this thread has no open card for it. " <>
      "Open a card with `decisions_ask` for each thing that waits on #{name}. " <>
      "If nothing does, or a card elsewhere asks for it already, answer only: Nothing waits."
  end

  # copy: agent
  defp about(ref) do
    name = Identity.display_name()

    "The last reply of the worker #{ref} says that something waits on #{name}, and it has no open card for it. " <>
      "That worker reports to you, so #{name} was not told. Read the reply with `workers_read`. " <>
      "Open a card with `decisions_ask` for each thing that waits on #{name}. " <>
      "If nothing does, or a card asks for it already, answer only: Nothing waits."
  end

  # Ontic's own model reads the reply. When it is unsure, or gives no answer, the words decide.
  defp judge(session, asker, reply) do
    name = Identity.display_name()
    hint = Waits.find(reply, name, asker == :agent) || Waits.hint(reply, name)

    case House.Waits.ask(session, reply, asker) do
      {:yes, sentence} -> Waits.quoted(reply, sentence) || hint
      :no -> nil
      _unsure -> if asker != :agent or Waits.names?(hint.says, name), do: hint
    end
  end

  # Whom the reply answers, which is whom its "you" means. A worker's brief has the words of
  # whoever started it, so only a later message of the owner makes them its "you".
  defp asker(session, turn) do
    cond do
      Turn.agent?(turn.by, turn.via) -> :agent
      session.kind == :worker and (turn.by != :owner or turn.seq == 1) -> :agent
      turn.by == :owner -> :owner
      true -> :ontic
    end
  end

  # One the owner wrote after, sent or not, has their eyes on the thread.
  defp left?(session, seq, key, reply) do
    later = from t in Turn, where: t.session_id == ^session.id and t.seq > ^seq and t.by == :owner

    not Repo.exists?(later) and
      not Enum.any?(Inbox.waiting(session.id), &(&1.by == :owner)) and
      not card?(key) and not names_card?(reply)
  end

  # A card of a linked machine is not known here, so its name alone counts.
  defp names_card?(reply) do
    refs = ~r/(?<![\w-])h-\d+\b/ |> Regex.scan(reply) |> List.flatten() |> Enum.uniq()

    reply =~ ~r{[\w-]/h-\d+\b} or
      (refs != [] and Repo.exists?(from h in Hold, where: ^Hold.waiting(), where: h.ref in ^refs))
  end

  # A lead often speaks of the card another thread of its project opened.
  defp project_card?(nil, _said), do: false

  defp project_card?(project_id, said) do
    "#{said.says}\n#{said.more}" =~ ~r/\bcards?\b/i and
      Repo.exists?(from h in Hold, where: ^Hold.waiting(), where: h.project_id == ^project_id)
  end

  # Whether the thread has a card, draft, question or held call, one of its helpers' too.
  defp card?(key) do
    sessions = sessions(key)
    helpers = from s in Session, where: s.parent_session_id in subquery(sessions), select: s.id

    Repo.exists?(
      from h in Hold,
        where: ^Hold.waiting(),
        where: h.session_id in subquery(sessions) or h.session_id in subquery(helpers)
    )
  end

  defp sessions("thread:" <> id), do: from(s in Session, where: s.thread_id == ^id, select: s.id)

  defp sessions("worker:" <> ref),
    do: from(s in Session, where: s.ticket_ref == ^ref, select: s.id)

  defp sessions("chat:" <> id) do
    from s in Session,
      where: s.agent_id == ^id and s.kind == :chat and is_nil(s.thread_id),
      select: s.id
  end

  defp open(key) do
    for %{refs: %{"about" => @about}} = item <- Pending.open_for(:report, "thread", key), do: item
  end

  @doc "Takes the thread of session `id` off, since `why`."
  @spec over_in(String.t() | nil, :wrote | :card) :: :ok
  def over_in(nil, _why), do: :ok
  def over_in(id, why), do: over(Starter.key(id), why)

  @doc "Takes the thread named by `key` off, since `why`."
  @spec over(String.t() | nil, :wrote | :card | :away) :: :ok
  def over(nil, _why), do: :ok

  def over(key, why) do
    case open(key) do
      [] ->
        :ok

      items ->
        aside(fn -> take_off(items, by(why), receipt(why)) end)
    end
  end

  defp take_off(items, actor, receipt) do
    for item <- items, do: Pending.settle(actor, item.id, receipt)
    Attention.broadcast()
  end

  defp by(:card), do: {:system, :runtime}
  defp by(_why), do: :owner

  defp receipt(:wrote), do: "You wrote in the thread."
  defp receipt(:card), do: "It opened a card."
  defp receipt(:away), do: "You put the thread away."

  # The caller can be inside a transaction or at the end of a turn, and waits for neither.
  defp aside(fun) do
    Task.Supervisor.start_child(@tasks, fn ->
      try do
        fun.()
      rescue
        error -> Logger.error("A waiting thread was not kept: #{inspect(error.__struct__)}")
      end
    end)

    :ok
  end

  @doc """
  How it went since `since`, by the program of the session: what the model said of the replies it
  read, how often an agent was asked (`asked`), and how often that one opened a card within ten
  minutes (`card`).
  """
  @spec counts(DateTime.t()) :: %{String.t() => %{String.t() => pos_integer()}}
  def counts(since) do
    read =
      Repo.all(
        from r in House.Run,
          join: s in Session,
          on: s.id == r.subject_id,
          where: r.task == ^House.Waits.task() and r.inserted_at >= ^since,
          select: {s.harness, r.answer}
      )

    asked =
      Repo.all(
        from r in Inbox.Row,
          join: s in Session,
          on: s.id == r.session_id,
          left_join: h in Hold,
          on: h.session_id == s.id and h.inserted_at >= r.inserted_at,
          where: r.via == @via and r.inserted_at >= ^since,
          group_by: [r.id, r.inserted_at, s.harness],
          select: {s.harness, r.inserted_at, min(h.inserted_at)}
      )

    whats =
      for({harness, answer} <- read, do: {to_string(harness), "model " <> (answer || "none")}) ++
        for {harness, at, card} <- asked,
            what <- ["asked", card && DateTime.diff(card, at) <= @soon && "card"],
            what,
            do: {to_string(harness), what}

    whats
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {harness, whats} -> {harness, Enum.frequencies(whats)} end)
  end

  @doc "Writes `counts/1` of the last 14 days to the log, one line for each program."
  @spec log_counts(DateTime.t()) :: :ok
  def log_counts(now \\ DateTime.utc_now()) do
    for {harness, counts} <- now |> DateTime.add(-14, :day) |> counts() |> Enum.sort() do
      words = counts |> Enum.sort() |> Enum.map_join("; ", fn {what, n} -> "#{what}: #{n}" end)
      Logger.info("Replies that seemed to wait, 14 days, #{harness}: #{words}")
    end

    :ok
  end

  @doc "Whether `item` is such a thread."
  @spec item?(Item.t()) :: boolean()
  def item?(%Item{kind: :report, refs: %{"about" => @about}}), do: true
  def item?(_item), do: false

  @doc "Whether `row` is such a thread, of this machine or a linked one."
  @spec row?(Row.t()) :: boolean()
  def row?(%Row{source: :peer, data: %{meta: %{waits?: true}}}), do: true
  def row?(%Row{data: %{item: item}}), do: item?(item)
  def row?(_row), do: false

  @doc "The button that settles the note in `row`."
  @spec settle_label(Row.t()) :: String.t()
  def settle_label(row), do: if(row?(row), do: "Nothing waits", else: "Got it")
end
