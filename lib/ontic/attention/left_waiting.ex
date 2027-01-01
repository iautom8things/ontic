defmodule Ontic.Attention.LeftWaiting do
  @moduledoc """
  A reply that leaves something to the owner in its words alone (ontic.attention.left_waiting).

  A chat or a worker can end its turn with "waiting on you" and open no card, and then nobody
  sees it. Plain words pick the few replies worth a look (`Ontic.Turns.Waits`), and Ontic's own
  model says whether one means it (`Ontic.House.Waits`). That is a guess, so it shows nowhere.
  It goes to an agent as one question: open a card, or say that nothing waits. The agent that
  started a worker is asked about it, since the reply was a report to that agent. Any other
  thread is asked itself.

  A thread the owner started gets a card once asking led to nothing: no answer in ten minutes, or
  one that says again that something waits. It is an ordinary decision card with the agent's
  sentence, so it is answered where every card is. `Ontic.Jobs.LeftWaiting` looks after the ten
  minutes.

  The same sentence of a thread brings no second question until the owner writes there. All of it
  runs beside the turn: what breaks here is logged, and holds nothing up.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Attention, Holds, House, Identity, Jobs, Messages, Repo, Secrets}
  alias Ontic.{Threads, Workers}
  alias Ontic.Fleet.Outbox
  alias Ontic.Holds.{Hold, Notify}
  alias Ontic.Runtime.Inbox
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Threads.{Starter, Thread}
  alias Ontic.Turns.Waits

  require Logger

  @tasks Ontic.Attention.Tasks
  # How the one question comes to an agent.
  @via "Waiting on you"
  @id "msg-waits-"
  # Within this many seconds, a card is the answer to the question.
  @soon 600
  @answered ~w(end_turn max_tokens max_turn_requests refusal)
  # What two texts about the same work share: a pull request, a ticket or a card.
  @names ~r/(?<![\w-])(?:#\d+|[a-z][a-z0-9]*-(?=[a-z0-9]*\d)[a-z0-9]{2,})\b/i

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

    cond do
      key == nil or not left?(session, seq, key, reply) -> :ok
      turn.via == @via -> answered(session, turn, key, reply)
      true -> unasked(session, turn, key, reply)
    end
  end

  defp unasked(session, %{seq: seq} = turn, key, reply) do
    asker = asker(session, turn)

    with %{} = said <- judge(session, asker, reply),
         # The model took its time, and the owner or a card can have come meanwhile.
         true <- left?(session, seq, key, reply),
         false <- project_card?(session.project_id, said),
         do: ask(session, asker, seq, said, message_id(key, said))
  end

  # It was asked, and says once more in words alone that something waits. Nobody asks again.
  defp answered(session, %{seq: seq} = turn, key, reply) do
    with true <- owners?(session) and not Waits.nothing?(reply),
         %{} = said <- again(session, reply),
         true <- left?(session, seq, key, reply),
         do: open(session, seq, key, said, turn.started_at)
  end

  defp again(session, reply) do
    strong = Waits.find(reply, Identity.display_name(), false)

    case House.Waits.ask(session, reply, :ontic) do
      {:yes, sentence} -> Waits.quoted(reply, sentence) || strong
      :no -> nil
      _unsure -> strong
    end
  end

  # A worker that answers the owner is asked itself. Else its reply is a report to its starter.
  defp ask(%{kind: :worker} = session, asker, seq, said, id) when asker != :owner do
    worker = Workers.get(session.ticket_ref)

    case {Workers.starter_session(worker), worker} do
      {"" <> starter, _worker} -> send_once(starter, about(session.ticket_ref), id)
      {nil, %{started_by_remote: %{} = by}} -> ask_away(session, by, id)
      _nobody -> ask_itself(session, seq, said, id)
    end
  end

  defp ask(session, _asker, seq, said, id), do: ask_itself(session, seq, said, id)

  defp ask_itself(session, seq, said, id) do
    if send_once(session.id, reminder(), id) == :ok and owners?(session),
      do: Jobs.LeftWaiting.schedule(session.id, seq, id, clean(said), @soon)
  end

  # A job's words are kept in the database, so none goes there that the screen would stop.
  defp clean(said) do
    if Secrets.screen("#{said.says}\n#{said.more}") == :clean,
      do: said,
      else: %{says: nil, more: nil}
  end

  # Whether the owner started the thread, and not an agent or a routine.
  defp owners?(%Session{kind: :worker, ticket_ref: ref}) do
    worker = Workers.get(ref)
    worker != nil and worker.started_by_session_id == nil and worker.started_by_remote == nil
  end

  defp owners?(%Session{thread_id: nil}), do: true

  defp owners?(%Session{thread_id: id}),
    do: match?(%Thread{started_by: :owner, archived_at: nil}, Repo.get(Thread, id))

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

  @doc """
  Opens the card of turn `seq` of session `id` when the question about it brought no answer.
  While the thread works it is too early, and `:busy` says so.
  """
  @spec unanswered(String.t(), pos_integer(), map()) :: :ok | :busy
  def unanswered(id, seq, said) do
    session = Repo.get!(Session, id)
    %{started_at: began} = turn = Repo.get_by!(Turn, session_id: id, seq: seq)
    key = Starter.key(id)

    cond do
      key == nil or not owners?(session) -> :ok
      answered?(key, began) or wrote?(key, turn.ended_at || began) -> :ok
      works?(key) -> :busy
      true -> open(session, seq, key, said, began)
    end
  end

  defp answered?(key, since) do
    Repo.exists?(
      from t in Turn,
        where: t.session_id in subquery(sessions(key)) and t.via == @via,
        where: t.started_at >= ^since and t.stop_reason in @answered
    )
  end

  defp wrote?(key, since) do
    Repo.exists?(
      from r in Inbox.Row,
        where: r.session_id in subquery(sessions(key)) and r.by == :owner,
        where: r.inserted_at >= ^since
    )
  end

  defp works?(key) do
    Repo.exists?(
      from s in Session,
        where: s.id in subquery(sessions(key)) and s.status in [:starting, :running]
    )
  end

  defp open(session, seq, key, said, since) do
    if not card?(key) and not elsewhere?(session, key, said, since) do
      row = Map.put(Map.take(session, [:agent_id, :project_id]), :session_id, session.id)
      {:ok, _hold} = Holds.open_left_waiting(Map.put(row, :turn, seq), title(session), said)
      Attention.broadcast()
    end

    :ok
  end

  defp title(%{kind: :worker, ticket_ref: ref}), do: Workers.get(ref).title || ref
  defp title(%{thread_id: nil, agent_id: id}), do: Agents.get(id).name

  defp title(%{thread_id: id, agent_id: agent}),
    do: Threads.label(Repo.get!(Thread, id), Agents.get(agent).name)

  # Whether another card asks for the same, or did since the reply.
  defp elsewhere?(session, key, said, since) do
    cards =
      from h in Hold,
        where: ^Hold.waiting(),
        or_where: h.inserted_at >= ^since,
        where: is_nil(h.tool) or h.tool != ^Holds.left_waiting()

    text = "#{said.says}\n#{said.more}"
    Enum.any?(Repo.all(cards), &same_work?(&1, key, session.project_id, text))
  end

  @doc "Takes off the cards of `Ontic.Holds.open_left_waiting/3` that the new `card` answers."
  @spec carded(Hold.t()) :: :ok
  def carded(%Hold{} = card) do
    left = Holds.left_waiting()

    if card.tool != left do
      for hold <- Repo.all(opened()),
          key = Starter.key(hold.session_id),
          same_work?(card, key, hold.project_id, hold.payload["question"] || ""),
          do: take_off(hold, {:system, :runtime}, "It opened a card.")
    end

    :ok
  end

  # A card of the thread, or of what it started. Another one of its project counts when it names
  # the thread, or a pull request or ticket that the reply names too.
  defp same_work?(card, key, project_id, text) do
    near?(card.session_id, key) or
      (project_id != nil and card.project_id == project_id and names?(card, key, text))
  end

  defp near?(nil, _key), do: false

  defp near?(id, key) do
    own = sessions(key)
    thread = for "thread:" <> id <- [key], do: id

    Repo.exists?(
      from s in Session,
        left_join: w in Workers.Worker,
        on: s.kind == :worker and w.ticket_ref == s.ticket_ref,
        left_join: t in Thread,
        on: t.id == s.thread_id,
        where: s.id == ^id,
        where:
          s.id in subquery(own) or s.parent_session_id in subquery(own) or
            w.started_by_session_id in subquery(own) or t.parent_thread_id in ^thread
    )
  end

  defp names?(card, key, text) do
    words = Enum.join([card.target | for({_key, "" <> words} <- card.payload, do: words)], "\n")
    [_kind, id] = String.split(key, ":", parts: 2)
    words =~ id or not MapSet.disjoint?(names(words), names(text))
  end

  defp names(text),
    do: @names |> Regex.scan(text) |> List.flatten() |> MapSet.new(&String.downcase/1)

  defp opened do
    from h in Hold,
      where: h.kind == :decision_ask and h.status == :pending and is_nil(h.answer_at),
      where: h.tool == ^Holds.left_waiting()
  end

  @doc "Takes the card of session `id`'s thread off, since the owner wrote there."
  @spec wrote(String.t()) :: :ok
  def wrote(id), do: over(Starter.key(id), "You wrote in the thread.")

  @doc "Takes the card of thread `id` off, since the owner put the thread away."
  @spec away(String.t()) :: :ok
  def away(id), do: over("thread:" <> id, "You put the thread away.")

  defp over(nil, _receipt), do: :ok

  defp over(key, receipt) do
    case Repo.all(from h in opened(), where: h.session_id in subquery(sessions(key))) do
      [] -> :ok
      holds -> aside(fn -> for hold <- holds, do: take_off(hold, :owner, receipt) end)
    end
  end

  defp take_off(hold, actor, receipt) do
    Holds.take_off(hold, actor, receipt)
    Attention.broadcast()
  end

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
  read, how often an agent was asked (`asked`), how often that one opened a card within ten
  minutes (`card`), and what became of the cards Ontic opened itself (`row answered`,
  `row nothing waits`, `row gone` and `row open`).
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

    rows =
      Repo.all(
        from h in Hold,
          join: s in Session,
          on: s.id == h.session_id,
          where: h.tool == ^Holds.left_waiting() and h.inserted_at >= ^since,
          select: {s.harness, h.status}
      )

    whats =
      for({harness, status} <- rows, do: {to_string(harness), "row " <> became(status)}) ++
        for({harness, answer} <- read, do: {to_string(harness), "model " <> (answer || "none")}) ++
        for {harness, at, card} <- asked,
            what <- ["asked", card && DateTime.diff(card, at) <= @soon && "card"],
            what,
            do: {to_string(harness), what}

    whats
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {harness, whats} -> {harness, Enum.frequencies(whats)} end)
  end

  defp became(:approved), do: "answered"
  defp became(:denied), do: "nothing waits"
  defp became(:pending), do: "open"
  defp became(_withdrawn), do: "gone"

  @doc "Writes `counts/1` of the last 14 days to the log, one line for each program."
  @spec log_counts(DateTime.t()) :: :ok
  def log_counts(now \\ DateTime.utc_now()) do
    for {harness, counts} <- now |> DateTime.add(-14, :day) |> counts() |> Enum.sort() do
      words = counts |> Enum.sort() |> Enum.map_join("; ", fn {what, n} -> "#{what}: #{n}" end)
      Logger.info("Replies that seemed to wait, 14 days, #{harness}: #{words}")
    end

    :ok
  end
end
