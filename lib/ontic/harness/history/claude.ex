defmodule Ontic.Harness.History.Claude do
  @moduledoc """
  Reads a Claude session from the JSONL Claude keeps under the profile home
  its pointer names: `<home>/projects/<cwd as a dir name>/<id>.jsonl`, never
  the default `.claude` under `$HOME` (ontic.harness.claude.req.history_pointer_home).

  `read/1` serves the page, which shows the owner their own conversations as
  they are. Agents read the same file through `conversations.read`, which
  uses the same backward reader (ontic.decision.raw_transcripts).

  Each assistant message comes back once, with the message id Claude gave
  it in the live stream (S0b: the JSONL shares `message.id` across a
  message's thinking, text and tool use records), so a page that renders
  history and then the running turn's ring drops what it already showed.
  Messages come in file order. Each tool call carries its input and the
  text of its result exactly as the file holds them, so the session reader
  shows them unredacted. Each prompt starts a turn. A prompt is a user
  record whose content is a string, as `Ontic.Harness.Claude.command/2`
  sends one, so the turns line up with the session's turn numbers. Claude's
  own user records are not prompts: the text-block notice an interrupt
  leaves ("[Request interrupted by user for tool use]") and a compaction
  summary. A message Claude read during a turn (its `queued_command` record)
  comes back as a user message with `mid_turn: true`, and starts no turn. Tool results join their calls, and meta and sidechain records
  are left out. Each call carries `started_at` and `ended_at`, the times of
  its tool_use and tool_result records, and `stopped` when its result is
  the marker an interrupt leaves. An Agent or Task call whose result record
  names a subagent (`agentId`) carries `subagent_meta`: its id, and the
  status, tokens, tool count and duration Claude wrote when it had them.

  `subagent/3` reads one subagent's own JSONL, `<session>/subagents/agent-<id>.jsonl`
  beside the session's file, whose records are all sidechain records. Only
  that read keeps them; every read of the session itself leaves them out.

  A wake record, the `<task-notification>` prompt Claude writes when
  background work wakes it, still starts a turn, since the session numbered
  that turn too, but comes back as `%{role: :user, text: "", wake: summary}`
  so no page draws its XML (ontic.harness.claude.req.wake_quiet). A
  subagent's read drops it. A `compact_boundary` record comes back as
  `%{role: :compaction}` with its trigger, the tokens before it, the tokens
  the next reply started with and whether a summary follows; `compaction/2`
  reads that summary on demand (ontic.harness.claude.req.compaction). Each
  Agent call's `subagent_meta` carries the model its first reply names,
  read from the first 64 KB of its own file (ontic.harness.claude.req.subagent_model).
  """

  alias Ontic.Attachments
  alias Ontic.Harness.History.Backward
  alias Ontic.Harness.Subagent
  alias Ontic.Harness.Workflow
  alias Ontic.Ops.Disk

  @workflow_max 8 * 1024 * 1024
  @output_max 64 * 1024

  @type message :: Ontic.Harness.message()

  @interrupt "[Request interrupted by user"
  @wake ~r/\A<task-notification>.*<\/task-notification>\z/s
  @summary ~r/<summary>(.*?)<\/summary>/s
  @head_bytes 64 * 1024
  @forbidden_external_segments [
    "/.config/ontic/",
    "/.config/mcpd/",
    "/.ssh/",
    "/.aws/",
    "/.gnupg/"
  ]

  @doc """
  The directory name Claude gives a cwd under `projects/`: every character
  outside `[A-Za-z0-9]` becomes a dash.
  """
  @spec project_dir(Path.t()) :: String.t()
  def project_dir(cwd), do: String.replace(cwd, ~r/[^A-Za-z0-9]/, "-")

  @doc """
  The JSONL file of the session a pointer names: `{:ok, path}`, `{:error,
  :gone}` when no file is there, or `{:error, {:bad_pointer, why}}` for a
  pointer with no home, a relative home or an id that is not a plain id.
  It looks only under the pointer's home, takes only a file named for the
  pointer's own id, and opens nothing.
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
      projects = Path.join(home, "projects")

      valid? = &(is_binary(&1) and inside?(&1, projects, id) and File.regular?(&1))
      stored = pointer["store"]

      if valid?.(stored) do
        {:ok, stored}
      else
        case Enum.find(Path.wildcard(Path.join([projects, "*", id <> ".jsonl"])), valid?) do
          nil ->
            case valid_external_path(pointer["external_path"]) do
              nil -> {:error, :gone}
              path -> {:ok, path}
            end

          path ->
            {:ok, path}
        end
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

  def locate(%{"home" => home}) when is_binary(home),
    do: {:error, {:bad_pointer, "the home #{home} is not an absolute path"}}

  def locate(_pointer), do: {:error, {:bad_pointer, "the pointer names no home"}}

  defp inside?(path, dir, id) do
    String.starts_with?(Path.expand(path), Path.expand(dir) <> "/") and
      Path.basename(path) == id <> ".jsonl"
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
  The messages of the session a pointer names, in file order:
  `{:ok, messages}`, the error `locate/1` gives, or the file error of a
  file it cannot read, such as `{:error, :eacces}`.
  """
  @spec read(map() | nil) :: {:ok, [message()]} | {:error, term()}
  def read(pointer) do
    with {:ok, path} <- locate(pointer) do
      messages =
        path
        |> File.stream!()
        |> Stream.map(&decode/1)
        |> Enum.reduce({[], %{}, %{}}, &collect/2)
        |> finish()
        |> subagent_models(path)

      {:ok, restore_images(messages, pointer)}
    end
  rescue
    error in File.Error -> {:error, error.reason}
  end

  @doc """
  The transcript of subagent `work_id` of the session a pointer names
  (ontic.harness.claude.req.subagent_transcript): its file under the
  session's `subagents/` directory, checked to stay there by real path,
  read bounded, its sidechain records kept. `{:ok, %{messages:,
  truncated?:}}`, `{:error, :gone}` while Claude has not written it, or the
  error `locate/1` or the read gives. It writes nothing.
  """
  @spec subagent(map() | nil, String.t(), keyword()) ::
          {:ok, Subagent.transcript()} | {:error, term()}
  def subagent(pointer, work_id, opts \\ []) do
    with true <-
           Subagent.valid_id?(work_id) ||
             {:error, {:bad_pointer, "the subagent id is not a plain id"}},
         {:ok, session} <- locate(pointer),
         dir = Path.join(Path.rootname(session), "subagents"),
         {:ok, path} <- subagent_file(dir, work_id, opts),
         {:ok, {bytes, cut?}} <- Subagent.read_tail(path, opts) do
      records = bytes |> String.split("\n") |> Enum.map(&main_record(decode(&1)))

      {:ok, transcript} =
        records
        |> Enum.reject(&wake?/1)
        |> Enum.reduce({[], %{}, %{}}, &collect/2)
        |> finish()
        |> Enum.reject(&(&1.role == :compaction))
        |> Subagent.finish(cut?, opts)

      {:ok, Map.put(transcript, :model, first_model(records))}
    else
      {:error, :gone} ->
        with {:ok, session} <- locate(pointer), do: ended_workflow(session, work_id, opts)

      error ->
        error
    end
  end

  # An agent of a workflow has its file in the run's own folder.
  defp subagent_file(dir, work_id, opts) do
    runs = Path.join(dir, "workflows")
    file = "agent-" <> work_id <> ".jsonl"

    with {:error, :gone} <- Subagent.contained_file(Path.join(dir, file), [dir], opts),
         {:ok, names} <- Disk.ls(runs, opts) do
      Enum.find_value(names, {:error, :gone}, fn name ->
        case Subagent.contained_file(Path.join([runs, name, file]), [runs], opts) do
          {:ok, path} -> {:ok, path}
          _error -> nil
        end
      end)
    else
      {:ok, path} -> {:ok, path}
      {:error, reason} when reason in [:enoent, :enotdir] -> {:error, :gone}
      {:error, _reason} = error -> error
    end
  end

  # What Claude wrote down of a workflow once it ended, by its task id.
  defp ended_workflow(session, task_id, opts) do
    dir = Path.join(Path.rootname(session), "workflows")

    with {:ok, names} <- Disk.ls(dir, opts) do
      names
      |> Enum.filter(&(Path.extname(&1) == ".json"))
      |> Enum.find_value({:error, :gone}, fn name ->
        with {:ok, path} <- Subagent.contained_file(Path.join(dir, name), [dir], opts),
             {:ok, bytes} <- Disk.read_bounded(path, @workflow_max, opts),
             {:ok, %{"taskId" => ^task_id} = run} <- Jason.decode(bytes) do
          workflow =
            run |> Map.put("workflow_progress", run["workflowProgress"]) |> Workflow.report()

          {:ok, %{messages: [], truncated?: false, workflow: workflow}}
        else
          _other -> nil
        end
      end)
    else
      _error -> {:error, :gone}
    end
  end

  @doc """
  The end of what background command or monitor `job_id` of this session
  printed so far (ontic.harness.claude.req.job_output): `{:ok, {text,
  truncated?}}`, or `{:error, :gone}` when Claude keeps no such file. Claude
  writes it under /tmp, in a folder named after the user, the project and the
  session.
  """
  @spec job_output(map() | nil, String.t(), keyword()) ::
          {:ok, {String.t(), boolean()}} | {:error, term()}
  def job_output(pointer, job_id, opts \\ []) do
    with {:ok, session} <- locate(pointer),
         {:ok, %File.Stat{uid: uid}} <- Disk.stat(session, opts),
         dir =
           Path.join([
             Keyword.get(opts, :tmp, "/tmp"),
             "claude-#{uid}",
             session |> Path.dirname() |> Path.basename(),
             Path.basename(session, ".jsonl"),
             "tasks"
           ]),
         {:ok, path} <- Subagent.contained_file(Path.join(dir, job_id <> ".output"), [dir], opts),
         {:ok, {bytes, cut?}} <- Subagent.read_tail(path, [max_bytes: @output_max] ++ opts) do
      {:ok, {String.replace_invalid(bytes), cut?}}
    end
  end

  # The model a subagent's first reply names, as Claude wrote it.
  defp first_model(records) do
    Enum.find_value(records, fn
      %{"type" => "assistant", "message" => %{"model" => "<" <> _}} -> nil
      %{"type" => "assistant", "message" => %{"model" => model}} when is_binary(model) -> model
      _record -> nil
    end)
  end

  # Each Agent call that names its subagent gets the model that subagent's
  # first reply names, from the head of its own file, bounded, beside the
  # session's file. A file not there yet leaves the call as it is.
  defp subagent_models(messages, session) do
    dir = Path.join(Path.rootname(session), "subagents")

    Enum.map(messages, fn
      %{tools: [_ | _] = tools} = message ->
        %{message | tools: Enum.map(tools, &subagent_model(&1, dir))}

      message ->
        message
    end)
  end

  defp subagent_model(%{subagent_meta: %{agent_id: id} = meta} = tool, dir)
       when not is_map_key(meta, :model) do
    with true <- Subagent.valid_id?(id),
         {:ok, path} <- Subagent.contained_file(Path.join(dir, "agent-#{id}.jsonl"), [dir]),
         {:ok, bytes} <- Subagent.read_head(path, @head_bytes),
         model when is_binary(model) <-
           bytes |> String.split("\n") |> Stream.map(&decode/1) |> first_model() do
      %{tool | subagent_meta: Map.put(meta, :model, model)}
    else
      _ -> tool
    end
  end

  defp subagent_model(tool, _dir), do: tool

  @doc """
  The summary Claude wrote at compaction `id`, the uuid of its
  `compact_boundary` record, read on demand: `{:ok, %{trigger:, pre_tokens:,
  post_tokens:, at:, summary:}}`, `{:error, :gone}` when the file holds no
  such compaction or no summary after it, or the error `locate/1` gives.
  `post_tokens` is nil until a reply follows the summary.
  """
  @spec compaction(map() | nil, String.t()) :: {:ok, map()} | {:error, term()}
  def compaction(pointer, id) when is_binary(id) and id != "" do
    with {:ok, path} <- locate(pointer) do
      init = %{summary: nil, next_post: nil}

      case Backward.fold(path, nil, init, fn line, offset, _stop, state ->
             compaction_step(line, offset, id, state)
           end) do
        {:ok, {:found, found}, _cursor, _bytes} -> {:ok, found}
        {:ok, _not_found, _cursor, _bytes} -> {:error, :gone}
        {:error, reason} -> {:error, reason}
      end
    end
  rescue
    error in File.Error -> {:error, error.reason}
  end

  def compaction(_pointer, _id), do: {:error, :gone}

  defp compaction_step(line, offset, id, state) do
    cond do
      Backward.matches?(line, "\"compact_boundary\"") ->
        case decode(line) do
          %{"subtype" => "compact_boundary", "uuid" => ^id} = record ->
            case state.summary do
              {text, post} when is_binary(text) and text != "" ->
                found =
                  record
                  |> boundary()
                  |> Map.merge(%{at: record["timestamp"], post_tokens: post, summary: text})

                {:halt, {:found, found}, offset}

              _ ->
                {:halt, :gone, offset}
            end

          %{"subtype" => "compact_boundary"} ->
            {:cont, %{summary: nil, next_post: nil}}

          _ ->
            {:cont, state}
        end

      Backward.matches?(line, "\"isCompactSummary\"") ->
        case decode(line) do
          %{"isCompactSummary" => true, "message" => %{"content" => content}} ->
            post = state.next_post || (state.summary && elem(state.summary, 1))
            {:cont, %{summary: {summary_text(content), post}, next_post: nil}}

          _ ->
            {:cont, state}
        end

      Backward.matches?(line, "\"usage\"") ->
        case decode(line) do
          %{"type" => "assistant", "message" => %{"usage" => %{} = usage}} ->
            {:cont, %{state | next_post: context_tokens(usage)}}

          _ ->
            {:cont, state}
        end

      true ->
        {:cont, state}
    end
  end

  @doc """
  Every compaction of the session, the oldest first: its uuid, its time, its trigger and the
  tokens before and after it, those the next reply started with.
  """
  @spec compactions(map() | nil) :: {:ok, [map()]} | {:error, term()}
  def compactions(pointer) do
    with {:ok, path} <- locate(pointer) do
      found = path |> File.stream!() |> Enum.reduce([], &compacted/2)
      {:ok, found |> Enum.reverse() |> Enum.uniq_by(& &1.message_id)}
    end
  rescue
    error in File.Error -> {:error, error.reason}
  end

  defp compacted(line, found) do
    waits? = match?([%{post_tokens: nil} | _], found)

    if Backward.matches?(line, ~s("compact_boundary")) or
         (waits? and Backward.matches?(line, ~s("usage"))),
       do: compacted(decode(line), found, waits?),
       else: found
  end

  defp compacted(%{"subtype" => "compact_boundary", "uuid" => id} = record, found, _waits?)
       when is_binary(id) do
    meta = %{message_id: id, at: record["timestamp"], post_tokens: nil}
    [Map.merge(boundary(record), meta) | found]
  end

  defp compacted(%{"isSidechain" => true}, found, _waits?), do: found

  defp compacted(
         %{"type" => "assistant", "message" => %{"usage" => %{} = usage}},
         [newest | older],
         true
       ),
       do: [%{newest | post_tokens: context_tokens(usage)} | older]

  defp compacted(_record, found, _waits?), do: found

  defp boundary(record) do
    meta = record["compactMetadata"] || record["compact_metadata"] || %{}

    %{
      trigger: trigger(meta["trigger"]),
      pre_tokens: integer(meta["preTokens"] || meta["pre_tokens"])
    }
  end

  defp trigger("manual"), do: :manual
  defp trigger("auto"), do: :auto
  defp trigger(_other), do: nil

  defp summary_text(text) when is_binary(text), do: text

  defp summary_text(blocks) when is_list(blocks),
    do: Enum.map_join(for(%{"type" => "text", "text" => t} <- blocks, do: t), "\n\n", & &1)

  defp summary_text(_content), do: ""

  @doc """
  What each model call used after `from`, newest first and the main conversation's
  before its subagents', as `{model, usage}`. A call that wrote several records
  counts once. Each subagent has a file of its own beside the conversation's.
  """
  @spec calls_since(Ontic.Sessions.Session.t() | map() | nil, DateTime.t()) ::
          {:ok, [{String.t(), map()}]} | {:error, term()}
  def calls_since(pointer, %DateTime{} = from) do
    with {:ok, path} <- locate(pointer),
         {:ok, main} <- calls_in(path, from) do
      # One that cannot be read leaves the rest as it is.
      subagents =
        for file <-
              path |> Path.rootname() |> Path.join("subagents/**/*.jsonl") |> Path.wildcard(),
            changed_since?(file, from),
            {:ok, calls} <- [calls_in(file, from)],
            call <- calls,
            do: call

      {:ok, main ++ subagents}
    end
  end

  defp calls_in(path, from) do
    step = fn line, offset, _stop, acc -> call_since(line, offset, from, acc) end

    with {:ok, {_seen, calls}, _cursor, _bytes} <- Backward.fold(path, nil, {%{}, []}, step),
         do: {:ok, Enum.reverse(calls)}
  end

  defp changed_since?(file, from) do
    case File.stat(file, time: :posix) do
      {:ok, %{type: :regular, mtime: at}} -> at >= DateTime.to_unix(from)
      _gone -> false
    end
  end

  defp call_since(line, offset, from, {seen, calls} = acc) do
    with true <- Backward.matches?(line, "\"usage\""),
         %{"type" => "assistant", "timestamp" => at, "message" => message} <- decode(line),
         %{"id" => id, "model" => model, "usage" => %{} = usage} <- message do
      cond do
        not Backward.newer?(at, from) -> {:halt, acc, offset}
        is_map_key(seen, id) or model == "<synthetic>" -> {:cont, acc}
        true -> {:cont, {Map.put(seen, id, true), [{model, usage} | calls]}}
      end
    else
      _no_call -> {:cont, acc}
    end
  end

  # A subagent's own file marks every record a sidechain; read there, its
  # records are the conversation.
  defp main_record(%{} = record), do: Map.delete(record, "isSidechain")
  defp main_record(nil), do: nil

  @window_limit 16 * 1024 * 1024

  @doc "Read complete turns up to the given byte cursor."
  def window(pointer, before, from) do
    with {:ok, path} <- locate(pointer),
         {:ok, records, page} <-
           Backward.window(path, before, from, &window_record/2, @window_limit) do
      messages =
        records |> Enum.reduce({[], %{}, %{}}, &collect/2) |> finish() |> subagent_models(path)

      {:ok, Map.put(page, :messages, restore_images(messages, pointer))}
    end
  end

  @doc false
  def read_slice(pointer, start_byte, end_byte)
      when is_integer(start_byte) and is_integer(end_byte) and end_byte >= start_byte do
    with {:ok, path} <- locate(pointer),
         {:ok, bytes} <- read_span(path, start_byte, end_byte - start_byte) do
      messages =
        bytes
        |> :binary.split("\n", [:global])
        |> Enum.map(&decode/1)
        |> Enum.reduce({[], %{}, %{}}, &collect/2)
        |> finish()
        |> subagent_models(path)

      {:ok, restore_images(messages, pointer)}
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

  defp window_record(line, _offset) do
    case decode(line) do
      nil ->
        nil

      record ->
        if prompt?(record),
          do: {:prompt, {:unique, record["uuid"]}, record["timestamp"], record},
          else: {:record, record}
    end
  end

  defp prompt?(%{"type" => "user", "uuid" => id, "message" => %{"content" => content}} = r) do
    is_binary(id) and (user_text(content) != "" or Attachments.image_sources(content) != []) and
      not Enum.any?(~w(isSidechain isMeta isCompactSummary midTurn), &(r[&1] == true))
  end

  defp prompt?(_record), do: false

  @doc "Fetch a single tool call and result, scanning backward and decoding only lines containing its id."
  def call(pointer, id) when is_binary(id) and id != "" do
    with {:ok, path} <- locate(pointer) do
      id_bytes = Jason.encode!(id)

      case Backward.fold(path, nil, %{result: nil}, fn line, offset, _stop, acc ->
             if Backward.matches?(line, id_bytes) do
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
  rescue
    _error in File.Error -> nil
  end

  def call(_pointer, _id), do: nil

  defp match_call_line(line, offset, id, acc) do
    case decode(line) do
      %{"isSidechain" => true} ->
        {:cont, acc}

      %{"isMeta" => true} ->
        {:cont, acc}

      %{"type" => "user", "message" => %{"content" => blocks}} = record when is_list(blocks) ->
        if acc.result == nil do
          {_, _, found} = results({[], %{}, %{}}, blocks, record)

          case Map.get(found, id) do
            nil -> {:cont, acc}
            res -> {:cont, %{acc | result: res}}
          end
        else
          {:cont, acc}
        end

      %{"type" => "assistant", "message" => %{"content" => blocks}} = record
      when is_list(blocks) ->
        {_texts, tools} = parts(blocks, record["timestamp"], record["ranByToolUseId"])

        case Enum.find(tools, &(&1.call_id == id)) do
          nil ->
            {:cont, acc}

          tool ->
            merged =
              tool
              |> Map.merge(acc.result || %{})
              |> Map.delete(:image_sources)

            {:halt, {:found, merged}, offset}
        end

      _ ->
        {:cont, acc}
    end
  end

  @doc false
  def decode(line) do
    if Backward.matches?(line, [
         "\"user\"",
         "\"assistant\"",
         "\"compact_boundary\"",
         "\"queued_command\""
       ]) do
      case Jason.decode(line) do
        # What Claude Code writes for itself when it resumes a turn that was cut
        # off. An error it writes has the same model and another text.
        {:ok,
         %{
           "type" => "assistant",
           "message" => %{
             "model" => "<synthetic>",
             "content" => [%{"type" => "text", "text" => "No response requested."}]
           }
         }} ->
          nil

        {:ok, %{"type" => type} = record} when type in ["user", "assistant"] ->
          record

        {:ok, %{"type" => "system", "subtype" => "compact_boundary"} = record} ->
          record

        {:ok, %{"type" => "attachment", "attachment" => attachment} = record} ->
          read_mid_turn(attachment, record)

        _ ->
          nil
      end
    end
  end

  # A message Claude read during a turn, as the user record of a prompt.
  defp read_mid_turn(
         %{
           "type" => "queued_command",
           "commandMode" => "prompt",
           "prompt" => prompt,
           "source_uuid" => id
         },
         record
       )
       when is_binary(id) do
    record
    |> Map.take(["timestamp", "isSidechain"])
    |> Map.merge(%{
      "type" => "user",
      "uuid" => id,
      "midTurn" => true,
      "message" => %{"content" => prompt}
    })
  end

  defp read_mid_turn(_attachment, _record), do: nil

  # A wake record: the whole prompt is one <task-notification>.
  defp wake?(%{"type" => "user", "message" => %{"content" => content}} = record)
       when is_binary(content),
       do:
         not Enum.any?(~w(isSidechain isMeta isCompactSummary), &(record[&1] == true)) and
           Regex.match?(@wake, String.trim(content))

  defp wake?(_record), do: false

  defp wake_summary(content) do
    case Regex.run(@summary, content, capture: :all_but_first) do
      [summary] -> String.trim(summary)
      nil -> ""
    end
  end

  # {ids in order, id => message, tool call id => result}
  defp collect(%{"isSidechain" => true}, acc), do: acc
  defp collect(%{"isMeta" => true}, acc), do: acc
  # The summary after a compaction stays out of the conversation; its
  # compaction says one is there to read.
  defp collect(%{"isCompactSummary" => true}, {ids, by_id, results} = acc) do
    case Map.fetch(by_id, results[:compaction]) do
      {:ok, compaction} ->
        {ids, Map.put(by_id, compaction.message_id, %{compaction | summary?: true}), results}

      :error ->
        acc
    end
  end

  defp collect(%{"subtype" => "compact_boundary", "uuid" => id} = record, acc)
       when is_binary(id) do
    message =
      Map.merge(
        %{message_id: id, role: :compaction, text: "", tools: [], at: record["timestamp"]},
        Map.merge(boundary(record), %{post_tokens: nil, summary?: false})
      )

    {ids, by_id, results} = update(acc, id, message, & &1)
    {ids, by_id, Map.put(results, :compaction, id)}
  end

  defp collect(%{"type" => "system"}, acc), do: acc

  defp collect(%{"type" => "assistant", "message" => %{"id" => id} = message} = record, acc)
       when is_binary(id) do
    {texts, tools} = parts(message["content"], record["timestamp"], record["ranByToolUseId"])

    acc
    |> post_tokens(message["usage"])
    |> update(
      id,
      %{message_id: id, role: :assistant, text: [], tools: [], at: record["timestamp"]},
      fn m ->
        %{m | text: Enum.reverse(texts, m.text), tools: Enum.reverse(tools, m.tools)}
      end
    )
  end

  defp collect(
         %{"type" => "user", "uuid" => id, "message" => %{"content" => content}} = record,
         acc
       )
       when is_binary(id) do
    acc = results(acc, content, record)

    text = user_text(content)
    images = Attachments.image_sources(content)

    if wake?(record) do
      wake = %{
        message_id: id,
        role: :user,
        text: "",
        wake: wake_summary(content),
        tools: [],
        at: record["timestamp"],
        image_sources: []
      }

      update(acc, id, wake, & &1)
    else
      prompt_or_skip(acc, id, record, text, images)
    end
  end

  defp collect(_record, acc), do: acc

  # The first reply after a compaction says how many tokens the context
  # holds now: its input, read from cache and written to cache.
  defp post_tokens({ids, by_id, results} = acc, %{} = usage) do
    with {:ok, %{post_tokens: nil} = compaction} <- Map.fetch(by_id, results[:compaction]),
         post when is_integer(post) <- context_tokens(usage) do
      {ids, Map.put(by_id, compaction.message_id, %{compaction | post_tokens: post}), results}
    else
      _ -> acc
    end
  end

  defp post_tokens(acc, _usage), do: acc

  # A reply's input, read from cache and written to cache: the context's size.
  defp context_tokens(usage) do
    case ~w(input_tokens cache_read_input_tokens cache_creation_input_tokens)
         |> Enum.map(&integer(usage[&1]))
         |> Enum.reject(&is_nil/1) do
      [] -> nil
      counts -> Enum.sum(counts)
    end
  end

  defp prompt_or_skip(acc, id, record, text, images) do
    if text == "" and images == [] do
      acc
    else
      message = %{
        message_id: id,
        role: :user,
        text: text,
        tools: [],
        at: record["timestamp"],
        image_sources: images
      }

      message = if record["midTurn"], do: Map.put(message, :mid_turn, true), else: message
      update(acc, id, message, & &1)
    end
  end

  defp update({ids, by_id, results}, id, new, fun) do
    case Map.fetch(by_id, id) do
      {:ok, message} -> {ids, Map.put(by_id, id, fun.(message)), results}
      :error -> {[id | ids], Map.put(by_id, id, fun.(new)), results}
    end
  end

  # A user record's tool_result blocks: each call's output text and whether
  # it failed, by tool call id. A subagent's result also keeps what the
  # record says about the subagent.
  defp results({ids, by_id, results}, blocks, record) when is_list(blocks) do
    meta = subagent_meta(record)
    kept = record["toolUseResult"] || record["tool_use_result"]

    found =
      for %{"type" => "tool_result", "tool_use_id" => call_id} = block <- blocks, into: %{} do
        output = output(result_text(block["content"]), kept)

        result = %{
          output: output,
          image_sources: Attachments.image_sources(block["content"]),
          error: block["is_error"] == true,
          ended_at: record["timestamp"],
          stopped: String.starts_with?(output, @interrupt)
        }

        {call_id, if(meta, do: Map.put(result, :subagent_meta, meta), else: result)}
      end

    {ids, by_id, Map.merge(results, found)}
  end

  defp results(acc, _content, _record), do: acc

  # Code Mode writes a script's result wrapped in <repl-output> framing and
  # keeps what the script returned in toolUseResult.result. A call the
  # script ran gets empty content, and toolUseResult keeps its output in
  # the tool's own shape: Bash in stdout and stderr
  # (test/fixtures/claude/probe_cm_transcript.jsonl), Read in file.content,
  # an MCP tool as its text or its content blocks, an image as nothing, any
  # other tool as a map.
  defp output("<repl-output>" <> _ = _framed, %{"result" => result}) when is_binary(result),
    do: result

  defp output("", kept), do: kept_output(kept)
  defp output(text, _kept), do: text

  defp kept_output(text) when is_binary(text), do: text
  defp kept_output(blocks) when is_list(blocks), do: result_text(blocks)

  defp kept_output(%{} = kept) when is_map_key(kept, "stdout") or is_map_key(kept, "stderr") do
    [kept["stdout"], kept["stderr"]]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.join("\n")
  end

  defp kept_output(%{"file" => %{"content" => text}}) when is_binary(text), do: text
  defp kept_output(%{"type" => "image"}), do: ""
  defp kept_output(%{} = kept) when map_size(kept) > 0, do: Jason.encode!(kept)
  defp kept_output(_kept), do: ""

  # Claude writes a subagent's id, status and usage beside the Agent call's
  # result. A result of any other tool carries nothing more.
  defp subagent_meta(record) do
    case record["toolUseResult"] || record["tool_use_result"] do
      %{"agentId" => id} = result when is_binary(id) ->
        %{
          agent_id: id,
          status: subagent_status(result["status"]),
          tokens: integer(result["totalTokens"]),
          tool_uses: integer(result["totalToolUseCount"]),
          duration_ms: integer(result["totalDurationMs"])
        }
        |> Map.reject(fn {_key, value} -> is_nil(value) end)

      _ ->
        nil
    end
  end

  defp subagent_status("completed"), do: :completed
  defp subagent_status(status) when status in ["failed", "error"], do: :failed
  defp subagent_status(status) when status in ["stopped", "killed"], do: :stopped
  defp subagent_status(_launched_or_unknown), do: nil

  defp integer(n) when is_integer(n) and n >= 0, do: n
  defp integer(_value), do: nil

  defp result_text(text) when is_binary(text), do: text

  defp result_text(blocks) when is_list(blocks) do
    Enum.map_join(blocks, "\n", fn
      %{"type" => "text", "text" => text} when is_binary(text) -> text
      %{"type" => "tool_reference", "tool_name" => name} -> name
      %{"type" => "image"} -> ""
      %{"type" => type} -> "[#{type}]"
      _block -> ""
    end)
  end

  defp result_text(_content), do: ""

  defp finish({ids, by_id, results}) do
    for id <- Enum.reverse(ids) do
      message = Map.fetch!(by_id, id)

      tools =
        for t <- Enum.reverse(message.tools), do: Map.merge(t, Map.get(results, t.call_id, %{}))

      text =
        if message.role == :assistant,
          do: message.text |> Enum.reverse() |> Enum.join("\n\n"),
          else: message.text

      %{message | text: text, tools: tools}
    end
  end

  # A call a Code Mode script ran names the script (`script_id`).
  defp parts(blocks, at, script_id) when is_list(blocks) do
    {texts, tools} =
      Enum.reduce(blocks, {[], []}, fn
        %{"type" => "text", "text" => text}, {texts, tools} when is_binary(text) ->
          {[text | texts], tools}

        %{"type" => "tool_use", "id" => call_id, "name" => name} = block, {texts, tools} ->
          tool = %{
            call_id: call_id,
            name: name,
            input: block["input"],
            output: nil,
            error: false,
            started_at: at
          }

          tool = if is_binary(script_id), do: Map.put(tool, :script_id, script_id), else: tool

          {texts, [tool | tools]}

        _block, acc ->
          acc
      end)

    {Enum.reverse(texts), Enum.reverse(tools)}
  end

  defp parts(_content, _at, _script_id), do: {[], []}

  defp restore_images(messages, pointer) do
    if Enum.any?(messages, fn m -> has_images?(m) or Enum.any?(m.tools, &has_images?/1) end) do
      session = Attachments.history_session(pointer, :claude)

      Enum.map(messages, fn message ->
        message
        |> restore(message.role, session)
        |> Map.update!(:tools, &Enum.map(&1, fn tool -> restore(tool, :tool, session) end))
      end)
    else
      Enum.map(messages, fn message ->
        message
        |> Map.delete(:image_sources)
        |> Map.update!(:tools, &Enum.map(&1, fn tool -> Map.delete(tool, :image_sources) end))
      end)
    end
  end

  defp has_images?(record), do: Map.get(record, :image_sources, []) != []

  # thread.show_part's image blocks are the agent's drafts and never show.
  defp restore(%{image_sources: [_ | _]} = record, role, session) do
    if role == :tool and not Attachments.inline_images?(Map.get(record, :name)),
      do: Map.delete(record, :image_sources),
      else: restore_sources(record, role, session)
  end

  defp restore(record, _role, _session), do: Map.delete(record, :image_sources)

  defp restore_sources(%{image_sources: sources} = record, role, session) do
    {key, name} =
      if role == :user, do: {:attachments, "Attached image"}, else: {:images, "Image from agent"}

    record
    |> Map.delete(:image_sources)
    |> Map.put(key, Attachments.store_sources(session, sources, name))
  end

  defp user_text(text) when is_binary(text), do: text

  defp user_text(content) when is_list(content) do
    if Attachments.image_sources(content) != [] do
      for(%{"type" => "text", "text" => text} <- content, is_binary(text), do: text)
      |> Enum.join("\n")
    else
      ""
    end
  end

  defp user_text(_content), do: ""
end
