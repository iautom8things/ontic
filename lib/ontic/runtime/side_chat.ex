defmodule Ontic.Runtime.SideChat do
  @moduledoc """
  A `/btw` side chat (ontic.runtime.session.req.side_chat): a side question
  about a conversation, asked in a drawer beside it, that never adds to
  it. It sits beside a project or standalone thread (`%Thread{}`) or a chat
  agent's canonical chat (`%Agent{kind: :chat}`). One process per thread
  or chat at most, keyed by the thread's or the agent's bare id (two kinds
  of uuid that never collide, and a key with no colon stays safe in a DOM
  id), holds the side chat's turns and its one `:side_chat` session
  (`Ontic.Runtime.start_session/2` with `side_of:`). The session's row
  carries neither the thread nor a parent session: the link lives here
  only, so nothing that follows a thread's sessions (PR watches, watch
  wakes, the rail's children, handoffs, Since, search, conversation reads)
  ever finds it, and every lookup of a canonical chat's sessions reads
  `kind: :chat` only.

  It starts on the first `/btw` (`ask/3`). Right after it starts it carries
  the newest chat session of the thread, or of the canonical chat, into its
  first prompt (`Ontic.Context.Handoff.carry/2`), or nothing when the
  domains differ or the transcript is missing or past its budget. Each
  question then goes to the session as the owner's message, and the answer
  streams back to every page watching (`{:side_chat, id, view}`).

  A page that goes away (a phone lock, a reload) does not end it: it ends
  30 seconds after the last page watching it left, 10 minutes after its
  last answer, on Close (`close/1`) and when its thread is archived. Then
  its session ends, and pages still watching get the final view with
  status `:ended`, or `:closed` after Close. Recovery ends a side chat
  session left by a restart (`Ontic.Runtime.Recovery`).
  """
  use GenServer, restart: :temporary

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Commands, Repo, Runtime}
  alias Ontic.Agents.Agent
  alias Ontic.Context.Handoff
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread

  @registry Ontic.Runtime.Registry
  @grace_ms 30_000
  @idle_ms 600_000

  @lead "A side question about the conversation below. Answer it here, briefly: nothing said here goes into that conversation."
  defp lead_bare_text,
    do:
      "A side question about the conversation #{Ontic.Identity.display_name()} is in. Answer it here, briefly: nothing said here goes into that conversation."

  @type turn :: %{
          id: String.t(),
          question: String.t(),
          answer: String.t(),
          status: :thinking | :done | :failed
        }
  @type side_of :: Thread.t() | Agent.t()
  @type view :: %{
          thread_id: String.t(),
          status: :starting | :ready | :thinking | :error | :ended,
          error: String.t() | nil,
          failure: Ontic.Diagnose.failure() | nil,
          turns: [turn()]
        }

  defstruct [
    :id,
    :agent_id,
    :side_of,
    :session_id,
    :handoff,
    :error,
    :failure,
    :grace,
    :idle,
    :message,
    status: :starting,
    viewers: %{},
    turns: [],
    primed?: false,
    running?: false,
    ending: :ended
  ]

  ## API

  @doc """
  Asks `question` in the side chat beside `side_of`, a thread or a chat
  agent's canonical chat, starting it if none runs, and makes `viewer` a
  page watching it. An empty question only opens it. Answers the side
  chat's view, whose `thread_id` is the thread's or the agent's id.
  """
  @spec ask(side_of(), String.t(), pid()) :: {:ok, view()} | {:error, term()}
  def ask(side_of, question, viewer \\ self())

  def ask(%Thread{} = thread, question, viewer) when is_binary(question),
    do: ask_in(thread, question, viewer)

  def ask(%Agent{kind: :chat} = agent, question, viewer) when is_binary(question),
    do: ask_in(agent, question, viewer)

  defp ask_in(side_of, question, viewer) do
    with {:ok, pid} <- ensure(side_of), do: safe_call(pid, {:ask, question, viewer})
  end

  @doc """
  The view of the side chat beside `id` (a thread's or a chat agent's id)
  for `viewer`, which now watches it, or nil when none runs. Reads no
  table.
  """
  @spec watch(String.t(), pid()) :: view() | nil
  def watch(id, viewer \\ self()) do
    with pid when is_pid(pid) <- whereis(id),
         {:ok, view} <- safe_call(pid, {:watch, viewer}) do
      view
    else
      _none -> nil
    end
  end

  @doc """
  `viewer` stops watching the side chat beside `id`, as a page that moves
  to another thread does. With no page left it ends after the grace.
  """
  @spec unwatch(String.t(), pid()) :: :ok
  def unwatch(id, viewer \\ self()) do
    case whereis(id) do
      nil -> :ok
      pid -> GenServer.cast(pid, {:unwatch, viewer})
    end
  end

  @doc "Ends the side chat beside `id` and its session, if one runs."
  @spec close(String.t()) :: :ok
  def close(id) do
    case whereis(id) do
      nil ->
        :ok

      pid ->
        _ = safe_call(pid, :close)
        :ok
    end
  end

  @doc "The side chat process beside `id`, a thread's or a chat agent's id, or nil."
  @spec whereis(String.t()) :: pid() | nil
  def whereis(id) when is_binary(id) do
    case Registry.lookup(@registry, key(id)) do
      [{pid, _}] -> if Process.alive?(pid), do: pid
      [] -> nil
    end
  end

  def whereis(_id), do: nil

  defp ensure(side_of) do
    # The key is read here, in the caller, so a test's side chat registers
    # under its owner as its sessions do.
    args = %{side_of: side_of, name: key(side_of.id), callers: Ontic.Env.test_callers()}
    spec = {__MODULE__, args}

    case Runtime.supervise_side_chat(spec) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      {:error, reason} -> {:error, reason}
    end
  end

  defp safe_call(pid, message) do
    GenServer.call(pid, message, 15_000)
  catch
    :exit, _ -> {:error, :gone}
  end

  defp key(id), do: Runtime.registry_key({:side_chat, id})

  @doc false
  def start_link(%{name: name} = args),
    do: GenServer.start_link(__MODULE__, args, name: {:via, Registry, {@registry, name}})

  ## Server

  @impl GenServer
  def init(%{side_of: side_of, callers: callers}) do
    Process.flag(:trap_exit, true)
    Ontic.Env.adopt_callers(callers)
    register_test_owner(callers, side_of.id)

    {:ok, %__MODULE__{id: side_of.id, agent_id: agent_id(side_of), side_of: side_of},
     {:continue, :start}}
  end

  defp agent_id(%Thread{agent_id: id}), do: id
  defp agent_id(%Agent{id: id}), do: id

  @impl GenServer
  def handle_continue(:start, s), do: {:noreply, s |> start_session() |> arm_idle()}

  @impl GenServer
  def handle_call({:watch, viewer}, _from, s) do
    s = s |> watch_viewer(viewer) |> arm_idle()
    {:reply, {:ok, view(s)}, s}
  end

  # A follow-up typed as `/btw <question>` asks the question. One question
  # runs at a time: a second while the first is answering is refused, so a
  # turn never ends with the answer of the one before it.
  def handle_call({:ask, question, viewer}, _from, s) do
    s = watch_viewer(s, viewer)
    question = String.trim(Commands.side_chat(question) || question)

    cond do
      question == "" ->
        {:reply, {:ok, view(s)}, s}

      s.status == :thinking ->
        {:reply, {:error, :busy}, s}

      true ->
        s = s |> ask_now(question) |> arm_idle() |> push()
        {:reply, {:ok, view(s)}, s}
    end
  end

  def handle_call(:close, _from, s), do: {:stop, :normal, :ok, %{s | ending: :closed}}

  @impl GenServer
  def handle_cast({:unwatch, viewer}, s) do
    case Map.pop(s.viewers, viewer) do
      {nil, _viewers} ->
        {:noreply, s}

      {ref, viewers} ->
        Process.demonitor(ref, [:flush])
        s = %{s | viewers: viewers}
        {:noreply, if(viewers == %{}, do: arm_grace(s), else: s)}
    end
  end

  @impl GenServer
  def handle_info({:session, id, {:event, %{event: event}}}, %{session_id: id} = s),
    do: {:noreply, on_event(s, event)}

  def handle_info({:session, id, {:status, status}}, %{session_id: id} = s),
    do: {:noreply, on_status(s, status)}

  def handle_info({:session, _id, _payload}, s), do: {:noreply, s}

  def handle_info({:DOWN, ref, :process, pid, _reason}, s) do
    case s.viewers do
      %{^pid => ^ref} ->
        s = %{s | viewers: Map.delete(s.viewers, pid)}
        {:noreply, if(s.viewers == %{}, do: arm_grace(s), else: s)}

      _other ->
        {:noreply, s}
    end
  end

  def handle_info({:grace, token}, %{grace: token, viewers: viewers} = s) when viewers == %{},
    do: {:stop, :normal, s}

  def handle_info({:idle, token}, %{idle: token} = s) do
    if Enum.any?(s.turns, &(&1.status == :thinking)),
      do: {:noreply, arm_idle(s)},
      else: {:stop, :normal, s}
  end

  def handle_info(_message, s), do: {:noreply, s}

  @impl GenServer
  def terminate(_reason, s) do
    # Close is the owner ending it; a grace or an idle run out is the idle reap.
    reason = if s.ending == :closed, do: :ended_by_owner, else: :idle
    if s.session_id, do: Runtime.end_session(s.session_id, reason)

    final =
      if s.ending == :closed,
        do: :closed,
        else: %{view(s) | status: :ended, error: nil, failure: nil}

    for pid <- Map.keys(s.viewers), do: send(pid, {:side_chat, s.id, final})
    :ok
  end

  ## Session

  # The session starts first, so its domain is known, then the newest chat
  # session beside it is carried into the first prompt when both domains
  # agree.
  defp start_session(s) do
    case Runtime.start_session(s.agent_id, kind: :side_chat, side_of: s.side_of) do
      {:ok, id} ->
        Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))

        %{
          s
          | session_id: id,
            status: :ready,
            error: nil,
            failure: nil,
            handoff: handoff(s.side_of, id)
        }

      {:error, reason} ->
        error = refusal(reason)
        %{s | session_id: nil, status: :error, error: error, failure: failure(s, reason, error)}
    end
  end

  defp handoff(side_of, side_id) do
    with %Session{domain: domain} <- Repo.get(Session, side_id),
         %Session{} = previous <- Repo.one(newest_chat(side_of)) do
      Handoff.carry(previous, domain)
    else
      _none -> nil
    end
  end

  # The newest chat session of a thread, or of an agent's canonical chat
  # (no thread).
  defp newest_chat(%Thread{id: id}),
    do:
      from(s in Session,
        where: s.thread_id == ^id and s.kind == :chat,
        order_by: [desc: s.inserted_at],
        limit: 1
      )

  defp newest_chat(%Agent{id: id}),
    do:
      from(s in Session,
        where: s.agent_id == ^id and s.kind == :chat and is_nil(s.thread_id),
        order_by: [desc: s.inserted_at],
        limit: 1
      )

  defp ask_now(s, question, retried? \\ false)

  # No session yet, or the last start failed: each question starts it again.
  defp ask_now(%{session_id: nil} = s, question, retried?) do
    case start_session(s) do
      %{status: :error} = s ->
        turn = %{id: turn_id(s), question: question, answer: "", status: :failed}
        %{s | turns: s.turns ++ [turn]}

      s ->
        ask_now(s, question, retried?)
    end
  end

  # A session that went away between questions starts again, once.
  defp ask_now(s, question, retried?) do
    turn = %{id: turn_id(s), question: question, answer: "", status: :thinking}

    case Runtime.send_message(s.session_id, turn.id, prompt(s, question)) do
      reply when reply in [:ok, :duplicate] ->
        %{
          s
          | turns: s.turns ++ [turn],
            status: :thinking,
            primed?: true,
            running?: false,
            message: nil
        }

      {:error, _not_live} when not retried? ->
        ask_now(%{s | session_id: nil, primed?: false}, question, true)

      {:error, _not_live} ->
        failed = %{turn | answer: "The side chat stopped.", status: :failed}
        %{s | session_id: nil, primed?: false, turns: s.turns ++ [failed]}
    end
  end

  defp turn_id(s), do: "btw-" <> s.id <> "-" <> Integer.to_string(length(s.turns) + 1)

  # The first question carries the thread's conversation; the rest go as
  # typed, but one that reads as a slash command goes under a lead line, so
  # the session never runs it as a command.
  defp prompt(%{primed?: true}, "/" <> _ = question), do: "Side question:\n" <> question
  defp prompt(%{primed?: true}, question), do: question
  defp prompt(%{handoff: nil}, question), do: lead_bare_text() <> "\n\n" <> question

  defp prompt(%{handoff: lines}, question),
    do: Enum.join([@lead, "" | lines] ++ ["", "Side question:", question], "\n")

  defp on_event(s, {:text_delta, %{message_id: mid, text: text}}) do
    update_current(s, fn turn ->
      sep = if s.message not in [nil, mid] and turn.answer != "", do: "\n\n", else: ""
      %{turn | answer: turn.answer <> sep <> text}
    end)
    |> Map.merge(%{message: mid, running?: true})
    |> push()
  end

  defp on_event(s, {:turn_done, _info}), do: s |> finish(:done) |> push()

  defp on_event(s, {:turn_failed, info}) do
    detail = Map.get(info, :detail) || "The side chat could not answer."

    s
    |> update_current(&%{&1 | answer: answer_or(&1.answer, detail)})
    |> finish(:failed)
    |> push()
  end

  defp on_event(s, _event), do: s

  defp on_status(s, :idle), do: s |> finish(:done) |> push()

  defp on_status(s, status) when status in [:running, :waiting], do: %{s | running?: true}

  defp on_status(s, :ended) do
    s = update_current(s, &%{&1 | answer: answer_or(&1.answer, "The side chat stopped.")})

    %{finish(%{s | running?: true}, :failed) | session_id: nil, status: :ready, primed?: false}
    |> push()
  end

  defp on_status(s, _status), do: s

  defp answer_or("", words), do: words
  defp answer_or(answer, _words), do: answer

  defp update_current(s, fun) do
    case Enum.find_index(s.turns, &(&1.status == :thinking)) do
      nil -> s
      i -> %{s | turns: List.update_at(s.turns, i, fun)}
    end
  end

  # A turn ends only once the session ran it: the end of the turn before it
  # can still be on its way when a new question goes out.
  defp finish(%{running?: false} = s, _status), do: s

  defp finish(s, status) do
    turns =
      Enum.map(s.turns, fn
        %{status: :thinking} = turn -> %{turn | status: status}
        turn -> turn
      end)

    next = if s.status == :thinking, do: :ready, else: s.status
    arm_idle(%{s | turns: turns, status: next, message: nil, running?: false})
  end

  ## Viewers and timers

  defp watch_viewer(s, viewer) do
    s = %{s | grace: nil}

    if Map.has_key?(s.viewers, viewer),
      do: s,
      else: %{s | viewers: Map.put(s.viewers, viewer, Process.monitor(viewer))}
  end

  defp arm_grace(s) do
    token = make_ref()
    Process.send_after(self(), {:grace, token}, limit(:grace_ms, @grace_ms))
    %{s | grace: token}
  end

  defp arm_idle(s) do
    token = make_ref()
    Process.send_after(self(), {:idle, token}, limit(:idle_ms, @idle_ms))
    %{s | idle: token}
  end

  defp limit(key, default), do: Ontic.Env.get(__MODULE__, []) |> Keyword.get(key, default)

  defp push(s) do
    view = view(s)
    for pid <- Map.keys(s.viewers), do: send(pid, {:side_chat, s.id, view})
    s
  end

  defp view(s),
    do: %{thread_id: s.id, status: s.status, error: s.error, failure: s.failure, turns: s.turns}

  defp refusal(:no_claude_profile),
    do: "Side chats run on Claude, and no Claude profile here works in this chat's domain."

  defp refusal({:refused, why}), do: why
  defp refusal(:no_thread), do: "This chat is gone, so there is nothing to ask about."
  defp refusal(_reason), do: "The side chat could not start. Close it and try again."

  # A refusal by a rule names the rule and its way out, with no Diagnose;
  # any other start that failed is a failure, which Diagnose reads.
  defp failure(_s, reason, _error)
       when reason in [:no_claude_profile, :no_thread] or
              (is_tuple(reason) and elem(reason, 0) == :refused),
       do: nil

  defp failure(s, reason, error) do
    %{
      what: "The side chat's start beside a thread",
      error: "#{error} Reason: #{reason_word(reason)}.",
      at: DateTime.utc_now(),
      records: [{"thread", s.id}],
      modules: ["Ontic.Runtime.SideChat", "Ontic.Runtime"]
    }
  end

  # The reason in a word or two, never its terms: a launch that raised can
  # carry the session's bearer in its arguments.
  defp reason_word(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_word({tag, _detail}) when is_atom(tag), do: Atom.to_string(tag)
  defp reason_word(_reason), do: "unexpected"

  if Mix.env() == :test do
    defp register_test_owner([_ | _] = callers, id) do
      for owner <- callers, is_pid(owner) do
        Registry.register(@registry, {:test_owner, owner, "side_chat:" <> id}, nil)
      end

      :ok
    end

    defp register_test_owner(_, _id), do: :ok
  else
    defp register_test_owner(_, _id), do: :ok
  end
end
