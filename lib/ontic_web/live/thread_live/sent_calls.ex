defmodule OnticWeb.ThreadLive.SentCalls do
  @moduledoc """
  The messages that a turn's calls sent to other agents: to whom, where each stands, and when it
  was read. A thread's own page reads them here, and so does the machine of a linked thread for
  the page that shows it (ontic.web.threads.req.remote_thread).
  """
  alias Ontic.Messages
  alias OnticWeb.SentMessage
  alias OnticWeb.ThreadLive.Thread

  @doc "Whether `entry` is a turn that sent a message."
  @spec sends?(map()) :: boolean()
  def sends?(%{type: :run, calls: calls}), do: Enum.any?(calls, &message_call?/1)
  def sends?(_entry), do: false

  @doc "`entries` with the session, of `session_ids`, and the turn that sent the messages of each."
  @spec senders([map()], [String.t()], [map()]) :: [map()]
  def senders(entries, session_ids, turns) do
    Enum.map(entries, fn entry ->
      if sends?(entry) do
        turn = Thread.recorded_turn(entry, turns)

        sender =
          case entry[:turn_key] do
            {id, _} -> id
            _ -> entry[:session_id] || (turn && turn.session_id) || hd(session_ids)
          end

        if sender in session_ids,
          do: Map.merge(entry, %{message_sender: sender, message_turn: turn}),
          else: entry
      else
        entry
      end
    end)
  end

  @doc """
  The calls of `entries` with whom each wrote to. The originating session comes from the page that
  loaded the run. Its deliveries are read only when it is drawn, under the current `focus`.
  """
  @spec words([map()], OnticWeb.DomainFocus.focus()) :: [map()]
  def words(entries, focus) do
    runs = Enum.filter(entries, & &1[:message_sender])

    if runs == [] do
      entries
    else
      senders = Enum.uniq_by(runs, & &1.message_sender) |> Enum.map(& &1.message_sender)

      claimed =
        for run <- runs,
            call <- run.calls,
            message_call?(call),
            id = call[:sent_message_id],
            into: MapSet.new(),
            do: {run.message_sender, id}

      ids = Enum.map(claimed, &elem(&1, 1))

      turns =
        for run <- runs,
            run.message_turn,
            Enum.any?(run.calls, &(message_call?(&1) and is_nil(&1[:sent_message_id]))),
            uniq: true,
            do: run.message_turn

      sent = Messages.sent(senders, ids, turns, SentMessage.scope(focus))
      key = &{&1.sender_session_id, &1.message_id}
      by_id = Map.new(sent, &{key.(&1), &1})
      available = Enum.reject(sent, &MapSet.member?(claimed, key.(&1)))

      Enum.map(entries, fn
        %{message_sender: sid, message_turn: turn, calls: calls} = run ->
          rows = message_turn_rows(turn, available)
          {calls, _} = Enum.map_reduce(calls, rows, &message_call(&1, &2, by_id, sid))
          %{run | calls: calls}

        entry ->
          entry
      end)
    end
  end

  @doc """
  `entries` of the sessions `ids` with whom they wrote to, as a link that serves `only` one domain,
  or every one for nil, may hear of it. An agent of the other domain is another agent there, on no
  machine, and why a message did not reach it stays here too.
  """
  @spec for_link([map()], [String.t()], atom()) :: [map()]
  def for_link(entries, [_ | _] = ids, only) do
    runs = Enum.filter(entries, &sends?/1)

    if runs == [] do
      entries
    else
      times = for %{at: %DateTime{} = at} <- runs, do: at
      bounds = if length(times) == length(runs), do: Thread.time_bounds(times)

      entries
      |> senders(ids, Thread.message_turns(ids, bounds))
      |> words(only || :all)
      |> Enum.map(&unnamed(&1, only))
    end
  end

  def for_link(entries, _none, _only), do: entries

  defp unnamed(%{type: :run, calls: calls} = run, only) when only != nil do
    calls =
      for call <- calls do
        if Map.has_key?(call, :recipient_id) and not named?(call, only),
          do: Map.merge(call, another(call)),
          else: call
      end

    %{run | calls: calls}
  end

  defp unnamed(entry, _only), do: entry

  defp another(call) do
    state = call[:recipient_state]

    %{
      target: "Another agent",
      recipient_id: nil,
      recipient_mark: nil,
      recipient_instance: nil,
      recipient_state: state && %{kind: state.kind, words: nil}
    }
  end

  defp named?(%{recipient_instance: "" <> _ = machine}, only),
    do: Ontic.Instances.only_domain(machine) == only

  defp named?(call, _only), do: call[:recipient_visible] == true

  defp message_call?(%{tool: tool, status: status}),
    do: tool in ["messages.send", "messages.reply"] and status not in [:failed, :denied]

  defp message_turn_rows(turn, available) do
    if turn do
      Enum.filter(available, fn row ->
        row.sender_session_id == turn.session_id and
          DateTime.compare(row.inserted_at, turn.started_at) != :lt and
          (is_nil(turn.ended_at) or DateTime.compare(row.inserted_at, turn.ended_at) != :gt)
      end)
    else
      []
    end
  end

  defp message_call(call, rows, by_id, sid) do
    call = call[:original_call] || call

    if message_call?(call) do
      case call[:sent_message_id] do
        nil ->
          case Enum.split_while(rows, &(&1.via != call.tool)) do
            {before, [row | after_row]} ->
              {Messages.call_words(Map.put(call, :original_call, call), row), before ++ after_row}

            {_before, []} ->
              {call, rows}
          end

        id ->
          case by_id[{sid, id}] do
            %{via: tool} = row when tool == call.tool ->
              {Messages.call_words(Map.put(call, :original_call, call), row), rows}

            _ ->
              {call, rows}
          end
      end
    else
      {call, rows}
    end
  end
end
