defmodule Ontic.Attention.LeftWaiting do
  @moduledoc """
  A thread that waits on the owner in its words alone (ontic.attention.left_waiting).

  A chat or a worker can end its turn with "waiting on you" and open no card, and then nobody
  sees it. This puts the thread on Home with the sentence, as a pending `:report` item whose
  `refs` say `"about" => "waits"`, the `"thread"` it is about (`Ontic.Threads.Starter.key/1`) and
  the list under the sentence as `"more"`. Plain words pick the few replies worth a look
  (`Ontic.Turns.Waits`), and Ontic's own model says whether one means it (`Ontic.House.Waits`).
  A thread has one such item at most, for its newest words.

  The item leaves when the owner writes in the thread, puts it away or says that nothing waits, and
  when the thread opens a card. The agent is asked once to open one or to say that nothing waits,
  and its "Nothing waits." takes the thread off too. All of it runs beside the turn and the message: what breaks here
  is logged, and holds nothing up.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Attention, House, Identity, Ledger, Pending, Repo, Runtime}
  alias Ontic.Attention.Row
  alias Ontic.Holds.Hold
  alias Ontic.Pending.Item
  alias Ontic.Runtime.Inbox
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Threads.Starter
  alias Ontic.Turns.Waits

  require Logger

  @about "waits"
  @tasks Ontic.Attention.Tasks
  # A sentence that holds a secret is not stored.
  @unsaid "It says that something waits on you."
  # How the one question to the agent comes to it. The turn it starts is never asked again.
  @via "Waiting on you"
  @nothing "It said that nothing waits."
  @anew "It said so anew."

  @doc "The last message of a turn's `events`, when its words can mean that something waits, or nil."
  @spec said(Session.t(), [map()]) :: String.t() | nil
  def said(%Session{kind: kind}, events) when kind in [:chat, :worker] do
    reply = last_message(events)
    if Waits.hint(reply, Identity.display_name()) || Waits.nothing?(reply), do: reply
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

  @doc "Puts the thread of `session` on Home after turn `seq`, when nothing else shows it there."
  @spec turn_ended(Session.t(), pos_integer(), String.t() | nil) :: :ok
  def turn_ended(_session, _seq, nil), do: :ok
  def turn_ended(session, seq, reply), do: aside(fn -> put(session, seq, reply) end)

  defp put(session, seq, reply) do
    key = Starter.key(session.id)
    turn = Repo.get_by!(Turn, session_id: session.id, seq: seq)

    cond do
      key == nil -> :ok
      turn.via != @via -> read(session, turn, key, reply)
      Waits.nothing?(reply) -> take_off(open(key), {:system, :runtime}, @nothing)
      true -> :ok
    end
  end

  defp read(session, %{seq: seq} = turn, key, reply) do
    with true <- hinted?(reply) and left?(session, seq, key, reply),
         %{} = said <- judge(session, turn, reply),
         # The model took its time, and the owner or a card can have come meanwhile.
         true <- left?(session, seq, key, reply),
         false <- project_card?(session.project_id, said) do
      {:ok, {_change, kept}} =
        with {:error, reason} <- write(session, seq, key, said) do
          Logger.warning("A waiting thread's words were not kept: #{kind(reason)}")
          write(session, seq, key, nil)
        end

      Attention.broadcast()
      if kept == :new, do: remind(session.id)
    end
  end

  defp hinted?(reply), do: Waits.hint(reply, Identity.display_name()) != nil

  # A session that has ended meanwhile is not started for it. Its thread stands on Home.
  defp remind(session_id), do: Runtime.send_system(session_id, reminder(), @via)

  # copy: agent
  defp reminder do
    name = Identity.display_name()

    "Your last reply says that something waits on #{name}, and this thread has no open card for it. " <>
      "Open a card with `decisions_ask` for each thing that waits on #{name}. " <>
      "If nothing does, or a card elsewhere asks for it already, answer only: Nothing waits."
  end

  # Ontic's own model reads the reply. When it is unsure, or gives no answer, the thread goes on
  # Home all the same: to miss one that waits is worse than one row too many.
  defp judge(session, turn, reply) do
    name = Identity.display_name()
    asker = asker(session, turn)
    hint = Waits.find(reply, name, asker == :agent) || Waits.hint(reply, name)

    case House.Waits.ask(session, reply, asker) do
      {:yes, sentence} ->
        reply |> Waits.quoted(sentence) |> Kernel.||(hint) |> by_model("yes")

      :no ->
        nil

      unsure ->
        if asker != :agent or Waits.names?(hint.says, name), do: by_model(hint, how(unsure))
    end
  end

  # How the row came, for the count.
  defp by_model(said, how), do: Map.put(said, :read, how)

  defp how(:unsure), do: "unsure"
  defp how(nil), do: "none"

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

  # The reason of a screen can hold the words it refused.
  defp kind(reason) when is_tuple(reason), do: reason |> elem(0) |> kind()
  defp kind(reason) when is_atom(reason), do: reason
  defp kind(_reason), do: :unknown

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

  # Ontic's own words need no screen, so they stand also while none can run.
  defp write(session, _seq, key, nil),
    do: write(session, key, {:system, :runtime}, %{}, fn _change -> {@unsaid, %{}} end)

  defp write(session, seq, key, said) do
    texts = %{
      summary: {Item, :summary, said.says},
      refs: {Item, :refs, if(said.more, do: %{"more" => said.more}, else: %{})}
    }

    read = %{"read" => said.read}
    actor = {:agent, session.agent_id, session.id, seq}
    write(session, key, actor, texts, &{&1.texts.summary, Map.merge(&1.texts.refs, read)})
  end

  defp write(session, key, actor, texts, words) do
    Ledger.transact(
      actor,
      "Left something waiting without a card",
      fn change ->
        Repo.advisory_lock!("waits:" <> key)
        {summary, refs} = words.(change)
        open = open(key)

        if not card?(key) and Enum.all?(open, &(&1.summary != summary)) do
          for item <- open, do: Pending.settle!(change, item, @anew)

          Pending.open!(actor, %{
            kind: :report,
            summary: summary,
            refs:
              Map.merge(refs, %{
                "about" => @about,
                "thread" => key,
                "session_id" => session.id,
                "harness" => to_string(session.harness),
                "asked" => Runtime.whereis(session.id) != nil
              }),
            project_id: session.project_id,
            agent_id: session.agent_id
          })

          {:ok, :new}
        else
          {:ok, :same}
        end
      end,
      texts: texts,
      screen_reason: false
    )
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
  How it went since `since`, by the program of the thread: how often a thread came on Home
  (`rows`) and its agent was asked (`asked`), what the model said of all it read, and how the
  threads left. `tapped` is the owner's Nothing waits. Where the agent said that nothing waits
  though the model had said yes, the words name both.
  """
  @spec counts(DateTime.t()) :: %{String.t() => %{String.t() => pos_integer()}}
  def counts(since) do
    items =
      Repo.all(from i in Item, where: i.kind == :report and i.inserted_at >= ^since)
      |> Enum.filter(&item?/1)

    runs =
      Repo.all(
        from r in House.Run,
          join: s in Session,
          on: s.id == r.subject_id,
          where: r.task == ^House.Waits.task() and r.inserted_at >= ^since,
          select: {s.harness, r.answer}
      )

    rows =
      for %{refs: refs} = item <- items,
          what <- ["rows", refs["asked"] && "asked", left(item)],
          what,
          do: {refs["harness"] || "unknown", what}

    read = for {harness, answer} <- runs, do: {to_string(harness), "model " <> (answer || "none")}

    (rows ++ read)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {harness, whats} -> {harness, Enum.frequencies(whats)} end)
  end

  defp left(%{status: :open}), do: "still open"

  defp left(%{receipt: receipt, refs: refs}) do
    cond do
      receipt == receipt(:card) -> "card"
      receipt == receipt(:wrote) -> "owner wrote"
      receipt == receipt(:away) -> "put away"
      # The two disagree here: one of them is wrong.
      receipt == @nothing and refs["read"] == "yes" -> "agent said nothing, model yes"
      receipt == @nothing -> "agent said nothing"
      receipt == @anew -> "said anew"
      true -> "tapped"
    end
  end

  @doc "Writes `counts/1` of the last 14 days to the log, one line for each program."
  @spec log_counts(DateTime.t()) :: :ok
  def log_counts(now \\ DateTime.utc_now()) do
    for {harness, counts} <- now |> DateTime.add(-14, :day) |> counts() |> Enum.sort() do
      words = counts |> Enum.sort() |> Enum.map_join("; ", fn {what, n} -> "#{what}: #{n}" end)
      Logger.info("Threads that said they wait, 14 days, #{harness}: #{words}")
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
