defmodule Ontic.Backfill.Records do
  @moduledoc """
  The archive's records as an extractor reads them, parsed from the lines
  of the frozen archive files as they are stored
  (ontic.decision.raw_transcripts).

  A file holds one harness's format (`opts[:format]`, from the archive
  file's name through `Ontic.Archive.file_harness/1`), and its records
  are read one file at a time, so nothing carries across two sessions.

  In a Claude file each line is one record. A record is a line with its own `uuid`;
  one without (a session summary line, a file snapshot) is not a record, and a record whose uuid came before (a resumed session
  repeats its history) is the same record. Compaction summaries are skipped
  (ontic.backfill.chunks_by_token_budget): a record marked
  `isCompactSummary`, a `summary` line and a `compact_boundary`.

  What an extractor reads of a record, and what its token count measures:
  user and assistant text in full, each tool call as its name and a short
  argument summary, and each tool result cut to the excerpt bound. Thinking
  blocks are left out. Tokens are estimated at four characters each, since
  Ontic carries no tokenizer.

  The other harnesses carry no record uuid, so each record takes one that
  is unique across every file of an archive, from its session id and the
  1-based line it came from, counted before any filter:

    * Codex (`codex:<session>:L<line>`): only `response_item` lines of a
      user or assistant `message`, a tool call or its output. Developer and
      system messages, reasoning, events and the instructions Codex injects
      as a user message (AGENTS.md, environment context) are left out, so
      nothing counts twice.
    * Antigravity (`agy:<session>:<step>:L<line>`): only `USER_INPUT`,
      `PLANNER_RESPONSE` (its text and tool calls) and `GENERIC` (a tool
      result) steps that are not the SDK's own; thinking, tries agy stopped and
      messages the model made up (`AgyStore.jsonl_reply/1`) are left out.
    * Grok (`grok:<session>:m<n>`): `updates.jsonl` lines are decoded in
      parallel and folded in order into messages as the Grok store reads
      them (`Ontic.Harness.Grok.Store.fold/2`), thoughts left out.

  A grown session's new part is its own archive file that starts at byte
  `<offset>` of the session (`Ontic.Archive.parse_session_span/1`). Its
  line and message numbers count from that file's start, so its uuids
  carry the offset after the session: `codex:<session>:o<offset>:L<line>`,
  `agy:<session>:o<offset>:<step>:L<line>` and
  `grok:<session>:o<offset>:m<n>`. A base file (offset 0) keeps the plain
  form, which stored chunks already name. Claude records keep their own
  uuids.
  """

  alias Ontic.Harness.ACP.AgyStore
  alias Ontic.Harness.Grok.Store

  @type record :: %{
          uuid: String.t(),
          at: DateTime.t() | nil,
          role: String.t(),
          text: String.t(),
          tokens: pos_integer()
        }

  @tool_summary 160
  @batch 500

  @doc """
  The records in `lines` (JSONL text, or an enumerable of its lines such
  as a file stream) of one file, in order, compaction summaries skipped.

  Lines are decoded in batches across the schedulers, so a 250 MB archive
  parses in about two seconds on the host, and only the order-dependent step (a uuid seen
  before is the same record, a Grok message folded from its updates) runs
  in the caller. Options: `:format` (`:claude` by default, `:codex`,
  `:antigravity` or `:grok`), `:session_id` (the file's session, for the
  uuids of the other formats), `:offset` (the byte the file starts at in
  its session, 0 by default), `:excerpt_tokens` bounds each tool result
  (default from `Ontic.Backfill.limits/0`), and `:only`, a function on the
  raw line, keeps a line from being decoded when it answers false (Claude
  and Codex only; Grok reads every line).
  """
  @spec parse(String.t() | Enumerable.t(), keyword()) :: [record()]
  def parse(lines, opts \\ [])

  def parse(text, opts) when is_binary(text), do: text |> String.split("\n") |> parse(opts)

  def parse(lines, opts) do
    bound =
      Keyword.get_lazy(opts, :excerpt_tokens, fn -> Ontic.Backfill.limits().excerpt_tokens end)

    only = Keyword.get(opts, :only, fn _line -> true end)

    sid =
      case Keyword.get(opts, :offset, 0) do
        0 -> Keyword.get(opts, :session_id, "session")
        offset -> "#{Keyword.get(opts, :session_id, "session")}:o#{offset}"
      end

    case Keyword.get(opts, :format, :claude) do
      :claude -> claude(lines, only, bound)
      :codex -> numbered(lines, only, &codex(&1, &2, sid, bound))
      :antigravity -> numbered(lines, only, &agy(&1, &2, sid, bound))
      :grok -> grok(lines, sid, bound)
    end
  end

  defp claude(lines, only, bound) do
    lines
    |> Stream.chunk_every(@batch)
    |> Task.async_stream(&entries(&1, only, bound), timeout: :infinity)
    |> Enum.reduce({[], MapSet.new()}, fn {:ok, entries}, acc ->
      Enum.reduce(entries, acc, &keep/2)
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  # Lines numbered from 1 before `only` sees them, decoded in batches and
  # kept in order; each record's uuid already names its line.
  defp numbered(lines, only, entry) do
    lines
    |> Stream.with_index(1)
    |> Stream.chunk_every(@batch)
    |> Task.async_stream(
      fn batch ->
        for {line, n} <- batch,
            only.(line),
            {:ok, %{} = map} <- [Jason.decode(line)],
            %{} = record <- [entry.(map, n)],
            do: record
      end,
      timeout: :infinity
    )
    |> Enum.flat_map(fn {:ok, records} -> records end)
  end

  ## Codex

  @codex_calls ~w(function_call custom_tool_call)
  @codex_outputs ~w(function_call_output custom_tool_call_output)
  @injected [
    "# AGENTS.md instructions",
    "<environment_context>",
    "<codex_internal_context",
    "<user_instructions>"
  ]

  defp codex(
         %{"type" => "response_item", "payload" => %{"type" => "message", "role" => role} = p} =
           map,
         n,
         sid,
         _bound
       )
       when role in ["user", "assistant"] do
    text =
      p["content"]
      |> List.wrap()
      |> Enum.flat_map(fn
        %{"type" => type, "text" => text}
        when type in ["input_text", "output_text", "text"] and is_binary(text) ->
          [text]

        _block ->
          []
      end)
      |> Enum.join("\n")

    cond do
      String.trim(text) == "" -> nil
      role == "user" and String.starts_with?(String.trim_leading(text), @injected) -> nil
      true -> made("codex:#{sid}:L#{n}", map["timestamp"], role, text)
    end
  end

  defp codex(%{"type" => "response_item", "payload" => %{"type" => type} = p} = map, n, sid, _b)
       when type in @codex_calls do
    args = p["arguments"] || p["input"]
    made("codex:#{sid}:L#{n}", map["timestamp"], "assistant", tool(p["name"], args))
  end

  defp codex(%{"type" => "response_item", "payload" => %{"type" => type} = p} = map, n, sid, b)
       when type in @codex_outputs do
    made("codex:#{sid}:L#{n}", map["timestamp"], "user", result(output_text(p["output"]), b))
  end

  defp codex(_map, _n, _sid, _bound), do: nil

  defp output_text(text) when is_binary(text), do: text
  defp output_text(%{"output" => text}) when is_binary(text), do: text
  defp output_text(%{"content" => content}), do: result_text(content)
  defp output_text(other) when is_list(other), do: result_text(other)
  defp output_text(_other), do: ""

  ## Antigravity

  @agy_steps ~w(USER_INPUT PLANNER_RESPONSE GENERIC)

  defp agy(%{"type" => type} = map, n, sid, bound) when type in @agy_steps do
    if map["source"] == "SYSTEM_SDK", do: nil, else: agy_step(type, map, n, sid, bound)
  end

  defp agy(_map, _n, _sid, _bound), do: nil

  defp agy_step("USER_INPUT", map, n, sid, _bound) do
    text =
      Regex.replace(
        ~r/\s*<ADDITIONAL_METADATA>.*?<\/ADDITIONAL_METADATA>\s*\z/s,
        plain(map["content"]),
        ""
      )

    if String.trim(text) != "", do: made(agy_id(map, n, sid), map["created_at"], "user", text)
  end

  defp agy_step("PLANNER_RESPONSE", map, n, sid, _bound) do
    {text, _made_up} = AgyStore.jsonl_reply(map)

    calls =
      for %{} = call <- List.wrap(map["tool_calls"]),
          do: tool(call["name"], call["args"] || call["arguments"] || call["input"])

    case Enum.reject([text | calls], &(String.trim(&1) == "")) do
      [] -> nil
      parts -> made(agy_id(map, n, sid), map["created_at"], "assistant", Enum.join(parts, "\n"))
    end
  end

  defp agy_step("GENERIC", map, n, sid, bound) do
    text = plain(map["content"])

    if String.trim(text) != "",
      do: made(agy_id(map, n, sid), map["created_at"], "user", result(text, bound))
  end

  defp agy_id(map, n, sid), do: "agy:#{sid}:#{map["step_index"]}:L#{n}"

  defp plain(text) when is_binary(text), do: text
  defp plain(blocks) when is_list(blocks), do: result_text(blocks)
  defp plain(_other), do: ""

  ## Grok

  defp grok(lines, sid, bound) do
    lines
    |> Stream.with_index()
    |> Stream.chunk_every(@batch)
    |> Task.async_stream(
      fn batch -> for {line, i} <- batch, r = Store.decode_line(line, i), r != nil, do: r end,
      timeout: :infinity
    )
    |> Stream.flat_map(fn {:ok, decoded} -> decoded end)
    |> Store.fold(sid)
    |> Enum.with_index()
    |> Enum.flat_map(fn {message, i} ->
      text =
        [message.text | Enum.flat_map(message.tools, &grok_tool(&1, bound))]
        |> Enum.reject(&(String.trim(&1) == ""))
        |> Enum.join("\n")

      if text == "",
        do: [],
        else: [made("grok:#{sid}:m#{i}", message.at, to_string(message.role), text)]
    end)
  end

  defp grok_tool(tool, bound) do
    call = tool(tool.name, tool.input)
    if is_binary(tool.output), do: [call, result(tool.output, bound)], else: [call]
  end

  ## Shared

  defp made(uuid, ts, role, text) do
    text = :binary.copy(text)
    %{uuid: uuid, at: parse_time(ts), role: role, text: text, tokens: tokens(text)}
  end

  defp tool(name, args), do: "[tool #{name || "tool"}] " <> summary(args)
  defp result(text, bound), do: "[result] " <> String.slice(text, 0, max(bound * 4 - 9, 0))

  # Each decoded line that has its own uuid, as {uuid, record} or
  # {uuid, :compaction}.
  defp entries(lines, only, bound) do
    for line <- lines,
        only.(line),
        {:ok, %{"uuid" => uuid} = map} <- [Jason.decode(line)],
        is_binary(uuid) and uuid != "" do
      {uuid, if(compaction?(map), do: :compaction, else: record(map, bound))}
    end
  end

  defp keep({uuid, entry}, {acc, seen}) do
    cond do
      MapSet.member?(seen, uuid) -> {acc, seen}
      entry == :compaction -> {acc, MapSet.put(seen, uuid)}
      true -> {[entry | acc], MapSet.put(seen, uuid)}
    end
  end

  @doc "Whether a decoded record is a compaction summary."
  @spec compaction?(map()) :: boolean()
  def compaction?(%{"isCompactSummary" => true}), do: true
  def compaction?(%{"type" => "summary"}), do: true
  def compaction?(%{"type" => "system", "subtype" => "compact_boundary"}), do: true
  def compaction?(_record), do: false

  @doc "The estimated token count of `text`: four characters a token, at least 1."
  @spec tokens(String.t()) :: pos_integer()
  def tokens(text), do: max(div(String.length(text) + 3, 4), 1)

  @doc "Cuts `text` to at most `tokens` estimated tokens."
  @spec cut(String.t(), pos_integer()) :: String.t()
  def cut(text, tokens), do: String.slice(text, 0, max(tokens * 4, 0))

  # The text is copied, so a record never keeps its whole line alive.
  defp record(map, bound) do
    {role, text} = reading(map, bound)
    text = :binary.copy(text)

    %{
      uuid: map["uuid"],
      at: time(map["timestamp"]),
      role: role,
      text: text,
      tokens: tokens(text)
    }
  end

  defp reading(%{"type" => type, "message" => %{"content" => content}}, bound)
       when type in ["user", "assistant"] do
    {type, content(content, bound)}
  end

  defp reading(%{"type" => type} = map, _bound) when is_binary(type) do
    {type, if(is_binary(map["content"]), do: map["content"], else: "")}
  end

  defp reading(_map, _bound), do: {"record", ""}

  defp content(text, _bound) when is_binary(text), do: text

  defp content(blocks, bound) when is_list(blocks) do
    blocks
    |> Enum.flat_map(&block(&1, bound))
    |> Enum.join("\n")
  end

  defp content(_other, _bound), do: ""

  defp block(%{"type" => "text", "text" => text}, _bound) when is_binary(text), do: [text]

  defp block(%{"type" => "tool_use", "name" => name} = call, _bound),
    do: ["[tool #{name}] " <> summary(call["input"])]

  defp block(%{"type" => "tool_result", "content" => content}, bound),
    do: ["[result] " <> String.slice(result_text(content), 0, max(bound * 4 - 9, 0))]

  defp block(%{"type" => "tool_result"}, _bound), do: ["[result]"]
  defp block(%{"type" => "image"}, _bound), do: ["[image]"]
  defp block(_block, _bound), do: []

  defp summary(nil), do: ""

  defp summary(input) do
    text = if is_binary(input), do: input, else: Jason.encode!(input)
    String.slice(text, 0, @tool_summary)
  end

  defp result_text(text) when is_binary(text), do: text

  defp result_text(blocks) when is_list(blocks) do
    Enum.map_join(blocks, " ", fn
      %{"type" => "text", "text" => text} when is_binary(text) -> text
      _block -> ""
    end)
  end

  defp result_text(_content), do: ""

  defp time(ts), do: parse_time(ts)

  @doc "An ISO 8601 time as a microsecond-precision DateTime, or nil."
  @spec parse_time(term()) :: DateTime.t() | nil
  def parse_time(ts) when is_binary(ts) do
    case DateTime.from_iso8601(ts) do
      {:ok, at, _offset} -> usec(at)
      _ -> nil
    end
  end

  def parse_time(_ts), do: nil

  @doc "A DateTime at microsecond precision, as utc_datetime_usec columns take it."
  @spec usec(DateTime.t() | nil) :: DateTime.t() | nil
  def usec(nil), do: nil
  def usec(%DateTime{microsecond: {n, _}} = at), do: %{at | microsecond: {n, 6}}
end
