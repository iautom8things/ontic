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
  when the thread opens a card. All of it runs beside the turn and the message: what breaks here
  is logged, and holds nothing up.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Attention, House, Identity, Ledger, Pending, Repo}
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

  @doc "Puts the thread of `session` on Home after turn `seq`, when nothing else shows it there."
  @spec turn_ended(Session.t(), pos_integer(), String.t() | nil) :: :ok
  def turn_ended(_session, _seq, nil), do: :ok
  def turn_ended(session, seq, reply), do: aside(fn -> put(session, seq, reply) end)

  defp put(session, seq, reply) do
    key = Starter.key(session.id)

    with true <- key != nil and left?(session, seq, key, reply),
         %{} = said <- judge(session, seq, reply),
         # The model took its time, and the owner or a card can have come meanwhile.
         true <- left?(session, seq, key, reply),
         false <- project_card?(session.project_id, said) do
      with {:error, reason} <- write(session, seq, key, said) do
        Logger.warning("A waiting thread's words were not kept: #{kind(reason)}")
        {:ok, _} = write(session, seq, key, nil)
      end

      Attention.broadcast()
    end
  end

  # Ontic's own model reads the reply. When it is unsure, or gives no answer, the thread goes on
  # Home all the same: to miss one that waits is worse than one row too many.
  defp judge(session, seq, reply) do
    name = Identity.display_name()
    asker = asker(session, seq)
    hint = Waits.find(reply, name, asker == :agent) || Waits.hint(reply, name)

    case House.Waits.ask(session, reply, asker) do
      {:yes, sentence} -> reply |> Waits.quoted(sentence) |> Kernel.||(hint) |> read("yes")
      :no -> nil
      unsure -> if asker != :agent or Waits.names?(hint.says, name), do: read(hint, how(unsure))
    end
  end

  # How the row came, for the count.
  defp read(said, how), do: Map.put(said, :read, how)

  defp how(:unsure), do: "unsure"
  defp how(nil), do: "none"

  # Whom the reply answers, which is whom its "you" means. A worker's brief has the words of
  # whoever started it, so only a later message of the owner makes them its "you".
  defp asker(session, seq) do
    turn = Repo.get_by!(Turn, session_id: session.id, seq: seq)

    cond do
      Turn.agent?(turn.by, turn.via) -> :agent
      session.kind == :worker and (turn.by != :owner or seq == 1) -> :agent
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

    read = %{"read" => said.read, "harness" => to_string(session.harness)}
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
          for item <- open, do: Pending.settle!(change, item, "It said so anew.")

          Pending.open!(actor, %{
            kind: :report,
            summary: summary,
            refs:
              Map.merge(refs, %{
                "about" => @about,
                "thread" => key,
                "session_id" => session.id
              }),
            project_id: session.project_id,
            agent_id: session.agent_id
          })
        end

        {:ok, key}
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
        aside(fn ->
          for item <- items, do: Pending.settle(by(why), item.id, receipt(why))
          Attention.broadcast()
        end)
    end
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
