defmodule Ontic.Harness.History.Search do
  @moduledoc """
  Find in a thread (ontic.web.threads.req.thread_find): the messages of the
  open thread's current resume chain that hold a query, read from the
  harness's own storage through the same reader and pages the thread
  draws, so every match carries a cursor in that reader's own space. It
  reads the transcript from disk and copies nothing into the database.
  The optional `:deliveries` loader runs once on the first possible screenshot.
  It returns a function that enriches prompts from the chain's deliveries.
  Find reuses that function to resolve the matched prompts' entry ids.

  `run/3` walks the transcript from the newest turn back, and matches only
  what a person or an agent wrote (`Ontic.Threads.Said`): prompts with their
  `<ontic-context>` spans, header and folded screenshot details stripped and
  replies, never thinking or a tool's input or output. When given a `%Session{}` (or `session:` option),
  it runs a raw-line byte prefilter before JSON decoding so 500-turn
  transcripts search in milliseconds. A path in a snippet that
  `Ontic.Tools.Thread.secret?/1` flags reads "[hidden]". It stops at `:max`
  matches (default 200) or after `:budget_ms` (default 1,500), and says so
  with `more?: true`.

  `centered_window/3` loads a bounded bidirectional window (~20 turns around
  a target turn, prompt index, or cursor) for Find / deep-link jumps without
  loading thousands of intermediate turns to the live tail.

  Each match is `%{session_id:, cursor:, prompt_index:, entry_dom_id:,
  snippet:}` plus the matched `message`:

    * `cursor` is the cursor of the page that holds it, so `window_to/2`
      loads that page and every newer one in one go; nil is the oldest page;
    * `prompt_index` counts the match's turn back from the newest prompt,
      the newest being 1;
    * `entry_dom_id` is the stream item the thread draws the message in:
      `entry-msg-<id>` for a reply and `entry-you-s-<id>` for a prompt,
      which the page refines for a prompt an inbox delivered.

  Matches come newest first, one per message.
  """

  alias Ontic.Harness.ACP.AgyStore
  alias Ontic.Harness.Grok.Store, as: GrokStore
  alias Ontic.Harness.History.{Claude, Codex, OffsetIndex}
  alias Ontic.Search.Words
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Said

  @max 200
  @budget_ms 1_500
  @store_ms 10_000
  @snippet_before 48
  @snippet_after 96
  @window_pages 200
  @chunk_size 256 * 1024
  @window_limit 16 * 1024 * 1024
  @prompt_limit 4 * 1024 * 1024
  @default_radius 10

  @context ~r/<ontic-context>.*?(<\/ontic-context>\n*|\z)/s
  @wake ~r/\A<task-notification>.*<\/task-notification>\z/s
  # A path or dotfile name in prose, without the punctuation after it.
  @path ~r/(?:~|\.{0,2})\/[^\s`'"()<>\[\]]*[^\s`'"()<>\[\].,;:!?]|\.[A-Za-z](?:[\w.-]*[\w-])?/
  @additional_meta ~r/\s*<ADDITIONAL_METADATA>.*?<\/ADDITIONAL_METADATA>\s*\z/s

  @grok_prose_pat [~s("user_message_chunk"), ~s("agent_message_chunk")]
  @agy_prose_pat [~s("USER_INPUT"), ~s("PLANNER_RESPONSE")]

  # What the line of a prompt holds, whichever program wrote it.
  @prompt_lines [~s("user"), ~s("UserMessage"), ~s("USER_INPUT")]

  @codex_injected [
    "# AGENTS.md instructions",
    "<environment_context>",
    "<codex_internal_context",
    "<user_instructions>",
    "<permissions instructions>",
    "<app-context>",
    "<collaboration_mode>",
    "<turn_aborted>"
  ]

  @type page :: %{
          required(:messages) => [map()],
          required(:cursor) => term(),
          optional(atom()) => term()
        }
  @type resolver :: ([map()] -> [map()])
  @type window :: (term() -> page())
  @type match :: %{
          session_id: String.t() | nil,
          cursor: term(),
          prompt_index: pos_integer(),
          entry_dom_id: String.t(),
          snippet: String.t(),
          message: map()
        }

  @doc """
  The matches of `query` in `source` (either a `%Session{}` / pointer map for
  fast raw-line prefiltered search, or a `window` page function), newest first.
  When a `window` function is passed alongside `session: %Session{}`, the fast
  prefilter path is used automatically when the transcript is on disk.

  Options: `:session`, `:session_id`, `:max`, `:budget_ms` (`:infinity` reads to
  the end), `:deliveries`, `:words`, to match as search does (`Ontic.Search.Words`)
  and not the text as typed, and `:positions`, false for a caller that needs no
  `cursor` or `prompt_index`, which spares a second read of the file. `:keep` is a function of a
  message that says whether it may match, for a caller who may not read them all.

  A transcript that cannot be read answers `failed?: true`.
  """
  @spec run(window() | Session.t() | map(), String.t(), keyword()) :: %{
          required(:matches) => [match()],
          required(:more?) => boolean(),
          required(:resolve) => resolver() | nil,
          optional(:failed?) => boolean()
        }
  def run(source, query, opts \\ [])

  def run(%Session{} = session, query, opts) do
    opts = Keyword.put_new(opts, :session_id, session.id)
    run_for_session(session, query, opts, nil)
  end

  def run(%{harness: harness, pointer: pointer} = source, query, opts)
      when harness in [:claude, :codex, :grok, :antigravity] and is_map(pointer) do
    opts = if id = Map.get(source, :id), do: Keyword.put_new(opts, :session_id, id), else: opts
    run_for_session(source, query, opts, nil)
  end

  def run(window, query, opts) when is_function(window, 1) do
    case String.trim(query) do
      "" ->
        %{matches: [], more?: false, resolve: nil}

      needle ->
        case opts[:session] do
          %{harness: h, pointer: p} = session
          when h in [:claude, :codex, :grok, :antigravity] and is_map(p) ->
            run_for_session(
              session,
              needle,
              Keyword.put_new(opts, :session_id, Map.get(session, :id)),
              window
            )

          _ ->
            run_window(window, needle, opts)
        end
    end
  end

  @passage_before 240
  @passage_after 640
  @asked_chars 280
  @asked_ms 300

  @doc """
  More of a match than its `snippet`, for a reader who has not opened it: the `text` around the
  words of `query` in `message`, with its line breaks, and who wrote it as `by`: `:person`,
  or `:agent`, which a reply always is.
  """
  @spec passage(map(), String.t()) :: %{text: String.t(), by: :person | :agent}
  def passage(%{role: role, text: text} = message, query) do
    prose = prose(role, text, false) || text
    {at, length} = Words.find(prose, Words.new(query)) || {0, 0}
    %{text: around(prose, at, length, @passage_before, @passage_after), by: by(message)}
  end

  defp by(%{role: :user, text: text}), do: with({writer, _words} <- Said.by(text), do: writer)
  defp by(_reply), do: :agent

  @doc """
  The start of what the owner asked before the reply that `match` found in `session`, or nil
  when an agent asked it, when it is not found within 300 ms, or when `:keep` holds it back.
  """
  @spec asked(Session.t(), match(), keyword()) :: String.t() | nil
  def asked(%Session{} = session, %{message: %{role: :assistant}} = match, opts) do
    before = [
      session_id: session.id,
      prompts: true,
      keep: &(&1.role == :user and earlier?(&1[:at], match.message[:at])),
      to: match[:offset],
      max: 1,
      positions: false,
      deliveries: opts[:deliveries],
      budget_ms: min(@asked_ms, opts[:budget_ms] || @asked_ms)
    ]

    with %{matches: [%{message: prompt} | _]} <- run(session, "prompt", before),
         true <- opts[:keep] == nil or opts[:keep].(prompt),
         {:person, _words} <- Said.by(prompt.text) do
      words = shown(:user, prose(:user, prompt.text, false))
      around(words, 0, 0, 0, @asked_chars)
    else
      _none -> nil
    end
  end

  def asked(_session, _match, _opts), do: nil

  defp earlier?(one, other) when is_binary(one) and is_binary(other) do
    with {:ok, one, _} <- DateTime.from_iso8601(one),
         {:ok, other, _} <- DateTime.from_iso8601(other),
         do: DateTime.compare(one, other) != :gt,
         else: (_unknown -> true)
  end

  defp earlier?(_unknown, _other), do: true

  defp run_for_session(session, query, opts, fallback_window) do
    case String.trim(query) do
      "" ->
        %{matches: [], more?: false, resolve: nil}

      needle ->
        pointer = effective_pointer(session)

        case fast_search(session.harness, pointer, needle, opts) do
          {:ok, result} ->
            result

          :fallback when is_function(fallback_window, 1) ->
            run_window(fallback_window, needle, opts)

          :fallback ->
            %{matches: [], more?: false, resolve: nil}
        end
    end
  end

  defp run_window(window, needle, opts) do
    find = finder(needle, opts)
    max = Keyword.get(opts, :max, @max)
    deadline = deadline(opts)

    walk(
      window,
      nil,
      %{
        find: find,
        id: opts[:session_id],
        max: max,
        deadline: deadline,
        deliveries: opts[:deliveries],
        keep: opts[:keep],
        resolve: nil
      },
      0,
      []
    )
  end

  defp walk(window, cursor, ctx, seen, acc) do
    page = window.(cursor)
    {images, ctx} = image_prompts(page.messages, ctx)
    {found, seen} = scan(page, ctx, seen, images)
    acc = Enum.reverse(found, acc)

    cond do
      length(acc) >= ctx.max ->
        %{matches: acc |> Enum.reverse() |> Enum.take(ctx.max), more?: true, resolve: ctx.resolve}

      page.cursor == nil ->
        %{matches: Enum.reverse(acc), more?: false, resolve: ctx.resolve}

      now() >= ctx.deadline ->
        %{matches: Enum.reverse(acc), more?: true, resolve: ctx.resolve}

      true ->
        walk(window, page.cursor, ctx, seen, acc)
    end
  end

  ## Fast raw-line prefiltered search

  defp fast_search(:claude, pointer, needle, opts) do
    with {:ok, path} <- Claude.locate(pointer) do
      {:ok, fast_jsonl_search(:claude, path, needle, opts, &claude_prose_from_line/2)}
    else
      _ -> :fallback
    end
  end

  defp fast_search(:codex, pointer, needle, opts) do
    with {:ok, path} <- Codex.locate(pointer) do
      {:ok, fast_jsonl_search(:codex, path, needle, opts, &codex_prose_from_line/2)}
    else
      _ -> :fallback
    end
  end

  defp fast_search(:grok, pointer, needle, opts) do
    with {:ok, path} <- GrokStore.locate(pointer) do
      {:ok, fast_grok_search(path, pointer["id"] || "grok", needle, opts)}
    else
      _ -> :fallback
    end
  end

  defp fast_search(:antigravity, pointer, needle, opts) do
    with {:ok, path} <- AgyStore.locate(pointer) do
      if String.ends_with?(path, ".jsonl") do
        id = pointer["id"] || "agy"

        {:ok,
         fast_jsonl_search(
           :antigravity,
           path,
           needle,
           opts,
           &agy_jsonl_prose_from_line(&1, &2, id)
         )}
      else
        {:ok, fast_agy_sqlite_search(pointer, needle, opts)}
      end
    else
      _ -> :fallback
    end
  end

  defp fast_search(_harness, _pointer, _needle, _opts), do: :fallback

  defp fast_jsonl_search(harness, path, needle, opts, decode_prose) do
    find = finder(needle, opts)
    raw_match? = raw_matcher(needle, opts)
    max = Keyword.get(opts, :max, @max)
    deadline = deadline(opts)

    ctx = %{
      find: find,
      id: opts[:session_id],
      max: max,
      deadline: deadline,
      deliveries: opts[:deliveries],
      keep: opts[:keep],
      to: opts[:to],
      resolve: nil
    }

    case scan_jsonl_raw_backward(path, raw_match?, decode_prose, ctx) do
      {:ok, [], more?, resolve} ->
        %{matches: [], more?: more?, resolve: resolve}

      {:ok, raw_hits, more?, resolve} ->
        offsets =
          with true <- Keyword.get(opts, :positions, true),
               {:ok, _size, tuple} <- OffsetIndex.prompts(harness, path) do
            tuple
          else
            _ -> {}
          end

        matches =
          raw_hits
          |> Enum.map(fn {offset, msg, snippet} ->
            {prompt_index, cursor} = offset_position(offsets, offset)

            %{
              session_id: ctx.id,
              cursor: cursor,
              prompt_index: prompt_index,
              entry_dom_id: dom_id(msg),
              snippet: snippet,
              message: Map.take(msg, [:message_id, :role, :text, :at]),
              offset: offset,
              _dedupe:
                if(harness == :codex,
                  do: {prompt_index, msg.role, String.trim(msg.text)},
                  else: msg.message_id
                )
            }
          end)
          |> Enum.uniq_by(& &1._dedupe)
          |> Enum.map(&Map.delete(&1, :_dedupe))
          |> Enum.take(max)

        %{matches: matches, more?: more?, resolve: resolve}

      {:error, _} ->
        failed()
    end
  end

  defp scan_jsonl_raw_backward(path, raw_match?, decode_prose, ctx) do
    with {:ok, file} <- :file.open(path, [:read, :raw, :binary]),
         {:ok, size} <- :file.position(file, :eof) do
      try do
        state = %{
          hits: [],
          hit_count: 0,
          seen_ids: MapSet.new(),
          ctx: ctx,
          more?: false
        }

        final = raw_chunks_backward(file, ctx.to || size, [], raw_match?, decode_prose, state)
        {:ok, Enum.reverse(final.hits), final.more?, final.ctx.resolve}
      after
        :file.close(file)
      end
    end
  end

  defp raw_chunks_backward(_file, 0, carry, raw_match?, decode_prose, state) do
    case carry do
      [] ->
        state

      _ ->
        line = IO.iodata_to_binary(carry)
        process_raw_line(line, 0, raw_match?, decode_prose, state)
    end
  end

  defp raw_chunks_backward(file, stop, carry, raw_match?, decode_prose, state) do
    cond do
      state.hit_count >= state.ctx.max ->
        %{state | more?: true}

      now() >= state.ctx.deadline ->
        %{state | more?: true}

      true ->
        start = max(0, stop - @chunk_size)
        len = stop - start

        case :file.pread(file, start, len) do
          {:ok, chunk} when byte_size(chunk) == len ->
            # A line longer than a chunk is tested once, when its start is read.
            whole_line? = start == 0 or :binary.match(chunk, "\n") != :nomatch

            if whole_line? and raw_match?.(IO.iodata_to_binary([chunk | carry])) do
              [first | rest] = :binary.split(chunk, "\n", [:global])

              case Enum.reverse(rest) do
                [] ->
                  raw_chunks_backward(
                    file,
                    start,
                    [first | carry],
                    raw_match?,
                    decode_prose,
                    state
                  )

                [last | lines] ->
                  last_line =
                    if carry == [], do: last, else: IO.iodata_to_binary([last | carry])

                  end_pos = stop + IO.iodata_length(carry)

                  state =
                    process_raw_lines(
                      [last_line | lines],
                      end_pos,
                      raw_match?,
                      decode_prose,
                      state
                    )

                  raw_chunks_backward(file, start, [first], raw_match?, decode_prose, state)
              end
            else
              # Skip the entire 256 KiB chunk without splitting lines; only keep the
              # leading partial line before the first newline for the preceding chunk.
              case :binary.match(chunk, "\n") do
                {nl, 1} ->
                  first = binary_part(chunk, 0, nl)
                  raw_chunks_backward(file, start, [first], raw_match?, decode_prose, state)

                :nomatch ->
                  raw_chunks_backward(
                    file,
                    start,
                    [chunk | carry],
                    raw_match?,
                    decode_prose,
                    state
                  )
              end
            end

          _ ->
            state
        end
    end
  end

  defp process_raw_lines([], _stop, _raw_match?, _decode_prose, state), do: state

  defp process_raw_lines([line | rest], stop, raw_match?, decode_prose, state) do
    if state.hit_count >= state.ctx.max do
      %{state | more?: true}
    else
      line_start = stop - byte_size(line)
      state = process_raw_line(line, line_start, raw_match?, decode_prose, state)
      process_raw_lines(rest, line_start - 1, raw_match?, decode_prose, state)
    end
  end

  defp process_raw_line("", _offset, _raw_match?, _decode_prose, state), do: state

  defp process_raw_line(line, offset, raw_match?, decode_prose, state) do
    if raw_match?.(line) do
      case decode_prose.(line, offset) do
        nil ->
          state

        msg ->
          record_prose_hit(msg, offset, state)
      end
    else
      state
    end
  end

  defp record_prose_hit(msg, offset, state) do
    id = msg.message_id

    if MapSet.member?(state.seen_ids, id) do
      state
    else
      {images, ctx} = image_prompts([msg], state.ctx)

      case match(msg, ctx, images) do
        nil ->
          %{state | ctx: ctx}

        snippet ->
          %{
            state
            | hits: [{offset, msg, snippet} | state.hits],
              hit_count: state.hit_count + 1,
              seen_ids: MapSet.put(state.seen_ids, id),
              ctx: ctx
          }
      end
    end
  end

  # A tool's output often holds the words too, and it is most of a transcript. A
  # quote inside a text is escaped, so this key stands only in a real result, and
  # one without a text block has no prose.
  defp claude_prose_from_line(line, offset) do
    if :binary.match(line, ~s("tool_use_id":)) != :nomatch and
         :binary.match(line, ~s("text")) == :nomatch,
       do: nil,
       else: claude_prose(line, offset)
  end

  defp claude_prose(line, _offset) do
    case Claude.decode(line) do
      %{"isSidechain" => true} ->
        nil

      %{"isMeta" => true} ->
        nil

      %{"isCompactSummary" => true} ->
        nil

      %{"type" => "user", "uuid" => id, "message" => %{"content" => content}} = record
      when is_binary(id) ->
        text = claude_user_text(content)

        if text != "" and not Regex.match?(@wake, String.trim(text)) do
          %{message_id: id, role: :user, text: text, at: record["timestamp"]}
        end

      %{"type" => "assistant", "message" => %{"id" => id, "content" => blocks}} = record
      when is_binary(id) and is_list(blocks) ->
        text =
          blocks
          |> Enum.flat_map(fn
            %{"type" => "text", "text" => t} when is_binary(t) -> [t]
            _ -> []
          end)
          |> Enum.join("\n\n")

        if text != "" do
          %{message_id: id, role: :assistant, text: text, at: record["timestamp"]}
        end

      _ ->
        nil
    end
  end

  defp claude_user_text(text) when is_binary(text), do: text

  defp claude_user_text(blocks) when is_list(blocks) do
    if Ontic.Attachments.image_sources(blocks) != [] do
      for(%{"type" => "text", "text" => t} <- blocks, is_binary(t), do: t) |> Enum.join("\n")
    else
      ""
    end
  end

  defp claude_user_text(_), do: ""

  defp codex_prose_from_line(line, offset) do
    cond do
      :binary.match(line, ~s("item_completed")) != :nomatch and
          (:binary.match(line, ~s("UserMessage")) != :nomatch or
             :binary.match(line, ~s("AgentMessage")) != :nomatch) ->
        case Jason.decode(line) do
          {:ok,
           %{
             "type" => "event_msg",
             "payload" => %{
               "type" => "item_completed",
               "item" => %{"type" => "UserMessage", "id" => id} = item
             }
           } = rec} ->
            text = codex_texts(item["content"])

            if text != "" do
              %{
                message_id: id,
                role: :user,
                text: text,
                at: rec["timestamp"],
                codex_dedupe_key: {:user, String.trim(text)}
              }
            end

          {:ok,
           %{
             "type" => "event_msg",
             "payload" => %{
               "type" => "item_completed",
               "item" => %{"type" => "AgentMessage", "id" => id} = item
             }
           } = rec} ->
            text = codex_texts(item["content"])

            if text != "" do
              %{
                message_id: id,
                role: :assistant,
                text: text,
                at: rec["timestamp"],
                codex_dedupe_key: {:assistant, String.trim(text)}
              }
            end

          _ ->
            nil
        end

      :binary.match(line, ~s("response_item")) != :nomatch and
          :binary.match(line, ~s("message")) != :nomatch ->
        case Jason.decode(line) do
          {:ok,
           %{
             "type" => "response_item",
             "payload" => %{"type" => "message", "role" => role, "content" => content} = payload
           } = rec}
          when role in ["user", "assistant"] ->
            text = codex_texts(content)
            trimmed = String.trim(text)

            cond do
              trimmed == "" ->
                nil

              role == "user" and String.starts_with?(trimmed, @codex_injected) ->
                nil

              true ->
                role_atom = if role == "user", do: :user, else: :assistant
                prefix = if role == "user", do: "codex-u-", else: "codex-a-"

                id =
                  case payload["id"] do
                    v when is_binary(v) and v != "" -> v
                    _ -> "#{prefix}#{offset}"
                  end

                %{
                  message_id: id,
                  role: role_atom,
                  text: text,
                  at: rec["timestamp"],
                  codex_dedupe_key: {role_atom, trimmed}
                }
            end

          _ ->
            nil
        end

      true ->
        nil
    end
  end

  defp codex_texts(text) when is_binary(text), do: text

  defp codex_texts(blocks) when is_list(blocks) do
    blocks
    |> Enum.flat_map(fn
      %{"text" => t} when is_binary(t) -> [t]
      _ -> []
    end)
    |> Enum.join("\n")
  end

  defp codex_texts(_), do: ""

  defp agy_jsonl_prose_from_line(line, offset, session_id) do
    if :binary.match(line, @agy_prose_pat) != :nomatch do
      case Jason.decode(line) do
        {:ok, %{"type" => "USER_INPUT"} = map} ->
          if map["source"] != "SYSTEM_SDK" do
            text =
              map["content"]
              |> plain_text()
              |> then(&Regex.replace(@additional_meta, &1, ""))
              |> String.trim()

            if text != "" do
              %{
                message_id: "#{session_id}:#{map["step_index"] || offset}",
                role: :user,
                text: text,
                at: map["created_at"]
              }
            end
          end

        {:ok, %{"type" => "PLANNER_RESPONSE"} = map} ->
          if map["source"] != "SYSTEM_SDK" do
            {text, _made_up} = AgyStore.jsonl_reply(map)

            if String.trim(text) != "" do
              %{
                message_id: "#{session_id}:#{map["step_index"] || offset}",
                role: :assistant,
                text: text,
                at: map["created_at"]
              }
            end
          end

        _ ->
          nil
      end
    end
  end

  defp plain_text(text) when is_binary(text), do: text

  defp plain_text(blocks) when is_list(blocks) do
    blocks
    |> Enum.flat_map(fn
      %{"text" => t} when is_binary(t) -> [t]
      _ -> []
    end)
    |> Enum.join("\n")
  end

  defp plain_text(_), do: ""

  # Grok streams assistant text across multiple `agent_message_chunk` lines, so
  # prefilter by skipping all non-prose lines (tools, thoughts, notices) before
  # JSON decoding, then fold only prose chunks per turn span newest-first.
  defp fast_grok_search(path, session_id, needle, opts) do
    find = finder(needle, opts)
    max = Keyword.get(opts, :max, @max)
    deadline = deadline(opts)

    ctx = %{
      find: find,
      id: opts[:session_id],
      max: max,
      deadline: deadline,
      deliveries: opts[:deliveries],
      keep: opts[:keep],
      resolve: nil
    }

    with {:ok, size, offsets} <- OffsetIndex.prompts(:grok, path),
         {:ok, file} <- :file.open(path, [:read, :raw, :binary]) do
      try do
        total = tuple_size(offsets)
        scan_grok_pages(file, size, offsets, total, total, session_id, ctx, [])
      after
        :file.close(file)
      end
    else
      _ -> failed()
    end
  end

  defp scan_grok_pages(_file, _size, _offsets, _total, 0, _sid, ctx, acc) do
    %{matches: Enum.reverse(acc), more?: false, resolve: ctx.resolve}
  end

  defp scan_grok_pages(file, size, offsets, total, page_end, sid, ctx, acc) do
    cond do
      length(acc) >= ctx.max ->
        %{matches: acc |> Enum.reverse() |> Enum.take(ctx.max), more?: true, resolve: ctx.resolve}

      now() >= ctx.deadline ->
        %{matches: Enum.reverse(acc), more?: true, resolve: ctx.resolve}

      true ->
        page_start = max(0, page_end - 10)
        start_byte = elem(offsets, page_start) |> elem(0)
        end_byte = if page_end < total, do: elem(offsets, page_end) |> elem(0), else: size
        cursor = if page_start > 0, do: start_byte, else: nil

        messages = read_grok_prose_span(file, start_byte, end_byte, sid)
        {images, ctx} = image_prompts(messages, ctx)
        seen_before = total - page_end
        page = %{messages: messages, cursor: cursor}
        {found, _seen} = scan(page, ctx, seen_before, images)
        acc = Enum.reverse(found, acc)
        scan_grok_pages(file, size, offsets, total, page_start, sid, ctx, acc)
    end
  end

  defp read_grok_prose_span(file, start_byte, end_byte, sid) do
    len = max(end_byte - start_byte, 0)

    if len == 0 do
      []
    else
      case :file.pread(file, start_byte, min(len, @window_limit)) do
        {:ok, bytes} ->
          if :binary.match(bytes, @grok_prose_pat) == :nomatch do
            []
          else
            {records, _off} =
              bytes
              |> :binary.split("\n", [:global])
              |> Enum.reduce({[], start_byte}, fn line, {acc, off} ->
                next_off = off + byte_size(line) + 1

                if :binary.match(line, @grok_prose_pat) != :nomatch do
                  case GrokStore.decode_line(line, off) do
                    nil -> {acc, next_off}
                    record -> {[record | acc], next_off}
                  end
                else
                  {acc, next_off}
                end
              end)

            records |> Enum.reverse() |> GrokStore.fold(sid)
          end

        _ ->
          []
      end
    end
  end

  # Antigravity SQLite: single query fetching ONLY prompt (14) and reply (15)
  # steps newest-first, skipping all tool BLOBs.
  defp fast_agy_sqlite_search(pointer, needle, opts) do
    find = finder(needle, opts)
    max = Keyword.get(opts, :max, @max)
    deadline = deadline(opts)
    # An atom sorts after every number, so :infinity takes the longest wait.
    timeout = opts |> Keyword.get(:budget_ms, @budget_ms) |> max(500) |> min(@store_ms)

    ctx = %{
      find: find,
      id: opts[:session_id],
      max: max,
      deadline: deadline,
      deliveries: opts[:deliveries],
      keep: opts[:keep],
      resolve: nil
    }

    case AgyStore.search_prose(pointer, timeout) do
      {:ok, prose_desc} ->
        prompt_steps =
          for %{role: :user, step_idx: idx} <- prose_desc do
            idx
          end
          |> Enum.reverse()
          |> List.to_tuple()

        total = tuple_size(prompt_steps)

        {hits, more?, ctx} =
          Enum.reduce_while(prose_desc, {[], false, ctx, 0}, fn msg, {acc, _more, ctx, seen} ->
            cond do
              length(acc) >= ctx.max ->
                {:halt, {acc, true, ctx}}

              now() >= ctx.deadline ->
                {:halt, {acc, true, ctx}}

              true ->
                seen = if msg.role == :user, do: seen + 1, else: seen
                turn = if msg.role == :user, do: seen, else: seen + 1
                {images, ctx} = image_prompts([msg], ctx)

                case match(msg, ctx, images) do
                  nil ->
                    {:cont, {acc, false, ctx, seen}}

                  snippet ->
                    cursor = agy_page_cursor(prompt_steps, total, turn)

                    hit = %{
                      session_id: ctx.id,
                      cursor: cursor,
                      prompt_index: turn,
                      entry_dom_id: dom_id(msg),
                      snippet: snippet,
                      message: Map.take(msg, [:message_id, :role, :text, :at])
                    }

                    {:cont, {[hit | acc], false, ctx, seen}}
                end
            end
          end)
          |> case do
            {acc, more?, ctx, _seen} -> {acc, more?, ctx}
            {acc, more?, ctx} -> {acc, more?, ctx}
          end

        %{matches: Enum.reverse(hits), more?: more?, resolve: ctx.resolve}

      {:error, _} ->
        failed()
    end
  end

  defp agy_page_cursor(_steps, 0, _turn), do: nil

  defp agy_page_cursor(steps, total, turn) do
    page_num = div(max(turn - 1, 0), 10)
    start_i = max(0, total - (page_num + 1) * 10)
    if start_i > 0, do: elem(steps, start_i), else: nil
  end

  # Binary search in sorted prompt offsets tuple `{{offset, len}, ...}` to find
  # the 1-based reverse `prompt_index` and 10-turn page `cursor`.
  defp offset_position({}, _offset), do: {1, nil}

  defp offset_position(offsets, offset) do
    total = tuple_size(offsets)
    idx = find_prompt_index(offsets, offset, 0, total - 1, 0)
    prompt_index = total - idx
    page_num = div(prompt_index - 1, 10)
    start_i = max(0, total - (page_num + 1) * 10)
    cursor = if start_i > 0, do: elem(offsets, start_i) |> elem(0), else: nil
    {prompt_index, cursor}
  end

  defp find_prompt_index(_offsets, _target, low, high, best) when low > high, do: best

  defp find_prompt_index(offsets, target, low, high, best) do
    mid = div(low + high, 2)
    {start_byte, _len} = elem(offsets, mid)

    if start_byte <= target do
      find_prompt_index(offsets, target, mid + 1, high, mid)
    else
      find_prompt_index(offsets, target, low, mid - 1, best)
    end
  end

  # Where a text holds the needle, as Find in this thread takes it, or with
  # `:words` as search does, each word whole or the start of one.
  defp finder(needle, opts) do
    cond do
      opts[:prompts] ->
        fn _any -> {0, 0} end

      opts[:words] ->
        words = Words.new(needle)
        &Words.find(&1, words)

      true ->
        regex = Regex.compile!(Regex.escape(needle), "iu")

        fn text ->
          with [at] <- Regex.run(regex, text, return: :index), do: at
        end
    end
  end

  # Each part of each word must stand somewhere in the bytes.
  defp raw_matcher(needle, opts) do
    if opts[:prompts],
      do: &(:binary.match(&1, @prompt_lines) != :nomatch),
      else: words_matcher(needle, opts)
  end

  defp words_matcher(needle, opts) do
    parts = if opts[:words], do: Enum.flat_map(Words.new(needle).words, & &1.runs), else: []

    case Enum.uniq(parts) do
      [] ->
        raw_matcher(needle)

      parts ->
        matchers = Enum.map(parts, &raw_matcher/1)
        fn bytes -> Enum.all?(matchers, & &1.(bytes)) end
    end
  end

  # Fast raw-byte prefilter matching either the plain needle or its JSON-escaped
  # form (so strings containing quotes/backslashes/newlines still match raw lines).
  defp raw_matcher(needle) do
    escaped = needle |> Jason.encode!() |> String.slice(1..-2//1)
    forms = Enum.uniq([needle, escaped])

    pattern = forms |> Enum.map_join("|", &any_case/1) |> Regex.compile!("i")
    &Regex.match?(pattern, &1)
  end

  # The pattern reads bytes, since a chunk may start inside a letter, so it folds the
  # case of ASCII alone. Every other letter is spelled out in both.
  defp any_case(text) do
    for letter <- String.codepoints(text), into: "" do
      if byte_size(letter) == 1,
        do: Regex.escape(letter),
        else: "(?:" <> Enum.map_join(cases(letter), "|", &Regex.escape/1) <> ")"
    end
  end

  defp cases(letter) when letter in ~w(σ ς Σ), do: ~w(σ ς Σ)
  defp cases(letter) when letter in ~w(ß ẞ), do: ~w(ß ẞ)
  defp cases(letter), do: Enum.uniq([letter, String.downcase(letter), String.upcase(letter)])

  # A page's matches, newest first, and the prompts counted back so far. A
  # reply belongs to the prompt above it, which the walk back meets next.
  defp scan(%{messages: messages, cursor: cursor}, ctx, seen, images) do
    messages
    |> Enum.reverse()
    |> Enum.reduce({[], seen}, fn message, {found, count} ->
      starts? = message.role == :user and not is_map_key(message, :mid_turn)
      count = if starts?, do: count + 1, else: count
      turn = if starts?, do: count, else: count + 1

      case match(message, ctx, images) do
        nil ->
          {found, count}

        snippet ->
          found = [
            %{
              session_id: ctx.id,
              cursor: cursor,
              prompt_index: turn,
              entry_dom_id: dom_id(message),
              snippet: snippet,
              message: Map.take(message, [:message_id, :role, :text, :at])
            }
            | found
          ]

          {found, count}
      end
    end)
    |> then(fn {found, count} -> {Enum.reverse(found), count} end)
  end

  # Harness logs omit attachments. Resolve only possible annotations in the inbox.
  defp image_prompts(messages, ctx) do
    candidates =
      for %{role: :user, text: text} = message <- messages,
          is_binary(text),
          Ontic.Composer.annotation?(String.replace(text, @context, "")),
          do: message

    {prompts, ctx} =
      if candidates != [] && ctx.deliveries do
        resolve = ctx.resolve || ctx.deliveries.()
        {resolve.(candidates), %{ctx | resolve: resolve}}
      else
        {candidates, ctx}
      end

    images =
      for prompt <- prompts,
          Enum.any?(prompt[:attachments] || [], &Ontic.Attachments.image?/1),
          into: MapSet.new(),
          do: prompt.message_id

    {images, ctx}
  end

  defp match(%{role: role, text: text, message_id: id} = message, ctx, images)
       when role in [:user, :assistant] and is_binary(text) and is_binary(id) do
    with text when is_binary(text) <- prose(role, text, MapSet.member?(images, id)),
         {at, length} <- ctx.find.(text),
         true <- ctx.keep == nil or ctx.keep.(message),
         do: snippet(text, at, length),
         else: (_no_match -> nil)
  end

  defp match(_message, _ctx, _images), do: nil

  # What Ontic or the harness wrote as the user is no prompt.
  defp prose(:assistant, text, _image?), do: text

  defp prose(:user, text, image?) do
    with {_writer, words} <- Said.by(text),
         do: if(image?, do: shown(:user, words), else: String.replace(words, @context, ""))
  end

  @doc "Visible prose for a prompt with screenshot details or an assistant reply."
  @spec shown(:user | :assistant, String.t()) :: String.t()
  def shown(:user, text) do
    {_, prose} = Ontic.Composer.split_context(String.replace(text, @context, ""))
    prose
  end

  def shown(_role, text), do: text

  defp dom_id(%{role: :user, message_id: id}), do: "entry-you-s-" <> id
  defp dom_id(%{message_id: id}), do: "entry-msg-" <> id

  # The words around a match on one line, cut at the edges with an ellipsis.
  defp snippet(text, at, length) do
    text
    |> around(at, length, @snippet_before, @snippet_after)
    |> String.replace(~r/\s+/u, " ")
  end

  defp around(text, at, length, before, rest) do
    from = max(at - before, 0)
    to = min(at + length + rest, byte_size(text))

    body =
      text
      |> binary_part(from, to - from)
      |> valid()
      |> String.trim()
      |> hide_secret_paths()

    Enum.join([if(from > 0, do: "…"), body, if(to < byte_size(text), do: "…")])
  end

  # A cut can land inside a character; drop the broken bytes at either end.
  defp valid(binary) do
    binary
    |> String.chunk(:valid)
    |> Enum.filter(&String.valid?/1)
    |> Enum.join()
  end

  defp hide_secret_paths(text) do
    Regex.replace(@path, text, fn path ->
      if Ontic.Tools.Thread.secret?(path), do: "[hidden]", else: path
    end)
  end

  @doc """
  The newest pages of `window` back to the one whose cursor is `target`,
  merged into one page: its messages in order, the oldest page's cursor,
  and the prompts of all of them. A nil target reads back to the oldest
  page. It reads at most 200 pages.
  """
  @spec window_to(window(), term()) :: page()
  def window_to(window, target) when is_function(window, 1),
    do: window_to(window, target, nil, [], @window_pages)

  defp window_to(window, target, cursor, pages, left) do
    page = window.(cursor)
    pages = [page | pages]

    if page.cursor == nil or left <= 1 or (target != nil and page.cursor <= target),
      do: merge(pages),
      else: window_to(window, target, page.cursor, pages, left - 1)
  end

  @doc """
  The newest pages of `window` back until `done?` holds for them merged
  into one page, as `window_to/2` merges them, or to the oldest page. Runs in
  O(N) by prepending each newly fetched older page onto the accumulated list
  instead of re-flattening all prior pages on every step. Reads at most 200 pages.
  """
  @spec window_until(window(), (page() -> boolean())) :: page()
  def window_until(window, done?) when is_function(window, 1) and is_function(done?, 1),
    do: window_until(window, done?, nil, [], 0, @window_pages)

  defp window_until(window, done?, cursor, acc_messages, acc_prompts, left) do
    page = window.(cursor)
    messages = page.messages ++ acc_messages
    prompts = Map.get(page, :prompts, 0) + acc_prompts
    merged = page |> Map.put(:messages, messages) |> Map.put(:prompts, prompts)

    if page.cursor == nil or left <= 1 or done?.(merged),
      do: merged,
      else: window_until(window, done?, page.cursor, messages, prompts, left - 1)
  end

  @doc """
  Loads a bounded bidirectional window (~20 turns by default: `radius: 10`
  before and `radius: 10` after) centered on `target`, without loading every
  intermediate turn up to the live tail.

  `source` may be a `%Session{}` (or `%{harness:, pointer:}` map) for O(1)
  indexed seeking via `OffsetIndex`, or a `window/1` page function.

  `target` may be:
    * `{:turn, n}` — 1-based chronological turn number from start of session;
    * `{:prompt_index, k}` — 1-based reverse index from newest prompt (as
      returned by `run/3`);
    * `{:cursor, cursor}` or a raw cursor integer / `nil`;
    * a match map from `run/3` (`%{prompt_index: k}` or `%{cursor: c}`).

  Options:
    * `:radius` — turns before and after target (default `10`, ~20 turns total)
    * `:before` — turns before target (default `:radius`)
    * `:after` — turns after target (default `:radius`)
    * `:by` — `:turn | :prompt_index | :cursor` when passing a bare integer target

  Returns a page map with `:messages`, `:cursor` (older), `:newer_cursor` (newer,
  nil at live tail), `:has_newer?`, `:prompts`, `:before`, `:after`,
  `:total_prompts`, and `:target_turn`.
  """
  @spec centered_window(Session.t() | map() | window(), term(), keyword()) :: map()
  def centered_window(source, target, opts \\ [])

  def centered_window(%Session{} = session, target, opts) do
    centered_for_pointer(session.harness, effective_pointer(session), target, opts)
  end

  def centered_window(%{harness: harness, pointer: pointer} = source, target, opts)
      when harness in [:claude, :codex, :grok, :antigravity] and is_map(pointer) do
    centered_for_pointer(harness, effective_pointer(source), target, opts)
  end

  def centered_window(window, target, opts) when is_function(window, 1) do
    centered_from_window(window, target, opts)
  end

  @doc """
  Reads the next forward page of turns starting at `newer_cursor` (returned by
  `centered_window/3`), advancing toward the live tail by `:count` turns
  (default `10`). Returns the same page shape as `centered_window/3`.
  """
  @spec window_after(Session.t() | map(), term(), keyword()) :: map()
  def window_after(source, newer_cursor, opts \\ [])

  def window_after(_source, nil, _opts), do: empty_centered()

  def window_after(%Session{} = session, newer_cursor, opts) do
    window_after_pointer(session.harness, effective_pointer(session), newer_cursor, opts)
  end

  def window_after(%{harness: harness, pointer: pointer} = source, newer_cursor, opts)
      when harness in [:claude, :codex, :grok, :antigravity] and is_map(pointer) do
    window_after_pointer(harness, effective_pointer(source), newer_cursor, opts)
  end

  @doc "How many prompts the session stores."
  @spec prompt_total(Session.t()) :: non_neg_integer()
  def prompt_total(%Session{harness: harness} = session) do
    with {:ok, path} <- locate_store(harness, effective_pointer(session)),
         {:ok, _size, offsets} <- OffsetIndex.prompts(harness, path) do
      tuple_size(offsets)
    else
      _ -> 0
    end
  end

  @doc """
  The prompts at `places`, 1-based from the start of the session, each read alone and none of
  the turns between them. A prompt longer than 4 MB, such as one with large pictures, is left
  out.
  """
  @spec prompts_at(Session.t(), [pos_integer()]) :: %{pos_integer() => map()}
  def prompts_at(%Session{harness: harness} = session, places) do
    pointer = effective_pointer(session)

    with {:ok, path} <- locate_store(harness, pointer),
         {:ok, _size, offsets} <- OffsetIndex.prompts(harness, path) do
      for place <- places,
          place in 1..tuple_size(offsets)//1,
          {:ok, messages} <- [read_prompt(harness, pointer, elem(offsets, place - 1))],
          message = Enum.find(messages, &(&1.role == :user)),
          into: %{},
          do: {place, message}
    else
      _ -> %{}
    end
  end

  defp read_prompt(harness, pointer, {start, length}) when length <= @prompt_limit,
    do: read_slice(harness, pointer, start, start + length)

  defp read_prompt(_harness, _pointer, {_start, _length}), do: :too_long
  defp read_prompt(:antigravity, pointer, step), do: AgyStore.read_range(pointer, step, step + 1)

  defp centered_for_pointer(harness, pointer, target, opts) do
    with {:ok, path} <- locate_store(harness, pointer),
         {:ok, size, offsets} <- OffsetIndex.prompts(harness, path) do
      total = tuple_size(offsets)

      if total == 0 do
        empty_centered()
      else
        radius = Keyword.get(opts, :radius, @default_radius)
        before_n = Keyword.get(opts, :before, radius)
        after_n = Keyword.get(opts, :after, radius)
        sqlite_agy? = harness == :antigravity and not String.ends_with?(path, ".jsonl")

        idx = resolve_target_index(offsets, total, target, opts, sqlite_agy?)
        start_idx = max(0, idx - before_n)
        end_idx = min(total - 1, idx + after_n)

        read_indexed_slice(
          harness,
          pointer,
          offsets,
          size,
          total,
          start_idx,
          end_idx,
          idx + 1,
          sqlite_agy?
        )
      end
    else
      _ -> empty_centered()
    end
  end

  defp window_after_pointer(harness, pointer, newer_cursor, opts) do
    with {:ok, path} <- locate_store(harness, pointer),
         {:ok, size, offsets} <- OffsetIndex.prompts(harness, path) do
      total = tuple_size(offsets)
      count = Keyword.get(opts, :count, 10)
      sqlite_agy? = harness == :antigravity and not String.ends_with?(path, ".jsonl")

      if total == 0 do
        empty_centered()
      else
        start_idx =
          find_cursor_index(offsets, newer_cursor, total, sqlite_agy?)
          |> min(total - 1)
          |> max(0)

        end_idx = min(total - 1, start_idx + max(count - 1, 0))

        read_indexed_slice(
          harness,
          pointer,
          offsets,
          size,
          total,
          start_idx,
          end_idx,
          start_idx + 1,
          sqlite_agy?
        )
      end
    else
      _ -> empty_centered()
    end
  end

  defp read_indexed_slice(
         :antigravity,
         pointer,
         offsets,
         _size,
         total,
         start_idx,
         end_idx,
         target_turn,
         true
       ) do
    from_step = elem(offsets, start_idx)
    next_step = if end_idx + 1 < total, do: elem(offsets, end_idx + 1), else: nil

    case AgyStore.read_range(pointer, from_step, next_step) do
      {:ok, msgs} ->
        %{
          messages: msgs,
          cursor: if(start_idx > 0, do: from_step, else: nil),
          newer_cursor: next_step,
          has_newer?: next_step != nil,
          prompts: end_idx - start_idx + 1,
          before: start_idx,
          after: total - 1 - end_idx,
          total_prompts: total,
          target_turn: target_turn
        }

      _ ->
        empty_centered()
    end
  end

  defp read_indexed_slice(
         harness,
         pointer,
         offsets,
         size,
         total,
         start_idx,
         end_idx,
         target_turn,
         false
       ) do
    {start_idx, end_idx, start_byte, end_byte} =
      cap_byte_slice(offsets, size, total, start_idx, end_idx, target_turn - 1)

    case read_slice(harness, pointer, start_byte, end_byte) do
      {:ok, msgs} ->
        newer_cursor = if end_idx + 1 < total, do: end_byte, else: nil

        %{
          messages: msgs,
          cursor: if(start_idx > 0, do: start_byte, else: nil),
          newer_cursor: newer_cursor,
          has_newer?: newer_cursor != nil,
          prompts: end_idx - start_idx + 1,
          before: start_idx,
          after: total - 1 - end_idx,
          total_prompts: total,
          target_turn: target_turn
        }

      _ ->
        empty_centered()
    end
  end

  defp cap_byte_slice(offsets, size, total, start_idx, end_idx, target_idx) do
    start_byte = elem(offsets, start_idx) |> elem(0)
    end_byte = if end_idx + 1 < total, do: elem(offsets, end_idx + 1) |> elem(0), else: size

    cond do
      end_byte - start_byte <= @window_limit ->
        {start_idx, end_idx, start_byte, end_byte}

      start_idx == target_idx and end_idx == target_idx ->
        {start_idx, end_idx, start_byte, min(end_byte, start_byte + @window_limit)}

      end_idx - target_idx >= target_idx - start_idx and end_idx > target_idx ->
        cap_byte_slice(offsets, size, total, start_idx, end_idx - 1, target_idx)

      start_idx < target_idx ->
        cap_byte_slice(offsets, size, total, start_idx + 1, end_idx, target_idx)

      true ->
        {start_idx, end_idx, start_byte, min(end_byte, start_byte + @window_limit)}
    end
  end

  defp resolve_target_index(_offsets, total, {:turn, n}, _opts, _sqlite?) when is_integer(n),
    do: clamp(n - 1, 0, total - 1)

  defp resolve_target_index(_offsets, total, {:prompt_index, k}, _opts, _sqlite?)
       when is_integer(k),
       do: clamp(total - k, 0, total - 1)

  defp resolve_target_index(_offsets, total, %{prompt_index: k}, _opts, _sqlite?)
       when is_integer(k),
       do: clamp(total - k, 0, total - 1)

  defp resolve_target_index(offsets, total, %{cursor: c}, _opts, sqlite?),
    do: find_cursor_index(offsets, c, total, sqlite?)

  defp resolve_target_index(offsets, total, {:cursor, c}, _opts, sqlite?),
    do: find_cursor_index(offsets, c, total, sqlite?)

  defp resolve_target_index(offsets, total, target, opts, sqlite?) when is_integer(target) do
    case Keyword.get(opts, :by) do
      :turn -> clamp(target - 1, 0, total - 1)
      :prompt_index -> clamp(total - target, 0, total - 1)
      _ -> find_cursor_index(offsets, target, total, sqlite?)
    end
  end

  defp resolve_target_index(_offsets, _total, nil, _opts, _sqlite?), do: 0
  defp resolve_target_index(_offsets, total, _other, _opts, _sqlite?), do: total - 1

  defp find_cursor_index(_offsets, nil, _total, _sqlite?), do: 0

  defp find_cursor_index(offsets, cursor, total, true) when is_integer(cursor) do
    find_step_index(offsets, cursor, 0, total - 1, 0)
  end

  defp find_cursor_index(offsets, cursor, total, false) when is_integer(cursor) do
    find_prompt_index(offsets, cursor, 0, total - 1, 0)
  end

  defp find_cursor_index(_offsets, _cursor, total, _sqlite?), do: total - 1

  defp find_step_index(_steps, _target, low, high, best) when low > high, do: best

  defp find_step_index(steps, target, low, high, best) do
    mid = div(low + high, 2)
    step = elem(steps, mid)

    if step <= target do
      find_step_index(steps, target, mid + 1, high, mid)
    else
      find_step_index(steps, target, low, mid - 1, best)
    end
  end

  # Fallback centered_window over an arbitrary window/1 page function: walks
  # backward until the target page is reached and keeps at most one newer page
  # + target page + one older page (~20-30 turns), dropping intermediate pages.
  defp centered_from_window(window, target, opts) do
    target_cursor =
      case target do
        %{cursor: c} -> c
        {:cursor, c} -> c
        c when is_integer(c) -> c
        nil -> nil
        _ -> nil
      end

    target_prompt_index =
      case target do
        %{prompt_index: k} when is_integer(k) -> k
        {:prompt_index, k} when is_integer(k) -> k
        k when is_integer(k) -> if(opts[:by] == :prompt_index, do: k)
        _ -> nil
      end

    walk_centered(window, nil, nil, 0, target_cursor, target_prompt_index, @window_pages)
  end

  defp walk_centered(window, cursor, prev_page, seen, target_cursor, target_pi, left) do
    page = window.(cursor)
    page_prompts = Map.get(page, :prompts, count_prompts(page.messages))
    next_seen = seen + page_prompts

    hit? =
      cond do
        target_pi != nil -> next_seen >= target_pi
        target_cursor != nil and page.cursor != nil -> page.cursor <= target_cursor
        target_cursor == nil -> page.cursor == nil
        true -> page.cursor == nil
      end

    if hit? or page.cursor == nil or left <= 1 do
      older_page = if page.cursor != nil, do: window.(page.cursor), else: nil

      kept_pages =
        [older_page, page, prev_page]
        |> Enum.reject(&is_nil/1)

      merged = merge(kept_pages)
      has_newer? = prev_page != nil and seen > Map.get(prev_page, :prompts, 0)
      newer_cursor = if has_newer?, do: prev_page.cursor, else: nil

      merged
      |> Map.put(:newer_cursor, newer_cursor)
      |> Map.put(:has_newer?, has_newer?)
      |> Map.put(:after, if(has_newer?, do: seen - Map.get(prev_page, :prompts, 0), else: 0))
      |> Map.put(:target_turn, nil)
    else
      walk_centered(window, page.cursor, page, next_seen, target_cursor, target_pi, left - 1)
    end
  end

  defp count_prompts(messages),
    do: Enum.count(messages, &(&1.role == :user and not is_map_key(&1, :mid_turn)))

  @doc "The file that holds the transcript of a session, or of a map with its `harness`, `pointer` and `external_path`."
  @spec locate(Session.t() | map()) :: {:ok, Path.t()} | {:error, term()}
  def locate(%{harness: harness} = source), do: locate_store(harness, effective_pointer(source))

  defp locate_store(:claude, pointer), do: Claude.locate(pointer)
  defp locate_store(:codex, pointer), do: Codex.locate(pointer)
  defp locate_store(:grok, pointer), do: GrokStore.locate(pointer)
  defp locate_store(:antigravity, pointer), do: AgyStore.locate(pointer)
  defp locate_store(_harness, _pointer), do: {:error, :unsupported}

  defp read_slice(:claude, pointer, from, to), do: Claude.read_slice(pointer, from, to)
  defp read_slice(:codex, pointer, from, to), do: Codex.read_slice(pointer, from, to)
  defp read_slice(:grok, pointer, from, to), do: GrokStore.read_slice(pointer, from, to)
  defp read_slice(:antigravity, pointer, from, to), do: AgyStore.read_range(pointer, from, to)

  defp effective_pointer(%{pointer: pointer, external_path: ext})
       when is_binary(ext) and is_map(pointer),
       do: Map.put_new(pointer, "external_path", ext)

  defp effective_pointer(%{pointer: nil, external_path: ext}) when is_binary(ext),
    do: %{"external_path" => ext}

  defp effective_pointer(%{pointer: pointer}), do: pointer

  defp empty_centered do
    %{
      messages: [],
      cursor: nil,
      newer_cursor: nil,
      has_newer?: false,
      prompts: 0,
      before: 0,
      after: 0,
      total_prompts: 0,
      target_turn: nil
    }
  end

  defp clamp(val, low, high), do: val |> max(low) |> min(high)

  # Pages arrive newest first and are listed oldest first.
  defp merge([oldest | _] = pages) do
    oldest
    |> Map.put(:messages, Enum.flat_map(pages, & &1.messages))
    |> Map.put(:prompts, pages |> Enum.map(&Map.get(&1, :prompts, 0)) |> Enum.sum())
  end

  defp failed, do: %{matches: [], more?: false, failed?: true, resolve: nil}

  # An atom sorts after every number, so no clock reaches :infinity.
  defp deadline(opts) do
    case Keyword.get(opts, :budget_ms, @budget_ms) do
      :infinity -> :infinity
      ms -> now() + ms
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
