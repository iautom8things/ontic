defmodule Ontic.Context.Handoff do
  @moduledoc """
  The turns a fresh session carries from the session before it
  (ontic.runtime.session.req.handoff): what lets a thread move to another
  harness, or past a harness session that can no longer resume, without
  losing the conversation.

  `carry/3` reads the ended session through the reader `conversations.read`
  uses (`Ontic.Tools.Conversations.read_session/3`), so the
  transcript pointer and the byte budget are that tool's. It builds the
  lines at launch for the context block alone: they go into the harness's
  own transcript with the first prompt and are never written to Postgres
  or sent as a system message (ontic.decision.pointers_not_copies).

  Only what the owner typed stands under "User:". An agent's message stands under
  "Agent:", Ontic's own text under "System:", and one nobody can name under "Sender
  not known:" (`Ontic.Threads.Said`). Every further line of those, and of a reply,
  begins with "> ", so no text can hold a "User:" line of its own.

  The lines keep, in this order of priority: the original goal (the first
  prompt of the thread's first session that Ontic did not write), the newest
  prompts and replies in file order up to the token cap, what was left open (a turn the end cut
  off, a hold still waiting on the owner), and a note that turns were left
  out, pointing at `conversations_read` when the new session holds it
  (`read?`, default true). Every `<ontic-context>` span
  is stripped, so handoffs never nest, and so is tool output. The text is
  screened through `Ontic.Secrets`: a finding is redacted, and a scan with
  no verdict carries nothing.

  The token cap reads `Ontic.Env.get(Ontic.Context.Handoff)[:tokens]`
  (default #{10_000}). The whole read runs within `[:budget_ms]` (default
  2500 ms); past it, or when the transcript cannot be read, `carry/3`
  falls back to the latest `Ontic.Context.Checkpoint` when one exists, else
  returns nil and the block keeps only the line naming the previous session.
  """
  import Ecto.Query

  require Logger

  alias Ontic.Context.Checkpoint
  alias Ontic.Harness.ACP.AgyStore
  alias Ontic.Harness.Grok.Store, as: GrokStore
  alias Ontic.Harness.History.Claude, as: ClaudeHistory
  alias Ontic.Harness.History.Codex, as: CodexHistory
  alias Ontic.Holds.Hold
  alias Ontic.Operator
  alias Ontic.Repo
  alias Ontic.Runtime.Records
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Said
  alias Ontic.Tools.Conversations

  @tokens 10_000
  @budget_ms 7_000
  # The original goal keeps at most this share of the cap.
  @goal_share 5
  # A first prompt sits near the top of its file: read this many lines for it.
  @head_lines 400

  @context ~r/<ontic-context>.*?(<\/ontic-context>\n*|\z)/s

  @doc """
  The handoff lines for a fresh session on `domain` after `previous`, or nil
  when its transcript cannot be read, the scan gave no verdict or the read ran
  past its time budget. The conversation follows its thread to whichever login
  the owner moves it to. The note names conversations_read only when the new
  session may read `previous` with it.
  """
  @spec carry(Session.t(), :work | :personal, boolean()) :: [String.t()] | nil
  def carry(%Session{} = previous, domain, read? \\ true) do
    read? = read? and (domain == :personal or previous.domain == :work)
    budget = config(:budget_ms, @budget_ms)
    task = Task.async(fn -> safely(fn -> build(previous, budget, read?) end) end)

    case Task.yield(task, budget) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, lines}} ->
        lines

      {:ok, :unscreened} ->
        Logger.warning(
          "Handoff transcript screening returned no verdict for session #{previous.id}; falling back to screened checkpoint"
        )

        checkpoint_fallback(previous, max(budget, 500))

      _late_or_unavailable ->
        checkpoint_fallback(previous, max(budget, 500))
    end
  end

  defp safely(fun) do
    fun.()
  rescue
    _error -> :unavailable
  catch
    :exit, _reason -> :unavailable
  end

  defp build(previous, budget, read?) do
    with {:ok, read} <- Conversations.read_session(previous.id, false) do
      tokens = config(:tokens, @tokens)
      goal = goal(previous, read, div(tokens, @goal_share))
      renamed? = Operator.before_rename?(previous)
      turns = Enum.flat_map(read.messages, &(&1 |> own_name(renamed?) |> turn()))
      {kept, dropped?} = newest(turns, tokens - Ontic.Context.tokens(goal || ""))
      # A short conversation carries its first prompt among its turns.
      goal = if goal && (goal in kept or ("User: " <> goal) in kept), do: nil, else: goal
      left_out? = dropped? or Map.get(read, :earlier_left_out, 0) > 0 or read[:truncated] == true

      lines =
        section("### Original goal", goal && [goal]) ++
          section("### Last turns", kept) ++
          section("### Left open", left_open(previous)) ++
          left_out(left_out?, read?, previous)

      case screened(lines, budget) do
        {:ok, safe} -> {:ok, safe}
        :unscreened -> :unscreened
      end
    else
      _error -> :unavailable
    end
  end

  defp checkpoint_fallback(previous, budget) do
    checkpoint =
      Checkpoint.latest_for_session(previous.id) || matching_thread_checkpoint(previous)

    with %Checkpoint{} = cp <- own_name(checkpoint, Operator.before_rename?(previous)),
         lines =
           section("### Session checkpoint", cp.summary && [cp.summary]) ++
             section("### Open loops", Enum.map(cp.open_loops || [], &("- " <> &1))) ++
             section("### Watch findings", Enum.map(cp.watch_findings || [], &("- " <> &1))) ++
             section("### Left open", left_open(previous)),
         [_ | _] <- lines,
         {:ok, safe} <- screened(lines, budget) do
      safe
    else
      _nothing -> nil
    end
  end

  @doc false
  # What an agent wrote before Ontic renamed it, with the name it has now, so it does not
  # take the old one from there. What others wrote stays as it is.
  def own_name(%Checkpoint{} = cp, true) do
    %{
      cp
      | summary: cp.summary && Operator.in_own_name(cp.summary),
        open_loops: Enum.map(cp.open_loops || [], &Operator.in_own_name/1),
        watch_findings: Enum.map(cp.watch_findings || [], &Operator.in_own_name/1)
    }
  end

  def own_name(%{role: role, text: text} = reply, true) when role != "user",
    do: %{reply | text: Operator.in_own_name(text)}

  def own_name(other, _renamed?), do: other

  defp matching_thread_checkpoint(%Session{} = previous) do
    target = if previous.thread_id, do: previous.thread_id, else: {:chat, previous.agent_id}

    case Checkpoint.latest_for_thread(target) do
      %Checkpoint{} = cp ->
        same_project? = cp.project_id == previous.project_id

        recent_enough? =
          cp.session_id == previous.id or
            (previous.started_at != nil and
               DateTime.compare(cp.inserted_at, previous.started_at) != :lt)

        if same_project? and recent_enough?, do: cp

      nil ->
        nil
    end
  end

  # The note names conversations_read only for a session that holds it
  # (ontic.runtime.session.req.granted_hints).
  defp left_out(false, _read?, _previous), do: []
  defp left_out(true, false, _previous), do: ["", "Turns before these are left out."]

  defp left_out(true, true, previous),
    do: [
      "",
      "Turns before these are left out. Read them with conversations_read, session #{previous.id}."
    ]

  defp section(_title, nil), do: []
  defp section(_title, []), do: []
  defp section(title, lines), do: ["", title | lines]

  # A message as the line it carries: a prompt or a reply, with context
  # blocks and tool output left out. A message with nothing left carries none.
  defp turn(message) do
    case words(message) do
      "" -> []
      text -> [said(message, text)]
    end
  end

  defp said(message, text) do
    case speaker(message) do
      "User" -> "User: #{text}"
      other -> "#{other}: #{String.replace(text, ~r/\R/u, "\n> ")}"
    end
  end

  defp speaker(%{role: "user"} = message) do
    case message[:from] do
      nil -> "User"
      "agent" -> "Agent"
      "unknown" -> "Sender not known"
      _system -> "System"
    end
  end

  defp speaker(_reply), do: "You"

  # A message's own words, without the header that names its sender.
  defp words(%{role: "user", text: text}), do: text |> Said.read() |> elem(1) |> clean()
  defp words(%{text: text}), do: clean(text)

  @doc false
  # Text without `<ontic-context>` spans (an unclosed one runs to the end)
  # or tool output, trimmed.
  @spec clean(String.t()) :: String.t()
  def clean(text) when is_binary(text) do
    text
    |> String.replace(@context, "")
    |> String.replace(["<ontic-context>", "</ontic-context>"], "")
    |> String.split("[tool result]", parts: 2)
    |> hd()
    |> String.trim()
  end

  # The newest lines whose tokens fit, in file order, and whether any were
  # dropped. The newest line alone keeps its start when it is too long.
  defp newest(lines, budget) do
    {kept, _left, dropped?} =
      lines
      |> Enum.reverse()
      |> Enum.reduce({[], budget, false}, fn
        _line, {kept, left, true} ->
          {kept, left, true}

        line, {kept, left, false} ->
          cost = Ontic.Context.tokens(line)

          cond do
            cost <= left -> {[line | kept], left - cost, false}
            kept == [] and left > 0 -> {[cut(line, left)], 0, true}
            true -> {kept, left, true}
          end
      end)

    {kept, dropped?}
  end

  defp cut(text, tokens) do
    String.slice(text, 0, max(tokens * 4 - 4, 0)) <> " [cut]"
  end

  # The first prompt of the thread's first session that somebody wrote: from the
  # read when it reaches the start of that conversation, else from the head of its
  # Claude or Codex file.
  defp goal(previous, read, tokens) do
    first = first_session(previous)

    text =
      cond do
        first == nil ->
          nil

        first.id == previous.id and complete?(read) ->
          first_prompt(read.messages)

        true ->
          case Conversations.read_session(first.id, false) do
            {:ok, read} -> if complete?(read), do: first_prompt(read.messages), else: head(first)
            _error -> nil
          end
      end

    case text do
      nil -> nil
      text -> if Ontic.Context.tokens(text) > tokens, do: cut(text, tokens), else: text
    end
  end

  defp complete?(read),
    do: Map.get(read, :earlier_left_out, 0) == 0 and read[:truncated] != true

  # The owner's words stand alone, anybody else's under who wrote them.
  defp first_prompt(messages) do
    Enum.find_value(messages, fn
      %{role: "user"} = message ->
        text = words(message)

        cond do
          text == "" or message[:from] in ["system", "tool"] -> nil
          message[:from] == nil -> text
          true -> said(message, text)
        end

      _reply ->
        nil
    end)
  end

  defp first_prompt(text, doubt) do
    {writer, _words} = Said.read(text, doubt)
    from = if writer != :person, do: Atom.to_string(writer)
    first_prompt([%{role: "user", text: text, from: from}])
  end

  # The canonical chat runs on with no goal of its own, so it carries none.
  defp first_session(%Session{kind: :chat, thread_id: nil}), do: nil

  defp first_session(%Session{} = previous) do
    Repo.one(
      from s in Session,
        where: s.agent_id == ^previous.agent_id and s.kind == ^previous.kind,
        where: ^same_thread(previous.thread_id),
        where: ^same_ticket(previous.ticket_ref),
        order_by: [asc: s.inserted_at],
        limit: 1
    )
  end

  defp same_thread(nil), do: dynamic([s], is_nil(s.thread_id))
  defp same_thread(id), do: dynamic([s], s.thread_id == ^id)

  defp same_ticket(nil), do: true
  defp same_ticket(ref), do: dynamic([s], s.ticket_ref == ^ref)

  # The first prompt at the head of a long Claude, Codex, Antigravity or Grok store.
  defp head(%Session{} = session) do
    doubt = Said.doubt(session)
    head(session.pointer, &first_prompt(&1, doubt))
  end

  defp head(%{"harness" => "claude"} = pointer, prompt) do
    head_lines(ClaudeHistory.locate(pointer), fn line ->
      case ClaudeHistory.decode(line) do
        %{"type" => "user", "message" => %{"content" => text}} = record when is_binary(text) ->
          if not Enum.any?(~w(isSidechain isMeta isCompactSummary), &(record[&1] == true)),
            do: prompt.(text)

        _record ->
          nil
      end
    end)
  end

  defp head(%{"harness" => "codex"} = pointer, prompt) do
    head_lines(CodexHistory.locate(pointer), fn line ->
      Enum.find_value(CodexHistory.conversation_line(line), fn
        %{role: "user", text: text} -> prompt.(text)
        _message -> nil
      end)
    end)
  end

  defp head(%{"harness" => "antigravity"} = pointer, prompt) do
    case AgyStore.head_prompt(pointer) do
      {:ok, text} when is_binary(text) -> prompt.(text)
      _none -> nil
    end
  end

  defp head(%{"harness" => "grok", "id" => id} = pointer, prompt) do
    case GrokStore.locate(pointer) do
      {:ok, path} ->
        path
        |> File.stream!()
        |> Stream.take(@head_lines)
        |> Stream.with_index()
        |> Stream.map(fn {line, idx} -> GrokStore.decode_line(line, idx) end)
        |> Stream.reject(&is_nil/1)
        |> GrokStore.fold(id)
        |> Enum.find_value(fn
          %{role: :user, text: text} -> prompt.(text)
          _message -> nil
        end)

      _error ->
        nil
    end
  end

  defp head(_pointer, _prompt), do: nil

  defp head_lines({:ok, path}, find) do
    path
    |> File.stream!()
    |> Stream.take(@head_lines)
    |> Enum.find_value(find)
  end

  defp head_lines(_error, _find), do: nil

  # A turn the end cut off, and holds still waiting on the owner.
  defp left_open(%Session{} = previous) do
    reason = previous.end_reason && Atom.to_string(previous.end_reason)

    cut =
      case Records.last_turn(previous.id) do
        %{seq: seq, stop_reason: ^reason} when reason != nil ->
          ["- Turn #{seq} stopped when that session ended (#{reason}), before it finished."]

        _turn ->
          []
      end

    holds =
      Repo.all(
        from h in Hold,
          where: h.session_id == ^previous.id,
          where: ^Hold.waiting(),
          order_by: [asc: h.n],
          select: struct(h, [:kind, :ref, :target, :payload])
      )
      |> Enum.map(fn %Hold{kind: kind, ref: ref} = hold ->
        target =
          if kind == :question, do: clean(Ontic.Holds.target_preview(hold)), else: hold.target

        "- Waiting on #{Ontic.Identity.display_name()}: #{kind} hold #{ref}#{if target, do: " on #{target}", else: ""}."
      end)

    cut ++ holds
  end

  defp screened(lines, budget) do
    text = Enum.join(lines, "\n")

    case Ontic.Secrets.screen(text, timeout: budget) do
      :clean -> {:ok, lines}
      {:found, findings} -> {:ok, text |> Ontic.Secrets.redact(findings) |> String.split("\n")}
      {:error, _reason} -> :unscreened
    end
  end

  defp config(key, default), do: Keyword.get(Ontic.Env.get(__MODULE__, []), key, default)
end
