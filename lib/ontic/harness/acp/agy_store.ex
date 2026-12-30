defmodule Ontic.Harness.ACP.AgyStore do
  @moduledoc """
  Reads an Antigravity conversation from agy's own store
  (ontic.harness.acp.req.history_from_store): one SQLite file per
  conversation, `<agy home>/antigravity-cli/conversations/<session id>.db`
  (S0a), with automatic fallback to `transcript_full.jsonl` under
  `<agy home>/antigravity-cli/brain/<session id>/` (or a validated read-only
  `external_path`) when the `.db` is missing or locked.

  SQLite reads run through the `sqlite3` command line tool with
  `PRAGMA query_only`, which refuses every write, and never starts agy, so
  no second process ever loads a session a live agy holds (04a T21, 04e
  M7). agy keeps the file in WAL mode, and `sqlite3 -readonly` cannot open
  a WAL file once agy has closed it and SQLite removed its `-shm` file, so
  the connection opens read-write and only the pragma keeps it to reads.
  Opening the connection can touch the WAL and SHM files, so each page
  reads its prompt boundaries and its steps in a single invocation.
  It reads nothing else under the agy home, and never agy's credential
  files.

  Each row of the `steps` table holds one protobuf step with no published
  schema. The fields read here come from S0a's store on agy 1.5.24 and the
  recording in test/fixtures/acp/agy_store_steps.jsonl:

    * field 1: the step type. 14 is the owner's prompt (text at 19.2), 15 an
      agent reply (text at 20.1, empty when the reply only calls a tool)
      and 132 a tool call. A try agy stopped itself (status 7, failed)
      gives no text. One stopped halfway (6, canceled) gives what it said, as
      `stopped`, and one from before a compaction (5) is a reply as any other;
    * 5.1: when the step started (seconds at 1, nanoseconds at 2);
    * 5.4: the tool call: its id at 1, name at 2 and arguments as JSON at 3;
    * 140.2.1: the tool's result text, and for a failed step (status 7)
      the `error_details` column's field 2.

  Messages the model made up at the end of a reply (`MadeUp`) are no part of its
  `text`. They stand beside it as `made_up`, which only the thread's page reads.

  Other step types, such as agy's own system notices (101), are left out.
  agy's chunks carry no message id, so each message here is named
  `<session id>:<step index>`, no name the live stream gives, and a page
  that reattaches leaves out the answers stored since the running turn began.
  """

  alias Ontic.Harness.ACP.{MadeUp, Protobuf}
  alias Ontic.Harness.History.Backward
  alias Ontic.Ops.Cmd

  @prompt 14
  @reply 15
  @tool 132
  # A reply stopped halfway, whose text the owner has read.
  @canceled 6
  # A try agy stopped itself. Its next try is the reply, so this one's text is none.
  @failed 7
  @canceled_jsonl "CANCELED"
  @failed_jsonl "ERROR"
  @max_rows_bytes 256 * 1024 * 1024
  @window_limit 16 * 1024 * 1024
  @head_lines 400

  @columns "idx, step_type, status, hex(step_payload) AS payload, hex(error_details) AS error"
  @query "SELECT " <> @columns <> " FROM steps ORDER BY idx"
  @head_prompt_query "SELECT " <>
                       @columns <>
                       " FROM steps WHERE step_type = #{@prompt} ORDER BY idx ASC LIMIT 5"
  @prose_search_query "SELECT idx, step_type, hex(step_payload) AS payload FROM steps WHERE step_type = #{@prompt} OR (step_type = #{@reply} AND status != #{@failed}) ORDER BY idx DESC"

  @additional_meta ~r/\s*<ADDITIONAL_METADATA>.*?<\/ADDITIONAL_METADATA>\s*\z/s
  @agy_jsonl_steps ~w(USER_INPUT PLANNER_RESPONSE GENERIC TOOL_RESULT)
  @agy_jsonl_bytes Enum.map(@agy_jsonl_steps, &<<34, &1::binary, 34>>)
  @forbidden_external_segments [
    "/.config/ontic/",
    "/.config/mcpd/",
    "/.ssh/",
    "/.aws/",
    "/.gnupg/"
  ]

  @doc "The SQLite store file of conversation `id` under agy home `home`."
  @spec path(Path.t(), String.t()) :: Path.t()
  def path(home, id), do: Path.join([home, "antigravity-cli", "conversations", id <> ".db"])

  @doc "Candidate `transcript_full.jsonl` paths for conversation `id` under agy home `home`."
  @spec transcript_jsonl_paths(Path.t(), String.t()) :: [Path.t()]
  def transcript_jsonl_paths(home, id) do
    [
      Path.join([
        home,
        "antigravity-cli",
        "brain",
        id,
        ".system_generated",
        "logs",
        "transcript_full.jsonl"
      ]),
      Path.join([home, "antigravity-cli", "brain", id, "transcript_full.jsonl"])
    ]
  end

  @doc "First existing `transcript_full.jsonl` for conversation `id` under agy home `home`, or nil."
  @spec transcript_jsonl_path(Path.t() | nil, String.t() | nil) :: Path.t() | nil
  def transcript_jsonl_path("/" <> _ = home, id) when is_binary(id) do
    if Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9-]*\z/, id) do
      Enum.find(transcript_jsonl_paths(home, id), &File.regular?/1)
    end
  end

  def transcript_jsonl_path(_home, _id), do: nil

  @doc """
  The store file a pointer names: `{:ok, path}`, `{:error, :gone}` when no
  file is there, or `{:error, {:bad_pointer, why}}`. Prefers the SQLite `.db`,
  falling back to `transcript_full.jsonl` or a validated `external_path`.
  It opens nothing.
  """
  @spec locate(map() | nil) :: {:ok, Path.t()} | {:error, :gone | {:bad_pointer, String.t()}}
  def locate(%Ontic.Sessions.Session{pointer: pointer, external_path: ext}) do
    pointer =
      if is_binary(ext) and is_map(pointer),
        do: Map.put_new(pointer, "external_path", ext),
        else: pointer || (is_binary(ext) && %{"external_path" => ext})

    locate(pointer)
  end

  def locate(%{"home" => "/" <> _ = home, "id" => id} = pointer) when is_binary(id) do
    if Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9-]*\z/, id) do
      file = path(home, id)

      cond do
        File.regular?(file) -> {:ok, file}
        jsonl = transcript_jsonl_path(home, id) -> {:ok, jsonl}
        ext = valid_external_path(pointer["external_path"]) -> {:ok, ext}
        true -> {:error, :gone}
      end
    else
      {:error, {:bad_pointer, "the session id is not a plain id"}}
    end
  end

  def locate(%{"external_path" => ext} = pointer)
      when is_binary(ext) and not is_map_key(pointer, "home") do
    case valid_external_path(ext) do
      nil -> {:error, :gone}
      path -> {:ok, path}
    end
  end

  def locate(%{"home" => "/" <> _}),
    do: {:error, {:bad_pointer, "the pointer names no session id"}}

  def locate(_pointer), do: {:error, {:bad_pointer, "the pointer names no agy home"}}

  defp valid_external_path("/" <> _ = path) do
    expanded = Path.expand(path)

    if not String.contains?(path, <<0>>) and
         Path.extname(expanded) in [".db", ".jsonl"] and
         Path.basename(expanded) != "auth.json" and
         not Enum.any?(@forbidden_external_segments, &String.contains?(expanded, &1)) and
         File.regular?(expanded) do
      expanded
    end
  end

  defp valid_external_path(_), do: nil

  @doc """
  The first prompt text of the conversation a pointer names, read without
  loading the full conversation: `{:ok, text | nil}` or `{:error, reason}`.
  Falls back to `transcript_full.jsonl` if the `.db` is missing or locked.
  """
  @spec head_prompt(map() | nil) :: {:ok, String.t() | nil} | {:error, term()}
  def head_prompt(pointer) do
    with {:ok, file} <- locate(pointer) do
      if jsonl?(file) do
        head_prompt_jsonl(file)
      else
        case rows(file, @head_prompt_query) do
          {:ok, rows} ->
            text =
              rows
              |> messages(pointer_id(pointer))
              |> Enum.find_value(fn
                %{role: :user, text: t} when is_binary(t) and t != "" -> t
                _ -> nil
              end)

            {:ok, text}

          {:error, {:store, _}} = err ->
            with_jsonl_fallback(pointer, err, &head_prompt_jsonl/1)

          error ->
            error
        end
      end
    end
  end

  @doc """
  The messages of the conversation a pointer names, in step order:
  `{:ok, messages}`, the error `locate/1` gives, or `{:error, {:store,
  why}}` for a file `sqlite3` cannot read.
  """
  @spec read(map() | nil) :: {:ok, [Ontic.Harness.message()]} | {:error, term()}
  def read(pointer) do
    with {:ok, file} <- locate(pointer) do
      id = pointer_id(pointer)

      if jsonl?(file) do
        read_jsonl(file, id)
      else
        case rows(file, @query) do
          {:ok, rows} -> {:ok, messages(rows, id)}
          {:error, {:store, _}} = err -> with_jsonl_fallback(pointer, err, &read_jsonl(&1, id))
          error -> error
        end
      end
    end
  end

  @doc "Read complete turns up to the given step index (or byte offset for JSONL fallback)."
  def window(pointer, before, from) when is_nil(before) or is_integer(before) do
    with {:ok, file} <- locate(pointer) do
      id = pointer_id(pointer)

      if jsonl?(file) do
        window_jsonl(file, id, before, from)
      else
        case window_sqlite(file, id, before, from) do
          {:ok, page} ->
            {:ok, page}

          {:error, {:store, _}} = err ->
            with_jsonl_fallback(pointer, err, &window_jsonl(&1, id, nil, from))

          error ->
            error
        end
      end
    end
  end

  defp window_sqlite(file, id, before, from) do
    limit = if from == nil, do: 10, else: 40
    before_sql = if before == nil, do: "", else: "AND idx < #{before}"

    query = """
    WITH prompts AS (
      SELECT idx FROM steps
      WHERE step_type = #{@prompt} #{before_sql}
      ORDER BY idx DESC LIMIT #{limit + 1}
    ), older AS (
      SELECT idx FROM prompts ORDER BY idx DESC LIMIT 1 OFFSET #{limit}
    )
    SELECT #{@columns}, (SELECT idx FROM older) AS older_idx
    FROM steps
    WHERE step_type IN (#{@prompt}, #{@reply}, #{@tool})
      AND idx >= coalesce(
        (SELECT min(idx) FROM prompts WHERE idx > (SELECT idx FROM older)),
        (SELECT min(idx) FROM steps)
      )
      #{before_sql}
    ORDER BY idx
    """

    with {:ok, rows} <- rows(file, query) do
      messages = messages(rows, id)
      older? = Enum.any?(rows, &(&1["older_idx"] != nil))

      prompts =
        messages
        |> Enum.reverse()
        |> Enum.filter(&(&1.role == :user))
        |> Enum.with_index(1)

      boundary =
        Enum.find(prompts, List.last(prompts), fn {message, count} ->
          count >= 10 and not Backward.newer?(message.at, from)
        end)

      {:ok, page(messages, boundary, older? or prompt_count(boundary) < length(prompts))}
    end
  end

  defp prompt_count(nil), do: 0
  defp prompt_count({_message, count}), do: count

  defp page(messages, {first, count}, true) do
    step = first.message_id |> String.split(":") |> List.last() |> String.to_integer()
    %{messages: Enum.drop_while(messages, &(&1 != first)), cursor: step, prompts: count}
  end

  defp page(messages, boundary, _earlier?),
    do: %{messages: messages, cursor: nil, prompts: prompt_count(boundary)}

  @doc """
  Read messages within step range `[from_step, before_step)` (or byte slice
  `[from_step, before_step)` when reading `transcript_full.jsonl`), in order.
  """
  @spec read_range(map() | nil, integer(), integer() | nil) ::
          {:ok, [Ontic.Harness.message()]} | {:error, term()}
  def read_range(pointer, from_step, before_step)
      when is_integer(from_step) and (is_nil(before_step) or is_integer(before_step)) do
    with {:ok, file} <- locate(pointer) do
      id = pointer_id(pointer)

      if jsonl?(file) do
        read_jsonl_slice(file, id, from_step, before_step)
      else
        before_sql = if before_step == nil, do: "", else: "AND idx < #{before_step}"

        query = """
        SELECT #{@columns}
        FROM steps
        WHERE step_type IN (#{@prompt}, #{@reply}, #{@tool})
          AND idx >= #{from_step}
          #{before_sql}
        ORDER BY idx
        """

        case rows(file, query) do
          {:ok, rows} -> {:ok, messages(rows, id)}
          {:error, {:store, _}} = err -> with_jsonl_fallback(pointer, err, &read_jsonl(&1, id))
          error -> error
        end
      end
    end
  end

  defp read_jsonl_slice(path, id, start_byte, end_byte) do
    with {:ok, %{size: size}} <- File.stat(path),
         stop = min(end_byte || size, size),
         len = max(stop - start_byte, 0),
         {:ok, file} <- :file.open(path, [:read, :raw, :binary]) do
      bytes =
        try do
          if len == 0 do
            {:ok, ""}
          else
            case :file.pread(file, start_byte, len) do
              {:ok, data} -> {:ok, data}
              :eof -> {:ok, ""}
              {:error, reason} -> {:error, reason}
            end
          end
        after
          :file.close(file)
        end

      with {:ok, data} <- bytes do
        {records, _pos} =
          data
          |> :binary.split("\n", [:global])
          |> Enum.reduce({[], start_byte}, fn line, {acc, off} ->
            next_off = off + byte_size(line) + 1

            case decode_jsonl_line(line) do
              nil -> {acc, next_off}
              map -> {[{map, off} | acc], next_off}
            end
          end)

        {:ok, jsonl_messages(Enum.reverse(records), id)}
      end
    end
  end

  @doc """
  Fast single-query prose reader for transcript search: fetches only prompt
  (14) and reply (15) steps in one `sqlite3` invocation (skipping tool BLOBs)
  ordered newest-first, or streams `transcript_full.jsonl` backward.

  Returns `{:ok, {:sqlite, rows}}` or `{:ok, {:jsonl, path}}` for `Search`
  to filter with minimal work.
  """
  @spec search_prose(map() | nil, integer()) ::
          {:ok, [map()]} | {:error, term()}
  def search_prose(pointer, timeout \\ sqlite3_timeout()) do
    with {:ok, file} <- locate(pointer) do
      id = pointer_id(pointer)

      if jsonl?(file) do
        with {:ok, msgs} <- read_jsonl(file, id) do
          {:ok, Enum.reverse(msgs)}
        end
      else
        case rows(file, @prose_search_query, timeout) do
          {:ok, raw_rows} ->
            {:ok, decode_prose_rows(raw_rows, id)}

          {:error, {:store, _}} = err ->
            with_jsonl_fallback(pointer, err, fn path ->
              with {:ok, msgs} <- read_jsonl(path, id), do: {:ok, Enum.reverse(msgs)}
            end)

          error ->
            error
        end
      end
    end
  end

  defp decode_prose_rows(raw_rows, id) do
    for %{"idx" => idx, "step_type" => type} = row <- raw_rows,
        {:ok, bytes} <- [Base.decode16(row["payload"] || "", case: :mixed)],
        {:ok, fields} <- [Protobuf.decode(bytes)],
        msg = prose_step(type, fields, "#{id}:#{idx}", idx),
        msg != nil do
      msg
    end
  end

  defp prose_step(@prompt, fields, message_id, idx) do
    text = fields |> Protobuf.message(19) |> Protobuf.string(2) || ""
    %{message_id: message_id, role: :user, text: text, at: at(fields), step_idx: idx}
  end

  defp prose_step(@reply, fields, message_id, idx) do
    {text, _made_up} =
      MadeUp.split(fields |> Protobuf.message(20) |> Protobuf.string(1) || "")

    if text == "",
      do: nil,
      else: %{message_id: message_id, role: :assistant, text: text, at: at(fields), step_idx: idx}
  end

  defp prose_step(_type, _fields, _message_id, _idx), do: nil

  @doc "Find one tool step by its protobuf call id."
  def call(pointer, id) when is_binary(id) and byte_size(id) in 1..256 do
    with {:ok, file} <- locate(pointer) do
      if jsonl?(file) do
        call_jsonl(file, id)
      else
        hex = Base.encode16(id, case: :upper)

        query = """
        SELECT #{@columns} FROM steps
        WHERE step_type = #{@tool} AND instr(step_payload, X'#{hex}') > 0
        ORDER BY idx DESC
        """

        case rows(file, query) do
          {:ok, rows} ->
            Enum.find_value(rows, fn row ->
              with {:ok, fields} <- Protobuf.decode(Base.decode16!(row["payload"] || "")),
                   [_ | _] = call <- Protobuf.path(fields, [5, 4]),
                   ^id <- Protobuf.string(call, 1) do
                tool(call, row, fields)
              else
                _ -> nil
              end
            end)

          {:error, {:store, _}} ->
            case fallback_jsonl_path(pointer) do
              nil -> nil
              jsonl -> call_jsonl(jsonl, id)
            end

          _ ->
            nil
        end
      end
    else
      _ -> nil
    end
  end

  def call(_pointer, _id), do: nil

  # A subagent's launch is looked up while the session waits on it, so the
  # read gives up well before a caller's 5 s call does.
  @lookup_timeout 1_500

  @doc """
  The id of the `invoke_subagent` call whose step names subagent
  `conversation`, in the parent conversation a pointer names, or nil. Only
  tool-call steps count, each decoded to check its tool's name, since other
  steps (agy's step 101) name the conversation too. The read gives up after
  1.5 s, and with no store file it returns nil without starting `sqlite3`.
  """
  @spec call_id_for_subagent(map() | nil, String.t()) :: String.t() | nil
  def call_id_for_subagent(pointer, conversation) when is_binary(conversation) do
    with true <- Regex.match?(~r/\A[A-Za-z0-9-]{1,128}\z/, conversation),
         {:ok, file} <- locate(pointer),
         false <- jsonl?(file),
         hex = Base.encode16(conversation, case: :upper),
         query =
           "SELECT #{@columns} FROM steps WHERE step_type = #{@tool} " <>
             "AND instr(step_payload, X'#{hex}') > 0 ORDER BY idx",
         {:ok, rows} <- rows(file, query, min(sqlite3_timeout(), @lookup_timeout)) do
      Enum.find_value(rows, fn row ->
        with {:ok, fields} <- Protobuf.decode(Base.decode16!(row["payload"] || "")),
             [_ | _] = call <- Protobuf.path(fields, [5, 4]),
             "invoke_subagent" <- Protobuf.string(call, 2) do
          Protobuf.string(call, 1)
        else
          _ -> nil
        end
      end)
    else
      _ -> nil
    end
  end

  def call_id_for_subagent(_pointer, _conversation), do: nil

  @doc """
  Whether agy stopped the reply `text`, one of the conversation's last few
  steps, and tried again. False when the store cannot tell within 1.5 s.
  """
  @spec stopped_reply?(map() | nil, String.t()) :: boolean()
  def stopped_reply?(pointer, text) do
    query =
      "SELECT #{@columns} FROM steps WHERE step_type = #{@reply} ORDER BY idx DESC LIMIT 4"

    with {:ok, file} <- locate(pointer),
         false <- jsonl?(file),
         {:ok, rows} <- rows(file, query, min(sqlite3_timeout(), @lookup_timeout)) do
      Enum.any?(rows, &(&1["status"] == @failed and reply_text(&1) == String.trim(text)))
    else
      _ -> false
    end
  end

  defp reply_text(row) do
    with {:ok, bytes} <- Base.decode16(row["payload"] || ""),
         {:ok, fields} <- Protobuf.decode(bytes),
         text when is_binary(text) <- fields |> Protobuf.message(20) |> Protobuf.string(1) do
      String.trim(text)
    else
      _ -> nil
    end
  end

  ## JSONL fallback reader (transcript_full.jsonl)

  @doc """
  What a `PLANNER_RESPONSE` line of the transcript says, and the messages the
  model made up after it, or nil. A try agy stopped itself says nothing.
  """
  @spec jsonl_reply(map()) :: {String.t(), String.t() | nil}
  def jsonl_reply(%{"status" => @failed_jsonl}), do: {"", nil}
  def jsonl_reply(map), do: map["content"] |> plain_jsonl() |> MadeUp.split()

  defp jsonl?(path) when is_binary(path), do: String.ends_with?(path, ".jsonl")
  defp jsonl?(_), do: false

  defp pointer_id(%{"id" => id}) when is_binary(id) and id != "", do: id
  defp pointer_id(%Ontic.Sessions.Session{harness_session_id: id}) when is_binary(id), do: id
  defp pointer_id(_), do: "agy"

  defp fallback_jsonl_path(%Ontic.Sessions.Session{pointer: pointer}),
    do: fallback_jsonl_path(pointer)

  defp fallback_jsonl_path(%{} = pointer) do
    cond do
      is_binary(pointer["fallback_path"]) and File.regular?(pointer["fallback_path"]) ->
        pointer["fallback_path"]

      is_binary(pointer["home"]) and is_binary(pointer["id"]) ->
        transcript_jsonl_path(pointer["home"], pointer["id"])

      true ->
        nil
    end
  end

  defp fallback_jsonl_path(_), do: nil

  defp with_jsonl_fallback(pointer, err, fun) do
    case fallback_jsonl_path(pointer) do
      nil -> err
      jsonl -> fun.(jsonl)
    end
  end

  defp head_prompt_jsonl(path) do
    text =
      path
      |> File.stream!()
      |> Stream.take(@head_lines)
      |> Enum.find_value(fn line ->
        case decode_jsonl_line(line) do
          %{"type" => "USER_INPUT"} = map ->
            cleaned = clean_agy_user_text(map["content"])
            if cleaned != "", do: cleaned

          _ ->
            nil
        end
      end)

    {:ok, text}
  rescue
    error in File.Error -> {:error, error.reason}
  end

  defp read_jsonl(path, id) do
    records =
      path
      |> File.stream!()
      |> Stream.with_index(1)
      |> Stream.flat_map(fn {line, n} ->
        case decode_jsonl_line(line) do
          nil -> []
          map -> [{map, n}]
        end
      end)

    {:ok, jsonl_messages(records, id)}
  rescue
    error in File.Error -> {:error, error.reason}
  end

  defp window_jsonl(path, id, before, from) do
    with {:ok, records, page} <-
           Backward.window(path, before, from, &jsonl_window_record/2, @window_limit) do
      {:ok, Map.put(page, :messages, jsonl_messages(records, id))}
    end
  end

  defp jsonl_window_record(line, offset) do
    case decode_jsonl_line(line) do
      %{"type" => "USER_INPUT"} = map ->
        if clean_agy_user_text(map["content"]) != "" do
          {:prompt, offset, map["created_at"], {map, offset}}
        end

      %{} = map ->
        {:record, {map, offset}}

      nil ->
        nil
    end
  end

  defp call_jsonl(path, call_id) do
    encoded = Jason.encode!(call_id)

    case Backward.fold(path, nil, %{output: nil}, fn line, offset, _stop, acc ->
           if Backward.matches?(line, encoded) do
             case decode_jsonl_line(line) do
               %{"type" => type, "tool_call_id" => ^call_id} = map
               when type in ["GENERIC", "TOOL_RESULT"] ->
                 {:cont,
                  %{
                    acc
                    | output: %{
                        output: plain_jsonl(map["content"]),
                        error: map["is_error"] == true
                      }
                  }}

               %{"type" => "PLANNER_RESPONSE", "tool_calls" => calls} when is_list(calls) ->
                 case Enum.find(calls, &(jsonl_call_id(&1) == call_id)) do
                   nil ->
                     {:cont, acc}

                   call ->
                     tool = jsonl_tool(call) |> Map.merge(acc.output || %{})
                     {:halt, {:found, tool}, offset}
                 end

               _ ->
                 {:cont, acc}
             end
           else
             {:cont, acc}
           end
         end) do
      {:ok, {:found, tool}, _cursor, _bytes} -> tool
      _ -> nil
    end
  end

  defp decode_jsonl_line(line) do
    if Backward.matches?(line, @agy_jsonl_bytes) do
      case Jason.decode(line) do
        {:ok, %{"type" => type} = map} when type in @agy_jsonl_steps ->
          if map["source"] != "SYSTEM_SDK", do: map

        _ ->
          nil
      end
    end
  end

  defp jsonl_messages(records, id) do
    list = Enum.to_list(records)

    results =
      for {%{"type" => type, "tool_call_id" => call_id} = map, _pos} <- list,
          type in ["GENERIC", "TOOL_RESULT"],
          is_binary(call_id) and call_id != "",
          into: %{} do
        {call_id, %{output: plain_jsonl(map["content"]), error: map["is_error"] == true}}
      end

    list
    |> Enum.reduce([], fn {map, pos}, acc ->
      step_id = map["step_index"] || pos
      message_id = "#{id}:#{step_id}"
      at = map["created_at"]

      case map["type"] do
        "USER_INPUT" ->
          text = clean_agy_user_text(map["content"])

          if text == "" do
            acc
          else
            [%{message_id: message_id, role: :user, text: text, tools: [], at: at} | acc]
          end

        "PLANNER_RESPONSE" ->
          {text, made_up} = jsonl_reply(map)

          tools =
            for %{} = call <- List.wrap(map["tool_calls"]) do
              tool = jsonl_tool(call)
              Map.merge(tool, Map.get(results, tool.call_id, %{}))
            end

          if String.trim(text) == "" and tools == [] and made_up == nil do
            acc
          else
            message =
              %{message_id: message_id, role: :assistant, text: text, tools: tools, at: at}

            message = made_up(message, made_up)
            [stopped(message, map["status"] == @canceled_jsonl) | acc]
          end

        _ ->
          acc
      end
    end)
    |> Enum.reverse()
  end

  defp jsonl_call_id(%{} = call), do: call["id"] || call["call_id"] || call["tool_call_id"] || ""

  defp jsonl_tool(%{} = call) do
    call_id = jsonl_call_id(call)
    raw = call["name"] || "tool"
    args = call["args"] || call["arguments"] || call["input"] || %{}
    decoded_args = if is_binary(args), do: input(args), else: args

    named =
      Ontic.Harness.Antigravity.tool(
        %{
          "toolCallId" => call_id,
          "name" => raw,
          "args" => if(is_map(decoded_args), do: decoded_args, else: %{})
        },
        %{mounts: ["ontic"], foreign: []}
      )

    %{
      call_id: call_id,
      name: named.name,
      input: if(named.name == raw, do: decoded_args, else: named.gate.input),
      output: nil,
      error: false
    }
  end

  defp clean_agy_user_text(content) do
    content
    |> plain_jsonl()
    |> then(&Regex.replace(@additional_meta, &1, ""))
    |> String.trim()
  end

  defp plain_jsonl(text) when is_binary(text), do: text

  defp plain_jsonl(blocks) when is_list(blocks) do
    blocks
    |> Enum.flat_map(fn
      %{"type" => "text", "text" => text} when is_binary(text) -> [text]
      %{"text" => text} when is_binary(text) -> [text]
      _ -> []
    end)
    |> Enum.join("\n")
  end

  defp plain_jsonl(_), do: ""

  ## SQLite queries

  defp rows(file, query, timeout \\ sqlite3_timeout()) do
    args = [
      "-batch",
      "-json",
      "-cmd",
      ".timeout #{min(timeout, 2000)}",
      "-cmd",
      "PRAGMA query_only = ON;",
      file,
      query
    ]

    opts = [timeout: timeout, max_bytes: @max_rows_bytes, stderr_to_stdout: true]

    case Cmd.run_leaf(sqlite3(), args, opts) do
      {:ok, {"", 0}} -> {:ok, []}
      {:ok, {out, 0}} -> decode(out)
      {:ok, {out, _status}} -> {:error, {:store, String.trim(out)}}
      {:error, :enoent} -> {:error, {:store, "sqlite3 is not on PATH"}}
      {:error, :timeout} -> {:error, {:store, "Reading this conversation timed out."}}
      {:error, :max_bytes} -> {:error, {:store, "This conversation is too large to read."}}
      {:error, reason} -> {:error, {:store, "Could not read this conversation (#{reason})."}}
    end
  end

  defp decode(out) do
    case Jason.decode(out) do
      {:ok, rows} when is_list(rows) -> {:ok, rows}
      _ -> {:error, {:store, "sqlite3 printed rows that are not JSON"}}
    end
  end

  ## Messages

  # Each prompt starts a turn. A reply opens an assistant message, and a tool
  # call joins the turn's last one, or an empty one when the turn has none.
  defp messages(rows, id) do
    rows
    |> Enum.reduce([], fn row, acc -> step(row, id, acc) end)
    |> Enum.reverse()
    |> Enum.reject(
      &(&1.role == :assistant and &1.text == "" and &1.tools == [] and
          not is_map_key(&1, :made_up))
    )
    |> Enum.map(fn m -> %{m | tools: Enum.reverse(m.tools)} end)
  end

  defp step(%{"idx" => idx, "step_type" => type} = row, id, acc) do
    case Protobuf.decode(Base.decode16!(row["payload"] || "")) do
      {:ok, fields} -> step(type, row, fields, "#{id}:#{idx}", acc)
      :error -> acc
    end
  end

  defp step(@prompt, _row, fields, message_id, acc) do
    text = fields |> Protobuf.message(19) |> Protobuf.string(2)
    [message(message_id, :user, text || "", fields) | acc]
  end

  # A stopped try keeps its place, so the calls it made do not join another reply.
  defp step(@reply, %{"status" => @failed}, fields, message_id, acc),
    do: [message(message_id, :assistant, "", fields) | acc]

  defp step(@reply, row, fields, message_id, acc) do
    text = fields |> Protobuf.message(20) |> Protobuf.string(1)
    {text, made_up} = MadeUp.split(text || "")
    message = message_id |> message(:assistant, text, fields) |> made_up(made_up)
    [stopped(message, row["status"] == @canceled) | acc]
  end

  defp step(@tool, row, fields, message_id, acc) do
    case Protobuf.path(fields, [5, 4]) do
      nil -> acc
      call -> add_tool(acc, tool(call, row, fields), message_id, fields)
    end
  end

  defp step(_type, _row, _fields, _message_id, acc), do: acc

  defp add_tool([%{role: :assistant} = last | rest], tool, _message_id, _fields),
    do: [%{last | tools: [tool | last.tools]} | rest]

  defp add_tool(acc, tool, message_id, fields),
    do: [%{message(message_id, :assistant, "", fields) | tools: [tool]} | acc]

  defp message(message_id, role, text, fields),
    do: %{message_id: message_id, role: role, text: text, tools: [], at: at(fields)}

  defp stopped(%{text: text} = message, true) when text != "",
    do: Map.put(message, :stopped, true)

  defp stopped(message, _canceled?), do: message

  defp made_up(message, nil), do: message
  defp made_up(message, text), do: Map.put(message, :made_up, text)

  # agy's own tool names read as the live stream reads them
  # (Antigravity.tool/2): run_command is Bash, mcp_<server>_<tool> and
  # call_mcp_tool are mcp__<server>__<tool>, with the input the gate reads.
  defp tool(call, row, fields) do
    args = Protobuf.string(call, 3)
    failed? = row["status"] == @failed
    id = Protobuf.string(call, 1) || ""
    raw = Protobuf.string(call, 2) || ""
    input = input(args)

    named =
      Ontic.Harness.Antigravity.tool(
        %{"toolCallId" => id, "name" => raw, "args" => if(is_map(input), do: input, else: %{})},
        %{mounts: ["ontic"], foreign: []}
      )

    %{
      call_id: id,
      name: named.name,
      input: if(named.name == raw, do: input, else: named.gate.input),
      output: if(failed?, do: error_text(row["error"]), else: output(fields)),
      error: failed?
    }
  end

  defp input(nil), do: %{}

  defp input(args) do
    case Jason.decode(args) do
      {:ok, input} -> input
      _ -> args
    end
  end

  defp output(fields), do: fields |> Protobuf.path([140, 2]) |> Protobuf.string(1)

  defp error_text(hex) when is_binary(hex) and hex != "" do
    with {:ok, bytes} <- Base.decode16(hex),
         {:ok, fields} <- Protobuf.decode(bytes) do
      Protobuf.string(fields, 2)
    else
      _ -> nil
    end
  end

  defp error_text(_hex), do: nil

  defp at(fields) do
    with time when is_list(time) <- Protobuf.path(fields, [5, 1]),
         seconds when is_integer(seconds) <- Protobuf.integer(time, 1),
         {:ok, at} <- DateTime.from_unix(seconds) do
      micro = div(Protobuf.integer(time, 2) || 0, 1000)
      at |> DateTime.add(micro, :microsecond) |> DateTime.to_iso8601()
    else
      _ -> nil
    end
  end

  defp sqlite3,
    do:
      Ontic.Env.get(Ontic.Harness.Antigravity, [])
      |> Keyword.get(:sqlite3, "sqlite3")

  defp sqlite3_timeout,
    do:
      Ontic.Env.get(Ontic.Harness.Antigravity, [])
      |> Keyword.get(:sqlite3_timeout, to_timeout(second: 10))
end
