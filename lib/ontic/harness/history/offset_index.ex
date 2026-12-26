defmodule Ontic.Harness.History.OffsetIndex do
  @moduledoc """
  Keeps the prompt positions of up to 256 recently read transcript files.
  The key changes when the file grows or its modification time changes; when a
  JSONL transcript only appends new lines at the tail, the cached index extends
  incrementally from the previous byte offset instead of rescanning the file.
  Antigravity SQLite stores cache on `{db, wal}` mtime and size.
  Only file metadata and positions enter the cache.
  """
  use GenServer

  @capacity 256
  @chunk_size 256 * 1024
  @tail_check_bytes 64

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

  @claude_user_pat ~s("user")
  @codex_line_pat [~s("UserMessage"), ~s("AgentMessage"), ~s("response_item")]
  @grok_user_pat ~s("user_message_chunk")
  @agy_jsonl_user_pat ~s("USER_INPUT")

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Return the size used to build the index and its zero-based prompt positions.
  The scan runs in the caller so a cold read cannot block other files' hits.
  """
  def fetch(path, scan) do
    with {:ok, %{size: size, mtime: mtime}} <- File.stat(path, time: :posix) do
      key = {path, size, mtime}

      with :miss <- GenServer.call(__MODULE__, {:get, key}),
           {:ok, offsets} <- scan.(path, size) do
        offsets = List.to_tuple(offsets)
        :ok = GenServer.call(__MODULE__, {:put, key, offsets})
        {:ok, size, offsets}
      end
    end
  end

  @doc "Locate the prompt boundaries without folding assistant messages or tool output."
  def prompts(:antigravity, path) do
    if String.ends_with?(path, ".jsonl") do
      prompts_jsonl(:antigravity_jsonl, path)
    else
      prompts_agy_sqlite(path)
    end
  end

  def prompts(harness, path) when harness in [:claude, :codex, :grok] do
    prompts_jsonl(harness, path)
  end

  def prompts(harness, path) do
    fetch(path, &scan_jsonl(&1, &2, fn line, offset -> prompt_key(harness, line, offset) end))
  end

  defp prompts_agy_sqlite(path) do
    with {:ok, db_stamp} <- sqlite_db_stamp(path) do
      wal_stamp = optional_wal_stamp(path <> "-wal")
      key = {:antigravity, path, db_stamp, wal_stamp}

      case GenServer.call(__MODULE__, {:get_agy, key}) do
        {:ok, offsets} ->
          {:ok, nil, offsets}

        :miss ->
          with {:ok, offsets} <- query_agy_prompts(path) do
            # Re-stat after sqlite3 opens the WAL file so the cached key matches
            # any WAL/SHM touch on the very next call.
            post_db =
              case sqlite_db_stamp(path) do
                {:ok, stamp} -> stamp
                _ -> db_stamp
              end

            post_wal = optional_wal_stamp(path <> "-wal")
            post_key = {:antigravity, path, post_db, post_wal}
            :ok = GenServer.call(__MODULE__, {:put_agy, path, post_key, offsets})
            {:ok, nil, offsets}
          end
      end
    end
  end

  defp query_agy_prompts(path) do
    sqlite =
      Ontic.Env.get(Ontic.Harness.Antigravity, [])
      |> Keyword.get(:sqlite3, "sqlite3")

    args = [
      "-batch",
      "-json",
      "-cmd",
      ".timeout 2000",
      "-cmd",
      "PRAGMA query_only = ON;",
      path,
      "SELECT idx FROM steps WHERE step_type = 14 ORDER BY idx"
    ]

    opts = [timeout: to_timeout(second: 10), max_bytes: 4 * 1024 * 1024, stderr_to_stdout: true]

    case Ontic.Ops.Cmd.run_leaf(sqlite, args, opts) do
      {:ok, {"", 0}} ->
        {:ok, {}}

      {:ok, {json, 0}} ->
        with {:ok, rows} <- Jason.decode(json),
             do: {:ok, List.to_tuple(Enum.map(rows, &Map.fetch!(&1, "idx")))}

      {:ok, {_error, _code}} ->
        {:error, :store}

      {:error, _reason} = error ->
        error
    end
  end

  defp prompts_jsonl(harness, path) do
    with {:ok, %{size: size, mtime: mtime, inode: inode}} <- File.stat(path, time: :posix) do
      key = {:jsonl, harness, path, size, mtime, inode}

      case GenServer.call(__MODULE__, {:lookup_jsonl, harness, path, size, mtime, inode}) do
        {:hit, offsets} ->
          {:ok, size, offsets}

        {:extend, prev} ->
          case extend_or_rescan(harness, path, size, prev) do
            {:ok, offsets_tuple, meta} ->
              :ok =
                GenServer.call(__MODULE__, {:put_jsonl, harness, path, key, offsets_tuple, meta})

              {:ok, size, offsets_tuple}

            {:error, _} = error ->
              error
          end

        :miss ->
          case scan_harness_jsonl(harness, path, 0, size, initial_scan_state(harness)) do
            {:ok, offsets_tuple, meta} ->
              :ok =
                GenServer.call(__MODULE__, {:put_jsonl, harness, path, key, offsets_tuple, meta})

              {:ok, size, offsets_tuple}

            {:error, _} = error ->
              error
          end
      end
    end
  end

  defp extend_or_rescan(harness, path, size, prev) do
    with {:ok, file} <- :file.open(path, [:read, :raw, :binary]) do
      try do
        if tail_matches?(file, prev.size, prev.tail) do
          scan_open_harness(harness, file, prev.size, size, prev.scan_state)
        else
          scan_open_harness(harness, file, 0, size, initial_scan_state(harness))
        end
      after
        :file.close(file)
      end
    end
  end

  defp tail_matches?(_file, 0, _tail), do: false
  defp tail_matches?(_file, _prev_size, ""), do: false

  defp tail_matches?(file, prev_size, prev_tail) do
    len = byte_size(prev_tail)

    case :file.pread(file, prev_size - len, len) do
      {:ok, ^prev_tail} -> true
      _ -> false
    end
  end

  defp scan_harness_jsonl(harness, path, start_pos, size, init_state) do
    with {:ok, file} <- :file.open(path, [:read, :raw, :binary]) do
      try do
        scan_open_harness(harness, file, start_pos, size, init_state)
      after
        :file.close(file)
      end
    end
  end

  defp scan_open_harness(harness, file, start_pos, size, init_state) do
    on_line = harness_reducer(harness)

    with {:ok, final_state} <-
           scan_chunks(file, start_pos, size, [], start_pos, init_state, on_line) do
      tail = read_tail_check(file, size)
      ends_nl? = tail != "" and :binary.last(tail) == ?\n
      offsets_tuple = final_state.offsets |> Enum.reverse() |> List.to_tuple()

      meta = %{
        size: size,
        tail: tail,
        ends_nl?: ends_nl?,
        scan_state: final_state
      }

      {:ok, offsets_tuple, meta}
    end
  end

  defp read_tail_check(_file, 0), do: ""

  defp read_tail_check(file, size) do
    len = min(size, @tail_check_bytes)

    case :file.pread(file, size - len, len) do
      {:ok, bytes} when byte_size(bytes) == len -> bytes
      _ -> ""
    end
  end

  defp initial_scan_state(:codex), do: %{offsets: [], replaceable_response?: false}
  defp initial_scan_state(_harness), do: %{offsets: [], seen: MapSet.new()}

  defp harness_reducer(:codex), do: &reduce_codex_line/4

  defp harness_reducer(harness) do
    fn line, offset, len, %{offsets: offsets, seen: seen} = state ->
      case prompt_key(harness, line, offset) do
        nil ->
          state

        key ->
          if MapSet.member?(seen, key) do
            state
          else
            %{state | offsets: [{offset, len} | offsets], seen: MapSet.put(seen, key)}
          end
      end
    end
  end

  # Codex rollouts written by app-server carry BOTH response_item user messages
  # and event_msg/item_completed UserMessage for the same turn, while external
  # codex_cli_rs rollouts carry ONLY response_item. When an event_msg UserMessage
  # follows a response_item user message with no assistant/tool line in between,
  # replace the response_item offset with the item_completed offset so each turn
  # counts once and Ontic app-server sessions keep their exact item_completed cursor.
  defp reduce_codex_line(line, offset, len, state) do
    if :binary.match(line, @codex_line_pat) == :nomatch do
      state
    else
      case classify_codex_line(line) do
        :event_user ->
          offsets =
            case state do
              %{replaceable_response?: true, offsets: [_prev | rest]} -> [{offset, len} | rest]
              %{offsets: offsets} -> [{offset, len} | offsets]
            end

          %{state | offsets: offsets, replaceable_response?: false}

        :response_user ->
          %{state | offsets: [{offset, len} | state.offsets], replaceable_response?: true}

        :turn_body ->
          %{state | replaceable_response?: false}

        :ignore ->
          state
      end
    end
  end

  defp classify_codex_line(line) do
    cond do
      :binary.match(line, ~s("UserMessage")) != :nomatch ->
        case Jason.decode(line) do
          {:ok,
           %{
             "type" => "event_msg",
             "payload" => %{
               "type" => "item_completed",
               "item" => %{"type" => "UserMessage", "id" => _}
             }
           }} ->
            :event_user

          _ ->
            :ignore
        end

      :binary.match(line, ~s("response_item")) != :nomatch ->
        classify_codex_response_item(line)

      :binary.match(line, ~s("AgentMessage")) != :nomatch ->
        :turn_body

      true ->
        :ignore
    end
  end

  defp classify_codex_response_item(line) do
    cond do
      :binary.match(line, ~s("message")) != :nomatch and
          :binary.match(line, ~s("user")) != :nomatch ->
        case Jason.decode(line) do
          {:ok,
           %{
             "type" => "response_item",
             "payload" => %{"type" => "message", "role" => "user", "content" => content}
           }} ->
            if real_codex_user_prompt?(content), do: :response_user, else: :ignore

          {:ok,
           %{
             "type" => "response_item",
             "payload" => %{"type" => "message", "role" => "assistant"}
           }} ->
            :turn_body

          _ ->
            :ignore
        end

      :binary.match(line, ~s("assistant")) != :nomatch or
        :binary.match(line, ~s("function_call")) != :nomatch or
          :binary.match(line, ~s("custom_tool_call")) != :nomatch ->
        :turn_body

      true ->
        :ignore
    end
  end

  defp real_codex_user_prompt?(content) do
    text =
      content
      |> List.wrap()
      |> Enum.flat_map(fn
        %{"type" => type, "text" => t}
        when type in ["input_text", "text"] and is_binary(t) ->
          [t]

        %{"text" => t} when is_binary(t) ->
          [t]

        _ ->
          []
      end)
      |> Enum.join("\n")
      |> String.trim()

    has_image? =
      Enum.any?(List.wrap(content), fn
        %{"type" => type} when type in ["localImage", "local_image", "input_image", "image"] ->
          true

        _ ->
          false
      end)

    cond do
      text == "" and not has_image? -> false
      text != "" and String.starts_with?(text, @codex_injected) -> false
      true -> true
    end
  end

  defp prompt_key(:claude, line, _offset) do
    if :binary.match(line, @claude_user_pat) != :nomatch and
         Regex.match?(~r/"type"\s*:\s*"user"/, line) and
         (not Regex.match?(~r/"type"\s*:\s*"tool_result"/, line) or
            Regex.match?(~r/"type"\s*:\s*"image"/, line)) do
      with %{"type" => "user", "uuid" => id, "message" => %{"content" => content}} = record <-
             Ontic.Harness.History.Claude.decode(line),
           true <- is_binary(id),
           false <-
             Enum.any?(~w(isSidechain isMeta isCompactSummary midTurn), &(record[&1] == true)),
           true <-
             (is_binary(content) and content != "") or
               Ontic.Attachments.image_sources(content) != [] do
        id
      else
        _ -> nil
      end
    end
  end

  defp prompt_key(:codex, line, offset) do
    case classify_codex_line(line) do
      kind when kind in [:event_user, :response_user] -> offset
      _ -> nil
    end
  end

  defp prompt_key(:grok, line, offset) do
    with true <- :binary.match(line, @grok_user_pat) != :nomatch,
         {:ok,
          %{
            "params" => %{
              "update" =>
                %{
                  "sessionUpdate" => "user_message_chunk",
                  "content" => content
                } = update
            }
          }} <- Jason.decode(line),
         true <- is_map(content) and (is_binary(content["text"]) or content["type"] == "image") do
      get_in(update, ["_meta", "promptIndex"]) || {:unindexed, offset}
    else
      _ -> nil
    end
  end

  defp prompt_key(:antigravity_jsonl, line, offset) do
    with true <- :binary.match(line, @agy_jsonl_user_pat) != :nomatch,
         {:ok, %{"type" => "USER_INPUT"} = map} <- Jason.decode(line),
         false <- map["source"] == "SYSTEM_SDK" do
      offset
    else
      _ -> nil
    end
  end

  @doc "Build prompt positions from a JSONL file up to the size in its cache key."
  def scan_jsonl(path, size, prompt_key) do
    with {:ok, file} <- :file.open(path, [:read, :raw, :binary]) do
      try do
        on_line = fn line, offset, len, {offsets, seen} ->
          key = prompt_key.(line, offset)

          if key != nil and not MapSet.member?(seen, key) do
            {[{offset, len} | offsets], MapSet.put(seen, key)}
          else
            {offsets, seen}
          end
        end

        with {:ok, {offsets, _seen}} <-
               scan_chunks(file, 0, size, [], 0, {[], MapSet.new()}, on_line) do
          {:ok, Enum.reverse(offsets)}
        end
      after
        :file.close(file)
      end
    end
  end

  defp scan_chunks(_file, pos, size, carry, carry_offset, acc, on_line) when pos >= size do
    case carry do
      [] ->
        {:ok, acc}

      _ ->
        line = carry |> Enum.reverse() |> IO.iodata_to_binary()

        if byte_size(line) > 0 do
          {:ok, on_line.(line, carry_offset, byte_size(line), acc)}
        else
          {:ok, acc}
        end
    end
  end

  defp scan_chunks(file, pos, size, carry, carry_offset, acc, on_line) do
    to_read = min(@chunk_size, size - pos)

    case :file.pread(file, pos, to_read) do
      {:ok, chunk} when byte_size(chunk) == to_read ->
        {next_carry, next_carry_offset, acc} =
          process_chunk(chunk, pos, carry, carry_offset, acc, on_line)

        scan_chunks(file, pos + to_read, size, next_carry, next_carry_offset, acc, on_line)

      {:error, reason} ->
        {:error, reason}

      _short ->
        {:error, :eof}
    end
  end

  defp process_chunk(chunk, pos, carry, carry_offset, acc, on_line) do
    case :binary.split(chunk, "\n", [:global]) do
      [partial] ->
        if carry == [] do
          {[partial], pos, acc}
        else
          {[partial | carry], carry_offset, acc}
        end

      [first | rest] ->
        next_pos = pos + byte_size(first) + 1

        {line1, off1, len1} =
          if carry == [] do
            {first, pos, byte_size(first) + 1}
          else
            full = [first | carry] |> Enum.reverse() |> IO.iodata_to_binary()
            {full, carry_offset, next_pos - carry_offset}
          end

        acc = on_line.(line1, off1, len1, acc)
        walk_rest(rest, next_pos, acc, on_line)
    end
  end

  defp walk_rest([""], cur_pos, acc, _on_line), do: {[], cur_pos, acc}
  defp walk_rest([partial], cur_pos, acc, _on_line), do: {[partial], cur_pos, acc}

  defp walk_rest([line | rest], cur_pos, acc, on_line) do
    len = byte_size(line) + 1
    acc = on_line.(line, cur_pos, len, acc)
    walk_rest(rest, cur_pos + len, acc, on_line)
  end

  @doc "Read the indexed bytes from one file without moving its cursor."
  def pread(path, offset, bytes) do
    with {:ok, file} <- :file.open(path, [:read, :raw, :binary]) do
      try do
        case :file.pread(file, offset, bytes) do
          {:ok, text} when byte_size(text) == bytes -> {:ok, text}
          {:error, _reason} = error -> error
          _short -> {:error, :eof}
        end
      after
        :file.close(file)
      end
    end
  end

  # SQLite header bytes 24..27 hold the rollback-journal file change counter; in
  # WAL mode SQLite leaves header bytes 24..27 untouched on checkpoint, so we
  # also fingerprint the tail 8 KiB (rightmost B-tree leaf pages) in one open.
  defp sqlite_db_stamp(path) do
    with {:ok, %{size: size, mtime: mtime, inode: inode}} <- File.stat(path, time: :posix) do
      {change_counter, tail_hash} =
        case :file.open(path, [:read, :raw, :binary]) do
          {:ok, file} ->
            try do
              cc =
                case :file.pread(file, 24, 4) do
                  {:ok, data} -> data
                  _ -> nil
                end

              tail_len = min(size, 8_192)
              tail_off = max(0, size - tail_len)

              th =
                if tail_len > 0 do
                  case :file.pread(file, tail_off, tail_len) do
                    {:ok, data} -> :erlang.phash2(data)
                    _ -> nil
                  end
                end

              {cc, th}
            after
              :file.close(file)
            end

          _ ->
            {nil, nil}
        end

      {:ok, {size, mtime, inode, change_counter, tail_hash}}
    end
  end

  # WAL header bytes 16..31 hold salt-1/salt-2/checksums and the last 64 bytes
  # capture the latest appended frame checksum even within the same second.
  defp optional_wal_stamp(path) do
    case File.stat(path, time: :posix) do
      {:ok, %{size: size, mtime: mtime, inode: inode}} ->
        {hdr, tail} =
          case :file.open(path, [:read, :raw, :binary]) do
            {:ok, file} ->
              try do
                h =
                  case :file.pread(file, 16, 16) do
                    {:ok, data} -> data
                    _ -> nil
                  end

                t_len = min(size, 64)

                t =
                  if t_len > 0 do
                    case :file.pread(file, max(0, size - t_len), t_len) do
                      {:ok, data} -> data
                      _ -> nil
                    end
                  end

                {h, t}
              after
                :file.close(file)
              end

            _ ->
              {nil, nil}
          end

        {size, mtime, inode, hdr, tail}

      {:error, _} ->
        nil
    end
  end

  ## GenServer

  @impl GenServer
  def init(_opts) do
    table = :ets.new(__MODULE__, [:set, :private])
    {:ok, %{table: table, recent: [], by_path: %{}}}
  end

  @impl GenServer
  def handle_call({:get, {_, size, _} = key}, _from, state) do
    case :ets.lookup(state.table, key) do
      [{^key, offsets}] -> {:reply, {:ok, size, offsets}, touch(state, key)}
      [] -> {:reply, :miss, state}
    end
  end

  def handle_call({:put, {path, _, _} = key, offsets}, _from, state) do
    state = insert_entry(state, {:fetch, path}, key, offsets)
    {:reply, :ok, state}
  end

  def handle_call({:get_agy, key}, _from, state) do
    case :ets.lookup(state.table, key) do
      [{^key, offsets}] -> {:reply, {:ok, offsets}, touch(state, key)}
      [] -> {:reply, :miss, state}
    end
  end

  def handle_call({:put_agy, path, key, offsets}, _from, state) do
    state = insert_entry(state, {:agy, path}, key, offsets)
    {:reply, :ok, state}
  end

  def handle_call({:lookup_jsonl, harness, path, size, mtime, inode}, _from, state) do
    key = {:jsonl, harness, path, size, mtime, inode}

    case :ets.lookup(state.table, key) do
      [{^key, {offsets, _meta}}] ->
        {:reply, {:hit, offsets}, touch(state, key)}

      [] ->
        path_key = {:jsonl, harness, path}

        case Map.get(state.by_path, path_key) do
          nil ->
            {:reply, :miss, state}

          prev_key ->
            case :ets.lookup(state.table, prev_key) do
              [{^prev_key, {_offsets, %{size: prev_size, ends_nl?: true} = meta}}]
              when prev_size > 0 and prev_size < size and elem(prev_key, 5) == inode ->
                {:reply, {:extend, meta}, state}

              _ ->
                {:reply, :miss, state}
            end
        end
    end
  end

  def handle_call({:put_jsonl, harness, path, key, offsets, meta}, _from, state) do
    state = insert_entry(state, {:jsonl, harness, path}, key, {offsets, meta})
    {:reply, :ok, state}
  end

  defp insert_entry(state, path_key, key, value) do
    {old_key, by_path} = Map.pop(state.by_path, path_key)

    if old_key != nil and old_key != key do
      :ets.delete(state.table, old_key)
    end

    recent =
      state.recent
      |> List.delete(old_key)
      |> List.delete(key)

    {keep, evict} = Enum.split([key | recent], @capacity)

    by_path =
      Enum.reduce(evict, Map.put(by_path, path_key, key), fn evict_key, acc ->
        :ets.delete(state.table, evict_key)
        Map.reject(acc, fn {_pk, k} -> k == evict_key end)
      end)

    :ets.insert(state.table, {key, value})
    %{state | recent: keep, by_path: by_path}
  end

  defp touch(state, key), do: %{state | recent: [key | List.delete(state.recent, key)]}
end
