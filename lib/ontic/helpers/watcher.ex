defmodule Ontic.Helpers.Watcher do
  @moduledoc """
  Follows one helper session for its answer (ontic.helpers). It subscribes
  to the helper's topic, the way `Ontic.Workers.Server` follows a worker,
  and keeps the text of each assistant message from `text_delta` and
  `message_done`. A council takes the first completed turn with no
  queued successor, even if a later follow-up has already finished. For a
  single helper the completion must match its latest idle turn. The answer
  is the last message with text. A message the owner sends mid-turn starts
  the next turn at once, so the answer comes after the turn that takes it.
  A turn that was stopped (stop `:cancelled`), one
  whose last word is a notice (Claude, Codex and ACP end a turn that hit
  an error with one, then `turn_done`), a turn that fails and a session
  that ends first (a hang ends a helper as hung) end it without one, so
  text written before the turn broke never reads as an answer. Either way
  `Ontic.Helpers.finish/2` tells the parent and closes the parent's work
  item, and the watcher stops. An answered helper closes if still idle.

  It follows the parent's topic too, for the owner's picks on the parent's
  Run free switch: each pick (the line the parent's core stamps for it,
  `Ontic.Runtime.Session.Core.run_free_text/0` or `ask_text/0`) goes to the
  helper through `Ontic.Runtime.Session.set_permission/2`, so the helper
  runs as the parent does. A line that only says the session's mode moved
  (a pick, the floor's own drops) is no turn error, so the answer that came
  before it stands.

  One watcher runs per helper that owes its answer, under
  `Ontic.Helpers.Watchers`, registered as `key/1` in
  `Ontic.Runtime.Registry`, so `Ontic.Helpers.answering?/1` reads it. It
  leaves the registry before it tells the parent, so every read after the
  parent's line finds the helper answered. After a restart
  `Ontic.Runtime.Recovery` starts it again for a helper that still owes
  its answer, before the helper's session starts, so it hears the resumed
  turn from its first word.

  A turn that ends while something it started is still open is no answer yet
  (`Ontic.Helpers.Open`). The watcher keeps its text and waits for the turn
  that takes the last answer. If none comes, the kept text is the answer.

  A council member's watcher (`:council` in its args) settles the member's
  seat through `Ontic.Helpers.finish_council_member/3` in place of
  `Ontic.Helpers.finish/2`, so the parent hears once for the whole
  council. While it runs it follows the member's status, a wait on the owner
  included, and nudges the parent's thread page with a coarse
  `{:council, id}` on each change (`Ontic.Helpers.announce_council/2`),
  never the member's text. It leaves both topics when its seat settles. An answered member keeps
  its answer in memory until the parent takes the council message.
  """
  use GenServer, restart: :temporary

  alias Ontic.{Helpers, Repo, Runtime}
  alias Ontic.Agents.Presence
  alias Ontic.Helpers.Open
  alias Ontic.Runtime.{Asks, Launch, Reaper, Records}
  alias Ontic.Runtime.Session.Core
  alias Ontic.Sessions.Session
  alias Ontic.Tools.Tokens

  @supervisor Ontic.Helpers.Watchers

  @doc """
  Starts the watcher of a helper: `%{helper_id:, parent_id:, label:}`, with no parent when
  another machine asked, and
  optionally `:harness`, `:council` (`%{id:, position:}`) and `:held`, the
  `{seq, text}` of a turn that waited for its helpers when Ontic stopped.
  """
  @spec start(map()) :: DynamicSupervisor.on_start_child()
  def start(args) do
    args = Map.put_new(args, :test_callers, Ontic.Env.test_callers())
    DynamicSupervisor.start_child(@supervisor, {__MODULE__, args})
  end

  @doc """
  Stops helper `id`'s watcher without a word to its parent: `:ok`, or
  `:none` when none runs.
  """
  @spec stop(String.t()) :: :ok | :none
  def stop(helper_id) do
    case Registry.lookup(Ontic.Runtime.Registry, key(helper_id)) do
      [{pid, _value}] ->
        _ = DynamicSupervisor.terminate_child(@supervisor, pid)
        :ok

      [] ->
        :none
    end
  end

  @doc "The watcher's key in `Ontic.Runtime.Registry`."
  @spec key(String.t()) :: {module(), String.t()}
  def key(helper_id), do: {__MODULE__, helper_id}

  @doc false
  def start_link(%{helper_id: id} = args),
    do:
      GenServer.start_link(__MODULE__, args,
        name: {:via, Registry, {Ontic.Runtime.Registry, key(id), :watcher}}
      )

  @impl GenServer
  def init(%{helper_id: id, parent_id: parent_id} = args) do
    Ontic.Env.adopt_callers(args[:test_callers])
    :ok = Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    if parent_id, do: Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(parent_id))
    :ok = Phoenix.PubSub.subscribe(Ontic.PubSub, Presence.topic())

    state =
      args
      |> Map.put_new(:council, nil)
      |> Map.put_new(:awaiting_launch, false)
      |> Map.update(:held, nil, fn {seq, text} -> Open.hold(nil, seq, text) end)
      |> Map.merge(%{
        texts: %{},
        order: [],
        status: nil,
        helper_monitor: nil,
        parent_topic_id: parent_id,
        parent_key: parent_key(parent_id)
      })

    {:ok, state, {:continue, :check}}
  end

  # A helper that ended or crashed before the subscription never says so on its topic.
  @impl GenServer
  def handle_continue(:check, state) do
    case Repo.get(Session, state.helper_id) do
      %Session{status: :ended, end_reason: reason} ->
        finish(state, {:ended, reason})

      %Session{} = row ->
        case Runtime.whereis(state.helper_id) do
          pid when is_pid(pid) ->
            {:noreply, monitor_helper(state, pid)}

          nil when state.awaiting_launch ->
            {:noreply, state}

          nil ->
            reap_crashed_helper(row)
            finish(state, {:ended, Repo.reload!(row).end_reason || :crashed})
        end

      nil ->
        {:stop, :normal, state}
    end
  end

  @impl GenServer
  def handle_info(:council_delivered, %{awaiting_delivery: pid} = state) do
    if pid, do: GenServer.cast(pid, :helper_answered)
    {:stop, :normal, state}
  end

  def handle_info(_late, %{awaiting_delivery: _} = state), do: {:noreply, state}

  def handle_info(:look_again, %{held: held} = state) do
    case Open.look(held, state.helper_id) do
      {:final, nil} ->
        finish(state, {:ended, :no_text})

      {:final, text} ->
        finish(state, {:answered, Open.with_left(text, state.helper_id)})

      {:open, held, open} ->
        :ok = Open.tell(state.helper_id, state.parent_id, held, open)
        {:noreply, %{state | held: held}}
    end
  end

  def handle_info({:DOWN, mon, :process, pid, reason}, %{helper_monitor: {pid, mon}} = state) do
    state = %{state | helper_monitor: nil}

    if shutdown_exit?(reason) do
      {:stop, :normal, state}
    else
      case Runtime.whereis(state.helper_id) do
        replacement when is_pid(replacement) and replacement != pid ->
          {:noreply, monitor_helper(state, replacement)}

        _gone ->
          settle_down_helper(state)
      end
    end
  end

  def handle_info({:helper_session_down, id, reason}, %{helper_id: id} = state) do
    if shutdown_exit?(reason),
      do: {:stop, :normal, state},
      else: settle_down_helper(state)
  end

  def handle_info({:session, id, {:event, %{event: event}}}, %{helper_id: id} = state) do
    state = ensure_helper_monitored(state)
    event(event, state)
  end

  def handle_info(
        {:session, id, {:event, %{event: {:notice, %{text: text}}}}},
        %{parent_topic_id: id} = state
      ) do
    case pick(text) do
      nil -> :ok
      permission -> _ = Runtime.Session.set_permission(state.helper_id, permission)
    end

    {:noreply, state}
  end

  def handle_info({:session, id, {:status, :ended}}, %{parent_topic_id: id} = state) do
    {:noreply, follow_parent_replacement(state)}
  end

  def handle_info({:thread_changed, _slug}, state) do
    {:noreply, follow_parent_replacement(state)}
  end

  def handle_info({:session, id, {:status, :ended}}, %{helper_id: id} = state) do
    row = Repo.get(Session, id)

    if row && Helpers.goes_on?(row) do
      # It starts again on the owner's pick, and a message that waits has its next turn.
      demonitor_helper(state.helper_monitor)
      {:noreply, %{state | helper_monitor: nil, awaiting_launch: true}}
    else
      finish(state, {:ended, (row && row.end_reason) || :error})
    end
  end

  # A council member's status, a wait on the owner included, nudges its
  # parent's thread page.
  def handle_info(
        {:session, id, {:status, status}},
        %{helper_id: id, council: %{id: cid}} = state
      )
      when status != state.status do
    state = ensure_helper_monitored(state)
    :ok = Helpers.announce_council(Repo.get(Session, state.parent_id), cid)
    {:noreply, %{state | status: status}}
  end

  def handle_info({:session, id, {:status, _status}}, %{helper_id: id} = state) do
    {:noreply, ensure_helper_monitored(state)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp settle_down_helper(state) do
    case Repo.get(Session, state.helper_id) do
      %Session{status: :ended, end_reason: ended} ->
        finish(state, {:ended, ended})

      %Session{} = row ->
        reap_crashed_helper(row)
        finish(state, {:ended, Repo.reload!(row).end_reason || :crashed})

      nil ->
        {:stop, :normal, state}
    end
  end

  defp reap_crashed_helper(%Session{id: id} = row) do
    if Code.ensure_loaded?(Runtime) and function_exported?(Runtime, :reap_crashed_session, 2) do
      apply(Runtime, :reap_crashed_session, [id, :crashed])
    else
      Tokens.revoke(id)
      Asks.settle([id])
      Asks.withdraw_messages(id)
      Launch.delete_mcp_config(row)
      Reaper.reap(id, row.cwd)
      Records.end_row!(row, :crashed, DateTime.utc_now())
      Presence.announce(row)

      Phoenix.PubSub.broadcast(
        Ontic.PubSub,
        Runtime.topic(id),
        {:session, id, {:status, :ended}}
      )
    end
  end

  defp ensure_helper_monitored(%{helper_monitor: nil} = state) do
    case Runtime.whereis(state.helper_id) do
      pid when is_pid(pid) -> monitor_helper(%{state | awaiting_launch: false}, pid)
      nil -> state
    end
  end

  defp ensure_helper_monitored(state), do: state

  defp monitor_helper(state, pid) do
    case state.helper_monitor do
      {^pid, _mon} ->
        state

      old ->
        demonitor_helper(old)
        %{state | helper_monitor: {pid, Process.monitor(pid)}, awaiting_launch: false}
    end
  end

  defp demonitor_helper(nil), do: :ok
  defp demonitor_helper({_pid, mon}), do: Process.demonitor(mon, [:flush])

  defp shutdown_exit?(:shutdown), do: true
  defp shutdown_exit?({:shutdown, _}), do: true
  defp shutdown_exit?(_reason), do: false

  # An agent on another machine asked (Ontic.Helpers.Guest).
  defp parent_key(nil), do: nil

  defp parent_key(parent_id) do
    case Repo.get(Session, parent_id) do
      %Session{kind: :chat, thread_id: tid} when is_binary(tid) -> {:thread, tid}
      %Session{kind: :chat, agent_id: aid} -> {:chat, aid}
      %Session{kind: :worker, ticket_ref: ref} when is_binary(ref) -> {:worker, ref}
      _ -> nil
    end
  end

  defp follow_parent_replacement(%{parent_key: nil} = state), do: state

  defp follow_parent_replacement(state) do
    case Runtime.lookup(state.parent_key) do
      new_id when is_binary(new_id) and new_id != state.parent_topic_id ->
        Phoenix.PubSub.unsubscribe(Ontic.PubSub, Runtime.topic(state.parent_topic_id))
        :ok = Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(new_id))
        %{state | parent_topic_id: new_id}

      _ ->
        state
    end
  end

  defp event({:text_delta, %{message_id: mid, text: text}}, state) when is_binary(text) do
    order = if Map.has_key?(state.texts, mid), do: state.order, else: [mid | state.order]
    texts = Map.update(state.texts, mid, text, &(&1 <> text))
    {:noreply, %{state | texts: texts, order: order}}
  end

  defp event({:message_dropped, %{message_id: mid}}, state),
    do: {:noreply, %{state | texts: Map.delete(state.texts, mid)}}

  defp event({:message_done, %{message_id: mid, text: text}}, state)
       when is_binary(text) and text != "" do
    if String.trim(Map.get(state.texts, mid, "")) == "" do
      order = if Map.has_key?(state.texts, mid), do: state.order, else: [mid | state.order]
      {:noreply, %{state | texts: Map.put(state.texts, mid, text), order: order}}
    else
      {:noreply, state}
    end
  end

  defp event({:turn_done, %{turn: seq} = info}, state) do
    case completion(state, info) do
      :superseded -> {:noreply, %{state | texts: %{}, order: []}}
      :completed -> done(state, seq, answer(state))
      :no_text -> done(state, seq, nil)
      reason -> finish(state, {:ended, reason})
    end
  end

  defp event({:turn_failed, info}, state), do: finish(state, {:ended, Map.get(info, :reason)})

  defp event(_event, state), do: {:noreply, state}

  # The session broadcasts turn_done before recording it. Wait for its
  # callback when live, then read the persisted outcome even after exit.
  defp completion(state, %{turn: seq}) do
    _ = Runtime.info(state.helper_id)

    if state.council,
      do: Helpers.council_stop(state.helper_id, seq),
      else: Helpers.single_stop(state.helper_id, seq)
  end

  defp done(state, seq, text) do
    cond do
      Open.list(state.helper_id) != [] ->
        {:noreply, %{state | held: Open.hold(state.held, seq, text), texts: %{}, order: []}}

      text == nil ->
        finish(state, {:ended, :no_text})

      true ->
        finish(state, {:answered, Open.with_left(text, state.helper_id)})
    end
  end

  # The owner's pick on the parent, from the line its core stamps for it.
  defp pick(text) do
    cond do
      text == Core.run_free_text() -> :run_free
      text == Core.ask_text() -> :ask
      true -> nil
    end
  end

  # The last assistant message with text.
  defp answer(state) do
    Enum.find_value(state.order, fn mid ->
      text = String.trim(state.texts[mid] || "")
      if text != "", do: text
    end)
  end

  defp finish(state, outcome) do
    demonitor_helper(state.helper_monitor)
    Phoenix.PubSub.unsubscribe(Ontic.PubSub, Runtime.topic(state.helper_id))
    if id = state.parent_topic_id, do: Phoenix.PubSub.unsubscribe(Ontic.PubSub, Runtime.topic(id))
    Phoenix.PubSub.unsubscribe(Ontic.PubSub, Presence.topic())
    Registry.unregister(Ontic.Runtime.Registry, key(state.helper_id))
    # Target this run only, even if the owner reopens the row during delivery.
    pid = Runtime.whereis(state.helper_id)

    case {state.council, outcome} do
      {%{id: cid}, {:answered, text}} ->
        # Persist the secret-screened answer onto `sessions.council_answer_text`
        # before settling so council synthesis survives watcher crashes/restarts.
        _ = Helpers.save_council_answer(state.helper_id, text)

        # Register in Registry as well so the final seat can still notify this
        # watcher to close the idle seat once the council message lands.
        {:ok, _} =
          Registry.register(Runtime.Registry, {:council_answer, state.helper_id}, %{text: text})

        :ok = Helpers.finish_council_member(cid, state.helper_id, outcome)
        {:noreply, %{awaiting_delivery: pid}, :hibernate}

      {%{id: cid}, _} ->
        :ok = Helpers.finish_council_member(cid, state.helper_id, outcome)
        {:stop, :normal, state}

      {nil, _} ->
        :ok = Helpers.finish(state, outcome)
        if pid && match?({:answered, _}, outcome), do: GenServer.cast(pid, :helper_answered)
        {:stop, :normal, state}
    end
  end

  @doc false
  def council_answer(id) do
    case Registry.lookup(Runtime.Registry, {:council_answer, id}) do
      [{_, %{text: text}}] -> text
      [] -> nil
    end
  end

  @doc false
  def council_delivered(id) do
    for {pid, _} <- Registry.lookup(Runtime.Registry, {:council_answer, id}),
        do: send(pid, :council_delivered)
  end
end
