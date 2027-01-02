defmodule Ontic.Harness.Grok.Store do
  @moduledoc """
  Reads a Grok session from Grok's own store
  (ontic.harness.acp.req.history_from_store):
  `$GROK_HOME/sessions/<cwd, URL-encoded>/<session id>/updates.jsonl` under the
  pointer's profile home (S0a). Each line is one update as Grok sent it to
  its client, wrapped as `{timestamp, method, params}`. This module reads the
  file and starts nothing, so no second Grok ever loads a session a live
  one holds (04a T21, 04e M7). Under the Grok home it reads only that
  file, the counters in `signals.json` beside it (`signals/1`) and the pictures a finished `image_gen` or `image_edit` call
  saved, which `read/1` and `window/3` keep in the thread's attachments
  through `thread.show_image`'s path rule, and never `auth.json`.

  The lines read: `user_message_chunk` (the owner's prompt, one per
  `promptIndex`), `agent_thought_chunk`, `agent_message_chunk`, `tool_call`
  and `tool_call_update`, and the `turn_completed` that ends each turn.
  Thoughts' text and Grok's own notices are left out. A message opens on
  its first thought or text and ends where a tool call starts, and the call
  joins it, as the live client (`Ontic.Harness.Grok`) opens and ends
  messages. An `auto_compact_completed`, which also `/compact` ends with, comes back as
  `%{role: :compaction}` named `<session id>:<n>`, where n counts them from 0.
  `compaction/2` reads its summary from `compaction/segment_<n>.md` beside the file, which Grok
  numbers the same way. Grok's chunks carry no message id, but each names its model
  stream, so a message is named after the stream it opens in
  (`message_id/1`), the name the live client gives it, and a page that
  reattaches mid-turn matches the two. A message that opens on a line
  naming no stream is named `<session id>:b<byte offset>`.
  """

  alias Ontic.Attachments
  alias Ontic.Harness.Grok
  alias Ontic.Harness.History.Backward
  alias Ontic.Harness.Subagent
  alias Ontic.Ops.Disk

  @window_limit 16 * 1024 * 1024
  # A segment holds its summary before the turns it was made from, which can be megabytes.
  @summary_bytes 1024 * 1024
  @summary_head "## Summary (curated by compaction step)"
  @summary_ends [
    "\n## Verbatim turns\n",
    "\n## Turns (balanced detail)\n",
    "\n## Turn signatures\n"
  ]
  # Its time is in whole seconds, and the compaction is told a moment after it is written.
  @segment_slack_s 5
  @forbidden_external_segments [
    "/.config/ontic/",
    "/.config/mcpd/",
    "/.ssh/",
    "/.aws/",
    "/.gnupg/"
  ]

  @doc """
  The id of a message that opens on an update whose `_meta` is `meta`:
  the model stream it names, `<promptId>:<streamStartMs>`, or nil when it
  names none. Grok 1.0.70 puts both on every thought, text and tool call
  update, live and in `updates.jsonl`; one stream is one model reply, whose
  text comes before its tool calls.
  """
  @spec message_id(term()) :: String.t() | nil
  def message_id(%{"promptId" => prompt, "streamStartMs" => ms})
      when is_binary(prompt) and prompt != "" and is_integer(ms),
      do: "#{prompt}:#{ms}"

  def message_id(_meta), do: nil

  @doc "The store file of session `id` started in `cwd` under Grok home `home`."
  @spec path(Path.t(), Path.t(), String.t()) :: Path.t()
  def path(home, cwd, id),
    do:
      Path.join([home, "sessions", URI.encode(cwd, &URI.char_unreserved?/1), id, "updates.jsonl"])

  @doc "The counters Grok keeps beside the store file `path`, or nil."
  @spec signals(Path.t() | nil) :: map() | nil
  def signals(nil), do: nil

  def signals(path) do
    with {:ok, body} <- path |> Path.dirname() |> Path.join("signals.json") |> File.read(),
         {:ok, %{} = signals} <- Jason.decode(body) do
      signals
    else
      _none -> nil
    end
  end

  @doc """
  The store file a pointer names: its `store` when that file is there, else
  the one session directory with its id under the home's sessions.
  `{:ok, path}`, `{:error, :gone}` or `{:error, {:bad_pointer, why}}`. It
  opens nothing.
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
      sessions = Path.expand(Path.join(home, "sessions"))

      stored =
        case pointer["store"] do
          "/" <> _ = store -> Path.expand(store)
          _ -> nil
        end

      found =
        if valid_store?(stored, sessions, id) do
          stored
        else
          [sessions, "*", id, "updates.jsonl"]
          |> Path.join()
          |> Path.wildcard()
          |> Enum.find(&valid_store?(&1, sessions, id))
        end

      cond do
        found != nil -> {:ok, found}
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

  def locate(_pointer), do: {:error, {:bad_pointer, "the pointer names no Grok home"}}

  defp valid_store?(file, sessions, id) do
    is_binary(file) and String.starts_with?(file, sessions <> "/") and
      Path.basename(file) == "updates.jsonl" and Path.basename(Path.dirname(file)) == id and
      File.regular?(file)
  end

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
  The messages of the session a pointer names, in order: `{:ok, messages}` or
  the error `locate/1` gives. A line that does not decode, such as the
  last line while Grok writes it, is skipped.
  """
  @spec read(map() | nil) :: {:ok, [Ontic.Harness.message()]} | {:error, term()}
  def read(pointer) do
    with {:ok, file} <- locate(pointer) do
      records =
        file
        |> File.stream!([], 64 * 1024)
        |> Stream.transform(
          fn -> {0, []} end,
          &forward_lines/2,
          fn {offset, carry} -> {[{IO.iodata_to_binary(Enum.reverse(carry)), offset}], nil} end,
          fn _ -> :ok end
        )
        |> Stream.map(fn {line, offset} -> decode(line, offset) end)
        |> Stream.reject(&is_nil/1)

      {:ok, records |> messages(pointer["id"]) |> numbered(file) |> restore_images(pointer)}
    end
  rescue
    File.Error -> {:error, :gone}
  end

  defp forward_lines(chunk, {offset, carry}) do
    case :binary.split(chunk, "\n", [:global]) do
      [partial] ->
        {[], {offset, [partial | carry]}}

      [first | rest] ->
        {complete, [partial]} = Enum.split(rest, -1)
        first = IO.iodata_to_binary(Enum.reverse(carry, [first]))

        {lines, offset} =
          Enum.map_reduce([first | complete], offset, fn line, offset ->
            {{line, offset}, offset + byte_size(line) + 1}
          end)

        {lines, {offset, [partial]}}
    end
  end

  @doc "Read complete turns up to the given byte cursor."
  def window(pointer, before, from) do
    with {:ok, path} <- locate(pointer),
         {:ok, records, page} <-
           Backward.window(path, before, from, &window_record/2, @window_limit) do
      {:ok,
       Map.put(
         page,
         :messages,
         records |> messages(pointer["id"]) |> numbered(path) |> restore_images(pointer)
       )}
    end
  end

  @doc false
  def read_slice(pointer, start_byte, end_byte)
      when is_integer(start_byte) and is_integer(end_byte) and end_byte >= start_byte do
    with {:ok, path} <- locate(pointer),
         {:ok, bytes} <- read_span(path, start_byte, end_byte - start_byte) do
      {records, _pos} =
        bytes
        |> :binary.split("\n", [:global])
        |> Enum.reduce({[], start_byte}, fn line, {acc, off} ->
          next_off = off + byte_size(line) + 1

          case decode(line, off) do
            nil -> {acc, next_off}
            record -> {[record | acc], next_off}
          end
        end)

      {:ok,
       records
       |> Enum.reverse()
       |> messages(pointer["id"])
       |> numbered(path)
       |> restore_images(pointer)}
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

  defp window_record(line, offset) do
    case decode(line, offset) do
      {"user_message_chunk", update, _, at, _} = record ->
        key =
          case get_in(update, ["_meta", "promptIndex"]) do
            nil -> offset
            index -> {:chunks, index}
          end

        {:prompt, key, at, record}

      nil ->
        nil

      record ->
        {:record, record}
    end
  end

  @compactions ~w(auto_compact_started auto_compact_completed auto_compact_failed auto_compact_cancelled)
  @compaction_bytes Enum.map(@compactions, &<<34, &1::binary, 34>>)
  @variants ~w(user_message_chunk agent_message_chunk agent_thought_chunk tool_call tool_call_update turn_completed) ++
              @compactions
  @variant_bytes Enum.map(@variants, &<<34, &1::binary, 34>>)

  defp decode(line, offset) do
    if Backward.matches?(line, @variant_bytes) do
      case Jason.decode(line) do
        {:ok,
         %{"params" => %{"update" => %{"sessionUpdate" => variant} = update} = params} = record}
        when variant in @variants ->
          {variant, update, message_id(params["_meta"]), at(record, params), offset}

        _ ->
          nil
      end
    end
  end

  @doc """
  One `updates.jsonl` line as the fold reads it, or nil for a line it
  skips; `offset` names a message that opens on a line naming no stream.
  Lines decode independently, so a caller may decode them in parallel and
  fold them in order with `fold/2`.
  """
  @spec decode_line(String.t(), non_neg_integer()) :: tuple() | nil
  def decode_line(line, offset), do: decode(line, offset)

  @doc """
  The messages of session `id`'s decoded lines (`decode_line/2`), in order, without its
  compactions, whose number only the whole file tells.
  """
  @spec fold(Enumerable.t(), String.t()) :: [map()]
  def fold(records, id), do: records |> messages(id) |> Enum.reject(&(&1.role == :compaction))

  @doc """
  Every compaction of the session, the oldest first: its id, its time, its trigger and the tokens
  before and after it. Grok tells of a start only when it compacts on its own.
  """
  @spec compactions(map() | nil) :: {:ok, [map()]} | {:error, term()}
  def compactions(pointer) do
    with {:ok, path} <- locate(pointer) do
      {:ok, for(one <- compacted(path), do: Map.put(named(one, path), :summary?, true))}
    end
  rescue
    File.Error -> {:error, :gone}
  end

  @doc "How many compactions the store at `path` tells of from before the time `at`."
  @spec compactions_before(Path.t() | nil, DateTime.t()) :: non_neg_integer() | nil
  def compactions_before(nil, _at), do: nil

  def compactions_before(path, at) do
    # The one at that time can be in the file already.
    before = DateTime.add(at, -1)
    path |> compacted() |> Enum.count(&(&1.at != nil and DateTime.before?(moment(&1.at), before)))
  rescue
    File.Error -> nil
  end

  @doc """
  The summary of the compaction `id`, one that `compactions/1` names:
  `{:ok, %{trigger:, pre_tokens:, post_tokens:, at:, summary:}}`, or `{:error, :gone}` when this
  session told of no such compaction or keeps no summary of it. The path comes from the session's
  own file alone, and a link that leads out of its folder is no summary.
  """
  @spec compaction(map() | nil, String.t()) :: {:ok, map()} | {:error, term()}
  def compaction(pointer, id) when is_binary(id) do
    with {:ok, path} <- locate(pointer) do
      found = compacted(path)

      case Enum.find(found, &(named(&1, path).message_id == id)) do
        nil ->
          {:error, :gone}

        %{n: n} = one ->
          previous = if n > 0, do: Enum.at(found, n - 1).at

          with {:ok, text} <- segment(path, one, previous) do
            {:ok,
             one
             |> Map.take([:trigger, :pre_tokens, :post_tokens, :at])
             |> Map.put(:summary, text)}
          end
      end
    end
  rescue
    File.Error -> {:error, :gone}
  end

  def compaction(_pointer, _id), do: {:error, :gone}

  defp named(%{n: n} = one, path) do
    conversation = path |> Path.dirname() |> Path.basename()
    one |> Map.drop([:n, :offset]) |> Map.put(:message_id, "#{conversation}:#{n}")
  end

  defp compacted(path) do
    {found, _started, _offset} =
      path
      |> File.stream!()
      |> Enum.reduce({[], nil, 0}, fn line, {found, started, offset} ->
        next = offset + byte_size(line)
        record = if Backward.matches?(line, @compaction_bytes), do: decode(line, offset)

        case record do
          {"auto_compact_started", update, _id, _at, _offset} ->
            {found, update, next}

          {"auto_compact_completed", update, _id, at, _offset} ->
            one = Map.merge(sizes(update, started), %{n: length(found), at: at, offset: offset})
            {[one | found], nil, next}

          {ended, _update, _id, _at, _offset} when ended in @compactions ->
            {found, nil, next}

          _other ->
            {found, started, next}
        end
      end)

    Enum.reverse(found)
  end

  @doc "What an `auto_compact_completed` says, `started` being the update of its start, or nil."
  @spec sizes(map(), map() | nil) :: map()
  def sizes(update, started) do
    %{
      trigger: if(started, do: :auto, else: :manual),
      pre_tokens: count(update["tokens_before"]) || count(started["tokens_used"]),
      post_tokens: count(update["tokens_after"])
    }
  end

  defp count(n), do: if(is_integer(n) and n >= 0, do: n)

  # A page of the file does not say how many came before it.
  defp numbered(messages, path) do
    if Enum.any?(messages, &(&1.role == :compaction)) do
      found = Map.new(compacted(path), &{&1.offset, named(&1, path)})

      Enum.flat_map(messages, fn
        %{role: :compaction, offset: offset} = message ->
          for one <- List.wrap(found[offset]),
              do: message |> Map.delete(:offset) |> Map.merge(one) |> Map.put(:summary?, true)

        message ->
          [message]
      end)
    else
      messages
    end
  end

  defp segment(path, one, previous) do
    dir = Path.dirname(path)
    name = "segment_#{one.n |> Integer.to_string() |> String.pad_leading(3, "0")}.md"
    segment = Path.join("compaction", name)

    with {:ok, file} <- Subagent.contained_file(Path.join(dir, segment), [dir]),
         # A link inside the folder is none that Grok made.
         {:ok, own} <- Disk.realpath(dir),
         true <- file == Path.join(own, segment),
         {:ok, text} <- Subagent.read_head(file, @summary_bytes),
         true <- written?(text, one.at, previous),
         [_head, rest] <- String.split(text, @summary_head, parts: 2),
         [summary | _turns] <- String.split(rest, @summary_ends, parts: 2),
         summary when summary not in ["", "(empty)"] <- String.trim(summary) do
      {:ok, summary}
    else
      _none -> {:error, :gone}
    end
  end

  # Grok can skip a segment, and then the numbers after it are those of other compactions.
  defp written?(text, at, previous) do
    with [_, time] <- Regex.run(~r/^- Timestamp: (\S+)$/m, text),
         %DateTime{} = written <- moment(time),
         %DateTime{} = told <- moment(at) do
      not DateTime.after?(written, DateTime.add(told, @segment_slack_s)) and
        (previous == nil or
           DateTime.after?(written, DateTime.add(moment(previous), -@segment_slack_s)))
    else
      _untold -> true
    end
  end

  defp moment(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} -> at
      _error -> nil
    end
  end

  defp moment(_none), do: nil

  defp messages(records, id) do
    records
    |> Enum.reduce(
      %{messages: [], open?: false, tools: %{}, prompt: nil},
      fn {variant, update, message_id, at, offset}, acc ->
        variant = if variant == "auto_compact_completed", do: {variant, offset}, else: variant
        step(variant, update, message_id || "#{id}:b#{offset}", at, acc)
      end
    )
    |> finish()
  end

  @doc "Find a call by scanning backward and folding only its own updates."
  def call(pointer, id) when is_binary(id) and id != "" do
    with {:ok, file} <- locate(pointer) do
      encoded = Jason.encode!(id)
      init = %{seen_call?: false, events: []}

      case Backward.fold(file, nil, init, fn line, offset, _stop, acc ->
             cond do
               Backward.matches?(line, encoded) ->
                 case decode(line, 0) do
                   {"tool_call", %{"toolCallId" => ^id} = update, _, _, _} ->
                     {:cont, %{seen_call?: true, events: [{:call, update} | acc.events]}}

                   {"tool_call_update", %{"toolCallId" => ^id} = update, _, _, _} ->
                     {:cont, %{acc | events: [{:update, update} | acc.events]}}

                   _ ->
                     {:cont, acc}
                 end

               acc.seen_call? and Backward.matches?(line, ~s("user_message_chunk")) ->
                 {:halt, acc, offset}

               true ->
                 {:cont, acc}
             end
           end) do
        {:ok, %{seen_call?: true, events: events}, _cursor, _bytes} ->
          Enum.reduce(events, nil, fn
            {:call, update}, acc -> tool(update, acc || new_tool(id))
            {:update, update}, acc when acc != nil -> tool(update, acc)
            _other, acc -> acc
          end)

        _ ->
          nil
      end
    else
      _ -> nil
    end
  rescue
    File.Error -> nil
  end

  def call(_pointer, _id), do: nil

  @doc "The text a finished call's rawOutput carries: a shell's output, an MCP tool's result."
  @spec output(map()) :: String.t()
  def output(%{"output_for_prompt" => text}) when is_binary(text), do: text
  def output(%{"output" => %{"OkayOutput" => text}}) when is_binary(text), do: text
  def output(%{"output" => text}) when is_binary(text), do: text
  def output(%{"output" => %{} = output}), do: Jason.encode!(output)
  def output(_raw), do: ""

  ## Folding the lines

  defp step("user_message_chunk", %{"content" => %{"text" => text}} = update, id, at, acc)
       when is_binary(text),
       do: user_chunk(update, id, at, acc, text)

  defp step("user_message_chunk", %{"content" => %{"type" => "image"}} = update, id, at, acc),
    do: user_chunk(update, id, at, acc, "")

  defp step("agent_message_chunk", %{"content" => %{"text" => text}}, id, at, acc)
       when is_binary(text) do
    case acc.messages do
      [%{role: :assistant} = last | rest] when acc.open? ->
        %{acc | messages: [%{last | text: [text | last.text]} | rest]}

      messages ->
        %{acc | messages: [message(id, :assistant, text, at) | messages], open?: true}
    end
  end

  defp step("agent_thought_chunk", _update, id, at, %{open?: false} = acc),
    do: %{acc | messages: [message(id, :assistant, "", at) | acc.messages], open?: true}

  defp step("tool_call", %{"toolCallId" => call_id} = update, id, at, acc)
       when is_binary(call_id) do
    if Map.has_key?(acc.tools, call_id) do
      step("tool_call_update", update, id, at, acc)
    else
      tool = tool(update, new_tool(call_id))

      messages =
        case acc.messages do
          [%{role: :assistant} = last | rest] -> [%{last | tools: [call_id | last.tools]} | rest]
          messages -> [%{message(id, :assistant, "", at) | tools: [call_id]} | messages]
        end

      %{acc | messages: messages, open?: false, tools: Map.put(acc.tools, call_id, tool)}
    end
  end

  defp step("tool_call_update", %{"toolCallId" => call_id} = update, _id, _at, acc)
       when is_map_key(acc.tools, call_id),
       do: %{acc | tools: Map.update!(acc.tools, call_id, &tool(update, &1))}

  defp step("turn_completed", _update, _id, _at, acc), do: %{acc | open?: false}

  defp step({"auto_compact_completed", offset}, _update, id, at, acc) do
    message = id |> message(:compaction, "", at) |> Map.put(:offset, offset)
    %{acc | messages: [message | acc.messages], open?: false}
  end

  defp step(_variant, _update, _id, _at, acc), do: acc

  defp user_chunk(update, id, at, acc, text) do
    index = get_in(update, ["_meta", "promptIndex"])

    case acc.messages do
      [%{role: :user} = last | rest] when index != nil and index == acc.prompt ->
        %{acc | messages: [%{last | text: [text | last.text]} | rest]}

      messages ->
        %{acc | messages: [message(id, :user, text, at) | messages], open?: false, prompt: index}
    end
  end

  # Each update adds what it carries: the name and input once, the output
  # when the call finishes.
  defp new_tool(id), do: %{call_id: id, name: "", input: %{}, output: nil, error: false}

  defp tool(update, tool) do
    meta = get_in(update, ["_meta", "x.ai/tool"]) || %{}
    raw = if is_map(update["rawInput"]), do: Map.delete(update["rawInput"], "variant"), else: nil

    tool
    |> name(meta["name"], raw)
    |> then(fn t -> if raw && t.input == %{}, do: %{t | input: input(raw)}, else: t end)
    |> finished(update)
  end

  defp name(tool, "use_tool", %{"tool_name" => name}) when is_binary(name),
    do: %{tool | name: name}

  defp name(%{name: ""} = tool, name, _raw) when is_binary(name), do: %{tool | name: name}
  defp name(tool, _name, _raw), do: tool

  defp input(%{"tool_input" => %{} = args}), do: args
  defp input(raw), do: raw

  defp finished(tool, %{"status" => "completed"} = update),
    do: %{tool | output: text(update), error: false} |> saved(update)

  defp finished(tool, %{"status" => "failed"} = update),
    do: %{tool | output: text(update), error: true}

  defp finished(tool, _update), do: tool

  # Grok's image_gen and image_edit name the picture they saved, which
  # shows inline on reload as it did live (`Grok.saved_images/1`).
  defp saved(tool, update) do
    if Grok.image_tool?(tool.name),
      do: Map.put(tool, :image_sources, Grok.saved_images(update)),
      else: tool
  end

  # The saved pictures land in the thread's attachments, as Codex's
  # history stores its image tool's.
  defp restore_images(messages, pointer) do
    session =
      if Enum.any?(messages, fn m ->
           Enum.any?(m.tools, &(&1[:image_sources] not in [nil, []]))
         end),
         do: Attachments.history_session(pointer, :grok)

    Enum.map(messages, fn message ->
      Map.update!(message, :tools, fn tools ->
        Enum.map(tools, fn tool ->
          case Map.pop(tool, :image_sources) do
            {[_ | _] = sources, tool} ->
              Map.put(
                tool,
                :images,
                Attachments.store_sources(session, sources, "Image from agent")
              )

            {_none, tool} ->
              tool
          end
        end)
      end)
    end)
  end

  defp text(%{"rawOutput" => %{} = raw} = update) do
    case output(raw) do
      "" -> content(update)
      text -> text
    end
  end

  defp text(update), do: content(update)

  defp content(%{"content" => content}) when is_list(content) do
    content
    |> Enum.map(fn
      %{"type" => "content", "content" => %{"type" => "text", "text" => text}} -> text
      _block -> ""
    end)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
  end

  defp content(_update), do: ""

  defp message(id, role, text, at),
    do: %{message_id: id, role: role, text: [text], tools: [], at: at}

  defp finish(acc) do
    acc.messages
    |> Enum.reverse()
    |> Enum.map(fn m ->
      %{
        m
        | text: m.text |> Enum.reverse() |> IO.iodata_to_binary(),
          tools: m.tools |> Enum.reverse() |> Enum.map(&Map.fetch!(acc.tools, &1))
      }
    end)
    |> Enum.reject(&(&1.role == :assistant and &1.text == "" and &1.tools == []))
  end

  defp at(record, params) do
    ms = get_in(params, ["_meta", "agentTimestampMs"])

    cond do
      is_integer(ms) ->
        ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

      is_integer(record["timestamp"]) ->
        record["timestamp"] |> DateTime.from_unix!() |> DateTime.to_iso8601()

      true ->
        nil
    end
  end
end
