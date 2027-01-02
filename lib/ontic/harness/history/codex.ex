defmodule Ontic.Harness.History.Codex do
  @moduledoc """
  Reads a Codex thread from the rollout file Codex keeps under the profile
  home its pointer names, `<CODEX_HOME>/sessions/YYYY/MM/DD/rollout-<time>-<thread id>.jsonl`
  (or `archived_sessions/`), never a hard-coded home directory
  (ontic.harness.codex.history_reader). It starts no process.

  codex-cli 0.173+ writes app-server's thread items into the rollout as
  `event_msg` records of type `item_completed`, with the same item ids the
  live stream carries and the turn's id, and marks each turn with
  `task_started`. External `codex_cli_rs` CLI sessions write `response_item`
  records (`message`, `function_call`, `function_call_output`,
  `custom_tool_call`, `custom_tool_call_output`). This reader decodes both
  formats and prefers `item_completed` per turn when a rollout carries both,
  so native app-server rollouts, pure external CLI rollouts, and resumed
  hybrid rollouts all read cleanly without duplicates.

  Messages come in file order: each user message starts a turn and carries
  its turn's id, each agent message is an assistant message, and each tool
  item (command execution as Bash, file change as `apply_patch`, MCP call as
  `mcp__<server>__<tool>`, web search, a started subagent as `spawn_agent`
  with `subagent_meta` naming its thread) joins the turn's latest assistant
  message, or the next one when none came yet, with its input and output as
  the file holds them, unredacted. `read/1` serves the page; agents read
  the same file through `conversations.read`, which opens `locate/1`'s path
  and keeps the text of each message with `conversation/1`.

  `subagent/3` reads a subagent's own thread the same way: Codex writes it
  as a rollout of its own, named for the subagent's thread id, under the
  same home.
  """

  @type message :: Ontic.Harness.message()

  alias Ontic.Attachments
  alias Ontic.Harness.History.Backward
  alias Ontic.Harness.Subagent

  @window_limit 16 * 1024 * 1024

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

  @forbidden_external_segments [
    "/.config/ontic/",
    "/.config/mcpd/",
    "/.ssh/",
    "/.aws/",
    "/.gnupg/"
  ]

  @doc """
  The rollout file of the thread a pointer names: `{:ok, path}`, `{:error,
  :gone}` when the home holds none, or `{:error, {:bad_pointer, why}}` for
  a pointer with no home, a relative home or an id that is not a plain id.
  When an externally attached pointer carries a validated `external_path`,
  falls back to that read-only transcript path if the profile home lookup
  does not find a rollout. It opens nothing.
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
    if Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_-]*\z/, id) do
      roots = [Path.join(home, "sessions"), Path.join(home, "archived_sessions")]
      name = "rollout-*-" <> id <> ".jsonl"

      stored = pointer["store"]

      valid? = fn path ->
        is_binary(path) and Enum.any?(roots, &inside?(path, &1)) and
          String.ends_with?(path, "-" <> id <> ".jsonl") and File.regular?(path)
      end

      found =
        if valid?.(stored) do
          stored
        else
          Enum.find_value(roots, fn root ->
            Enum.find(Path.wildcard(Path.join([root, "**", name])), valid?)
          end)
        end

      cond do
        found != nil -> {:ok, found}
        ext = valid_external_path(pointer["external_path"]) -> {:ok, ext}
        true -> {:error, :gone}
      end
    else
      {:error, {:bad_pointer, "the thread id is not a plain id"}}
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
    do: {:error, {:bad_pointer, "the pointer names no thread id"}}

  def locate(%{"home" => home}) when is_binary(home),
    do: {:error, {:bad_pointer, "the home #{home} is not an absolute path"}}

  def locate(_pointer), do: {:error, {:bad_pointer, "the pointer names no home"}}

  defp inside?(path, dir), do: String.starts_with?(Path.expand(path), Path.expand(dir) <> "/")

  defp valid_external_path("/" <> _ = path) do
    expanded = Path.expand(path)

    if not String.contains?(path, <<0>>) and
         Path.extname(expanded) == ".jsonl" and
         Path.basename(expanded) != "auth.json" and
         not Enum.any?(@forbidden_external_segments, &String.contains?(expanded, &1)) and
         File.regular?(expanded) do
      expanded
    end
  end

  defp valid_external_path(_), do: nil

  @doc """
  The messages of the thread a pointer names, in order: `{:ok, messages}`,
  the error `locate/1` gives, or the error of a file it cannot read.
  """
  @spec read(map() | nil) :: {:ok, [message()]} | {:error, term()}
  def read(pointer) do
    with {:ok, path} <- locate(pointer) do
      messages =
        path
        |> File.stream!()
        |> Stream.with_index(1)
        |> Enum.flat_map(fn {line, n} -> items(line, n) end)
        |> messages()

      {:ok, restore_images(messages, pointer)}
    end
  rescue
    error in File.Error -> {:error, error.reason}
  end

  @doc """
  The transcript of the subagent whose thread is `work_id`, under the home
  of the session a pointer names (ontic.harness.codex.req.subagent_transcript):
  its rollout, checked to stay inside `sessions/` or `archived_sessions/`
  by real path, read bounded, with no image restored.
  `{:ok, %{messages:, truncated?:}}`, `{:error, :gone}` while Codex has
  not written it, or the error `locate/1` or the read gives.
  """
  @spec subagent(map() | nil, String.t(), keyword()) ::
          {:ok, Subagent.transcript()} | {:error, term()}
  def subagent(pointer, work_id, opts \\ [])

  def subagent(%{"home" => "/" <> _ = home}, work_id, opts) do
    roots = [Path.join(home, "sessions"), Path.join(home, "archived_sessions")]

    with true <-
           Subagent.valid_id?(work_id) ||
             {:error, {:bad_pointer, "the subagent id is not a plain id"}},
         {:ok, found} <- locate(%{"home" => home, "id" => work_id}),
         {:ok, path} <- Subagent.contained_file(found, roots, opts),
         {:ok, {bytes, cut?}} <- Subagent.read_tail(path, opts) do
      bytes
      |> String.split("\n")
      |> Stream.with_index(1)
      |> Enum.flat_map(fn {line, n} -> items(line, n) end)
      |> messages()
      |> Enum.reject(&(&1.role == :compaction))
      |> Subagent.finish(cut?, opts)
    end
  end

  def subagent(pointer, _work_id, _opts), do: locate(pointer)

  @doc "Read complete turns up to the given byte cursor."
  def window(pointer, before, from) do
    with {:ok, path} <- locate(pointer),
         {:ok, items, page} <- Backward.window(path, before, from, &window_item/2, @window_limit) do
      {:ok, Map.put(page, :messages, items |> messages() |> restore_images(pointer))}
    end
  end

  @doc false
  def read_slice(pointer, start_byte, end_byte)
      when is_integer(start_byte) and is_integer(end_byte) and end_byte >= start_byte do
    with {:ok, path} <- locate(pointer),
         {:ok, bytes} <- read_span(path, start_byte, end_byte - start_byte) do
      {items, _pos} =
        bytes
        |> :binary.split("\n", [:global])
        |> Enum.reduce({[], start_byte}, fn line, {acc, off} ->
          {Enum.reverse(items(line, off), acc), off + byte_size(line) + 1}
        end)

      {:ok, items |> Enum.reverse() |> messages() |> restore_images(pointer)}
    end
  end

  defp read_span(_path, _offset, 0), do: {:ok, ""}

  defp read_span(path, offset, len) do
    with {:ok, file} <- :file.open(path, [:read, :raw, :binary]) do
      try do
        case :file.pread(file, offset, len) do
          {:ok, bytes} -> {:ok, bytes}
          :eof -> {:ok, ""}
          {:error, reason} -> {:error, reason}
        end
      after
        :file.close(file)
      end
    end
  end

  defp window_item(line, offset) do
    case items(line, offset) do
      [{:event, %{"type" => "UserMessage", "id" => _} = data, _, at} = record] ->
        {:prompt, {:chunks, prompt_group_key(texts(data["content"]), offset)}, at, record}

      [
        {:response, %{"type" => "message", "role" => "user", "content" => content}, _, at} =
            record
      ] ->
        case real_response_user_prompt(content) do
          {:ok, text, _paths} ->
            {:prompt, {:chunks, prompt_group_key(text, offset)}, at, record}

          :skip ->
            nil
        end

      [record] ->
        {:record, record}

      [] ->
        nil
    end
  end

  defp prompt_group_key(text, offset) when is_binary(text) do
    case String.trim(text) do
      "" -> {:codex_prompt_offset, offset}
      trimmed -> {:codex_prompt, trimmed}
    end
  end

  @doc "Find a completed tool item by its id (item_completed or response_item)."
  def call(pointer, id) when is_binary(id) and id != "" do
    with {:ok, path} <- locate(pointer) do
      encoded = Jason.encode!(id)

      case Backward.fold(path, nil, %{output: nil}, fn line, offset, _stop, acc ->
             if Backward.matches?(line, encoded) do
               match_call_line(line, offset, id, acc)
             else
               {:cont, acc}
             end
           end) do
        {:ok, {:found, tool}, _cursor, _bytes} -> tool
        _ -> nil
      end
    else
      _ -> nil
    end
  end

  def call(_pointer, _id), do: nil

  defp match_call_line(line, offset, id, acc) do
    case items(line, offset) do
      [{:event, %{"id" => ^id} = data, _, _}] ->
        case item(:event, data, offset) do
          {:tool, tool} -> {:halt, {:found, Map.delete(tool, :image_sources)}, offset}
          _ -> {:cont, acc}
        end

      [{:response, %{"type" => type, "call_id" => ^id} = data, _, at}]
      when type in ["function_call_output", "custom_tool_call_output"] ->
        case item(:response, data, offset, at) do
          {:tool_result, ^id, result} -> {:cont, %{acc | output: result}}
          _ -> {:cont, acc}
        end

      [{:response, %{"type" => type} = data, _, at}]
      when type in ["function_call", "custom_tool_call"] ->
        case item(:response, data, offset, at) do
          {:tool, %{call_id: ^id} = tool} ->
            merged =
              tool
              |> Map.merge(acc.output || %{})
              |> Map.delete(:image_sources)

            {:halt, {:found, merged}, offset}

          _ ->
            {:cont, acc}
        end

      _ ->
        {:cont, acc}
    end
  end

  @doc """
  Every compaction of the thread, the oldest first: its id, its time and the tokens before and
  after it. Codex tells those in the token counts around it, as it does live, and never why.
  """
  @spec compactions(map() | nil) :: {:ok, [map()]} | {:error, term()}
  def compactions(pointer) do
    with {:ok, path} <- locate(pointer) do
      {found, _used, _left} = path |> File.stream!() |> Enum.reduce({[], nil, nil}, &compacted/2)
      {:ok, Enum.reverse(found)}
    end
  rescue
    error in File.Error -> {:error, error.reason}
  end

  defp compacted(line, {found, used, left} = acc) do
    cond do
      Backward.matches?(line, ~s("token_count")) ->
        case Jason.decode(line) do
          {:ok, %{"payload" => %{"type" => "token_count", "info" => %{} = info}}} ->
            counted(info["last_token_usage"], acc)

          _ ->
            acc
        end

      Backward.matches?(line, ["ContextCompaction", "contextCompaction"]) ->
        case items(line, 0) do
          [{:event, %{"type" => type, "id" => id}, _turn, at}]
          when type in ["ContextCompaction", "contextCompaction"] ->
            {[%{message_id: id, at: at, pre_tokens: used, post_tokens: left} | found], left, nil}

          _ ->
            acc
        end

      true ->
        acc
    end
  end

  # A request, or the size that a compaction left, which names no request.
  defp counted(%{"input_tokens" => input, "output_tokens" => output}, {found, _used, _left})
       when is_integer(input) and is_integer(output) and input + output > 0,
       do: {found, input + output, nil}

  defp counted(%{"total_tokens" => left}, {found, used, _left})
       when is_integer(left) and left > 0,
       do: {found, used, left}

  defp counted(_none, acc), do: acc

  @doc "Codex encrypts its summaries, so none can be read."
  @spec compaction(map() | nil, String.t()) :: {:error, :encrypted}
  def compaction(_pointer, _id), do: {:error, :encrypted}

  @doc "Fold the conversation's lines from latest to earliest."
  def backward(path, before, acc, reduce), do: Backward.fold(path, before, acc, reduce)

  @doc false
  def conversation(lines), do: Enum.flat_map(lines, &conversation_line/1)

  @doc false
  def conversation_line(line) do
    for {source, data, _, at} <- items(line, 0),
        message <- conversation_item(item(source, data, 0, at)),
        message.text != "",
        do: message
  end

  defp conversation_item({:user, _id, text, _paths}), do: [%{role: "user", text: text}]
  defp conversation_item({:assistant, _id, text}), do: [%{role: "assistant", text: text}]

  defp conversation_item({:tool, tool}),
    do: [%{role: "assistant", text: Enum.join(["[called #{tool.name}]" | result(tool)], "\n")}]

  defp conversation_item({:tool_result, _call_id, %{output: output}})
       when is_binary(output) and output != "",
       do: [%{role: "assistant", text: "[tool result] " <> String.slice(output, 0, 2_000)}]

  defp conversation_item(_compaction_or_nil), do: []

  defp result(%{output: output}) when is_binary(output) and output != "",
    do: ["[tool result] " <> String.slice(output, 0, 2_000)]

  defp result(_tool), do: []

  @item_bytes Enum.map(
                ~w(UserMessage AgentMessage CommandExecution FileChange McpToolCall ImageView WebSearch
                   ImageGeneration imageGeneration SubAgentActivity subAgentActivity CollabAgentToolCall collabAgentToolCall
                   ContextCompaction contextCompaction),
                &<<34, &1::binary, 34>>
              )

  @response_types ~w(message function_call function_call_output custom_tool_call custom_tool_call_output)
  @response_bytes Enum.map(@response_types, &<<34, &1::binary, 34>>)

  # {source, item, turn id, timestamp} of an item_completed or response_item record.
  defp items(line, offset) do
    cond do
      Backward.matches?(line, ~s("item_completed")) and Backward.matches?(line, @item_bytes) ->
        decode_event_items(line)

      Backward.matches?(line, ~s("response_item")) and Backward.matches?(line, @response_bytes) ->
        decode_response_items(line, offset)

      true ->
        []
    end
  end

  defp decode_event_items(line) do
    case Jason.decode(line) do
      {:ok,
       %{
         "type" => "event_msg",
         "payload" => %{"type" => "item_completed", "item" => %{} = item} = payload
       } = record} ->
        [{:event, item, payload["turn_id"], record["timestamp"]}]

      _ ->
        []
    end
  end

  defp decode_response_items(line, offset) do
    case Jason.decode(line) do
      {:ok, %{"type" => "response_item", "payload" => %{"type" => type} = payload} = record}
      when type in @response_types ->
        [{:response, Map.put_new(payload, "_offset", offset), nil, record["timestamp"]}]

      _ ->
        []
    end
  end

  # Builds messages from decoded items, preferring `:event` (`item_completed`)
  # records per turn whenever a turn contains any `:event` items so rollouts
  # carrying both `response_item` and `item_completed` never duplicate messages.
  defp messages(items) do
    parsed =
      for {source, data, turn, at} <- items,
          parsed_item = item(source, data, data["_offset"] || 0, at),
          parsed_item != nil do
        {source, parsed_item, turn, at}
      end

    deduped = prefer_events_per_turn(parsed)

    results =
      for {_, {:tool_result, call_id, res}, _, _} <- deduped, into: %{} do
        {call_id, res}
      end

    {done, _turn, open, waiting} =
      Enum.reduce(deduped, {[], nil, nil, []}, fn {_source, parsed_item, turn, at},
                                                  {done, current, open, waiting} ->
        case parsed_item do
          {:user, id, text, paths} ->
            done = close(done, open, waiting, current)
            message = %{message_id: id, role: :user, text: text, tools: [], at: at, turn: turn}
            message = if paths == [], do: message, else: Map.put(message, :local_images, paths)
            {[message | done], turn, nil, []}

          {:assistant, id, text} ->
            done = close(done, open, waiting, current)

            message = %{
              message_id: id,
              role: :assistant,
              text: text,
              tools: [],
              at: at,
              turn: turn
            }

            {done, turn, message, []}

          {:compaction, id} ->
            done = close(done, open, waiting, current)

            message = %{
              message_id: id,
              role: :compaction,
              text: "",
              tools: [],
              at: at,
              turn: turn,
              summary?: false
            }

            {[message | done], current, nil, []}

          {:tool, tool} when open != nil ->
            tool = merge_tool_result(tool, results)
            {done, turn, %{open | tools: [tool | open.tools]}, waiting}

          {:tool, tool} ->
            tool = merge_tool_result(tool, results)
            {done, turn, nil, [Map.put(tool, :at, at) | waiting]}

          {:tool_result, _call_id, _res} ->
            {done, current, open, waiting}

          nil ->
            {done, current, open, waiting}
        end
      end)

    done |> close(open, waiting, nil) |> Enum.reverse()
  end

  defp merge_tool_result(tool, results) do
    case Map.get(results, tool.call_id) do
      nil -> tool
      res -> Map.merge(tool, res)
    end
  end

  # Segment parsed items into turns; within any turn that has at least one
  # `:event` (`item_completed`) entry, drop `:response` entries.
  defp prefer_events_per_turn(parsed) do
    {turns, current} =
      Enum.reduce(parsed, {[], []}, fn entry, {turns, current} ->
        case entry do
          {:event, {:user, _, _, _}, _, _} ->
            if only_response_users?(current) do
              {turns, [entry | current]}
            else
              {finish_turn(turns, current), [entry]}
            end

          {:response, {:user, _, _, _}, _, _} ->
            {finish_turn(turns, current), [entry]}

          _ ->
            {turns, [entry | current]}
        end
      end)

    turns
    |> finish_turn(current)
    |> Enum.reverse()
    |> Enum.flat_map(fn turn_items ->
      if Enum.any?(turn_items, &(elem(&1, 0) == :event)) do
        Enum.filter(turn_items, &(elem(&1, 0) == :event))
      else
        turn_items
      end
    end)
  end

  defp only_response_users?([]), do: false

  defp only_response_users?(items) do
    Enum.all?(items, &match?({:response, {:user, _, _, _}, _, _}, &1))
  end

  defp finish_turn(turns, []), do: turns
  defp finish_turn(turns, current), do: [Enum.reverse(current) | turns]

  # Ends the open message. Tools that ran before any assistant message of
  # their turn get an empty one of their own, under the first tool's id, so
  # they read before the reply that follows them, as they streamed.
  defp close(done, nil, [], _turn), do: done

  defp close(done, nil, waiting, turn) do
    [first | _] = tools = Enum.reverse(waiting)

    message = %{
      message_id: first.call_id,
      role: :assistant,
      text: "",
      tools: Enum.map(tools, &Map.delete(&1, :at)),
      at: first[:at],
      turn: turn
    }

    [message | done]
  end

  defp close(done, open, [], _turn), do: [%{open | tools: Enum.reverse(open.tools)} | done]

  ## Decoding items

  defp item(:event, data, _offset, _at), do: item(data)

  defp item(
         :response,
         %{"type" => "message", "role" => "user", "content" => content} = payload,
         offset,
         _at
       ) do
    case real_response_user_prompt(content) do
      {:ok, text, paths} ->
        id =
          case payload["id"] do
            id when is_binary(id) and id != "" -> id
            _ -> "codex-u-#{offset}"
          end

        {:user, id, text, paths}

      :skip ->
        nil
    end
  end

  defp item(
         :response,
         %{"type" => "message", "role" => "assistant", "content" => content} = payload,
         offset,
         _at
       ) do
    text = response_texts(content)

    if String.trim(text) == "" do
      nil
    else
      id =
        case payload["id"] do
          id when is_binary(id) and id != "" -> id
          _ -> "codex-a-#{offset}"
        end

      {:assistant, id, text}
    end
  end

  defp item(:response, %{"type" => "function_call"} = payload, offset, at) do
    response_tool_call(payload, payload["arguments"], offset, at)
  end

  defp item(:response, %{"type" => "custom_tool_call"} = payload, offset, at) do
    response_tool_call(payload, payload["input"] || payload["arguments"], offset, at)
  end

  defp item(:response, %{"type" => type} = payload, _offset, at)
       when type in ["function_call_output", "custom_tool_call_output"] do
    case payload["call_id"] || payload["id"] do
      call_id when is_binary(call_id) and call_id != "" ->
        {out, error?} = response_output(payload["output"], payload["is_error"] == true)

        {:tool_result, call_id,
         %{
           output: out,
           error: error?,
           ended_at: at
         }}

      _ ->
        nil
    end
  end

  defp item(:response, _payload, _offset, _at), do: nil

  defp item(source, data, offset), do: item(source, data, offset, nil)

  defp response_tool_call(payload, raw_args, offset, at) do
    call_id =
      case payload["call_id"] || payload["id"] do
        id when is_binary(id) and id != "" -> id
        _ -> "codex-call-#{offset}"
      end

    raw_name = payload["name"] || "tool"
    decoded = decode_tool_args(raw_args)
    {name, input} = normalize_response_tool(raw_name, decoded)

    {:tool,
     %{
       call_id: call_id,
       name: name,
       input: input,
       output: nil,
       error: false,
       started_at: at
     }}
  end

  defp decode_tool_args(args) when is_map(args), do: args

  defp decode_tool_args(args) when is_binary(args) do
    case Jason.decode(args) do
      {:ok, %{} = map} -> map
      _ -> args
    end
  end

  defp decode_tool_args(_), do: %{}

  defp normalize_response_tool(name, args)
       when name in ["shell", "shell_command", "exec_command", "local_shell_call"] do
    command =
      case args do
        %{"command" => [_ | _] = argv} -> unwrap(argv)
        %{"command" => cmd} when is_binary(cmd) -> cmd
        %{"cmd" => [_ | _] = argv} -> unwrap(argv)
        %{"cmd" => cmd} when is_binary(cmd) -> cmd
        %{"script" => cmd} when is_binary(cmd) -> cmd
        cmd when is_binary(cmd) -> cmd
        _ -> ""
      end

    input =
      if is_map(args),
        do: Map.put(args, "command", command),
        else: %{"command" => command}

    {"Bash", input}
  end

  defp normalize_response_tool("apply_patch", patch) when is_binary(patch),
    do: {"apply_patch", %{"patch" => patch}}

  defp normalize_response_tool(name, args) when is_map(args), do: {name, args}
  defp normalize_response_tool(name, args) when is_binary(args), do: {name, %{"input" => args}}
  defp normalize_response_tool(name, _args), do: {name, %{}}

  defp response_output(text, is_error) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, %{"output" => out} = map} when is_binary(out) ->
        code = get_in(map, ["metadata", "exit_code"])
        {out, is_error or nonzero?(code)}

      _ ->
        {text, is_error}
    end
  end

  defp response_output(%{"output" => out} = map, is_error) when is_binary(out) do
    code = get_in(map, ["metadata", "exit_code"])
    {out, is_error or nonzero?(code)}
  end

  defp response_output(%{"content" => content}, is_error),
    do: {response_texts(content), is_error}

  defp response_output(blocks, is_error) when is_list(blocks),
    do: {response_texts(blocks), is_error}

  defp response_output(_other, is_error), do: {"", is_error}

  defp real_response_user_prompt(content) do
    text = response_texts(content)
    paths = local_paths(content)
    trimmed = String.trim(text)

    cond do
      trimmed == "" and paths == [] -> :skip
      trimmed != "" and String.starts_with?(trimmed, @codex_injected) -> :skip
      true -> {:ok, text, paths}
    end
  end

  defp response_texts(content) when is_list(content) do
    content
    |> Enum.flat_map(fn
      %{"type" => type, "text" => text}
      when type in ["input_text", "output_text", "text", "Text"] and is_binary(text) ->
        [text]

      %{"text" => text} when is_binary(text) ->
        [text]

      _part ->
        []
    end)
    |> Enum.join("\n")
  end

  defp response_texts(text) when is_binary(text), do: text
  defp response_texts(_), do: ""

  defp item(%{"type" => "UserMessage", "id" => id} = item),
    do: {:user, id, texts(item["content"]), local_paths(item["content"])}

  defp item(%{"type" => "AgentMessage", "id" => id} = item),
    do: {:assistant, id, texts(item["content"])}

  defp item(%{"type" => "CommandExecution", "id" => id} = item) do
    command =
      case item["command"] do
        [_ | _] = argv -> unwrap(argv)
        text when is_binary(text) -> text
        _ -> ""
      end

    {:tool,
     %{
       call_id: id,
       name: "Bash",
       input:
         Map.reject(
           %{"command" => command, "commandActions" => actions(item["parsed_cmd"])},
           &is_nil(elem(&1, 1))
         ),
       output: item["aggregated_output"],
       error: item["status"] in ["failed", "declined"] or nonzero?(item["exit_code"]),
       denied: item["status"] == "declined"
     }}
  end

  defp item(%{"type" => "FileChange", "id" => id} = item) do
    changes = item["changes"] || %{}

    {:tool,
     %{
       call_id: id,
       name: "apply_patch",
       input: %{"changes" => changes},
       output:
         Enum.join(
           Enum.filter([item["stdout"], item["stderr"]], &(is_binary(&1) and &1 != "")),
           "\n"
         ),
       error: item["status"] in ["failed", "declined"],
       denied: item["status"] == "declined"
     }}
  end

  defp item(%{"type" => "McpToolCall", "id" => id} = item) do
    result = item["result"] || %{}

    {:tool,
     %{
       call_id: id,
       name: "mcp__#{item["server"]}__#{item["tool"]}",
       input: item["arguments"],
       output: texts(result["content"]) |> blank_to(item["error"]),
       image_sources:
         if(Attachments.inline_images?(item["tool"]),
           do: Attachments.image_sources(result["content"]),
           else: []
         ),
       error:
         result["isError"] == true or item["status"] in ["failed", "declined"] or
           item["error"] != nil,
       denied: item["status"] == "declined"
     }}
  end

  defp item(%{"type" => "ImageView", "id" => id, "path" => path}) when is_binary(path) do
    {:tool,
     %{
       call_id: id,
       name: "view_image",
       input: %{"path" => path},
       output: "",
       error: false,
       image_sources: [{:path, path}]
     }}
  end

  # Codex's own image tool, as the live item reads it
  # (`Ontic.Harness.Codex.generated_image/1`).
  defp item(%{"type" => type, "id" => id} = item)
       when type in ["ImageGeneration", "imageGeneration"] do
    {:tool,
     %{
       call_id: id,
       name: "image_generation",
       input: %{"prompt" => item["revised_prompt"] || item["revisedPrompt"]},
       output: "",
       error: item["status"] == "failed",
       image_sources: Ontic.Harness.Codex.generated_image(item)
     }}
  end

  defp item(%{"type" => "WebSearch", "id" => id} = item),
    do:
      {:tool,
       %{
         call_id: id,
         name: "web_search",
         input: %{"query" => item["query"]},
         output: "",
         error: false
       }}

  # A subagent the session started, as the spawn call that started it. A
  # re-task or any other collaboration call adds nothing.
  defp item(%{"type" => type, "id" => id} = item)
       when type in ["SubAgentActivity", "subAgentActivity"] do
    thread = item["agentThreadId"] || item["agent_thread_id"]

    if (item["kind"] || "started") == "started" and is_binary(thread),
      do: spawn_tool(id, thread, item["agentPath"] || item["agent_path"]),
      else: nil
  end

  defp item(%{"type" => type, "id" => id} = item)
       when type in ["CollabAgentToolCall", "collabAgentToolCall"] do
    case {item["tool"], item["receiverThreadIds"] || item["receiver_thread_ids"]} do
      {tool, [thread]} when tool in ["spawn_agent", "spawnAgent"] and is_binary(thread) ->
        # The model and effort the spawn asked for (ontic.harness.codex.req.subagent_model).
        picked = %{
          model: item["model"],
          effort: item["reasoningEffort"] || item["reasoning_effort"]
        }

        spawn_tool(id, thread, item["agentPath"] || item["agent_path"], picked)

      _ ->
        nil
    end
  end

  # Codex compacted the context here. It keeps no summary to read.
  defp item(%{"type" => type, "id" => id})
       when type in ["ContextCompaction", "contextCompaction"],
       do: {:compaction, id}

  defp item(_item), do: nil

  defp spawn_tool(id, thread, path, picked \\ %{}) do
    name = if is_binary(path), do: Path.basename(path)

    meta =
      %{agent_id: thread, name: name}
      |> Map.merge(picked)
      |> Map.reject(fn {_key, value} -> not is_binary(value) or value == "" end)

    {:tool,
     %{
       call_id: id,
       name: "spawn_agent",
       input: Map.reject(%{"name" => name}, &is_nil(elem(&1, 1))),
       output: "",
       error: false,
       subagent_meta: meta
     }}
  end

  # The rollout's parsed_cmd as the live stream's commandActions, so a
  # reloaded read, search or listing reads as one, as it did live.
  defp actions(parsed) when is_list(parsed) do
    for %{"type" => type} = action <- parsed do
      action
      |> Map.take(~w(name path query))
      |> Map.merge(%{"type" => action_type(type), "command" => action["cmd"]})
    end
  end

  defp actions(_parsed), do: nil

  defp action_type("list_files"), do: "listFiles"
  defp action_type(type), do: type

  defp blank_to("", other) when is_binary(other), do: other
  defp blank_to("", %{"message" => message}), do: message
  defp blank_to(text, _other), do: text

  defp nonzero?(code), do: is_integer(code) and code != 0

  # Codex runs a command through its login shell, argv ["/bin/zsh", "-lc", script].
  defp unwrap([shell, flag, script]) when is_binary(script) do
    if Path.basename(shell) in ~w(sh bash zsh) and flag =~ ~r/^-l?c$/,
      do: script,
      else: Enum.join([shell, flag, script], " ")
  end

  defp unwrap(argv), do: Enum.join(argv, " ")

  defp local_paths(content) do
    for %{"type" => type, "path" => path} <- List.wrap(content),
        type in ["localImage", "local_image"],
        is_binary(path),
        do: path
  end

  defp restore_images(messages, pointer) do
    session =
      if Enum.any?(messages, fn m ->
           m[:local_images] != nil or Enum.any?(m.tools, &(&1[:image_sources] not in [nil, []]))
         end) do
        Attachments.history_session(pointer, :codex)
      end

    Enum.map(messages, fn message ->
      message
      |> restore_prompt(session)
      |> Map.update!(:tools, fn tools ->
        Enum.map(tools, fn tool ->
          case Map.pop(tool, :image_sources) do
            {[_ | _] = sources, tool} ->
              Map.put(
                tool,
                :images,
                Attachments.store_sources(session, sources, "Image from agent")
              )

            {_empty, tool} ->
              tool
          end
        end)
      end)
    end)
  end

  defp restore_prompt(%{local_images: paths} = message, session) do
    refs = Enum.flat_map(paths, &Attachments.local_ref(session, &1))
    message |> Map.delete(:local_images) |> Map.put(:attachments, refs)
  end

  defp restore_prompt(message, _session), do: message

  defp texts(content) when is_list(content) do
    content
    |> Enum.flat_map(fn
      %{"text" => text} when is_binary(text) -> [text]
      _part -> []
    end)
    |> Enum.join("\n")
  end

  defp texts(text) when is_binary(text), do: text
  defp texts(_content), do: ""
end
