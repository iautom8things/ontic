defmodule Ontic.Tools.Conversations do
  @moduledoc """
  The conversations family: `conversations.read` hands an agent a past
  session's conversation as the harness stored it
  (ontic.tools.conversations_read, ontic.decision.raw_transcripts).

  The reader goes by the harness the session's pointer names, and opens
  only the one file that pointer resolves to under its home: Claude's session
  JSONL, Codex's rollout, Antigravity's SQLite store or Grok's updates JSONL.
  A pointer that resolves to no file, or a harness without a reader, returns
  an error. A session reading only the work domain reads every session of its
  own project, whatever login it ran on. Outside it, a personal-domain session,
  or one whose thread has since moved into the personal domain, is refused with
  no text.

  Claude takes an MCP result of up to about 50,000 characters inline (S0b),
  so the JSON result keeps the newest messages within 40,000 bytes and
  flattens tool calls to their names. Claude and Codex count earlier messages
  for files up to 4 MiB and report omitted bytes when a larger read stops
  early. Antigravity and Grok read by turn and mark when earlier pages remain.
  A newest message longer than the budget keeps its start, cut to fit, and
  carries `cut: true`.

  A harness stores all it is sent as the user's. So a user message that the owner did
  not type says who wrote it in `from`: `agent`, `system` (Ontic or the harness),
  `tool` for a tool's result, or `unknown` (`Ontic.Threads.Said`). A skill Claude
  loaded and a summary it wrote for itself are left out.
  """
  @behaviour Ontic.Tools

  import Ontic.Tools.Schema

  alias Ontic.Fleet.AgentRpc
  alias Ontic.Harness.ACP.AgyStore
  alias Ontic.Harness.Grok.Store, as: GrokStore
  alias Ontic.Harness.History.Backward
  alias Ontic.Harness.History.Claude, as: ClaudeHistory
  alias Ontic.Harness.History.Codex, as: CodexHistory
  alias Ontic.Repo
  alias Ontic.Sessions.Session
  alias Ontic.Threads.{Asked, Said}
  alias Ontic.Tools.Context

  @budget 40_000
  @exact_count_limit 4 * 1024 * 1024
  # Reserve room for the result fields and the opening message bracket.
  # Each message also accounts for a comma or the closing bracket.
  @result_overhead 160
  @empty {[], @result_overhead, 0}
  @personal "That session is in the personal domain, and this session reads only work."

  @impl Ontic.Tools
  def tools do
    [
      tool(
        "conversations.read",
        "Read a past session's conversation by its session id. A work session reads work sessions, and on this machine every session of its own project. Name instance to read a session on another of #{Ontic.Identity.display_name()}'s machines, such as a thread you opened there with thread.open. A user message with from was not typed by #{Ontic.Identity.display_name()}: from says agent, system (Ontic or the harness), tool or unknown.",
        %{
          "session" => str("The past session's id."),
          "instance" =>
            str("The machine the session ran on, by its peers.json name, when not this one.")
        },
        ["session"]
      )
    ]
  end

  @impl Ontic.Tools
  def call("conversations.read", args, ctx) do
    with {:ok, id} <- required(args, "session") do
      case optional(args, "instance") do
        nil -> read_session(id, Context.work?(ctx), ctx.session.project_id)
        instance -> remote(instance, id, ctx)
      end
    end
  end

  @doc """
  Session `id`'s conversation, as `conversations.read` answers it. With
  `work_only?` a personal session is refused with no text. The agent
  endpoint answers another machine's agent with it
  (ontic.tools.remote_conversations).
  """
  @spec read_session(String.t(), boolean()) :: {:ok, map()} | {:error, String.t()}
  def read_session(id, work_only?), do: read_session(id, work_only?, nil)

  @doc "The same, for a reader whose own project is `own`: `work_only?` refuses nothing in it."
  @spec read_session(String.t(), boolean(), String.t() | nil) ::
          {:ok, map()} | {:error, String.t()}
  def read_session(id, work_only?, own) do
    with {:ok, session} <- fetch(id),
         :ok <- in_scope(session, work_only?, own),
         {:ok, result} <- session |> Ontic.Fleet.Copies.Unpacked.file() |> read() do
      {:ok, Map.merge(result, %{session: session.id, harness: to_string(session.harness)})}
    end
  end

  # A session on another machine, read through its agent endpoint with the
  # caller's domain key (ontic.tools.remote_conversations). A work session
  # never borrows a personal key.
  defp remote(instance, id, ctx) do
    if instance == Ontic.Instances.name() do
      read_session(id, Context.work?(ctx), ctx.session.project_id)
    else
      domain = if Context.work?(ctx), do: :work, else: :personal
      from = %{agent: ctx.agent.slug || ctx.agent.id, session_id: ctx.session.id}

      with {:ok, peer} <- AgentRpc.peer(instance),
           {:ok, key} <- key_domain(domain, peer) do
        case AgentRpc.request(peer, key, :get, "/sessions/" <> URI.encode(id), %{}, from) do
          {:ok, answer} ->
            {:ok, Map.merge(answer, %{"instance" => instance, "read_at" => DateTime.utc_now()})}

          {:cross_domain, other} ->
            {:error, "That session on #{instance} is in the #{other} domain."}

          {:error, why} ->
            {:error, why}
        end
      end
    end
  end

  defp key_domain(domain, peer) do
    cond do
      domain in peer.allowed_domains ->
        {:ok, domain}

      domain == :work ->
        {:error, "#{peer.name} holds only personal sessions, which a work session cannot read."}

      true ->
        {:ok, hd(peer.allowed_domains)}
    end
  end

  defp fetch(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Session{} = session <- Repo.get(Session, uuid) do
      {:ok, session}
    else
      _ -> {:error, "No session has the id #{id}."}
    end
  end

  # A session counts as personal when it ran there or when its thread has
  # since moved into the personal domain (Ontic.Threads.domain/1): its old
  # sessions follow the thread. The reader's own project is open to it on any
  # login, until the thread leaves that project.
  defp in_scope(_session, false, _own), do: :ok

  defp in_scope(session, true, own) do
    own? = is_binary(own) and session.project_id == own
    thread = session.thread_id && Ontic.Threads.get(session.thread_id)

    cond do
      own? and (is_nil(thread) or thread.project_id == own) ->
        :ok

      session.domain == :personal ->
        {:error, @personal}

      session.project_id && not own? && is_nil(Ontic.Projects.get(session.project_id)) ->
        {:error, @personal}

      thread && Ontic.Threads.domain(thread) == :personal ->
        {:error, @personal}

      true ->
        :ok
    end
  end

  @doc """
  The first thing the user's side said in `session` that `keep` gives words for,
  read from the start of its transcript, however long that is. Nil when there is
  none or it cannot be read.
  """
  @spec first_message(Session.t(), (String.t() -> String.t() | nil)) :: String.t() | nil
  def first_message(%Session{pointer: %{"harness" => harness} = pointer} = session, keep) do
    messages =
      case harness do
        "claude" -> from_start(ClaudeHistory.locate(pointer), &claude_message/1)
        "codex" -> from_start(CodexHistory.locate(pointer), &CodexHistory.conversation_line/1)
        _paged -> whole(read(session))
      end

    Enum.find_value(messages, fn
      %{role: role, text: text} when role in ["user", :user] and is_binary(text) -> keep.(text)
      _message -> nil
    end)
  end

  def first_message(_session, _keep), do: nil

  defp from_start({:ok, path}, decode), do: path |> File.stream!() |> Stream.flat_map(decode)
  defp from_start(_unreadable, _decode), do: []

  # A conversation read in part starts in its middle.
  defp whole({:ok, %{earlier_left_out: 0, messages: messages}}), do: messages
  defp whole(_partial), do: []

  defp read(%Session{pointer: %{"harness" => "claude"} = pointer} = session) do
    result =
      with {:ok, path} <- ClaudeHistory.locate(pointer) do
        read_tail(path, &Backward.fold/4, named(session, &claude_message/1))
      end

    format_result(result, "Claude", "transcript")
  end

  defp read(%Session{pointer: %{"harness" => "codex"} = pointer} = session) do
    result =
      with {:ok, path} <- CodexHistory.locate(pointer) do
        read_tail(
          path,
          &CodexHistory.backward/4,
          named(session, &CodexHistory.conversation_line/1)
        )
      end

    format_result(result, "Codex", "rollout file")
  end

  defp read(%Session{pointer: %{"harness" => "antigravity"}} = session),
    do: format_result(read_pages(session, &AgyStore.window/3), "Antigravity", "transcript")

  defp read(%Session{pointer: %{"harness" => "grok"}} = session),
    do: format_result(read_pages(session, &GrokStore.window/3), "Grok", "transcript")

  defp read(%Session{pointer: %{"harness" => harness}}),
    do: {:error, "conversations.read has no reader for #{harness} sessions yet."}

  defp read(%Session{harness: harness}),
    do: {:error, "That #{harness} session has no transcript pointer."}

  defp format_result({:error, :gone}, harness, file),
    do: {:error, "#{harness} no longer has that session's #{file}."}

  defp format_result({:error, {:bad_pointer, why}}, _harness, _file),
    do: {:error, "That session's pointer is unusable: #{why}."}

  defp format_result({:error, {:store, why}}, harness, _file),
    do:
      {:error, "#{harness} could not read that conversation. #{String.trim_trailing(why, ".")}."}

  defp format_result({:error, reason}, _harness, _file) when is_atom(reason),
    do: {:error, "That session's transcript could not be read: #{:file.format_error(reason)}."}

  defp format_result({:ok, result}, _harness, _file), do: {:ok, result}

  # `decode`'s messages, each with who wrote it.
  defp named(session, decode) do
    doubt = Said.doubt(session)
    fn line -> Enum.map(decode.(line), &from(&1, doubt)) end
  end

  defp from(%{role: "user", text: "[tool result]" <> _} = message, _doubt),
    do: Map.put(message, :from, "tool")

  defp from(%{role: "user", text: text} = message, doubt) do
    message = %{message | text: Asked.words(text)}

    case Said.read(text, doubt) do
      {:person, _words} -> message
      {writer, _words} -> Map.put(message, :from, Atom.to_string(writer))
    end
  end

  defp from(message, _doubt), do: message

  defp read_pages(session, window),
    do: read_pages(session.pointer, window, Said.doubt(session), nil, @empty)

  defp read_pages(pointer, window, doubt, before, acc) do
    with {:ok, %{messages: messages, cursor: cursor}} <- window.(pointer, before, nil) do
      {kept, used, omitted} =
        next = Enum.reduce(Enum.reverse(messages), acc, &keep_normalized(&1, &2, doubt))

      cond do
        cursor == nil -> {:ok, %{messages: kept, earlier_left_out: omitted}}
        omitted > 0 or used == @budget -> {:ok, %{messages: kept, truncated: true}}
        true -> read_pages(pointer, window, doubt, cursor, next)
      end
    end
  end

  defp keep_normalized(_message, {kept, used, omitted}, _doubt) when omitted > 0,
    do: {kept, used, omitted + 1}

  defp keep_normalized(%{role: :compaction}, acc, _doubt), do: acc

  defp keep_normalized(%{role: role, text: text, tools: tools} = message, acc, doubt) do
    lines = if text == "", do: [], else: [text]
    lines = if message[:stopped], do: lines ++ ["[stopped halfway]"], else: lines
    text = Enum.join(lines ++ Enum.map(tools, &"[called #{&1.name}]"), "\n")
    keep(from(%{role: Atom.to_string(role), text: text}, doubt), acc)
  end

  defp read_tail(path, backward, decode) do
    result =
      backward.(path, nil, @empty, fn line, offset, size, acc ->
        {kept, used, omitted} = next = Enum.reduce(decode.(line), acc, &keep/2)

        cond do
          size <= @exact_count_limit -> {:cont, next}
          omitted > 0 -> {:halt, {kept, used, omitted}, min(size, offset + byte_size(line) + 1)}
          used == @budget and offset > 0 -> {:halt, next, offset}
          true -> {:cont, next}
        end
      end)

    case result do
      {:ok, {kept, _used, omitted}, nil, _bytes} ->
        {:ok, %{messages: kept, earlier_left_out: omitted}}

      {:ok, {kept, _used, _omitted}, offset, _bytes} ->
        {:ok, %{messages: kept, truncated: true, omitted_bytes: offset}}

      {:error, _reason} = error ->
        error
    end
  end

  defp claude_message(line) do
    case ClaudeHistory.decode(line) do
      %{"isSidechain" => true} -> []
      %{"isMeta" => true} -> []
      %{"isCompactSummary" => true} -> []
      %{"type" => role, "message" => body} -> message(role, body)
      _record -> []
    end
  end

  defp keep(_message, {kept, used, omitted}) when omitted > 0,
    do: {kept, used, omitted + 1}

  defp keep(message, {kept, used, 0}) do
    room = @budget - used

    size = if byte_size(message.text) < room, do: encoded_size(message), else: room + 1

    cond do
      size <= room -> {[message | kept], used + size, 0}
      kept == [] -> {[cut(message, room)], @budget, 0}
      true -> {kept, used, 1}
    end
  end

  defp message(role, %{"content" => text}) when is_binary(text), do: [%{role: role, text: text}]

  defp message(role, %{"content" => blocks}) when is_list(blocks) do
    text =
      blocks
      |> Enum.flat_map(fn
        %{"type" => "text", "text" => text} ->
          [text]

        %{"type" => "tool_use", "name" => name} ->
          ["[called #{name}]"]

        %{"type" => "tool_result", "content" => content} ->
          ["[tool result] " <> result_text(content)]

        _block ->
          []
      end)
      |> Enum.join("\n")

    if text == "", do: [], else: [%{role: role, text: text}]
  end

  defp message(_role, _message), do: []

  defp result_text(text) when is_binary(text), do: String.slice(text, 0, 2_000)

  defp result_text(blocks) when is_list(blocks) do
    blocks
    |> Enum.map_join(" ", fn
      %{"type" => "text", "text" => text} -> text
      _block -> ""
    end)
    |> String.slice(0, 2_000)
  end

  defp result_text(_content), do: ""

  defp encoded_size(message), do: IO.iodata_length(Jason.encode_to_iodata!(message)) + 1

  defp cut(message, room) do
    message = Map.put(message, :cut, true)
    cut(message, room, 0, min(room, byte_size(message.text)))
  end

  # Search by byte count because JSON escaping can cost more than the text itself.
  defp cut(message, _room, bytes, bytes),
    do: %{message | text: String.byte_slice(message.text, 0, bytes)}

  defp cut(message, room, low, high) do
    bytes = div(low + high + 1, 2)
    candidate = %{message | text: String.byte_slice(message.text, 0, bytes)}

    if encoded_size(candidate) <= room,
      do: cut(message, room, bytes, high),
      else: cut(message, room, low, bytes - 1)
  end
end
