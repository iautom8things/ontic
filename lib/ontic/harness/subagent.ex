defmodule Ontic.Harness.Subagent do
  @moduledoc """
  Reads one subagent's transcript from the harness's own storage, for the
  thread's subagent drawer (ontic.web.threads.req.subagent_transcript).
  Pointers, not copies: it reads the file the harness wrote, writes
  nothing anywhere and restores no image into Ontic.

  `read/3` checks the subagent's id before anything touches the disk, then
  asks the harness module's optional `c:Ontic.Harness.subagent_history/3`.
  The harness readers share the rest:

    * `contained_file/3` answers a candidate path only when it stays inside
      one of the directories the harness keeps subagents in, by its name and
      again by its real path through `Ontic.Ops.Disk.realpath/2`, so a
      symlink cannot lead out, and only when it is a regular file.
    * `read_tail/2` reads at most 2 MiB, the newest part of a longer file,
      from its first whole line.
    * `finish/3` clips each tool call's input and output for a preview and
      keeps the newest 150 messages.

  Every disk read goes through `Ontic.Ops.Disk` or its task supervisor, so
  a stalled read answers `{:error, {:stalled, ms}}` and never holds the VM's
  file server (ontic.platform.reads_never_stall).
  """

  alias Ontic.Harness
  alias Ontic.Ops.Disk

  @work_id ~r/\A[A-Za-z0-9][A-Za-z0-9_-]{0,127}\z/
  @max_bytes 2 * 1024 * 1024
  @max_messages 150
  @clip 2_000
  @timeout 5_000

  @type transcript :: %{messages: [Harness.message()], truncated?: boolean()}

  @doc "Whether `id` is a subagent id a reader may put in a path."
  @spec valid_id?(term()) :: boolean()
  def valid_id?(id), do: is_binary(id) and Regex.match?(@work_id, id)

  @doc """
  The transcript of subagent `work_id` of `session` (its `harness` and
  `pointer`), newest part first kept: `{:ok, transcript}`, `{:error, :gone}`
  when the harness has not saved it, `{:error, :unsupported}` for a harness
  that keeps none, or another read error.
  """
  @spec read(map() | nil, String.t(), keyword()) :: {:ok, transcript()} | {:error, term()}
  def read(session, work_id, opts \\ [])

  def read(%{harness: harness, pointer: pointer}, work_id, opts) when not is_nil(harness) do
    module = Harness.module(harness)

    cond do
      not valid_id?(work_id) ->
        {:error, {:bad_pointer, "the subagent id is not a plain id"}}

      Code.ensure_loaded?(module) and function_exported?(module, :subagent_history, 3) ->
        module.subagent_history(pointer, work_id, opts)

      true ->
        {:error, :unsupported}
    end
  end

  def read(_session, _work_id, _opts), do: {:error, :gone}

  @doc """
  The end of what background command or monitor `job_id` of `session` printed
  so far, as `{:ok, {text, truncated?}}`. The errors are `read/3`'s.
  """
  @spec output(map() | nil, String.t(), keyword()) ::
          {:ok, {String.t(), boolean()}} | {:error, term()}
  def output(session, job_id, opts \\ [])

  def output(%{harness: harness, pointer: pointer}, job_id, opts) when not is_nil(harness) do
    module = Harness.module(harness)

    cond do
      not valid_id?(job_id) ->
        {:error, {:bad_pointer, "the job id is not a plain id"}}

      Code.ensure_loaded?(module) and function_exported?(module, :job_output, 3) ->
        module.job_output(pointer, job_id, opts)

      true ->
        {:error, :unsupported}
    end
  end

  def output(_session, _job_id, _opts), do: {:error, :gone}

  @doc """
  `path` when it is a regular file inside one of `dirs`, by name and by
  real path: `{:ok, real_path}`, `{:error, :gone}` when it is missing or
  leads outside them, or the read error, such as `{:error, {:stalled, ms}}`.
  """
  @spec contained_file(Path.t(), [Path.t()], keyword()) ::
          {:ok, Path.t()} | {:error, :gone | Disk.error()}
  def contained_file(path, dirs, opts \\ []) do
    expanded = Path.expand(path)

    with {:ok, dir} <- lexical_dir(expanded, dirs),
         {:ok, real_dir} <- Disk.realpath(dir, opts),
         {:ok, real} <- Disk.realpath(expanded, opts),
         true <- String.starts_with?(real, real_dir <> "/") || {:error, :gone},
         {:ok, %File.Stat{type: :regular}} <- Disk.stat(real, opts) do
      {:ok, real}
    else
      {:ok, %File.Stat{}} -> {:error, :gone}
      {:error, reason} when reason in [:enoent, :enotdir, :eloop] -> {:error, :gone}
      {:error, _reason} = error -> error
    end
  end

  defp lexical_dir(path, dirs) do
    case Enum.find(dirs, &String.starts_with?(path, Path.expand(&1) <> "/")) do
      nil -> {:error, :gone}
      dir -> {:ok, Path.expand(dir)}
    end
  end

  @doc """
  The bytes of `path`, at most `:max_bytes` (2 MiB): the whole file when it
  fits, else its last `:max_bytes` from the first whole line, as
  `{:ok, {bytes, truncated?}}`.
  """
  @spec read_tail(Path.t(), keyword()) :: {:ok, {binary(), boolean()}} | {:error, term()}
  def read_tail(path, opts \\ []) do
    max = Keyword.get(opts, :max_bytes, @max_bytes)

    with {:ok, %File.Stat{size: size}} <- Disk.stat(path, opts) do
      if size <= max do
        case Disk.read_bounded(path, max, opts) do
          {:ok, bytes} -> {:ok, {bytes, false}}
          {:error, :too_large} -> tail(path, max, opts)
          error -> error
        end
      else
        tail(path, max, opts)
      end
    end
  end

  # Ontic.Ops.Disk reads from a file's start, so the tail reads raw in a
  # task under its supervisor with the same deadline, and is left to finish
  # when it stalls.
  defp tail(path, max, opts) do
    timeout = Keyword.get(opts, :timeout, @timeout)
    task = Task.Supervisor.async_nolink(Ontic.Ops.Disk.Tasks, fn -> pread_tail(path, max) end)

    case Task.yield(task, timeout) do
      {:ok, {:ok, bytes}} -> {:ok, {whole_lines(bytes), true}}
      {:ok, {:error, _reason} = error} -> error
      {:exit, reason} -> {:error, reason}
      nil -> {:error, {:stalled, timeout}}
    end
  end

  defp pread_tail(path, max) do
    with {:ok, file} <- :prim_file.open(path, [:read, :raw, :binary]) do
      try do
        with {:ok, size} <- :prim_file.position(file, :eof) do
          case :prim_file.pread(file, max(size - max, 0), max) do
            {:ok, bytes} -> {:ok, bytes}
            :eof -> {:ok, ""}
            error -> error
          end
        end
      after
        :prim_file.close(file)
      end
    end
  end

  @doc """
  The first `max` bytes of `path`, to its last whole line, read in a task
  under `Ontic.Ops.Disk`'s supervisor with the same deadline as the tail,
  so an Evidence row can name a subagent's model without reading its whole
  transcript.
  """
  @spec read_head(Path.t(), pos_integer(), keyword()) :: {:ok, binary()} | {:error, term()}
  def read_head(path, max, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @timeout)
    task = Task.Supervisor.async_nolink(Ontic.Ops.Disk.Tasks, fn -> pread_head(path, max) end)

    case Task.yield(task, timeout) do
      {:ok, {:ok, bytes}} -> {:ok, bytes}
      {:ok, {:error, _reason} = error} -> error
      {:exit, reason} -> {:error, reason}
      nil -> {:error, {:stalled, timeout}}
    end
  end

  defp pread_head(path, max) do
    with {:ok, file} <- :prim_file.open(path, [:read, :raw, :binary]) do
      try do
        case :prim_file.read(file, max) do
          {:ok, bytes} when byte_size(bytes) < max -> {:ok, bytes}
          {:ok, bytes} -> {:ok, head_lines(bytes)}
          :eof -> {:ok, ""}
          error -> error
        end
      after
        :prim_file.close(file)
      end
    end
  end

  # The cut lands inside a line, so the last partial line goes.
  defp head_lines(bytes) do
    case :binary.matches(bytes, "\n") do
      [] -> ""
      matches -> binary_part(bytes, 0, elem(List.last(matches), 0))
    end
  end

  # The cut lands inside a line, so the first partial line goes.
  defp whole_lines(bytes) do
    case :binary.split(bytes, "\n") do
      [_partial, rest] -> rest
      [_no_newline] -> ""
    end
  end

  @doc """
  Messages as the drawer shows them: no image to restore, each tool call's
  input strings and output clipped to 2,000 bytes, and the newest
  `:max_messages` (150) kept. `cut?` says the read already dropped the
  start; either cut sets `truncated?`.
  """
  @spec finish([map()], boolean(), keyword()) :: {:ok, transcript()}
  def finish(messages, cut?, opts \\ []) do
    max = Keyword.get(opts, :max_messages, @max_messages)
    dropped = max(length(messages) - max, 0)

    messages =
      messages
      |> Enum.drop(dropped)
      |> Enum.map(fn message ->
        message
        |> Map.drop([:image_sources, :local_images, :attachments, :images])
        |> Map.update(:tools, [], &Enum.map(&1, fn tool -> clip_tool(tool) end))
      end)

    {:ok, %{messages: messages, truncated?: cut? or dropped > 0}}
  end

  defp clip_tool(tool) do
    tool
    |> Map.drop([:image_sources, :images])
    |> Map.update(:output, nil, &clip/1)
    |> Map.update(:input, nil, &clip_input/1)
  end

  defp clip_input(input) when is_map(input),
    do: Map.new(input, fn {key, value} -> {key, clip(value)} end)

  defp clip_input(input), do: clip(input)

  @doc "Text cut to 2,000 bytes at a character boundary; anything else as it is."
  @spec clip(term()) :: term()
  def clip(text) when is_binary(text) and byte_size(text) > @clip,
    do: String.replace_invalid(binary_part(text, 0, @clip), "") <> "…"

  def clip(value), do: value

  @doc """
  A subagent's name and type, as a launch call gives them, so a live
  thread and a reloaded one read them alike: the name from the meta's
  `name`, the input's `role`, then `Role` (agy), `description` and `name`,
  else the call's `title`; the type from the meta's `agentType`, the
  input's `type_name`, `TypeName` (agy), `subagent_type` or `agent_type`.
  Either is nil when the call gives none.
  """
  @spec identity(map(), map(), term()) :: %{name: String.t() | nil, agent_type: String.t() | nil}
  def identity(meta, input, title) do
    %{
      name:
        first_text([
          meta["name"],
          input["role"],
          input["Role"],
          input["description"],
          input["name"],
          title
        ]),
      agent_type:
        first_text([
          meta["agentType"],
          input["type_name"],
          input["TypeName"],
          input["subagent_type"],
          input["agent_type"]
        ])
    }
  end

  defp first_text(values), do: Enum.find(values, &(is_binary(&1) and &1 != ""))
end
