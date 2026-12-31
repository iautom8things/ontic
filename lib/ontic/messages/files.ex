defmodule Ontic.Messages.Files do
  @moduledoc """
  The files that go with a message (ontic.tools.message_files): logs and pictures. Code
  goes as a pushed branch.

  Ontic keeps a checked copy among the sender's attachments, so what the recipient reads is
  what the sender named, also when the file changes later. On this machine the recipient
  reads that copy. For a linked machine the bytes go first, in pieces and apart from the
  text, and the outbox holds the message back until they are there. Other messages go ahead.

  This machine pushes the pieces with the agent key of the message's domain, or a machine
  that only connects here fetches them, as it fetches messages (`Ontic.Fleet.Outbox`). The
  one that gets a piece answers how much it has, so a transfer goes on where it stopped.
  """
  require Logger

  alias Ontic.{Attachments, Bw, Paths, Repo, Secrets}
  alias Ontic.Fleet.{AgentRpc, Outbox, Peer}
  alias Ontic.Ops.Disk
  alias Ontic.Projects.Project
  alias Ontic.Sessions.Session
  alias Ontic.Tools.Context

  @max_bytes 32_000_000
  @piece 512 * 1024
  @keep_arriving_s 26 * 60 * 60
  @beginning 1_000
  @long_check_ms to_timeout(second: 30)

  @id ~r/\Amsg-[A-Za-z0-9-]{1,60}\z/
  @sha256 ~r/\A[a-f0-9]{64}\z/

  @typedoc "One file as the outbox row keeps it. `id` names the copy in `Ontic.Attachments`."
  @type kept :: %{String.t() => String.t() | pos_integer()}

  ## The sender's side

  @doc """
  Keeps a checked copy of each of `paths` for the session of `caller`, or says why none of
  them goes. A relative path starts at the session's folder. `"changed"` marks text that a
  secret was taken out of.
  """
  @spec keep(Context.t(), [String.t()]) :: {:ok, [kept()]} | {:error, String.t()}
  def keep(_caller, []), do: {:ok, []}

  def keep(caller, paths) do
    with {:ok, sources} <- each(paths, &source(caller, &1)),
         :ok <- fits(Enum.sum_by(sources, & &1.bytes)),
         do: each(sources, &copy(caller.session, &1))
  end

  defp each(items, fun) do
    result =
      Enum.reduce_while(items, [], fn item, done ->
        case fun.(item) do
          {:ok, one} -> {:cont, [one | done]}
          {:error, why} -> {:halt, {:error, why}}
        end
      end)

    if is_list(result), do: {:ok, Enum.reverse(result)}, else: result
  end

  defp source(caller, path) do
    full = Path.expand(path, caller.session.cwd || "/")
    scope = Context.read_scope(caller)

    with :ok <- open(full, scope),
         {:ok, real} <- Disk.realpath(full),
         :ok <- open(real, scope),
         {:ok, %File.Stat{type: :regular, size: size}} when size > 0 <- Disk.stat(real) do
      {:ok, %{path: real, name: Path.basename(full), bytes: size}}
    else
      {:ok, %File.Stat{type: :regular}} -> {:error, "#{path} is empty."}
      {:ok, %File.Stat{}} -> {:error, "#{path} is not a file."}
      {:error, "" <> why} -> {:error, "#{path} #{why}"}
      {:error, why} -> {:error, "Ontic could not read #{path}: #{Disk.format_error(why)}."}
    end
  end

  defp open(path, scope) do
    cond do
      Ontic.Tools.Thread.secret?(path) ->
        {:error, "can hold secrets, so it does not go with a message."}

      personal?(path, scope) ->
        {:error, "is personal, so it does not go with a message from here."}

      true ->
        :ok
    end
  end

  @doc """
  Whether `path`, as given or where a link leads, is personal and so closed to a session that
  reads as `scope` (`Ontic.Tools.Context.read_scope/1`): a folder of a personal project, or
  what came to a personal chat.
  """
  @spec personal?(Path.t(), tuple()) :: boolean()
  def personal?(path, scope),
    do: Bw.allow_real_path(path, scope) != :ok or (work?(scope) and personal_copy?(path))

  @doc """
  Whether the file at `path`, which may be a link, is closed to `session`: its copy would count
  as the thread's own from then on, so a work thread copies nothing personal, whatever link
  leads there. What belongs to the session's own project or came to its thread stays open,
  also on a work login.
  """
  @spec closed?(Session.t(), Path.t()) :: boolean()
  def closed?(session, path) do
    scope = Context.read_scope(session)
    real = real(path)

    work?(scope) and (personal?(path, scope) or personal?(real, scope)) and
      not arrived?(session, real) and not in_own_folder?(session, real, scope)
  end

  @doc "Whether the file that really lies at `real` came to the very thread of `session`."
  @spec arrived?(Session.t(), Path.t()) :: boolean()
  def arrived?(session, real) do
    {domain, thread} = Attachments.scope(session)
    inside?(real, Paths.attachments_dir(domain, thread))
  end

  # `personal?/2` leaves the session's own folders open, unless they lie in a folder of
  # another personal project.
  defp in_own_folder?(session, real, scope) do
    project = session.project_id && Repo.get(Project, session.project_id)

    Enum.any?([session.worktree, project && project.workdir], fn
      "/" <> _ = folder -> inside?(real, folder) and personal?(Path.expand(folder), scope)
      _none -> false
    end)
  end

  defp inside?(real, folder), do: String.starts_with?(real, real(folder) <> "/")

  defp real(path) do
    case Disk.realpath(path) do
      {:ok, real} -> real
      _none -> Path.expand(path)
    end
  end

  defp work?(scope), do: elem(scope, 1) == :work

  # What came to a personal chat.
  defp personal_copy?(path) do
    kept = Path.join([Paths.state_dir(), "attachments", "personal"])
    Enum.any?([kept, real(kept)], &String.starts_with?(path, &1 <> "/"))
  end

  defp fits(bytes) when bytes <= @max_bytes, do: :ok

  defp fits(bytes) do
    {:error,
     "That is #{size(bytes)}, and a message takes at most #{size(@max_bytes)}. " <>
       "Push a branch and send its name."}
  end

  # The copy is checked, never the file itself, which can change meanwhile.
  defp copy(session, %{path: path, name: name}) do
    temp = Path.join(arriving_dir(), "copy-" <> Ecto.UUID.generate())

    try do
      sweep()

      with :ok <- File.mkdir_p(arriving_dir()),
           :ok <- File.cp(path, temp),
           {:ok, %File.Stat{size: bytes}} <- File.stat(temp),
           :ok <- fits(bytes),
           {:ok, ref} <- Attachments.put_file(Attachments.scope(session), temp, name) do
        {:ok, kept(ref)}
      else
        {:error, "" <> why} -> {:error, why}
        {:error, why} -> {:error, "#{name}: #{Attachments.file_message(why)}"}
      end
    after
      File.rm(temp)
    end
  end

  @doc """
  Keeps `text` that is too long for a message as a file of the session, next to `files`, with
  the short text that goes in its place. The whole text is checked for secrets before it is
  written anywhere. Without a verdict nothing goes.
  """
  @spec long(Session.t(), String.t(), [kept()]) ::
          {:ok, String.t(), kept()} | {:error, String.t()}
  def long(session, text, files) do
    with :ok <- fits(byte_size(text) + Enum.sum_by(files, & &1["bytes"])),
         {:ok, text, found?} <- checked(text),
         {:ok, file} <- write(session, text) do
      file = if found?, do: Map.put(file, "changed", true), else: file
      {:ok, beginning(text, file), file}
    end
  end

  defp checked(text) do
    case Secrets.screen(text, timeout: @long_check_ms) do
      :clean ->
        {:ok, text, false}

      {:found, found} ->
        {:ok, Secrets.redact(text, found), true}

      {:error, _why} ->
        {:error,
         "Ontic could not check this long message for secrets, so it was not sent. Try again."}
    end
  end

  defp write(session, text) do
    temp = Path.join(arriving_dir(), "long-" <> Ecto.UUID.generate())

    try do
      sweep()

      with :ok <- File.mkdir_p(arriving_dir()),
           :ok <- File.write(temp, text),
           {:ok, ref} <- Attachments.put_file(Attachments.scope(session), temp, "message.md") do
        {:ok, kept(ref)}
      else
        {:error, why} -> {:error, "message.md: #{Attachments.file_message(why)}"}
      end
    after
      File.rm(temp)
    end
  end

  # copy: agent
  defp beginning(text, file) do
    "This message is long (#{size(file["bytes"])}). Its whole text is in message.md, which came with it. It begins:\n\n" <>
      String.slice(text, 0, @beginning) <> " ..."
  end

  defp kept(ref) do
    file = %{"id" => ref.id, "name" => ref.name, "bytes" => File.stat!(ref.path).size}
    if ref[:scan] == :redacted, do: Map.put(file, "changed", true), else: file
  end

  @doc "What the answer to the sender says of its files, or nil for none."
  @spec note([kept()]) :: String.t() | nil
  def note([]), do: nil

  def note(files) do
    names = Enum.map_join(files, ", ", &"#{&1["name"]} (#{size(&1["bytes"])})")

    case for(%{"changed" => true, "name" => name} <- files, do: name) do
      [] ->
        "With #{names}."

      changed ->
        "With #{names}. Ontic took what looks like a secret out of #{Enum.join(changed, ", ")}."
    end
  end

  @doc "`text` with where each of its files lies on this machine."
  @spec with_paths(String.t(), [kept()]) :: String.t()
  def with_paths(text, []), do: text

  # copy: agent
  def with_paths(text, files) do
    lines =
      for %{"id" => id, "name" => name, "bytes" => bytes} <- files,
          {:ok, path, _mime} <- [Attachments.locate(id, false)],
          do: "\n- #{path} (#{name}, #{size(bytes)})"

    text <> "\n\nFiles that came with this message:" <> Enum.join(lines)
  end

  defp size(bytes) when bytes >= 1_000_000, do: "#{Float.round(bytes / 1_000_000, 1)} MB"
  defp size(bytes), do: "#{max(div(bytes, 1000), 1)} KB"

  @doc "The files as the other machine reads them."
  @spec wire([kept()] | nil) :: [map()]
  def wire(files),
    do:
      for(
        file <- files || [],
        do: %{"name" => file["name"], "bytes" => file["bytes"], "sha256" => sha256(file)}
      )

  # The copy is stored under it.
  defp sha256(%{"id" => id}), do: id |> Path.rootname() |> String.slice(-64, 64)

  @doc "The piece of the file `sha256` of `row` that begins at `offset`."
  @spec piece(Outbox.t(), String.t(), non_neg_integer()) :: {:ok, binary()} | {:error, String.t()}
  def piece(row, sha256, offset) when is_integer(offset) and offset >= 0 do
    with %{"id" => id} <- Enum.find(row.files || [], &(sha256(&1) == sha256)),
         {:ok, path, _mime} <- Attachments.locate(id, false),
         {:ok, {:ok, bytes}} <-
           File.open(path, [:read, :raw, :binary], &:file.pread(&1, offset, @piece)) do
      {:ok, bytes}
    else
      _gone -> {:error, "#{Ontic.Instances.name()} no longer has that file."}
    end
  end

  @doc "Pushes the files of every row that waits for them to `peer`, in a process of its own."
  @spec push_later(map()) :: :ok
  def push_later(peer), do: alone({:push, peer.name}, fn -> push(peer) end)

  @doc "Pushes the files of every row for `peer` that waits for them and is due."
  @spec push(map()) :: :ok
  def push(peer) do
    case Outbox.waiting_for_files(peer.name) do
      [] ->
        :ok

      rows ->
        Enum.each(rows, &push_row(peer, &1))
        push(peer)
    end
  end

  defp push_row(peer, row) do
    if row = Outbox.leaving(row, peer.allowed_domains), do: push_files(peer, row)
  end

  defp push_files(peer, row) do
    if row.sender_domain in peer.allowed_domains do
      case each(wire(row.files), &send_file(peer, row, &1, 0)) do
        {:ok, _all} -> Outbox.files_there!(row)
        {:error, {:refused, why}} -> Outbox.failed!(row, why, notify: true)
        {:error, why} -> Outbox.files_later!(row, why)
      end
    else
      Outbox.failed!(row, "#{peer.name} takes no #{row.sender_domain} messages.", notify: true)
    end
  end

  defp send_file(peer, row, %{"sha256" => sha256, "bytes" => bytes} = file, offset) do
    with {:ok, piece} <- own(piece(row, sha256, offset)),
         {:ok, have} <- AgentRpc.send_file_piece(peer, row, file, offset, piece) do
      cond do
        have >= bytes -> {:ok, sha256}
        have > offset -> send_file(peer, row, file, have)
        true -> {:error, "#{peer.name} did not keep a piece of #{file["name"]}."}
      end
    end
  end

  # A later try finds it no better.
  defp own({:error, why}), do: {:error, {:refused, why}}
  defp own(ok), do: ok

  ## The recipient's side

  @doc """
  Keeps one piece of a file that comes from `instance` with the message `message_id` and
  answers how many bytes of it are here. A piece that begins elsewhere is dropped, so the
  sender goes on from that number. The whole file has to have its SHA-256.
  """
  @spec take(String.t(), map(), term(), binary()) ::
          {:ok, non_neg_integer()} | {:error, String.t()}
  def take(instance, %{"message_id" => id, "sha256" => sha256, "bytes" => bytes}, offset, piece)
      when is_binary(id) and is_binary(sha256) and is_integer(bytes) and bytes > 0 do
    if Regex.match?(@id, id) and Regex.match?(@sha256, sha256) do
      path = Path.join(arriving_dir(instance, id), sha256)

      :global.trans({{__MODULE__, path}, self()}, fn -> add(path, bytes, offset, piece) end, [
        node()
      ])
    else
      {:error, "That names no file of a message."}
    end
  end

  def take(_instance, _file, _offset, _piece), do: {:error, "That names no file of a message."}

  defp add(path, bytes, offset, piece) do
    have = file_size(path)

    cond do
      have >= bytes or offset != have ->
        {:ok, have}

      have + byte_size(piece) > bytes or others(path) + bytes > @max_bytes ->
        {:error, "A message takes at most #{size(@max_bytes)} of files."}

      true ->
        if have == 0, do: sweep()

        with :ok <- File.mkdir_p(Path.dirname(path)),
             :ok <- File.write(path, piece, [:append]) do
          whole(path, have + byte_size(piece), bytes)
        else
          {:error, why} -> raise File.Error, reason: why, action: "keep", path: path
        end
    end
  end

  defp whole(_path, have, bytes) when have < bytes, do: {:ok, have}

  defp whole(path, have, _bytes) do
    if hash(path) == Path.basename(path) do
      {:ok, have}
    else
      File.rm(path)
      {:error, "A file came damaged. Send it again."}
    end
  end

  defp hash(path) do
    path
    |> File.stream!(@piece)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  defp file_size(path) do
    case File.stat(path) do
      {:ok, %File.Stat{size: size}} -> size
      _none -> 0
    end
  end

  defp others(path) do
    for other <- Path.wildcard(Path.join(Path.dirname(path), "*")), other != path, reduce: 0 do
      sum -> sum + file_size(other)
    end
  end

  @doc """
  Fetches the files of `rows`, which `instance` holds for this machine, over its channel
  `req`, in a process of its own.
  """
  @spec fetch_later(String.t(), Req.Request.t(), [map()], [atom()]) :: :ok
  def fetch_later(_instance, _req, [], _allowed), do: :ok

  def fetch_later(instance, req, rows, allowed) do
    alone({:fetch, instance}, fn ->
      if fetch(instance, req, rows, allowed) == :again, do: Peer.ask_again(instance)
    end)
  end

  @doc """
  Fetches the files of `rows`, tells `instance` of each row and asks it for more. Answers
  `:again` when some did not come now, since nothing else asks for them later.
  """
  @spec fetch(String.t(), Req.Request.t(), [map()], [atom()]) :: :ok | :again
  def fetch(instance, req, rows, allowed) do
    with [_ | _] = results <- Enum.flat_map(rows, &fetch_row(instance, req, &1, allowed)),
         :ok <- Outbox.ack(req, results),
         {:ok, held} <- Outbox.pending(req) do
      case List.wrap(held["files"]) do
        [] -> :ok
        more -> fetch(instance, req, more, allowed)
      end
    else
      _away -> :again
    end
  rescue
    error in File.Error ->
      Logger.error("Could not keep a file from #{instance}: #{Exception.message(error)}")
      :again
  end

  defp fetch_row(instance, req, %{"message_id" => id, "files" => files} = row, allowed)
       when is_list(files) do
    if row["sender_domain"] in Enum.map(allowed, &to_string/1) do
      case each(files, &fetch_file(instance, req, Map.put(&1, "message_id", id), 0)) do
        {:ok, _all} -> [%{"message_id" => id, "status" => "files"}]
        {:error, {:away, _why}} -> []
        {:error, why} -> [%{"message_id" => id, "status" => "files_failed", "error" => why}]
      end
    else
      why =
        "#{Ontic.Instances.name()} takes no #{row["sender_domain"]} messages from #{instance}."

      [%{"message_id" => id, "status" => "files_failed", "error" => why}]
    end
  end

  defp fetch_row(_instance, _req, _row, _allowed), do: []

  defp fetch_file(instance, req, file, offset) do
    params = [message_id: file["message_id"], sha256: file["sha256"], offset: offset]

    with {:ok, %Req.Response{status: status, body: body}} when status in [200, 422] <-
           Req.get(req, url: "/peer/v1/outbox/file", params: params),
         {:ok, %{"data" => data}} <- Outbox.decode(body),
         {:ok, piece} <- Base.decode64(data),
         {:ok, have} <- take(instance, file, offset, piece) do
      cond do
        have >= file["bytes"] -> {:ok, file["sha256"]}
        have > offset -> fetch_file(instance, req, file, have)
        true -> {:error, "A file did not come whole. Send it again."}
      end
    else
      {:ok, %{"error" => why}} when is_binary(why) -> {:error, why}
      {:error, "" <> why} -> {:error, why}
      other -> {:error, {:away, other}}
    end
  end

  @doc """
  The files `wire` names, which came from `instance` before the message `message_id`, kept
  here for `scope`. The pieces stay until `landed/2`, since the message can come again.
  """
  @spec land(String.t(), String.t(), term(), {atom(), String.t()}) ::
          {:ok, [kept()]} | {:error, String.t()}
  def land(_instance, _message_id, nil, _scope), do: {:ok, []}

  def land(instance, message_id, wire, scope) when is_list(wire) do
    if Regex.match?(@id, message_id),
      do: each(wire, &land_one(arriving_dir(instance, message_id), &1, scope)),
      else: missing()
  end

  def land(_instance, _message_id, _wire, _scope), do: missing()

  defp land_one(dir, %{"sha256" => sha256, "name" => name, "bytes" => bytes}, scope)
       when is_binary(sha256) and is_binary(name) and is_integer(bytes) do
    path = Path.join(dir, Path.basename(sha256))
    temp = Path.join(arriving_dir(), "copy-" <> Ecto.UUID.generate())

    try do
      with true <- Regex.match?(@sha256, sha256) and file_size(path) == bytes,
           :ok <- File.cp(path, temp),
           {:ok, ref} <- Attachments.receive_file(scope, temp, shown(name)) do
        {:ok, kept(ref)}
      else
        false -> missing()
        {:error, why} -> {:error, Attachments.file_message(why)}
      end
    after
      File.rm(temp)
    end
  end

  defp land_one(_dir, _file, _scope), do: missing()

  defp missing, do: {:error, "A file of this message did not arrive. Send it again."}

  # The other machine wrote it, and the recipient reads it in its message.
  defp shown(name) do
    case name
         |> Path.basename()
         |> String.replace(~r/[^\p{L}\p{N} ._-]/u, "_")
         |> String.slice(0, 120) do
      "" -> "file"
      name -> name
    end
  end

  @doc "The message was taken, so its pieces go."
  @spec landed(String.t(), String.t()) :: :ok
  def landed(instance, message_id) do
    # The other machine chose the id, and no file is kept under one of another form.
    if Regex.match?(@id, message_id), do: File.rm_rf(arriving_dir(instance, message_id))
    :ok
  end

  defp arriving_dir, do: Path.join(Paths.state_dir(), "message_files")
  defp arriving_dir(instance, id), do: Path.join([arriving_dir(), "from", instance, id])

  # What never became a message goes after the day a message waits, and so does a copy that
  # a stop of Ontic left behind.
  defp sweep do
    old = System.os_time(:second) - @keep_arriving_s
    left = Path.wildcard(Path.join(arriving_dir(), "copy-*"))

    for path <- left ++ Path.wildcard(Path.join([arriving_dir(), "from", "*", "*"])),
        {:ok, %File.Stat{mtime: mtime}} <- [File.stat(path, time: :posix)],
        mtime < old,
        do: File.rm_rf(path)

    :ok
  end

  # One at a time for each machine. Who comes later finds its rows taken along.
  defp alone(what, fun) do
    callers = Ontic.Env.test_callers()

    {:ok, _pid} =
      Task.start(fn ->
        Ontic.Env.adopt_callers(callers)
        :global.trans({{__MODULE__, what}, self()}, fun, [node()], 0)
      end)

    :ok
  end
end
