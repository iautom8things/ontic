defmodule OnticWeb.SessionLive do
  @moduledoc """
  /sessions/:id, the session reader (ontic.web.threads.req.session_reader):
  the session record and the newest 25 turns from the harness's own storage.
  The connected page reads more turns when the owner pages or follows a turn
  link. It shows a loading state until the first page returns.

  Each turn carries the DOM id `t-<seq>`, the number a `harness_turn`
  source stores (ontic.web.threads.req.turn_anchors); the `.TurnAnchor`
  hook scrolls a followed `#t-<seq>` into view and highlights it. A session
  the harness no longer holds reads "<Harness> no longer has this session
  in its storage." with the path its pointer named, and any other read
  error is one line; the record stays either way
  (ontic.web.threads.req.gone_from_storage).

  A session that another resumed by id shares its file with the turns that
  came after it, so its reader stops at its own last turn and links to the
  session that went on.

  The page ends with the thread's composer for every session the owner can
  continue (ontic.web.threads.req.continue_session), its draft shared with
  the agent's thread. On a live chat session a message goes to the agent's
  thread as the thread's own composer sends it. On an ended chat session
  the harness can resume, whose agent has no live chat session (running,
  or left idle in the record by Recovery), it resumes that harness session
  by id on the agent's current version through `resume/1`, with the
  message as the new session's first turn. Either way the page opens the
  thread and hands it the draft, and the thread's composer sends it as its
  own, so their bubble shows on the page they land on. Any other session
  shows one line in the composer's place saying why, with the nearest way
  on, and the header offers the same: Resume, Open thread or New chat.

  A helper's page goes on as a chat's does, in the helper's own thread: a
  message to a live helper goes there, and an ended one its harness can
  resume reopens in its own row with the message as its next turn
  (`Ontic.Runtime.start_session/2`). Its conversation ends with "Helper of
  <parent agent>. Its answer goes to that thread." and Open thread to the
  parent's thread. Started by names the parent agent, and the brief it
  sent reads as its message, in the parent's name and mark.

  A session on another of the owner's machines reads at
  /instances/:instance/sessions/:id (ontic.web.shell.req.linked_session):
  its record, what was said from the newest turns back, and a link that opens
  its thread, asked of that machine after the page connects (`Ontic.Fleet.Remote.get_session/3` in
  `start_async`). A machine out of reach shows a calm offline state with
  Retry.

  While the page is open it follows the session's status, so the record's
  status, usage and way on move as turns finish.
  Opening the page starts nothing and writes nothing. A Resume tapped
  after the agent went live or after the harness lost the session says
  which, and starts nothing.
  """
  use OnticWeb, :live_view

  require Logger

  import Ecto.Query, only: [from: 2, recursive_ctes: 2, union: 2, with_cte: 3]
  import OnticWeb.SessionComponents
  import OnticWeb.ShellComponents, only: [lamp: 1, page: 1, page_head: 1]

  alias Ontic.{Activity, Agents, Harness, Helpers, Repo, Runtime, Threads, Workers}
  alias Ontic.Agents.Version
  alias Ontic.Compat.LegacyOwner
  alias Ontic.Harness.ACP.AgyStore
  alias Ontic.Harness.Grok.Store, as: GrokStore
  alias Ontic.Harness.History.{Claude, Codex, OffsetIndex}
  alias Ontic.Runtime.Inbox
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Sessions.{Session, Turn}
  alias OnticWeb.{Entities, Markdown, TicketComponents}
  alias OnticWeb.SessionLive.Linked
  alias OnticWeb.ThreadLive.{Entries, RemoteHealth, Thread}
  alias OnticWeb.ThreadLive.Remote, as: RemoteThread

  @session_page 25
  @call_bytes 64 * 1024

  # How long a change of a linked machine waits before its running session is read again.
  @follow_ms 3_000

  @doc "The session record with `id`, or nil for an id no record has."
  @spec get(String.t()) :: Session.t() | nil
  def get(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> Repo.get(Session, uuid)
      :error -> nil
    end
  end

  @doc """
  Resume: starts the session's agent again through `Runtime.start_session/2`,
  resuming this session's harness session by id in a new session row on the
  agent's current version. It starts nothing and answers `{:error, :live}`
  when the agent has a live chat session (a running process, or a row
  Recovery left live), `{:error, :gone}` when the harness can no longer
  resume this session because its storage no longer holds it, and
  `{:error, :not_resumable}` for any session `resumable?/1` never offers.
  """
  @spec resume(Session.t()) ::
          {:ok, String.t()} | {:error, :live | :gone | :not_resumable | term()}
  def resume(%Session{} = session) do
    with :ok <- resume_check(session),
         do: Runtime.start_session(session.agent_id, resume: session)
  end

  @doc """
  Whether the reader offers Resume: an ended chat session with a harness
  session id that the harness module's `resumable?/1` says it can resume,
  and no live chat session for its agent: none running, and no chat row
  still live in the record, as Recovery leaves an idle session after a
  restart.
  """
  @spec resumable?(Session.t()) :: boolean()
  def resumable?(%Session{} = session), do: resume_check(session) == :ok

  defp resume_check(%Session{end_reason: :restarted}), do: {:error, :not_resumable}

  # A helper resumes in its own row, so only its own key can be live.
  defp resume_check(%Session{status: :ended, kind: :helper, harness_session_id: hsid} = s)
       when is_binary(hsid) do
    module = Harness.module(s.harness)

    cond do
      not Code.ensure_loaded?(module) -> {:error, :not_resumable}
      Runtime.lookup({:session, s.id}) -> {:error, :live}
      not module.resumable?(s.pointer) -> {:error, :gone}
      true -> :ok
    end
  end

  defp resume_check(
         %Session{status: :ended, kind: :chat, agent_id: agent_id, harness_session_id: hsid} = s
       )
       when is_binary(agent_id) and is_binary(hsid) do
    module = Harness.module(s.harness)

    cond do
      not Code.ensure_loaded?(module) -> {:error, :not_resumable}
      Runtime.live?(chat_key(s)) -> {:error, :live}
      not module.resumable?(s.pointer) -> {:error, :gone}
      true -> :ok
    end
  end

  defp resume_check(_session), do: {:error, :not_resumable}

  # The live key of the chat a session belongs to: its project thread's, or
  # its agent's canonical chat.
  defp chat_key(%Session{thread_id: id}) when is_binary(id), do: {:thread, id}
  defp chat_key(%Session{agent_id: agent_id}), do: {:chat, agent_id}

  @impl Phoenix.LiveView
  def mount(
        %{"instance" => instance, "id" => id},
        _session,
        %{assigns: %{live_action: :remote}} = socket
      ) do
    {:ok,
     socket
     |> assign(
       instance: instance,
       remote_id: id,
       remote_pending?: false,
       continuing?: false,
       mcp_refreshing: false,
       composer_error: nil,
       resume_error: nil
     )
     |> open_remote()}
  end

  def mount(%{"id" => id}, _session, socket) do
    socket =
      socket
      |> assign(
        now: DateTime.utc_now(),
        resume_error: nil,
        resume_failure: nil,
        composer_error: nil,
        composer_failure: nil,
        detail: nil,
        facts: %{},
        links: Entities.none(),
        window: nil,
        switch: nil,
        history_pending?: false,
        path: "/sessions/" <> id,
        mcp: nil,
        catalog: nil,
        mcp_live: false,
        mcp_refreshing: false,
        mcp_asked_at: nil
      )
      |> stream_configure(:turns, dom_id: &"t-#{&1.seq}")
      |> stream(:turns, [])

    case get(id) do
      nil ->
        {:ok, assign(socket, session: nil)}

      session ->
        if connected?(socket) do
          Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(session.id))
          Phoenix.PubSub.subscribe(Ontic.PubSub, "bw:tickets")
        end

        {:ok, socket |> load(session) |> live_reports() |> read()}
    end
  end

  # The record's data: the agent, its icon, the definition version, what
  # followed the session, who started each turn, the session this one
  # resumed and how many of the file's turns belong to it.
  defp load(socket, session) do
    {by, record} = session |> record(connected?(socket)) |> Map.pop!(:by)
    socket |> assign(record) |> put_private(:turn_starters, by)
  end

  defp record(%Session{id: id} = session, connected) do
    {agent, worker, by, parent, asker, next, version, switch} =
      Repo.read_many([
        fn -> session.agent_id && Agents.get(session.agent_id) end,
        fn -> worker(session) end,
        fn ->
          if connected,
            do:
              Map.new(Repo.all(from t in Turn, where: t.session_id == ^id, select: {t.seq, t.by})),
            else: %{}
        end,
        fn -> if connected, do: resumed_from(session) end,
        fn -> helper_parent(session) end,
        fn ->
          Repo.all(
            from s in Session,
              where:
                (s.parent_session_id == ^id and s.kind == ^session.kind) or
                  s.handoff_from_id == ^id,
              order_by: [asc: s.inserted_at]
          )
          |> Enum.find(&(Session.resumed?(session, &1) or &1.handoff_from_id == id))
        end,
        fn ->
          Repo.one(from v in Version, where: v.id == ^session.agent_version_id, select: v.n)
        end,
        fn -> if connected, do: switch_into(session) end
      ])

    %{
      by: by,
      session: session,
      agent: agent,
      mark: mark(session, agent, worker),
      title: worker && worker.title,
      version: version,
      next: next,
      parent: parent,
      earlier: earlier_turns(parent),
      started_by: started_by(session, by, asker),
      asker: asker,
      way_on: way_on(session, agent, :checking),
      switch: switch
    }
  end

  @doc """
  A page of `session` for another of the owner's machines
  (`OnticWeb.Peer.SessionController`), read as this page reads it: `:latest`, `:first`,
  `{:earlier, seq}`, `{:jump, seq}` or `{:more, seq}`. `who` names who ran it, their mark, the
  path of its thread, the session before and after it, who a helper answers, its agent and version
  and who started it, with whether that was an agent of another machine.
  """
  @spec page(
          Session.t(),
          :latest | :first | {:earlier | :jump | :more, non_neg_integer()},
          atom()
        ) ::
          {:ok, map()} | {:error, term(), map()}
  def page(%Session{} = session, request, focus) do
    record = record(session, true)

    who = %{
      name: who(session, record.agent, record.title),
      mark: record.mark,
      path: thread_path(session, record.agent),
      earlier: record.parent,
      later: record.next,
      asker: record.asker,
      agent: record.agent,
      version: record.version,
      started_by: record.started_by,
      from_afar?: session.kind != :helper and record.by[1] == :peer,
      way: way_on(session, record.agent)
    }

    case read_page(session, Map.put(record, :domain_focus, focus), request) do
      {:ok, page} -> {:ok, Map.put(page, :who, who)}
      {:error, reason} -> {:error, reason, who}
    end
  end

  @doc """
  Goes on with `session` for another of the owner's machines as this page does: a live one or
  one left idle is started as its thread starts it, an ended one is resumed. Answers the path of
  the thread that takes the message.
  """
  @spec go_on(Session.t()) :: {:ok, String.t()} | {:error, String.t()}
  def go_on(%Session{} = session) do
    agent = session.agent_id && Agents.get(session.agent_id)

    result =
      case way_on(session, agent) do
        %{send: :live, go: {:thread, path}} ->
          with {:ok, _id} <- live_start(session, agent), do: {:ok, path}

        %{send: :resume} ->
          with {:ok, id} <- resume(session) do
            announce(session, agent, {:session, id})
            {:ok, thread_path(session, agent)}
          end

        %{line: line} ->
          {:error, {:refused, line}}
      end

    with {:error, reason} <- result, do: {:error, not_started(session, reason)}
  end

  defp not_started(_session, {:refused, text}) when is_binary(text), do: text

  defp not_started(_session, :live),
    do: "This agent has a live session now. Open its thread to go on."

  defp not_started(session, :gone),
    do:
      "#{harness_text(session.harness)} no longer has this session, so it can't resume. " <>
        "Message the agent in its thread to start a fresh one."

  defp not_started(_session, :not_resumable),
    do: "Ontic cannot resume this session. Open the agent's thread to start a fresh one."

  defp not_started(_session, reason) do
    Logger.warning("resume refused: #{OnticWeb.ThreadLive.Thread.reason_word(reason)}")
    "The session did not start."
  end

  defp read_page(%Session{pointer: pointer}, _record, _request) when pointer in [nil, %{}],
    do: {:error, :no_pointer}

  defp read_page(_session, record, request), do: history_page(record, request)

  # The divider over the session's first turn when it took over from the
  # thread's previous session on another harness, model or effort
  # (ontic.web.threads.req.switch_dividers).
  defp switch_into(session) do
    case Threads.switches(session, [session.id], true) do
      [%{id: id} = run] when id == session.id -> Entries.switch(run, id)
      _same -> nil
    end
  end

  defp check_resume(%{assigns: %{session: session, agent: agent}} = socket) do
    if connected?(socket) and needs_resume_check?(session, agent) do
      start_async(socket, :resume_check, fn -> way_on(session, agent) end)
    else
      socket
    end
  end

  defp needs_resume_check?(%Session{kind: :chat, status: :ended}, %{kind: :chat}), do: true
  defp needs_resume_check?(%Session{kind: :helper}, _agent), do: true
  defp needs_resume_check?(_session, _agent), do: false

  defp way_on(session, agent), do: way_on(session, agent, resume_state(session))

  defp resume_state(%Session{kind: :helper, status: status} = session) when status != :ended do
    if Runtime.lookup({:session, session.id}) || Thread.resumable?(session),
      do: :ok,
      else: {:error, :gone}
  end

  defp resume_state(session), do: resume_check(session)

  # How the page goes on from the session (req.continue_session): the
  # composer, sending to the live session (:live) or resuming this one
  # (:resume), or one line saying why not, with the nearest way on.
  defp way_on(%Session{kind: :chat, status: status} = session, %{kind: :chat} = agent, _check)
       when status != :ended,
       do: %{send: :live, line: nil, go: {:thread, thread_path(session, agent)}}

  defp way_on(%Session{kind: :chat} = session, %{kind: :chat} = agent, check) do
    path = thread_path(session, agent)

    case check do
      :checking ->
        line(nil, nil)

      :ok ->
        %{send: :resume, line: nil, go: nil}

      {:error, :live} ->
        line("#{agent.name} has a live session now.", {:thread, path})

      {:error, _cannot} ->
        line("#{harness_text(session.harness)} can't resume this session.", {:new_chat, path})
    end
  end

  # The thread picks an ended worker up again (`Thread.wake/1`).
  defp way_on(%Session{kind: :worker} = session, agent, _check) do
    go = if path = thread_path(session, agent), do: {:thread, path}
    line("This worker takes messages in its thread.", go)
  end

  # A helper takes messages in its own thread: live, or picked up again in
  # its row while its harness can resume it.
  defp way_on(%Session{kind: :helper} = session, _agent, check) do
    go = {:thread, Ontic.Helpers.thread_path(session.id)}

    case check do
      :checking -> line(nil, go)
      :ok -> %{send: if(Session.ended?(session), do: :resume, else: :live), line: nil, go: go}
      {:error, :live} -> line("This helper is running again.", go)
      {:error, _cannot} -> cannot_resume(session)
    end
  end

  defp way_on(%Session{kind: :extractor}, agent, _check),
    do: line("A backfill ran this session, so it takes no messages.", chat(agent))

  defp way_on(%Session{kind: :eval}, agent, _check),
    do: line("An eval ran this session, so it takes no messages.", chat(agent))

  defp way_on(_session, _agent, _check), do: line("This agent no longer exists.", nil)

  defp line(text, go), do: %{send: nil, line: text, go: go}

  defp cannot_resume(session) do
    line(
      "#{harness_text(session.harness)} can't resume this helper.",
      with(%{path: path} <- helper_parent(session), do: {:thread, path})
    )
  end

  # The agent a helper answered: its name, its thread and its mark.
  defp helper_parent(%Session{kind: :helper, parent_session_id: id}) when is_binary(id) do
    with %Session{} = parent <- Repo.get(Session, id),
         %{} = agent <- parent.agent_id && Agents.get(parent.agent_id),
         path when is_binary(path) <- thread_path(parent, agent) do
      %{name: agent.name, path: path, mark: mark(parent, agent, nil)}
    else
      _ -> nil
    end
  end

  defp helper_parent(_session), do: nil

  # A chat agent's thread: Open thread while it has a live session, else
  # New chat.
  defp chat(%{kind: :chat} = agent) do
    path = thread_path(%Session{kind: :chat}, agent)
    if Runtime.live?({:chat, agent.id}), do: {:thread, path}, else: {:new_chat, path}
  end

  defp chat(_agent), do: nil

  # A worker session goes by its worker's title and draws its stored pick,
  # as its thread does, or the template tile for a row stored before picks
  # or gone; a chat session draws its agent's, or the unknown tile.
  defp worker(%Session{kind: :worker, ticket_ref: ref}) when is_binary(ref), do: Workers.get(ref)
  defp worker(_session), do: nil

  defp mark(%Session{kind: :worker} = session, _agent, worker),
    do: Agents.Icon.mark_for(worker || session)

  defp mark(session, agent, _worker),
    do: Agents.Icon.mark_for((agent && Agents.Icon.picks([agent])[agent.id]) || agent || session)

  @doc false
  def sender_mark(id) do
    case Thread.session(id) do
      %Session{kind: :helper, parent_session_id: parent_id} when is_binary(parent_id) ->
        sender_mark(parent_id)

      %Session{} = session ->
        mark(session, session.agent_id && Agents.get(session.agent_id), worker(session))

      nil ->
        :unknown
    end
  end

  # The turns of the sessions this one resumed by id, which the harness
  # file holds before this session's own: each one resumed its parent, so
  # the file carries the whole chain.
  defp earlier_turns(nil), do: 0

  defp earlier_turns(parent) do
    first =
      from s in Session,
        where: s.id == ^parent.id,
        select: %{id: s.id, parent_id: s.parent_session_id}

    ancestors =
      from a in "resumed_sessions",
        join: s in Session,
        on: s.id == a.parent_id,
        where:
          fragment("? IS NOT DISTINCT FROM ?", s.agent_id, type(^parent.agent_id, :binary_id)) and
            s.kind == ^parent.kind and
            fragment("? IS NOT DISTINCT FROM ?", s.ticket_ref, type(^parent.ticket_ref, :string)),
        select: %{id: s.id, parent_id: s.parent_session_id}

    from(t in Turn, join: a in "resumed_sessions", on: a.id == t.session_id, select: count(t.id))
    |> recursive_ctes(true)
    |> with_cte("resumed_sessions", as: ^union(first, ^ancestors))
    |> Repo.one()
  end

  # The session this one resumed by id, or nil: a worker's parent can be
  # the session that started it.
  # An agent on another machine has no session here: its turn keeps its
  # machine and name.
  defp remote_starter(session) do
    case Repo.one(
           from t in Turn,
             where: t.session_id == ^session.id and t.seq == 1,
             select: {t.sender_name, t.sender_instance}
         ) do
      {name, instance} when is_binary(instance) -> "#{name || "Unknown agent"} on #{instance}"
      _local -> nil
    end
  end

  defp resumed_from(%Session{parent_session_id: nil}), do: nil

  defp resumed_from(%Session{parent_session_id: parent_id} = session) do
    case Repo.get(Session, parent_id) do
      %Session{} = parent -> if Session.resumed?(parent, session), do: parent
      nil -> nil
    end
  end

  # A helper's first turn is its parent's brief.
  defp started_by(%Session{kind: :helper}, _by, %{name: name}), do: name

  defp started_by(session, by, _asker) do
    case Map.get(by, 1) do
      :owner -> "You"
      :system -> "Ontic"
      :peer -> remote_starter(session) || "Unknown agent"
      :agent -> "An agent"
      nil -> if session.kind == :chat, do: "You", else: "Ontic"
    end
  end

  defp read(%{assigns: %{session: %Session{pointer: pointer}}} = socket)
       when pointer in [nil, %{}],
       do: socket |> assign(reading: :no_pointer) |> check_resume()

  defp read(socket) do
    socket = assign(socket, reading: :loading)
    if connected?(socket), do: load_window(socket, :latest, initial_resume(socket)), else: socket
  end

  defp initial_resume(%{assigns: %{session: session, agent: agent}}) do
    if needs_resume_check?(session, agent), do: make_ref()
  end

  defp load_window(socket, request, resume_ref \\ nil) do
    context =
      socket.assigns
      |> Map.take([
        :session,
        :next,
        :asker,
        :earlier,
        :agent,
        :started_by,
        :domain_focus
      ])
      |> Map.put(:by, socket.private.turn_starters)

    socket
    |> assign(history_pending?: true)
    |> put_private(:initial_resume, resume_ref)
    |> start_async(:history, fn ->
      way = if resume_ref, do: way_on(context.session, context.agent)
      {resume_ref, way, history_page(context, request)}
    end)
  end

  defp history_source(%{session: %{harness: harness, pointer: pointer} = session} = context) do
    case Harness.module(harness) do
      Ontic.Harness.Claude ->
        indexed_source(Claude, context)

      Ontic.Harness.Codex ->
        indexed_source(Codex, context)

      Ontic.Harness.Grok ->
        indexed_source(GrokStore, context)

      Ontic.Harness.Antigravity ->
        indexed_source(AgyStore, context)

      module ->
        with true <- Code.ensure_loaded?(module) and function_exported?(module, :history, 1),
             {:ok, messages} <- module.history(pointer) do
          turns = turns(messages, context.earlier)

          last =
            case List.last(turns) do
              nil -> -1
              turn -> turn.seq
            end

          {:ok,
           %{
             turns: turns,
             session: session,
             earlier: context.earlier,
             first: if(context.earlier > 0 or not match?([%{seq: 0} | _], turns), do: 1, else: 0),
             last: own_count(context, last)
           }}
        else
          false -> {:error, :no_reader}
          error -> error
        end
    end
  end

  defp indexed_source(reader, %{session: session, earlier: earlier} = context) do
    with {:ok, path} <- reader.locate(session.pointer),
         {:ok, stop, offsets} <- OffsetIndex.prompts(session.harness, path) do
      last = max(0, tuple_size(offsets) - earlier)

      {:ok,
       %{
         reader: reader,
         pointer: session.pointer,
         path: path,
         stop: stop,
         offsets: offsets,
         earlier: earlier,
         first: if(earlier == 0 and last == 0, do: 0, else: 1),
         last: own_count(context, last)
       }}
    end
  end

  defp own_count(%{session: session, next: %Session{} = next, by: by}, last)
       when map_size(by) > 0 do
    if Session.resumed?(session, next), do: min(last, map_size(by)), else: last
  end

  defp own_count(_context, last), do: last

  defp read_turns(_source, first, last) when first > last, do: {:ok, []}

  defp read_turns(%{reader: _} = source, first, last), do: indexed_window(source, first, last, [])

  defp read_turns(%{turns: turns}, first, last) do
    {:ok, Enum.filter(turns, &(&1.seq in first..last))}
  end

  defp read_turns(
         %{session: %{harness: harness, pointer: pointer}, earlier: earlier},
         first,
         last
       ) do
    with {:ok, messages} <- Harness.module(harness).history(pointer) do
      read_turns(%{turns: turns(messages, earlier)}, first, last)
    end
  end

  defp indexed_window(_source, first, last, acc) when first > last, do: {:ok, acc}

  # The harness readers return at most 40 prompts and may stop early for large
  # turns. Start at the indexed end of the requested page, then fill any gap.
  defp indexed_window(source, first, last, acc) do
    with {:ok, page} <-
           source.reader.window(source.pointer, stop_at(source, last), ~U[0000-01-01 00:00:00Z]) do
      offset = last - page.prompts

      page_turns =
        for %{seq: seq} = turn <- turns(page.messages),
            position = seq + offset,
            (position >= first or (position == 0 and first == 1 and source.earlier == 0)) and
              position <= last,
            do: %{turn | seq: position}

      if page.cursor && page.prompts > 0,
        do: indexed_window(source, first, offset, page_turns ++ acc),
        else: {:ok, page_turns ++ acc}
    end
  end

  defp stop_at(source, last) do
    after_last = source.earlier + last

    if after_last < tuple_size(source.offsets),
      do: position(source, after_last),
      else: source.stop
  end

  defp position(source, index) do
    case elem(source.offsets, index) do
      {offset, _bytes} -> offset
      offset -> offset
    end
  end

  defp history_page(context, request) do
    :telemetry.execute([:ontic, :session_reader, :history], %{count: 1}, %{
      session_id: context.session.id
    })

    with {:ok, source} <- history_source(context) do
      {first, last, mode} = window(source, request)

      with {:ok, turns} <- read_turns(source, first, last),
           {:ok, starter} <- starter_turn(source, turns, request) do
        %{by: by, session: session, asker: asker} = context

        domain =
          OnticWeb.WidgetController.domain(
            context.agent && context.agent.slug,
            session.project_id,
            session.domain
          )

        widget_context = %{scope: :session_parts, owner: session.id, domain: domain}
        deliveries = Inbox.deliveries([session.id])
        holds = Thread.holds(session.id)
        fallback = if session.kind == :chat, do: :owner, else: :system

        turns =
          for turn <- turns do
            entries =
              turn.replies
              |> Entries.stored(holds)
              |> Enum.map(fn
                %{type: :run} = run ->
                  Entries.attach_holds(run, holds)

                %{type: :part, input: %{"kind" => "html"}} = entry ->
                  Map.merge(entry, %{
                    widget_context: widget_context,
                    validation: OnticWeb.PartComponents.validate(entry)
                  })

                entry ->
                  prepare_entry(entry)
              end)

            delivery = prompt_delivery(turn.prompt, deliveries)
            prompt = prompt_images(turn.prompt, delivery)
            {from, body, command?} = turn_prompt(turn.prompt, delivery, turn.seq == 1 && asker)
            {prompt, context} = prepare_prompt(prompt)

            %{
              seq: turn.seq,
              prompt: prompt,
              reply_at: Enum.find_value(turn.replies, & &1.at),
              replied?: turn.replies != [],
              entries: entries,
              by: by[turn.seq] || fallback,
              from: from,
              body: if(context == :lazy, do: :binary.copy(body), else: body),
              context: context,
              command?: command?
            }
          end

        links = links(turns)
        linked_turns = linked_turns(turns, links)

        facts = linked_facts(linked_turns, context)

        started_by =
          case starter && turn_sender(starter, deliveries, asker) do
            {%{name: name}, _, _} -> name
            _ -> context.started_by
          end

        {:ok,
         %{
           turns: turns,
           linked_turns: linked_turns,
           first: first,
           last: last,
           source: Map.delete(source, :turns),
           mode: mode,
           focus: context.domain_focus,
           facts: facts,
           links: links,
           started_by: started_by
         }}
      end
    end
  end

  @doc false
  def window(%{first: first, last: last}, :latest),
    do: {max(first, last - @session_page + 1), last, :reset}

  def window(%{first: min, last: max}, :first),
    do: {min, min(max, min + @session_page - 1), :reset}

  def window(%{first: min, last: max}, {:jump, seq}) do
    first = max(min, min(seq - div(@session_page, 2), max - @session_page + 1))
    {first, min(max, first + @session_page - 1), :reset}
  end

  def window(%{first: min}, {:earlier, before}),
    do: {max(min, before - @session_page), before - 1, :prepend}

  def window(%{last: max}, {:more, after_seq}),
    do: {after_seq + 1, min(max, after_seq + @session_page), :append}

  defp starter_turn(source, turns, :latest) do
    case Enum.find(turns, &(&1.seq == 1)) do
      nil when source.last >= 1 ->
        read_starter(source)

      starter ->
        {:ok, starter}
    end
  end

  defp starter_turn(_source, _turns, _request), do: {:ok, nil}

  defp read_starter(source) do
    with {:ok, prompt} <- read_prompt(source, 1) do
      {:ok, %{seq: 1, prompt: prompt}}
    end
  end

  # Context and the record's starter need only the prompt. Claude and Codex
  # store it on one line. Grok can split it across several chunks in one turn.
  defp read_prompt(%{reader: reader} = source, seq) when reader in [Claude, Codex, GrokStore] do
    {offset, bytes} = elem(source.offsets, source.earlier + seq - 1)
    bytes = if reader == GrokStore, do: stop_at(source, seq) - offset, else: bytes

    with {:ok, input} <- OffsetIndex.pread(source.path, offset, bytes),
         %{} = prompt <- decode_prompt(reader, source, input, offset) do
      {:ok, prompt}
    else
      {:error, _reason} = error -> error
      _ -> {:error, :changed}
    end
  end

  defp read_prompt(source, seq) do
    case read_turns(source, seq, seq) do
      {:ok, [%{prompt: prompt} | _]} -> {:ok, prompt}
      {:ok, []} -> {:ok, nil}
      error -> error
    end
  end

  defp decode_prompt(Claude, _source, line, _offset) do
    with %{"message" => %{"content" => content}} = record <- Claude.decode(line) do
      %{message_id: record["uuid"], text: prompt_text(content), at: record["timestamp"]}
    end
  end

  defp decode_prompt(Codex, _source, line, _offset) do
    with {:ok, %{"payload" => %{"item" => item}} = record} <- Jason.decode(line) do
      %{message_id: item["id"], text: prompt_text(item["content"]), at: record["timestamp"]}
    end
  end

  defp decode_prompt(GrokStore, source, input, offset) do
    chunks =
      for line <- :binary.split(input, "\n", [:global]),
          :binary.match(line, ~s("user_message_chunk")) != :nomatch,
          {:ok,
           %{
             "params" =>
               %{"update" => %{"sessionUpdate" => "user_message_chunk"} = update} = params
           } = record} <-
            [Jason.decode(line)],
          do: {record, params, update}

    with [{record, params, _update} | _] <- chunks do
      at =
        case get_in(params, ["_meta", "agentTimestampMs"]) do
          ms when is_integer(ms) ->
            ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

          _ ->
            grok_timestamp(record["timestamp"])
        end

      %{
        message_id: GrokStore.message_id(params["_meta"]) || "#{source.pointer["id"]}:#{offset}",
        text:
          Enum.map_join(chunks, fn {_, _, update} -> get_in(update, ["content", "text"]) || "" end),
        at: at
      }
    end
  end

  defp grok_timestamp(seconds) when is_integer(seconds),
    do: seconds |> DateTime.from_unix!() |> DateTime.to_iso8601()

  defp grok_timestamp(_seconds), do: nil

  defp prompt_text(content) when is_binary(content), do: content

  defp prompt_text(content) do
    Enum.map_join(
      for(%{"text" => text} <- List.wrap(content), is_binary(text), do: text),
      "\n",
      & &1
    )
  end

  defp turn_sender(turn, deliveries, asker) do
    turn_prompt(turn.prompt, prompt_delivery(turn.prompt, deliveries), turn.seq == 1 && asker)
  end

  defp prompt_delivery(nil, _deliveries), do: nil
  defp prompt_delivery(prompt, deliveries), do: Entries.prompt_delivery(deliveries, prompt)

  defp prepare_entry(%{type: :part, input: %{"kind" => "chart"}} = entry) do
    Map.put(entry, :validation, OnticWeb.PartComponents.validate(entry))
  end

  defp prepare_entry(%{type: :part} = entry) do
    html = OnticWeb.PartComponents.part(%{__changed__: nil, entry: entry, reader: true})
    %{type: :prepared, html: Phoenix.HTML.Safe.to_iodata(html)}
  end

  defp prepare_entry(%{type: :files} = entry) do
    html = OnticWeb.ThreadComponents.shown_files(%{__changed__: nil, entry: entry})
    %{type: :prepared, html: Phoenix.HTML.Safe.to_iodata(html)}
  end

  defp prepare_entry(entry), do: entry

  defp prepare_prompt(nil), do: {nil, nil}

  defp prepare_prompt(prompt) do
    context =
      case prompt_context(prompt.text) do
        text when is_binary(text) and byte_size(text) > 2048 -> :lazy
        text -> text
      end

    {Map.drop(prompt, [:text]), context}
  end

  @impl Phoenix.LiveView
  def handle_async({:remote_session, way}, {:ok, {:ok, %{} = page}}, socket) do
    {:noreply,
     socket |> assign(remote_pending?: false) |> put_remote(way, page) |> waiting_jump()}
  end

  # That machine no longer shows it here, so nothing of it stays.
  def handle_async({:remote_session, _way}, {:ok, {:error, :closed}}, socket) do
    {:noreply,
     socket
     |> put_private(:jump, nil)
     |> assign(
       remote: {:error, :closed},
       turns: [],
       before: nil,
       next: nil,
       remote_pending?: false
     )}
  end

  def handle_async({:remote_session, way}, result, socket) do
    reason = with {:ok, {:error, reason}} <- result, do: reason
    socket = assign(socket, remote_pending?: false)

    {:noreply,
     cond do
       way == :open ->
         assign(socket, remote: {:error, reason})

       # What the page shows stays, and the next change there asks again.
       way == :follow ->
         waiting_jump(socket)

       true ->
         put_flash(socket, :error, "#{socket.assigns.instance} did not answer. Try again.")
     end}
  end

  # The harness there answers in its own time, so the page reads the report a little later.
  def handle_async(:remote_servers, {:ok, {:ok, _asked}}, socket) do
    Process.send_after(self(), :read_servers, 3_000)
    {:noreply, socket}
  end

  def handle_async(:remote_servers, _failed, socket) do
    {:noreply,
     socket
     |> assign(mcp_refreshing: false)
     |> put_flash(:error, "#{socket.assigns.instance} did not answer. Try again.")}
  end

  # The thread there takes the message once its page is open, as one of this machine does.
  def handle_async({:continue, mid}, {:ok, {:ok, %{"thread" => "" <> slug}}}, socket) do
    path = Linked.thread_path(socket.assigns.instance, slug)
    socket = assign(socket, continuing?: false)

    {:noreply, if(mid, do: hand_off(socket, mid, path), else: push_navigate(socket, to: path))}
  end

  def handle_async({:continue, mid}, result, socket) do
    words =
      case result do
        {:ok, {:error, reason}} -> RemoteThread.act_words(reason, socket.assigns.instance)
        _none -> "The session did not start."
      end

    field = if mid, do: :composer_error, else: :resume_error
    {:noreply, socket |> assign([{field, words}, continuing?: false]) |> read_newest()}
  end

  def handle_async(:history, {:ok, {ref, way, result}}, socket) do
    socket =
      if ref && socket.private.initial_resume == ref,
        do: socket |> put_private(:initial_resume, nil) |> assign(way_on: way),
        else: socket

    finish_history(result, socket)
  end

  def handle_async(:history, {:exit, reason}, socket) do
    socket =
      if socket.private.initial_resume,
        do: socket |> put_private(:initial_resume, nil) |> check_resume(),
        else: socket

    failed_read(socket, reason)
  end

  def handle_async(:resume_check, {:ok, way}, socket), do: {:noreply, assign(socket, way_on: way)}

  def handle_async(:resume_check, {:exit, _reason}, socket) do
    %{session: session, agent: agent} = socket.assigns
    {:noreply, assign(socket, way_on: way_on(session, agent, {:error, :gone}))}
  end

  def handle_async({:context, seq}, {:ok, {:ok, %{text: text}}}, socket) do
    {:noreply, push_event(socket, "session-context-#{seq}", %{text: prompt_context(text)})}
  end

  def handle_async({:context, seq}, _result, socket) do
    {:noreply, push_event(socket, "session-context-#{seq}", %{text: nil})}
  end

  def handle_async({:call, id}, result, %{assigns: %{detail: %{id: id} = detail}} = socket) do
    case result do
      {:ok, %{} = raw} -> {:noreply, assign(socket, detail: filled(detail, raw))}
      _gone -> {:noreply, assign(socket, detail: %{detail | state: :gone})}
    end
  end

  def handle_async({:call, _id}, _result, socket), do: {:noreply, socket}

  defp finish_history({:ok, page}, socket) do
    if page.mode == :reset, do: OnticWeb.WidgetController.prune(:session_parts)

    window =
      case page.mode do
        :reset -> %{first: page.first, last: page.last}
        :prepend -> %{socket.assigns.window | first: page.first}
        :append -> %{socket.assigns.window | last: page.last}
      end

    window = Map.put(window, :bounds, Map.take(page.source, [:first, :last]))

    # Focus and project membership can change during the history read.
    loaded =
      if page.facts && page.focus == socket.assigns.domain_focus,
        do: page.facts,
        else: linked_facts(page.linked_turns, socket.assigns)

    facts =
      if page.mode == :reset, do: loaded, else: Map.merge(socket.assigns.facts, loaded)

    previous = if page.mode == :reset, do: [], else: socket.private.linked_turns
    facts = Map.merge(facts, tickets(page.linked_turns, socket.assigns.domain_focus))

    links =
      if page.mode == :reset,
        do: page.links,
        else: %{page.links | known: Map.merge(socket.assigns.links.known, page.links.known)}

    socket =
      socket
      |> put_private(:history_source, page.source)
      |> put_private(:linked_turns, page.linked_turns ++ previous)
      |> assign(
        reading: :ok,
        history_pending?: false,
        window: window,
        facts: facts,
        links: links,
        started_by: page.started_by
      )

    socket =
      case page.mode do
        :reset -> stream(socket, :turns, page.turns, reset: true)
        :prepend -> stream(socket, :turns, Enum.reverse(page.turns), at: 0)
        :append -> stream(socket, :turns, page.turns)
      end

    {:noreply, socket}
  end

  defp finish_history({:error, :gone}, socket),
    do: {:noreply, assign(socket, reading: :gone, history_pending?: false)}

  defp finish_history({:error, reason}, socket), do: failed_read(socket, reason)

  # The tickets the page's replies name, each a chip linking to its
  # ticket's page (ontic.web.threads.req.ticket_chips). The turns carry
  # one map to the reply, so a ticket rides in it under {:ticket, id}.
  # Streamed turns leave the socket. Keep only those naming tickets, facts or entities so
  # focus or board changes can update them without rereading the session file.
  defp linked_turns(turns, links) do
    for turn <- turns,
        ids =
          for(
            %{type: :agent, text: text} <- turn.entries,
            id <- Markdown.ticket_keys(text),
            do: id
          ),
        refs = Enum.flat_map(turn.entries, &entry_refs/1),
        ids != [] or refs != [] or
          Enum.any?(turn.entries, fn
            %{type: :agent, text: text} when is_binary(text) -> Entities.mentions?(links, text)
            _ -> false
          end),
        do: {turn, ids, refs}
  end

  defp linked_facts(turns, context) do
    refs = for {_, _, refs} <- turns, ref <- refs, uniq: true, do: ref

    if refs == [],
      do: %{},
      else: Thread.session_facts(refs, context.session, context.agent, context.domain_focus)
  end

  defp tickets(turns, focus) do
    ids = for {_, ids, _} <- turns, id <- ids, uniq: true, do: id

    for {id, ticket} <- TicketComponents.known_tickets(ids, link: true, focus: focus),
        into: %{},
        do: {{:ticket, id}, ticket}
  end

  # The page's vocabulary, and every thread, session and page its replies
  # link or name by id (ontic.web.threads.req.entity_links).
  defp links(turns) do
    keys =
      for turn <- turns,
          %{type: :agent, text: text} <- turn.entries,
          key <- Markdown.entity_keys(text),
          uniq: true,
          do: key

    Entities.resolve(Entities.load(), keys)
  end

  defp entry_refs(%{type: :agent, text: text}), do: Entries.refs(text)
  defp entry_refs(%{type: :run} = run), do: Entries.run_refs(run)
  defp entry_refs(_entry), do: []

  defp prompt_images(prompt, %{attachments: attachments}) do
    case Inbox.Row.images(attachments) do
      [] -> prompt
      images -> Map.put(prompt, :attachments, images)
    end
  end

  defp prompt_images(prompt, nil), do: prompt

  defp turn_prompt(nil, _delivery, _asker), do: {nil, "", false}

  defp turn_prompt(prompt, delivery, asker) do
    text = Entries.prompt_text(prompt.text, delivery && delivery.via)
    remote = Inbox.remote_sender(delivery)

    case Inbox.stamped(text) do
      {sender, body} ->
        {actor, body} = stamped_prompt(remote || sender, body)
        {asker || actor, body, false}

      nil ->
        command? = Inbox.command?(text)

        sender =
          with true <- command?,
               %{message_id: id} <- delivery do
            remote || Inbox.command_sender(id)
          end

        {asker || prompt_actor(sender), text, command? && !asker}
    end
  end

  # One from another machine names that machine after it; its session and
  # pick are not here, so it wears the remote tile.
  defp prompt_actor(%{by: :peer, name: name, instance: instance}),
    do: %{name: name, instance: instance, mark: :remote}

  defp prompt_actor(%{by: :peer, name: name, session_id: id}),
    do: %{name: name, session_id: id, mark: sender_mark(id)}

  defp prompt_actor(%{by: :system}), do: %{name: "Ontic", mark: :system}
  defp prompt_actor(_sender), do: nil

  # A council's one message: its line names it, and the answers read below.
  # A member's kickoff names its parent, so it falls through.
  defp stamped_prompt(%{via: "helpers.council", session_id: nil}, body) do
    case String.split(body, "\n\n", parts: 2) do
      [line, rest] -> {%{name: line, mark: :system}, rest}
      [line] -> {%{name: line, mark: :system}, ""}
    end
  end

  defp stamped_prompt(%{via: "helpers.answer", name: name, session_id: id} = sender, body) do
    body =
      body
      |> String.replace_prefix(name <> " answered:\n\n", "")
      |> String.replace_prefix(name <> " ended", "Ended")

    actor = prompt_actor(sender)
    footer = ~r/\n\nIts thread: \S*\/(?:chat|sessions)\/#{id}\s*\z/

    case Regex.split(footer, body, parts: 2) do
      [answer, ""] -> {Map.put(actor, :helper_path, Helpers.thread_path(id)), answer}
      [_body] -> {actor, body}
    end
  end

  defp stamped_prompt(sender, body), do: {prompt_actor(sender), body}

  # The page says why in words; the term goes to the log.
  defp failed_read(socket, reason) do
    Logger.warning(
      "The reader could not read session #{socket.assigns.session.id}: #{Thread.reason_word(reason)}"
    )

    {:noreply, assign(socket, reading: {:error, reason}, history_pending?: false)}
  end

  @impl Phoenix.LiveView
  def handle_params(_params, _uri, %{assigns: %{live_action: :remote}} = socket),
    do: {:noreply, socket}

  def handle_params(%{"id" => id}, uri, %{assigns: %{path: current}} = socket)
      when current != "/sessions/" <> id do
    OnticWeb.WidgetController.prune(:session_parts)
    target = URI.parse(uri)

    {:noreply,
     push_navigate(socket, to: URI.to_string(%URI{path: target.path, query: target.query}))}
  end

  def handle_params(params, _uri, socket), do: {:noreply, open_call(socket, params["call"])}

  # ?call=<id> opens one call's detail in a slide-over: the live session's
  # call cache first, else the harness's storage.
  defp open_call(socket, nil), do: assign(socket, detail: nil)
  defp open_call(%{assigns: %{detail: %{id: id}}} = socket, id), do: socket
  defp open_call(%{assigns: %{session: nil}} = socket, _id), do: socket

  defp open_call(socket, id) do
    session = socket.assigns.session
    detail = %{id: id, state: :loading, words: nil, raw: nil, reader: nil}

    case session.status != :ended && Ontic.Runtime.Session.call_detail(session.id, id) do
      %{} = raw ->
        assign(socket, detail: filled(detail, raw))

      _ ->
        socket = assign(socket, detail: detail)

        if connected?(socket),
          do: start_async(socket, {:call, id}, fn -> stored_call(session, id) end),
          else: socket
    end
  end

  defp filled(detail, raw) do
    raw = cap_raw(raw)
    state = if raw.status in [:running, :waiting], do: :running, else: :done
    %{detail | state: state, raw: raw, words: Entries.raw_words(raw)}
  end

  defp stored_call(session, id) do
    case Thread.stored_call(session, id) do
      nil -> nil
      tool -> Entries.stored_raw(tool)
    end
  end

  defp cap_raw(%{output: output, status: status} = raw)
       when is_binary(output) and byte_size(output) > @call_bytes and status != :failed do
    if json_output?(output) do
      raw
    else
      words = Activity.call(raw.name, raw.input)
      excerpt = output |> output_excerpt(words[:shell?]) |> :binary.copy()
      %{raw | output: excerpt, truncated?: true}
    end
  end

  defp cap_raw(raw), do: raw

  defp json_output?(output) do
    String.starts_with?(String.trim_leading(output), ["{", "["]) and
      match?({:ok, json} when is_map(json) or is_list(json), Jason.decode(output))
  end

  defp output_excerpt(output, true) do
    start = utf8_start(output, byte_size(output) - @call_bytes)
    binary_part(output, start, byte_size(output) - start)
  end

  defp output_excerpt(output, _shell?) do
    output |> binary_part(0, @call_bytes) |> :unicode.characters_to_binary() |> utf8_prefix()
  end

  defp utf8_start(output, offset) when offset < byte_size(output) do
    if :binary.at(output, offset) in 128..191, do: utf8_start(output, offset + 1), else: offset
  end

  defp utf8_start(_output, offset), do: offset

  defp utf8_prefix({:incomplete, text, _}), do: text
  defp utf8_prefix({:error, text, _}), do: text
  defp utf8_prefix(text), do: text

  @impl Phoenix.LiveView
  def handle_event("remote-retry", _params, %{assigns: %{live_action: :remote}} = socket),
    do: {:noreply, open_remote(socket)}

  def handle_event("remote-more", _params, %{assigns: %{next: next}} = socket)
      when is_integer(next),
      do: {:noreply, read_remote(socket, :more, after: next)}

  def handle_event("remote-earlier", _params, %{assigns: %{before: before}} = socket)
      when is_integer(before),
      do: {:noreply, read_remote(socket, :earlier, before: before)}

  def handle_event(event, _params, socket) when event in ["remote-more", "remote-earlier"],
    do: {:noreply, socket}

  # A link to a turn that the page does not hold. An older Ontic there knows no turn to open at.
  def handle_event("jump", %{"seq" => seq}, %{assigns: %{live_action: :remote}} = socket),
    do: {:noreply, socket |> put_private(:jump, seq) |> waiting_jump()}

  def handle_event("jump", %{"seq" => seq}, %{assigns: %{window: window}} = socket) do
    with %{bounds: %{first: first, last: last}} <- window,
         {:ok, seq} <- parse_seq(seq),
         true <- seq in first..last and seq not in window.first..window.last do
      {:noreply, load_window(socket, {:jump, seq})}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("earlier", _, %{assigns: %{window: window, history_pending?: false}} = socket)
      when window.first > window.bounds.first,
      do: {:noreply, load_window(socket, {:earlier, window.first})}

  def handle_event("more", _, %{assigns: %{window: window, history_pending?: false}} = socket)
      when window.last < window.bounds.last,
      do: {:noreply, load_window(socket, {:more, window.last})}

  def handle_event(event, _, socket) when event in ["earlier", "more"], do: {:noreply, socket}

  def handle_event("context", %{"seq" => seq}, %{assigns: %{window: window}} = socket) do
    with %{first: first, last: last} <- window,
         %{history_source: source} <- socket.private,
         {:ok, seq} <- parse_seq(seq),
         true <- seq in first..last do
      {:noreply, start_async(socket, {:context, seq}, fn -> read_prompt(source, seq) end)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("refresh_mcp", _params, %{assigns: %{live_action: :remote}} = socket) do
    %{instance: instance, remote_id: id} = socket.assigns

    if socket.assigns.mcp_refreshing,
      do: {:noreply, socket},
      else:
        {:noreply,
         socket
         |> assign(mcp_refreshing: true)
         |> start_async(:remote_servers, fn ->
           Ontic.Fleet.Remote.refresh_servers(instance, id)
         end)}
  end

  # Refresh asks the live session for a fresh MCP report, at most once in
  # 10 seconds from this page, as the session itself allows.
  def handle_event("refresh_mcp", _params, %{assigns: %{session: session}} = socket) do
    now = System.monotonic_time(:millisecond)
    at = socket.assigns.mcp_asked_at

    if session.status == :ended or (at && now - at < 10_000) do
      {:noreply, socket}
    else
      Ontic.Runtime.Session.refresh_mcp(session.id)
      Process.send_after(self(), {:mcp_refresh_over, session.id}, 3_000)
      {:noreply, assign(socket, mcp_asked_at: now, mcp_refreshing: true)}
    end
  end

  def handle_event("resume", _params, %{assigns: %{live_action: :remote}} = socket),
    do: {:noreply, continue_there(socket, nil)}

  def handle_event("resume", _params, %{assigns: %{session: session, agent: agent}} = socket) do
    case resume(session) do
      {:ok, id} ->
        announce(session, agent, {:session, id})
        {:noreply, push_navigate(socket, to: thread_path(session, agent))}

      {:error, reason} = error when reason in [:live, :gone, :not_resumable] ->
        {:noreply,
         assign(socket,
           way_on: way_on(session, agent, error),
           resume_error: not_started(session, reason),
           resume_failure: nil
         )}

      {:error, {:refused, text}} ->
        {:noreply, assign(socket, resume_error: text, resume_failure: nil)}

      {:error, reason} ->
        Logger.warning("resume refused: #{OnticWeb.ThreadLive.Thread.reason_word(reason)}")

        {:noreply,
         assign(socket,
           resume_error: "The session did not start.",
           resume_failure: resume_failure(session, agent, reason)
         )}
    end
  end

  def handle_event("send", %{"text" => text, "message_id" => mid}, socket)
      when is_binary(text) and is_binary(mid) and mid != "" do
    cond do
      String.trim(text) == "" -> {:noreply, socket}
      socket.assigns.live_action == :remote -> {:noreply, continue_there(socket, mid)}
      true -> {:noreply, continue(socket, socket.assigns.way_on, mid)}
    end
  end

  def handle_event("send", _params, socket), do: {:noreply, socket}

  defp refresh_links(socket, refocus \\ false)

  defp refresh_links(%{private: %{linked_turns: turns}} = socket, refocus) do
    fresh = tickets(turns, socket.assigns.domain_focus)

    facts =
      if refocus,
        do: linked_facts(turns, socket.assigns),
        else: socket.assigns.facts

    changed =
      for {turn, ids, _} <- turns,
          refocus or Enum.any?(ids, fn id -> facts[{:ticket, id}] != fresh[{:ticket, id}] end),
          do: turn

    {:noreply,
     socket
     |> assign(facts: Map.merge(facts, fresh))
     |> stream(:turns, changed)}
  end

  defp refresh_links(socket, _), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def handle_info(:fleet_refreshed, %{assigns: %{live_action: :remote}} = socket),
    do: {:noreply, follow_remote(socket)}

  def handle_info(:read_servers, socket),
    do: {:noreply, socket |> assign(mcp_refreshing: false) |> read_remote(:servers, at: "latest")}

  def handle_info(:follow_remote, socket),
    do: {:noreply, socket |> put_private(:follow, nil) |> read_newest()}

  def handle_info({:domain_focus_changed, _focus}, socket), do: refresh_links(socket, true)
  def handle_info({:bw_board_state, _, _}, socket), do: refresh_links(socket)
  def handle_info({:bw_tickets_changed, _, _, _}, socket), do: refresh_links(socket)

  def handle_info({:open_thread, path}, socket), do: {:noreply, push_navigate(socket, to: path)}

  # A status change moves the record: its status, its usage once a turn
  # ends, and the way on.
  def handle_info(
        {:session, id, {:status, _status}},
        %{assigns: %{session: %{id: id} = previous, agent: agent}} = socket
      ) do
    session = Repo.get(Session, id)

    way =
      if session.kind == :helper and previous.status != :ended and session.status != :ended,
        do: socket.assigns.way_on,
        else: way_on(session, agent, :checking)

    {:noreply,
     socket
     |> put_private(:initial_resume, nil)
     |> assign(session: session, way_on: way)
     |> check_resume()}
  end

  def handle_info(
        {:session, id, {:mcp_status, status}},
        %{assigns: %{session: %{id: id}}} = socket
      ),
      do: {:noreply, assign(socket, mcp: status, mcp_live: true, mcp_refreshing: false)}

  def handle_info(
        {:session, id, {:commands, catalog}},
        %{assigns: %{session: %{id: id}}} = socket
      ),
      do: {:noreply, assign(socket, catalog: catalog, mcp_live: true)}

  def handle_info({:mcp_refresh_over, id}, %{assigns: %{session: %{id: id}}} = socket),
    do: {:noreply, assign(socket, mcp_refreshing: false)}

  def handle_info(_message, socket), do: {:noreply, socket}

  # What a live session's harness last reported, from Gate.Rows' ETS table
  # with no call into the session (ontic.web.threads.req.session_mcp).
  defp live_reports(%{assigns: %{session: %Session{status: :ended}}} = socket), do: socket

  defp live_reports(%{assigns: %{session: session}} = socket) do
    assign(socket,
      mcp: Rows.mcp_status(session.id),
      catalog: Rows.commands(session.id),
      mcp_live: Rows.get(session.id) != nil
    )
  end

  ## Continuing

  # A message to the agent's live session, started as the thread's own
  # composer starts it, so a row Recovery left idle resumes in place.
  defp continue(socket, %{send: :live, go: {:thread, path}}, mid) do
    case live_start(socket.assigns.session, socket.assigns.agent) do
      {:ok, _id} -> hand_off(socket, mid, path)
      {:error, :not_resumable} -> reread(socket)
      {:error, reason} -> refused(socket, reason)
    end
  end

  # The ended session resumed by id, with the message as its first turn. A
  # send that finds the agent live or the session gone starts nothing, and
  # the line that takes the composer's place says why.
  defp continue(%{assigns: %{session: session, agent: agent}} = socket, %{send: :resume}, mid) do
    case resume(session) do
      {:ok, id} ->
        announce(session, agent, {:session, id})
        hand_off(socket, mid, thread_path(session, agent))

      {:error, reason} when reason in [:live, :gone, :not_resumable] ->
        assign(socket,
          way_on: way_on(session, agent, {:error, reason}),
          composer_error: nil,
          composer_failure: nil
        )

      {:error, reason} ->
        refused(socket, reason)
    end
  end

  defp continue(socket, _way_on, _mid), do: socket

  # A helper its harness could no longer resume has ended, so the page
  # reads its record again and the line takes the composer's place.
  defp reread(%{assigns: %{session: session, agent: agent}} = socket) do
    session = Repo.get(Session, session.id)

    socket
    |> put_private(:initial_resume, nil)
    |> assign(
      session: session,
      way_on: way_on(session, agent, :checking),
      composer_error: nil,
      composer_failure: nil
    )
    |> check_resume()
  end

  # A helper's own session, started again in its row when Recovery left it
  # idle in the record; a chat agent's live session.
  defp live_start(%Session{kind: :helper} = session, agent),
    do: Runtime.start_session(agent, resume: session)

  defp live_start(%Session{thread_id: id}, agent) when is_binary(id),
    do: Runtime.start_session(agent, kind: :chat, thread_id: id)

  defp live_start(_session, agent), do: Runtime.start_session(agent, kind: :chat)

  # The session is live, so the thread sends the message: the composer
  # hands its draft to the thread's composer, which sends it once the
  # thread opens, as a send from there would. Their bubble then shows on the
  # page they land on and on every other page open on the thread, at its
  # end. The thread opens once the hand-off has reached the browser.
  defp hand_off(socket, mid, path) do
    send(self(), {:open_thread, path})

    socket
    |> push_event("composer:handoff", %{message_id: mid})
    |> assign(composer_error: nil, composer_failure: nil)
  end

  # Tells the pages open on the agent's thread, the helper's own or the
  # project thread's, what its session can't: a session started.
  defp announce(session, agent, message) do
    slug =
      cond do
        session.kind == :helper -> session.id
        is_binary(session.thread_id) -> session.thread_id
        true -> agent.slug
      end

    case Thread.load(slug) do
      %Thread{} = thread ->
        topic = Thread.topic(thread)
        Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:thread, topic, message})

      nil ->
        :ok
    end
  end

  # A send that started nothing: the words under the composer, the text
  # kept, and Diagnose for anything but a refusal in words.
  defp refused(socket, {:refused, text}),
    do: assign(socket, composer_error: text, composer_failure: nil)

  defp refused(%{assigns: %{session: session, agent: agent}} = socket, reason) do
    Logger.warning("continue refused: #{Thread.reason_word(reason)}")

    assign(socket,
      composer_error: "The session did not start.",
      composer_failure: resume_failure(session, agent, reason)
    )
  end

  # What a failed Resume's Diagnose sends.
  defp resume_failure(session, agent, reason) do
    %{
      what: "Resuming #{agent.name}'s #{harness_text(session.harness)} session",
      error:
        "The session did not start. Reason: " <> OnticWeb.ThreadLive.Thread.reason_word(reason),
      at: DateTime.utc_now(),
      records: [
        {"session", session.id},
        {"agent", agent.slug},
        {"harness session", session.harness_session_id}
      ],
      modules: ["Ontic.Runtime", "Ontic.Runtime.Launch", inspect(Harness.module(session.harness))]
    }
  end

  ## Page

  @impl Phoenix.LiveView
  def render(%{live_action: :remote} = assigns) do
    page = with {:ok, page} <- assigns.remote, do: page, else: (_none -> %{})

    assigns =
      assign(assigns,
        thread: Linked.thread_path(assigns.instance, page["thread"]),
        way: Linked.way(page, assigns.instance) || %{send: nil, line: nil, go: nil},
        name: page["name"] || "the agent",
        crumbs: remote_crumbs(assigns.crumbs, page["name"])
      )

    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      waiting={@waiting}
      dock={:composer}
    >
      <.page id="session-page" width={:work} flush class="flex min-h-full flex-col">
        <.page_head crumbs={@crumbs}>
          <:actions>
            <span class="inline-flex items-center">
              <.instance_tag id="remote-session-instance" name={@instance} />
            </span>
            <.button
              :if={@way.send == :resume}
              id="resume"
              phx-click="resume"
              disabled={@continuing?}
            >
              <.icon name="hero-play-mini" class="size-4" /> Resume
            </.button>
            <.go_button :if={@thread} id="open-thread" go={{:thread, @thread}} />
          </:actions>
        </.page_head>
        <.failure :if={@resume_error} id="resume-error" linked failure={%{}} class="mb-4">
          {@resume_error}
        </.failure>
        <div class="flex-1">
          <p :if={@remote == :loading} id="remote-session-loading" class="text-body-sm text-graphite">
            <.spinner size="sm" /> Asking {@instance} for this session.
          </p>
          <p
            :if={@remote == {:error, :closed}}
            id="remote-session-closed"
            class="text-body-sm text-graphite"
          >
            {@instance} does not show this session here.
          </p>
          <OnticWeb.ShellComponents.peer_unreachable
            :if={match?({:error, why} when why != :closed, @remote)}
            id="remote-session-offline"
            instance={@instance}
            what="this session"
            retry="remote-retry"
          />
          <.remote_session
            :if={match?({:ok, _}, @remote)}
            session={elem(@remote, 1)}
            turns={@turns}
            before={@before}
            next={@next}
            pending?={@remote_pending?}
            instance={@instance}
            domain_focus={@domain_focus}
            refreshing?={@mcp_refreshing}
          />
        </div>
        <OnticWeb.ThreadComponents.composer
          :if={@way.send && @thread}
          in_thread={false}
          slug={"peer:" <> String.replace_prefix(@thread, "/instances/#{@instance}/chat/", @instance <> "--")}
          placeholder={"Ask " <> @name}
          error={@composer_error}
          no_files="This page takes no files."
        />
        <.way_on :if={!@way.send && @way.line} line={@way.line} go={@way.go} />
      </.page>
    </Layouts.app>
    """
  end

  def render(%{session: nil} = assigns) do
    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      waiting={@waiting}
    >
      <.page id="session-page" width={:work}>
        <.page_head crumbs={@crumbs} title="Session not found">
          <:actions>
            <.button id="all-sessions" navigate={~p"/sessions"}>All sessions</.button>
          </:actions>
        </.page_head>
      </.page>
    </Layouts.app>
    """
  end

  def render(assigns) do
    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      waiting={@waiting}
      dock={:composer}
    >
      <.page id="session-page" width={:work} flush class="flex min-h-full flex-col">
        <.page_head crumbs={@crumbs} title={who(@session, @agent, @title)} ref={ref(@session, @title)}>
          <:description>
            <span id="session-ran">
              <.harness_name harness={@session.harness} /> session, {ran(@session, @now)}
            </span>
          </:description>
          <:actions>
            <.button :if={@way_on.send == :resume} id="resume" phx-click="resume">
              <.icon name="hero-play-mini" class="size-4" /> Resume
            </.button>
            <.go_button :if={@way_on.go} id={go_id(@way_on.go)} go={@way_on.go} />
          </:actions>
        </.page_head>

        <div :if={@resume_failure} class="mb-4 rounded-lg bg-stuck-wash px-3.5 py-2.5">
          <.failure id="resume-error" failure={@resume_failure}>{@resume_error}</.failure>
        </div>
        <p
          :if={@resume_error && !@resume_failure}
          id="resume-error"
          role="alert"
          class="mb-4 rounded-lg bg-stuck-wash px-3.5 py-2.5 text-body-sm text-stuck-ink"
        >
          {@resume_error}
        </p>

        <div class="flex flex-1 flex-col gap-5 xl:grid xl:grid-cols-3 xl:items-start">
          <section
            id="conversation"
            aria-label="Conversation"
            class="flex min-w-0 flex-1 flex-col xl:col-span-2 xl:self-stretch"
          >
            <div id="reader" class="flex-1">
              <%= case @reading do %>
                <% :loading -> %>
                  <.reading harness={@session.harness} />
                <% :ok -> %>
                  <p
                    :if={@parent && @earlier > 0}
                    id="reader-resumed"
                    class="mb-3 text-meta text-graphite"
                  >
                    Earlier turns are on <.link
                      navigate={"/sessions/" <> @parent.id}
                      class="font-semibold text-ink-2 underline underline-offset-2 hover:text-ink"
                    >
                    the {harness_text(@parent.harness)} session from {Ontic.Stamp.stamp(
                      @parent.started_at || @parent.inserted_at
                    )}</.link>.
                  </p>
                  <div
                    :if={@switch && @window.first <= @window.bounds.first}
                    id="reader-switch"
                    class="mb-6"
                  >
                    <OnticWeb.ThreadComponents.entry entry={@switch} />
                  </div>
                  <.button
                    :if={@window.first > @window.bounds.first}
                    id="session-earlier"
                    phx-click="earlier"
                    intent={:secondary}
                    class="mb-3 w-full desk:w-auto"
                    disabled={@history_pending?}
                  >
                    Show earlier
                  </.button>
                  <%!-- Session turns open their details in place. --%>
                  <div
                    id="turns"
                    phx-update="stream"
                    data-no-menu
                    phx-hook=".TurnAnchor"
                    data-first={@window.first}
                  >
                    <p id="turns-empty" class="hidden py-6 text-body-sm text-graphite only:block">
                      {if @session.status == :ended,
                        do: "#{harness_text(@session.harness)} saved no messages for this session.",
                        else: "No messages yet."}
                    </p>
                    <.turn
                      :for={{id, turn} <- @streams.turns}
                      id={id}
                      turn={turn}
                      by={turn.by}
                      from={turn.from}
                      facts={@facts}
                      links={Entities.focused(@links, @domain_focus)}
                      mark={@mark}
                      name={who(@session, @agent, @title)}
                      href={&OnticWeb.ThreadLive.call_path(@path, %{}, &1)}
                      day={@session.started_at || @session.inserted_at}
                    />
                  </div>
                  <.button
                    :if={@window.last < @window.bounds.last}
                    id="session-more"
                    phx-click="more"
                    intent={:secondary}
                    class="mt-3 w-full desk:w-auto"
                    disabled={@history_pending?}
                  >
                    Show more
                  </.button>
                <% :gone -> %>
                  <.gone harness={@session.harness} stored={stored_at(@session.pointer)} />
                <% :no_pointer -> %>
                  <p
                    id="reader-error"
                    class="rounded-lg border border-line px-3.5 py-3 text-body-sm text-ink-2"
                  >
                    <.harness_name harness={@session.harness} />
                    never said where it saved this session, so there is nothing to show.
                  </p>
                <% {:error, reason} -> %>
                  <p
                    id="reader-error"
                    role="alert"
                    class="rounded-lg border border-line px-3.5 py-3 text-body-sm text-ink-2"
                  >
                    {read_failed(@session.harness, reason)}
                  </p>
              <% end %>
              <div
                :if={@asker}
                id="helper-of"
                class="mt-4 flex flex-wrap items-center gap-x-3 gap-y-2 text-body-sm text-ink-2"
              >
                <span>Helper of {@asker.name}. Its answer goes to that thread.</span>
                <.go_button id="helper-parent" go={{:thread, @asker.path}} size="sm" />
              </div>
              <p :if={@next} id="reader-end" class="mt-4 text-body-sm text-ink-2">
                <.link
                  navigate={"/sessions/" <> @next.id}
                  id="reader-next"
                  class="font-semibold text-ink underline underline-offset-2"
                >
                  {next_line(@session, @next)}
                </.link>
              </p>
            </div>

            <OnticWeb.ThreadComponents.composer
              :if={@way_on.send}
              in_thread={false}
              slug={draft_slug(@session, @agent)}
              placeholder={ask(@session, @agent)}
              error={@composer_error}
              failure={@composer_failure}
              no_files="This page takes no files."
            />
            <.way_on :if={!@way_on.send && @way_on.line} line={@way_on.line} go={@way_on.go} />
          </section>

          <div class="min-w-0 max-xl:order-first xl:sticky xl:top-6">
            <.record
              session={@session}
              agent={@agent}
              mark={@mark}
              title={@title}
              version={@version}
              next={@next}
              started_by={@started_by}
              now={@now}
              live={@mcp_live and @session.status != :ended}
              mcp={@mcp}
              catalog={@catalog}
              refreshing={@mcp_refreshing}
            />
          </div>
        </div>
      </.page>
      <OnticWeb.ThreadComponents.call_detail
        :if={@detail}
        detail={@detail}
        close={@path}
      />
      <script :type={Phoenix.LiveView.ColocatedHook} name=".TurnAnchor">
        import {pushAside} from "@/js/push_aside.js"
        export default {
          mounted() {
            this.onNavigate = () => requestAnimationFrame(() => this.land())
            window.addEventListener("hashchange", this.onNavigate)
            window.addEventListener("phx:navigate", this.onNavigate)
            this.preAnchor = null
            this.onNavigate()
          },
          beforeUpdate() {
            const first = this.el.querySelector("article")
            const firstSeq = Number(this.el.dataset.first || 0)
            if (first && Number.isFinite(firstSeq)) {
              this.preAnchor = {
                first,
                top: first.getBoundingClientRect().top,
                firstSeq
              }
            } else {
              this.preAnchor = null
            }
          },
          updated() {
            const anchor = this.preAnchor
            this.preAnchor = null
            const nextFirst = Number(this.el.dataset.first || 0)
            if (
              anchor &&
              Number.isFinite(nextFirst) &&
              nextFirst < anchor.firstSeq &&
              anchor.first.isConnected &&
              this.el.querySelector("article") !== anchor.first
            ) {
              const scroller = document.getElementById("main")
              if (scroller) {
                scroller.scrollTop += anchor.first.getBoundingClientRect().top - anchor.top
              }
            }
            this.land()
          },
          destroyed() {
            window.removeEventListener("hashchange", this.onNavigate)
            window.removeEventListener("phx:navigate", this.onNavigate)
          },
          land() {
            if (!this.el.isConnected) return
            const hash = window.location.hash
            if (hash === this.landed) return
            this.el.querySelectorAll("[data-hit]").forEach(el => this.js().removeAttribute(el, "data-hit"))
            const match = /^#t-([0-9]+)$/.exec(hash)
            if (!match) {
              this.landed = hash
              this.requested = null
              return
            }
            const turn = document.getElementById("t-" + match[1])
            if (!turn) {
              this.landed = null
              if (this.requested !== hash) {
                this.requested = hash
                pushAside("jump", {seq: match[1]})
              }
              return
            }
            this.landed = hash
            this.requested = null
            this.js().setAttribute(turn, "data-hit", "")
            const still = window.matchMedia("(prefers-reduced-motion: reduce)").matches
            turn.scrollIntoView({block: "start", behavior: still ? "auto" : "smooth"})
          }
        }
      </script>
    </Layouts.app>
    """
  end

  defp parse_seq(seq) when is_integer(seq), do: {:ok, seq}

  defp parse_seq(seq) when is_binary(seq) do
    case Integer.parse(seq) do
      {seq, ""} -> {:ok, seq}
      _ -> :error
    end
  end

  defp parse_seq(_seq), do: :error

  defp go_id({:thread, _path}), do: "open-thread"
  defp go_id({:new_chat, _path}), do: "new-chat"

  # The composer's placeholder names who the message goes to, and its draft
  # is that thread's: a helper's own, else its agent's.
  defp ask(%Session{kind: :helper} = session, _agent), do: "Ask " <> Ontic.Helpers.label(session)
  defp ask(_session, %{slug: "chief-of-staff"}), do: "Ask the chief of staff"
  defp ask(_session, %{name: name}), do: "Ask " <> name

  defp draft_slug(%Session{kind: :helper, id: id}, _agent), do: id
  defp draft_slug(%Session{thread_id: id}, _agent) when is_binary(id), do: id
  defp draft_slug(_session, agent), do: agent.slug

  defp next_line(session, next), do: session |> recovery(next) |> next_words()

  defp next_words("Resumed"), do: "Continued in the next session."
  defp next_words(_handoff), do: "Handed off to a fresh session."

  defp read_failed(harness, :no_reader),
    do: "Ontic cannot read #{harness_text(harness)} sessions yet."

  defp read_failed(harness, reason) do
    case why_failed(reason) do
      nil -> "Ontic could not read this session from #{harness_text(harness)}."
      why -> "Ontic could not read this session from #{harness_text(harness)} (#{why})."
    end
  end

  # Words for the page, never a term: a POSIX reason as the system says it
  # ("permission denied"), and nothing for any other term.
  defp why_failed({:bad_pointer, why}), do: why

  defp why_failed(reason) when is_atom(reason) do
    case to_string(:file.format_error(reason)) do
      "unknown POSIX error" <> _ -> nil
      words -> words
    end
  end

  defp why_failed(_reason), do: nil

  # Its name is known once that machine answered.
  defp remote_crumbs(crumbs, name) when is_binary(name),
    do: List.update_at(crumbs, -1, &%{&1 | label: name})

  defp remote_crumbs(crumbs, _none), do: crumbs

  # A message and Resume first start the session there. The thread sends the message itself.
  defp continue_there(%{assigns: %{continuing?: true}} = socket, _mid), do: socket

  defp continue_there(%{assigns: %{instance: instance, remote_id: id}} = socket, mid) do
    socket
    |> assign(continuing?: true, composer_error: nil, resume_error: nil)
    |> start_async({:continue, mid}, fn -> Ontic.Fleet.Remote.continue_session(instance, id) end)
  end

  defp open_remote(socket) do
    socket
    |> assign(remote: :loading, turns: [], before: nil, next: nil)
    |> read_remote(:open, at: "latest")
  end

  # A page of a peer's session, off the page's process once it connects, one at a time.
  defp read_remote(%{assigns: %{remote_pending?: true}} = socket, _way, _opts), do: socket

  defp read_remote(%{assigns: %{instance: instance, remote_id: id}} = socket, way, opts) do
    if connected?(socket) do
      socket
      |> assign(remote_pending?: true)
      |> start_async({:remote_session, way}, fn ->
        Ontic.Fleet.Remote.get_session(instance, id, opts)
      end)
    else
      socket
    end
  end

  # The turn that a link named last. One that is asked for while the page reads waits for that.
  defp waiting_jump(%{assigns: %{remote_pending?: true}} = socket), do: socket

  defp waiting_jump(%{private: private, assigns: %{remote: remote, turns: turns}} = socket) do
    socket = put_private(socket, :jump, nil)

    with {:ok, %{"before" => _}} <- remote,
         {:ok, seq} <- parse_seq(private[:jump]),
         false <- Enum.any?(turns, &(&1.seq == seq)) do
      read_remote(socket, :jump, turn: seq)
    else
      _none_here_or_older -> socket
    end
  end

  # After Refresh servers the turns stay as they stand.
  defp put_remote(%{assigns: %{remote: {:ok, was}}} = socket, :servers, page),
    do: assign(socket, remote: {:ok, Map.merge(was, Map.take(page, ~w(live mcp)))})

  # A turn read again takes the place of the one the page has, as a running one grows.
  defp put_remote(%{assigns: was} = socket, way, page) do
    read = Linked.turns(page, was.instance)
    seqs = MapSet.new(read, & &1.seq)
    kept = if way in [:open, :jump], do: [], else: Enum.reject(was.turns, &(&1.seq in seqs))

    assign(socket,
      remote: {:ok, page},
      turns: Enum.sort_by(kept ++ read, & &1.seq),
      before: if(way in [:open, :jump, :earlier], do: page["before"], else: was.before),
      next: if(way == :earlier, do: was.next, else: page["next"])
    )
  end

  # A session that runs is read again when its machine tells of a change, at most every
  # @follow_ms, and only while the page is at its end.
  defp follow_remote(%{assigns: %{remote: {:ok, page}, next: nil}} = socket) do
    if page["status"] == "ended" or not is_map_key(page, "before") or socket.private[:follow],
      do: socket,
      else: put_private(socket, :follow, Process.send_after(self(), :follow_remote, @follow_ms))
  end

  defp follow_remote(socket), do: socket

  defp read_newest(%{assigns: %{turns: turns, next: nil}} = socket) do
    case List.last(turns) do
      %{seq: seq} when seq > 0 -> read_remote(socket, :follow, after: seq - 1)
      _none -> read_remote(socket, :follow, at: "latest")
    end
  end

  defp read_newest(socket), do: socket

  attr :session, :map, required: true
  attr :turns, :list, required: true
  attr :before, :any, default: nil
  attr :next, :any, default: nil
  attr :pending?, :boolean, default: false
  attr :refreshing?, :boolean, default: false
  attr :instance, :string, required: true
  attr :domain_focus, :any, required: true

  defp remote_session(assigns) do
    assigns =
      assign(assigns,
        started: remote_time(assigns.session["started_at"]),
        ended: remote_time(assigns.session["ended_at"]),
        why: remote_why(assigns.session),
        asker: remote_asker(assigns.session["asker"], assigns.instance)
      )

    ~H"""
    <section id="remote-session" class="grid gap-4">
      <dl class="grid gap-1.5 text-meta">
        <div :if={@why} class="flex items-center gap-3">
          <dt class="w-24 shrink-0 font-semibold text-graphite">Status</dt>
          <dd id="remote-session-status">
            <.lamp kind={elem(@why, 0)}>{elem(@why, 1)}</.lamp>
          </dd>
        </div>
        <div
          :for={{label, value, mono?} <- remote_facts(@session, @instance, @started, @ended)}
          class="flex gap-3"
        >
          <dt class="w-24 shrink-0 font-semibold text-graphite">{label}</dt>
          <dd class={["min-w-0 text-ink", mono? && "font-mono"]}>{value}</dd>
        </div>
        <div :if={@session["live"] == true} class="flex gap-3">
          <dt class="w-24 shrink-0 font-semibold text-graphite">MCP servers</dt>
          <dd class="min-w-0 text-ink">
            <.mcp_servers
              id="remote-session-mcp"
              status={RemoteHealth.mcp(@session["mcp"])}
              refresh="refresh_mcp"
              refreshing={@refreshing?}
              linked
            />
          </dd>
        </div>
      </dl>
      <p
        :if={why = @turns != [] && unsaid(@session, @instance)}
        id="remote-session-unsaid"
        class="text-body-sm text-graphite"
      >
        {why}
      </p>
      <.link
        :if={id = @session["earlier"]}
        id="remote-session-earlier-session"
        navigate={~p"/instances/#{@instance}/sessions/#{id}"}
        class="justify-self-start text-body-sm font-semibold text-ink underline underline-offset-2"
      >
        Continues an earlier session.
      </.link>
      <h2 class="text-meta font-semibold text-graphite">Turns</h2>
      <.button
        :if={@before}
        id="remote-session-earlier"
        type="button"
        phx-click="remote-earlier"
        disabled={@pending?}
        class="justify-self-start"
      >
        Show earlier turns
      </.button>
      <p :if={@turns == []} id="remote-session-no-turns" class="text-body-sm text-graphite">
        No turns yet.
      </p>
      <div
        :if={Enum.any?(@turns, & &1.said?)}
        id="remote-session-said"
        phx-hook=".TurnAnchor"
        data-first={hd(@turns).seq}
        data-no-menu
      >
        <.turn
          :for={turn <- @turns}
          :if={turn.said?}
          id={"t-#{turn.seq}"}
          turn={turn}
          links={@instance |> Entities.linked() |> Entities.focused(@domain_focus)}
          by={turn.by}
          from={turn.from}
          mark={Linked.mark(@session["mark"])}
          name={@session["name"] || "Unknown agent"}
          day={@started}
        />
      </div>
      <ol
        :if={Enum.any?(@turns, &(!&1.said?))}
        id="remote-session-turns"
        class="grid gap-1"
      >
        <li
          :for={turn <- @turns}
          :if={!turn.said?}
          id={"t-#{turn.seq}"}
          class="flex min-h-(--o-row) items-center gap-3 rounded-md border border-line bg-raised px-3 py-2 text-body-sm"
        >
          <span class="font-semibold text-ink">Turn {turn.seq}</span>
          <span class="min-w-0 flex-1 truncate text-graphite">
            {turn_by(LegacyOwner.current(turn.by))}
          </span>
          <span :if={at = remote_time(turn.started_at)} class="shrink-0 text-meta text-graphite">
            {Ontic.Stamp.stamp(at)}
          </span>
        </li>
      </ol>
      <.button
        :if={@next}
        id="remote-session-more"
        type="button"
        phx-click="remote-more"
        disabled={@pending?}
        class="justify-self-start"
      >
        Show more turns
      </.button>
      <div :if={@asker} class="flex flex-wrap items-center gap-x-3 gap-y-2 text-body-sm text-ink-2">
        <span>Helper of {@asker.name}. Its answer goes to that thread.</span>
        <.go_button id="remote-session-asker" go={{:thread, @asker.path}} size="sm" />
      </div>
      <.link
        :if={later = @session["later"]}
        id="remote-session-later-session"
        navigate={~p"/instances/#{@instance}/sessions/#{later["id"]}"}
        class="justify-self-start text-body-sm font-semibold text-ink underline underline-offset-2"
      >
        {next_words(later["how"])}
      </.link>
    </section>
    """
  end

  defp remote_facts(session, instance, started, ended) do
    # An older Ontic names neither the agent nor the login nor who started it.
    [
      session["agent"] && {"Agent", remote_agent(session, instance), false},
      {"Ticket", session["ticket_ref"] || "None", session["ticket_ref"] != nil},
      {"Started", if(started, do: Ontic.Stamp.stamp(started), else: "Not yet"), false},
      ended && {"Ended", Ontic.Stamp.stamp(ended), false},
      session["model"] && {"Model", session["model"], true},
      session["effort"] && {"Effort", Harness.Models.effort_label(session["effort"]), false},
      session["profile"] && {"Login", remote_login(session), false},
      session["started_by"] && {"Started by", session["started_by"], false},
      is_map(session["usage"]) && {"Usage", remote_usage(session), false}
    ]
    |> Enum.reject(&(&1 in [nil, false]))
  end

  # As in the record of a session here: a worker leads to its thread, any other agent to its page,
  # and the version to its place there. An older Ontic does not name the page.
  defp remote_agent(%{"agent" => name} = session, instance) do
    path = if slug = session["agent_slug"], do: Ontic.Fleet.Remote.agent_path(instance, slug)
    thread = if session["kind"] == "worker", do: Linked.thread_path(instance, session["thread"])
    version = if is_integer(session["version"]), do: session["version"]
    assigns = %{name: name, path: path, thread: thread, version: version}

    ~H"""
    <span :if={!@path}>{@name}{@version && ", version #{@version}"}</span>
    <span :if={@path} phx-no-format><.link
        id="remote-session-agent"
        navigate={@thread || @path}
        class="font-medium underline underline-offset-2 hover:text-ink-2"
      >{@name}</.link><span :if={@version}>, <.link
        id="remote-session-version"
        navigate={"#{@path}#version-#{@version}"}
        class="font-medium underline underline-offset-2 hover:text-ink-2"
      >version {@version}</.link></span></span>
    """
  end

  defp remote_login(%{"profile" => profile, "domain" => domain})
       when domain in ["work", "personal"],
       do: "#{profile}, #{domain}"

  defp remote_login(%{"profile" => profile}), do: profile

  defp remote_usage(%{"usage" => usage, "status" => status}) do
    said = if usage == %{} and status == "ended", do: "No usage reported", else: usage(usage)
    Enum.join([said | List.wrap(cost(usage))], ", ")
  end

  # As the record of a session here says it. An older Ontic there does not say why one ended.
  defp remote_why(%{"status" => "ended", "end_reason" => reason}) do
    reason =
      Enum.find_value(reasons(), fn {name, _words} -> to_string(name) == reason && name end)

    why(%Session{status: :ended, end_reason: reason})
  end

  defp remote_why(%{"status" => "ended"}), do: nil
  defp remote_why(%{"status" => _live}), do: why(%Session{status: :running})
  defp remote_why(_none), do: nil

  defp remote_asker(%{"name" => name, "thread" => slug}, instance) do
    if path = Linked.thread_path(instance, slug), do: %{name: name, path: path}
  end

  defp remote_asker(_none, _instance), do: nil

  # Why the turns show no messages: that machine lost them, could not read
  # them, or runs a release that does not send them.
  defp unsaid(%{"said" => "ok"}, _instance), do: nil

  defp unsaid(%{"said" => "gone"}, instance),
    do: "#{instance} no longer has this session's messages in its storage."

  defp unsaid(%{"said" => "none", "status" => "ended", "harness" => harness}, _instance),
    do: "#{harness_text(harness)} saved no messages for this session."

  defp unsaid(%{"said" => "none"}, _instance), do: "No messages yet."

  defp unsaid(%{"said" => _unread}, instance), do: "#{instance} could not read its messages."

  defp unsaid(_older, instance),
    do: "Ontic on #{instance} does not send its messages yet. Update it to read them here."

  defp turn_by("owner"), do: "From you"
  defp turn_by("system"), do: "From Ontic"
  defp turn_by(by) when is_binary(by), do: "From #{by}"
  defp turn_by(_by), do: "From the agent"

  defp remote_time(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _other -> nil
    end
  end

  defp remote_time(_none), do: nil
end
