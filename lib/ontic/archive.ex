defmodule Ontic.Archive do
  @moduledoc """
  The frozen copy of triage-chief's conversation (ontic.backfill,
  ontic.handover.archive_import). The owner AirDrops the session files into
  Downloads and imports them on the Handover tab; Ontic never reaches the remote host
  itself, and this module starts no process but the freeze (04c D11).

  `import/3` takes one or more absolute paths to local .jsonl files and
  records them as one archive:

    * it refuses a path that is not an absolute path to an existing regular
      .jsonl file, such as a remote path, before it reads anything,
      and names a file it cannot read and why, so a file in a folder macOS
      refuses never reads as one that is not there;
    * it refuses any file whose sha256 matches a file already in any archive,
      or another file of the same call, naming that file, and two files of
      one call with the same name;
    * it copies each file into the project's archive directory under
      `Ontic.Paths`, retaining its logical name, sets mode 0444 and freezes it through
      `Ontic.Archive.Freeze`;
    * then one ledger change records the archive and its files, and settles
      the project's open Import item.

  When a copy, a freeze or the record fails, it thaws and removes the copies
  it made and records nothing. The files it read from are never changed.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Archive.{ArchiveFile, Freeze, Import, Storage}
  alias Ontic.{Handover, Ledger, Paths, Repo}
  alias Ontic.Ops.{Disk, LocalZone}
  alias Ontic.Projects.Project

  @read_bytes 65_536
  @file_cap 512 * 1024 * 1024
  @batch_cap 2 * 1024 * 1024 * 1024

  @type error ::
          {:not_local, String.t()}
          | {:not_jsonl, String.t()}
          | {:already_imported, String.t(), DateTime.t() | nil}
          | {:name_taken, String.t()}
          | {:same_name, String.t()}
          | {:read_failed, String.t(), Disk.error()}
          | {:copy_failed, String.t(), term()}
          | {:freeze_failed, String.t(), term()}
          | {:too_large, String.t()}
          | {:bad_name, String.t()}
          | :batch_too_large
          | :run_exists
          | :immutability_unavailable
          | :no_files

  @doc """
  The .jsonl files in `dir` (default `Ontic.Paths.downloads_dir/0`), newest
  first, each as `%{name:, path:, size:, mtime:}`. Files of other types are
  left out, and a missing `dir` holds none. macOS guards Downloads, so it is
  read through `Ontic.Ops.Disk`: a read it holds, or refuses, answers
  `{:error, message}` for the Handover tab to show.
  """
  @spec downloads(Path.t()) :: {:ok, [map()]} | {:error, String.t()}
  def downloads(dir \\ Paths.downloads_dir()) do
    with {:ok, names} <- Disk.ls(dir),
         {:ok, files} <- jsonl_files(dir, names) do
      {:ok, Enum.sort_by(files, &{-DateTime.to_unix(&1.mtime), &1.name})}
    else
      {:error, :enoent} -> {:ok, []}
      {:error, why} -> {:error, "Could not read Downloads: #{Disk.format_error(why)}."}
    end
  end

  defp jsonl_files(dir, names) do
    names
    |> Enum.filter(&(Path.extname(&1) == ".jsonl"))
    |> Enum.reduce_while({:ok, []}, fn name, {:ok, files} ->
      path = Path.join(dir, name)

      case Disk.stat(path) do
        {:ok, %File.Stat{type: :regular, size: size, mtime: mtime}} ->
          file = %{name: name, path: path, size: size, mtime: DateTime.from_unix!(mtime)}
          {:cont, {:ok, [file | files]}}

        {:error, {:stalled, _ms}} = stalled ->
          {:halt, stalled}

        _other ->
          {:cont, {:ok, files}}
      end
    end)
  end

  @doc "The project's latest archive with its files, or nil."
  @spec for_project(Project.t()) :: Import.t() | nil
  def for_project(%Project{id: id}) do
    Repo.one(
      from a in Import,
        where: a.project_id == ^id,
        order_by: [desc: a.inserted_at],
        limit: 1,
        preload: [files: ^from(f in ArchiveFile, order_by: f.name)]
    )
  end

  @doc """
  Imports `paths` for `project`. Returns `{:ok, archive}` with its files,
  or `{:error, error}`. Options:

    * `:require_immutable` - reject storage without OS immutability;
    * `:freeze` - the `Ontic.Archive.Freeze` implementation (default
      `Freeze.impl/0`);
    * `:sessions` - one `%{host:, harness:, profile:, session_id:}` per
      path, for sessions a repo backfill collects: each copy is named
      `<first_at>__<host>__<profile>__<session_id>.jsonl` for Claude and
      `<first_at>__<host>__<harness>__<profile>__<session_id>.jsonl` for
      the other harnesses (`session_name/5`), so name order is time order
      (`Ontic.Backfill.Reader.paths/1`). A session with `offset: n` (a
      positive byte offset) is the new part of a grown session, named
      `..__<session_id>__from<n>.jsonl` with its harness, Claude included
      (`session_name/6`);
    * `:append` - adds the files to the project's one archive instead of
      recording a new one, under the backfill's start lock, and refuses
      with `{:error, :run_exists}` while a backfill pass is running
      (`Ontic.Backfill.active_run?/1`); once a pass is done, new files
      wait for the next one;
    * `:actor` - who the ledger change names (default the owner).
  """
  @spec import(Project.t(), [Path.t()], keyword()) :: {:ok, Import.t()} | {:error, error()}
  def import(project, paths, opts \\ [])

  def import(_project, [], _opts), do: {:error, :no_files}

  def import(%Project{} = project, paths, opts) do
    freeze = Keyword.get_lazy(opts, :freeze, &Freeze.impl/0)
    dir = Paths.archive_dir(project.slug)

    with :ok <- protection(freeze, opts),
         {:ok, sessions} <- sessions(paths, Keyword.get(opts, :sessions)),
         {:ok, sizes} <- check_local(paths),
         :ok <- check_batch(sizes) do
      with_archive_lock(dir, fn -> import_locked(project, paths, sessions, dir, freeze, opts) end)
    end
  end

  # The same lock guards staging, publication through ledger commit or undo,
  # and each sweep. Do not hold a SQL transaction open while copying files.
  defp with_archive_lock(dir, fun) do
    Repo.with_session_lock("archive_files:" <> Path.basename(dir), fun, wait: true)
  end

  defp import_locked(project, paths, sessions, dir, freeze, opts) do
    with {:ok, staged} <- stage(paths, sessions, dir),
         :ok <- check_staged(staged, dir, project.id),
         {:ok, copies} <- place_all(staged, freeze),
         {:ok, archive} <- record(project, copies, opts) do
      {:ok, archive}
    else
      {:error, {:undo, copies, error}} ->
        discard(copies, freeze)
        {:error, error}

      {:error, _error} = error ->
        error
    end
  end

  defp protection(freeze, opts) do
    if opts[:require_immutable] && freeze != Freeze.Chflags,
      do: {:error, :immutability_unavailable},
      else: :ok
  end

  defp sessions(paths, nil), do: {:ok, Enum.map(paths, fn _ -> nil end)}

  defp sessions(paths, sessions) when length(paths) == length(sessions) do
    case Enum.find(sessions, &(not valid_session?(&1))) do
      nil ->
        {:ok, sessions}

      bad ->
        {:error, {:bad_name, inspect(Map.take(bad, [:host, :harness, :profile, :session_id]))}}
    end
  end

  defp sessions(_paths, _sessions), do: {:error, {:bad_name, "one session per file"}}

  defp check_local(paths) do
    Enum.reduce_while(paths, {:ok, []}, fn path, {:ok, sizes} ->
      case local(path) do
        {:ok, size} -> {:cont, {:ok, [{path, size} | sizes]}}
        error -> {:halt, error}
      end
    end)
  end

  defp local(path) when not is_binary(path), do: {:error, {:not_local, to_string(path)}}

  defp local(path) do
    with :absolute <- Path.type(path),
         {:ok, %File.Stat{type: :regular, size: size}} <- Disk.stat(path),
         ".jsonl" <- Path.extname(path) do
      if size > @file_cap, do: {:error, {:too_large, Path.basename(path)}}, else: {:ok, size}
    else
      ext when is_binary(ext) -> {:error, {:not_jsonl, path}}
      {:error, :enoent} -> {:error, {:not_local, path}}
      {:error, why} -> {:error, {:read_failed, Path.basename(path), why}}
      _other -> {:error, {:not_local, path}}
    end
  end

  defp check_batch(sizes) do
    if sizes |> Enum.map(&elem(&1, 1)) |> Enum.sum() > @batch_cap,
      do: {:error, :batch_too_large},
      else: :ok
  end

  # One pass over each file in 64 KiB reads: each read is hashed, counted
  # and written to a hidden part file in the archive dir at once, so no
  # file is ever held whole in memory. The part file takes its final name
  # once every check passes.
  defp stage(paths, sessions, dir) do
    with :ok <- Storage.directory(dir, true) do
      stage_files(paths, sessions, dir)
    else
      {:error, why} -> {:error, {:copy_failed, "the archive directory", why}}
    end
  end

  defp stage_files(paths, sessions, dir) do
    paths
    |> Enum.zip(sessions)
    |> Enum.reduce_while({:ok, []}, fn {path, session}, {:ok, done} ->
      part = Path.join(dir, ".import-#{Ecto.UUID.generate()}.part")

      case stream_copy(path, part) do
        {:ok, tally} ->
          file =
            Map.merge(tally, %{
              source: path,
              part: part,
              name: name_for(path, session, tally.first_at)
            })

          {:cont, {:ok, [file | done]}}

        {:error, error} ->
          {:halt, {:error, {:undo, done, error}}}
      end
    end)
    |> case do
      {:ok, done} -> {:ok, Enum.reverse(done)}
      error -> error
    end
  end

  defp name_for(path, nil, _first_at), do: Path.basename(path)

  defp name_for(_path, session, first_at) do
    harness = Map.get(session, :harness) || :claude

    session_name(
      first_at,
      session.host,
      harness,
      session.profile,
      session.session_id,
      Map.get(session, :offset) || 0
    )
  end

  defp stream_copy(path, part) do
    name = Path.basename(path)

    case :file.open(path, [:read, :raw, :binary]) do
      {:ok, src} ->
        try do
          result =
            Storage.create(part, 0o600, fn out, id ->
              with {:ok, tally} <-
                     pump(src, out, name, %{
                       hash: :crypto.hash_init(:sha256),
                       size: 0,
                       carry: "",
                       count: 0,
                       first: nil,
                       last: nil
                     }),
                   :ok <- Storage.chmod(out, 0o444) do
                {:ok, Map.put(tally, :identity, id)}
              else
                error ->
                  Storage.remove(part, id)
                  error
              end
            end)

          case result do
            {:error, reason} when is_atom(reason) -> {:error, {:copy_failed, name, reason}}
            other -> other
          end
        after
          :file.close(src)
        end

      {:error, why} ->
        {:error, {:read_failed, name, why}}
    end
  end

  defp pump(src, out, name, acc) do
    case :file.read(src, @read_bytes) do
      {:ok, bytes} ->
        case :file.write(out, bytes) do
          :ok -> pump(src, out, name, absorb(acc, bytes))
          {:error, why} -> {:error, {:copy_failed, name, why}}
        end

      :eof ->
        {count, first, last} = tally(acc.carry, {acc.count, acc.first, acc.last})

        {:ok,
         %{
           sha256: acc.hash |> :crypto.hash_final() |> Base.encode16(case: :lower),
           size: acc.size,
           record_count: count,
           first_at: first,
           last_at: last
         }}

      {:error, why} ->
        {:error, {:read_failed, name, why}}
    end
  end

  defp absorb(acc, bytes) do
    [carry | lines] = (acc.carry <> bytes) |> :binary.split("\n", [:global]) |> Enum.reverse()

    {count, first, last} =
      lines |> Enum.reverse() |> Enum.reduce({acc.count, acc.first, acc.last}, &tally/2)

    %{
      acc
      | hash: :crypto.hash_update(acc.hash, bytes),
        size: acc.size + byte_size(bytes),
        carry: carry,
        count: count,
        first: first,
        last: last
    }
  end

  defp tally(line, {count, first, last}) do
    case String.trim(line) do
      "" ->
        {count, first, last}

      record ->
        at = timestamp(record)
        {count + 1, earliest(first, at), latest(last, at)}
    end
  end

  # A line's time in any harness's format: Claude's and Codex's ISO
  # `timestamp`, Antigravity's ISO `created_at`, and Grok's
  # `params._meta.agentTimestampMs` or its `timestamp` in Unix seconds.
  defp timestamp(record) do
    case Jason.decode(record) do
      {:ok, %{} = map} -> map |> line_time() |> usec()
      _ -> nil
    end
  end

  defp line_time(%{"params" => %{"_meta" => %{"agentTimestampMs" => ms}}}) when is_integer(ms),
    do: unix(ms, :millisecond)

  defp line_time(%{"timestamp" => ts}) when is_binary(ts), do: iso_time(ts)
  defp line_time(%{"created_at" => ts}) when is_binary(ts), do: iso_time(ts)
  defp line_time(%{"timestamp" => s}) when is_integer(s), do: unix(s, :second)
  defp line_time(_map), do: nil

  defp iso_time(ts) do
    case DateTime.from_iso8601(ts) do
      {:ok, at, _offset} -> at
      _ -> nil
    end
  end

  defp unix(n, unit) do
    case DateTime.from_unix(n, unit) do
      {:ok, at} -> at
      _ -> nil
    end
  end

  defp usec(nil), do: nil
  defp usec(at), do: %{at | microsecond: {elem(at.microsecond, 0), 6}}

  defp earliest(nil, at), do: at
  defp earliest(first, nil), do: first
  defp earliest(first, at), do: if(DateTime.before?(at, first), do: at, else: first)

  defp latest(nil, at), do: at
  defp latest(last, nil), do: last
  defp latest(last, at), do: if(DateTime.after?(at, last), do: at, else: last)

  defp check_new(files) do
    shas = Enum.map(files, & &1.sha256)

    known =
      Repo.all(from f in ArchiveFile, where: f.sha256 in ^shas, select: {f.sha256, f.inserted_at})
      |> Map.new()

    files
    |> Enum.reduce_while(MapSet.new(), fn file, seen ->
      cond do
        Map.has_key?(known, file.sha256) ->
          {:halt, {:error, {:already_imported, file.name, known[file.sha256]}}}

        file.sha256 in seen ->
          {:halt, {:error, {:already_imported, file.name, nil}}}

        true ->
          {:cont, MapSet.put(seen, file.sha256)}
      end
    end)
    |> case do
      {:error, _} = error -> error
      _seen -> :ok
    end
  end

  defp taken_name(files, project_id) do
    names = Enum.map(files, & &1.name)

    Repo.one(
      from f in ArchiveFile,
        where: f.project_id == ^project_id and f.name in ^names,
        select: f.name,
        limit: 1
    )
  end

  defp check_names(files, dir, project_id) do
    twice = files |> Enum.frequencies_by(& &1.name) |> Enum.find(fn {_name, n} -> n > 1 end)

    cond do
      twice ->
        {:error, {:same_name, elem(twice, 0)}}

      taken = taken_name(files, project_id) ->
        {:error, {:name_taken, taken}}

      file = Enum.find(files, &File.exists?(Path.join(dir, &1.name))) ->
        {:error, {:name_taken, file.name}}

      true ->
        :ok
    end
  end

  defp check_staged(staged, dir, project_id) do
    with :ok <- check_new(staged),
         :ok <- check_names(staged, dir, project_id) do
      :ok
    else
      {:error, why} -> {:error, {:undo, staged, why}}
    end
  rescue
    error -> {:error, {:undo, staged, {:copy_failed, "the archive record", error.__struct__}}}
  end

  defp protect(Freeze.Chflags, path, id), do: Freeze.Chflags.freeze(path, id)

  defp protect(freeze, path, _id) do
    freeze.freeze(path)
  rescue
    error -> {:error, error.__struct__}
  end

  # Link the read-only part without replacing an existing copy, then freeze it.
  defp place_all(staged, freeze) do
    staged
    |> Enum.reduce_while({:ok, []}, fn file, {:ok, done} ->
      path = Path.join(Path.dirname(file.part), Freeze.filename(freeze, file))
      copy = Map.put(file, :path, path)
      rest = fn -> Enum.drop(staged, length(done) + 1) end

      with :ok <- Storage.place(file.part, path, file.identity),
           {:copy, :ok} <- {:copy, Storage.check(path, file.identity)},
           {:freeze, :ok} <- {:freeze, protect(freeze, path, file.identity)},
           {:copy, :ok} <- {:copy, Storage.check(path, file.identity)} do
        {:cont, {:ok, [copy | done]}}
      else
        {:error, reason} ->
          {:halt, {:error, {:undo, [file | done] ++ rest.(), {:copy_failed, file.name, reason}}}}

        {:placed, reason} ->
          {:halt, {:error, {:undo, [copy | done] ++ rest.(), {:copy_failed, file.name, reason}}}}

        {:copy, {:error, reason}} ->
          {:halt, {:error, {:undo, [copy | done] ++ rest.(), {:copy_failed, file.name, reason}}}}

        {:freeze, {:error, reason}} ->
          {:halt,
           {:error, {:undo, [copy | done] ++ rest.(), {:freeze_failed, file.name, reason}}}}
      end
    end)
    |> case do
      {:ok, done} -> {:ok, Enum.reverse(done)}
      error -> error
    end
  end

  # Removes what an import made: the part files it staged and the copies
  # it placed, thawed first.
  defp discard(files, freeze) do
    for file <- files do
      _ = Storage.remove(file.part, file.identity)

      if path = file[:path] do
        discard_copy(path, file.identity, freeze)
      end
    end

    :ok
  end

  defp discard_copy(path, id, freeze) do
    with :ok <- Storage.check(path, id) do
      if freeze == Freeze.Chflags, do: Freeze.Chflags.thaw(path, id), else: freeze.thaw(path)
      Storage.remove(path, id)
    end
  end

  # Only the change can undo the copies: a returned error or a raise inside
  # it (a constraint, a lost connection) rolls it back. Nothing that can raise
  # runs after the commit, so committed archive_files rows keep their copies.
  defp record(project, copies, opts) do
    case transact_record(project, copies, opts) do
      {:ok, {_change, archive}} -> {:ok, archive}
      {:error, {:name_taken, _} = error} -> {:error, {:undo, copies, error}}
      {:error, :run_exists} -> {:error, {:undo, copies, :run_exists}}
      {:error, reason} -> {:error, {:undo, copies, {:copy_failed, "the archive record", reason}}}
    end
  end

  defp transact_record(project, copies, opts) do
    actor = Keyword.get(opts, :actor, :owner)

    Ledger.transact(actor, "Imported #{length(copies)} archive files", fn change ->
      # Digest filenames do not arbitrate a race between different contents
      # with the same logical name. Serialize the final check with the insert.
      Repo.advisory_lock!("archive_names:" <> project.id)

      archive =
        cond do
          taken = taken_name(copies, project.id) -> {:error, {:name_taken, taken}}
          Keyword.get(opts, :append, false) -> append_to(project, copies)
          true -> {:ok, insert_archive(project, copies)}
        end

      with {:ok, archive} <- archive do
        for copy <- copies do
          Repo.insert!(%ArchiveFile{
            archive_id: archive.id,
            project_id: project.id,
            name: copy.name,
            path: copy.path,
            sha256: copy.sha256,
            size: copy.size,
            record_count: copy.record_count
          })
        end

        Handover.settle!(change, project, :archive, "Imported #{length(copies)} files.")

        {:ok,
         Repo.preload(archive, [files: from(f in ArchiveFile, order_by: f.name)], force: true)}
      end
    end)
  rescue
    error -> {:error, error.__struct__}
  end

  defp insert_archive(project, copies) do
    Repo.insert!(%Import{
      project_id: project.id,
      handover_from: project.handover_from,
      record_count: copies |> Enum.map(& &1.record_count) |> Enum.sum(),
      first_at: copies |> Enum.map(& &1.first_at) |> Enum.reduce(nil, &earliest(&2, &1)),
      last_at: copies |> Enum.map(& &1.last_at) |> Enum.reduce(nil, &latest(&2, &1))
    })
  end

  # The backfill's start takes the same lock, so a pass never starts over
  # an archive still growing, and no file joins an archive while a pass
  # reads it. A file that joins after a pass is done waits for the next
  # one (`Ontic.Backfill.continue/2`).
  defp append_to(project, copies) do
    Repo.advisory_lock!("backfill_start:" <> project.id)

    if Ontic.Backfill.active_run?(project) do
      {:error, :run_exists}
    else
      case for_project(project) do
        nil ->
          {:ok, insert_archive(project, copies)}

        archive ->
          {:ok,
           archive
           |> Ecto.Changeset.change(
             record_count: archive.record_count + Enum.sum(Enum.map(copies, & &1.record_count)),
             first_at:
               copies
               |> Enum.map(& &1.first_at)
               |> Enum.reduce(archive.first_at, &earliest(&2, &1)),
             last_at:
               copies |> Enum.map(& &1.last_at) |> Enum.reduce(archive.last_at, &latest(&2, &1))
           )
           |> Repo.update!()}
      end
    end
  end

  ## Session file names

  @harnesses [:claude, :codex, :antigravity, :grok]
  @harness_names Map.new(@harnesses, &{Atom.to_string(&1), &1})

  @host ~r/\A[a-z0-9][a-z0-9-]*\z/
  @profile ~r/\A[A-Za-z0-9][A-Za-z0-9.-]*\z/
  @session_id ~r/\A[A-Za-z0-9][A-Za-z0-9-]*\z/

  @doc "The harnesses a repo backfill collects sessions from."
  @spec harnesses() :: [atom()]
  def harnesses, do: @harnesses

  @doc """
  The harness a name such as `"codex"` names, from a fixed list and never
  a new atom, or nil.
  """
  @spec harness(term()) :: atom() | nil
  def harness(name) when is_binary(name), do: Map.get(@harness_names, name)
  def harness(name) when name in @harnesses, do: name
  def harness(_name), do: nil

  @doc """
  The archive name of a collected Claude session:
  `<first_at as 20261020T090100Z>__<host>__<profile>__<session_id>.jsonl`,
  so the archive's name order is the sessions' time order. A session with
  no timestamp sorts first.
  """
  @spec session_name(DateTime.t() | nil, String.t(), String.t(), String.t()) :: String.t()
  def session_name(first_at, host, profile, session_id),
    do: Enum.join([stamp(first_at), host, profile, session_id], "__") <> ".jsonl"

  defp stamp(nil), do: "00000000T000000Z"
  defp stamp(first_at), do: Calendar.strftime(first_at, "%Y%m%dT%H%M%SZ")

  @doc """
  The archive name of a collected session of `harness`: a Claude session
  keeps `session_name/4`'s four parts, and any other harness names itself
  after the host,
  `<first_at>__<host>__<harness>__<profile>__<session_id>.jsonl`.
  """
  @spec session_name(DateTime.t() | nil, String.t(), atom(), String.t(), String.t()) ::
          String.t()
  def session_name(first_at, host, :claude, profile, session_id),
    do: session_name(first_at, host, profile, session_id)

  def session_name(first_at, host, harness, profile, session_id) when harness in @harnesses,
    do: Enum.join([stamp(first_at), host, harness, profile, session_id], "__") <> ".jsonl"

  @doc """
  The archive name of the part of a collected session that starts at byte
  `offset`: `session_name/5`'s name at offset 0, else six parts that
  always name the harness, Claude included,
  `<first_at>__<host>__<harness>__<profile>__<session_id>__from<offset>.jsonl`.
  """
  @spec session_name(
          DateTime.t() | nil,
          String.t(),
          atom(),
          String.t(),
          String.t(),
          non_neg_integer()
        ) :: String.t()
  def session_name(first_at, host, harness, profile, session_id, 0),
    do: session_name(first_at, host, harness, profile, session_id)

  def session_name(first_at, host, harness, profile, session_id, offset)
      when harness in @harnesses and is_integer(offset) and offset > 0,
      do:
        Enum.join([stamp(first_at), host, harness, profile, session_id, "from#{offset}"], "__") <>
          ".jsonl"

  @doc """
  The `{host, harness, profile, session_id, offset}` an archive file name
  names: `:claude` at offset 0 for a four-part name, the named harness at
  offset 0 for a five-part one, and the named harness at `<n>` for a
  six-part tail name ending `__from<n>`. Nil for any other name.
  """
  @spec parse_session_span(String.t()) ::
          {String.t(), atom(), String.t(), String.t(), non_neg_integer()} | nil
  def parse_session_span(name) do
    with true <- Path.basename(name) == name,
         parts = name |> Path.rootname(".jsonl") |> String.split("__"),
         {host, harness, profile, id, offset} <- span_parts(parts),
         true <- valid_session?(%{host: host, profile: profile, session_id: id}) do
      {host, harness, profile, id, offset}
    else
      _ -> nil
    end
  end

  defp span_parts([_stamp, host, profile, id]), do: {host, :claude, profile, id, 0}

  defp span_parts([_stamp, host, harness, profile, id]) do
    case harness(harness) do
      h when h in [:codex, :antigravity, :grok] -> {host, h, profile, id, 0}
      _ -> nil
    end
  end

  defp span_parts([_stamp, host, harness, profile, id, "from" <> digits]) do
    with h when h != nil <- harness(harness),
         {offset, ""} when offset > 0 <- Integer.parse(digits) do
      {host, h, profile, id, offset}
    else
      _ -> nil
    end
  end

  defp span_parts(_parts), do: nil

  @doc """
  The `{host, harness, profile, session_id}` an archive file name names,
  a base file's or a tail part's alike (`parse_session_span/1`), or nil.
  """
  @spec parse_session_key(String.t()) :: {String.t(), atom(), String.t(), String.t()} | nil
  def parse_session_key(name) do
    case parse_session_span(name) do
      {host, harness, profile, id, _offset} -> {host, harness, profile, id}
      nil -> nil
    end
  end

  @doc """
  The harness whose format an archive file holds, from its name
  (`parse_session_span/1`), else `:claude`, as for a file the owner imported
  on the Handover tab.
  """
  @spec file_harness(String.t()) :: atom()
  def file_harness(name) do
    case parse_session_span(name) do
      {_host, harness, _profile, _id, _offset} -> harness
      nil -> :claude
    end
  end

  @doc """
  The `{host, profile, session_id}` an archive file name names, or nil
  for a name `session_name/4` did not make.
  """
  @spec parse_session_name(String.t()) :: {String.t(), String.t(), String.t()} | nil
  def parse_session_name(name) do
    with true <- Path.basename(name) == name,
         [_stamp, host, profile, id] <- name |> Path.rootname(".jsonl") |> String.split("__"),
         true <- valid_session?(%{host: host, profile: profile, session_id: id}) do
      {host, profile, id}
    else
      _ -> nil
    end
  end

  @doc """
  Whether a session's host, profile and id are plain names a file name can
  carry, its harness, when it names one, is one a backfill collects, and
  its offset, when it names one, is a byte offset.
  """
  @spec valid_session?(term()) :: boolean()
  def valid_session?(%{host: host, profile: profile, session_id: id} = session)
      when is_binary(host) and is_binary(profile) and is_binary(id) do
    Map.get(session, :harness, :claude) in @harnesses and
      offset?(Map.get(session, :offset)) and
      Regex.match?(@host, host) and not String.contains?(host, "--") and
      Regex.match?(@profile, profile) and Regex.match?(@session_id, id)
  end

  def valid_session?(_session), do: false

  defp offset?(nil), do: true
  defp offset?(offset), do: is_integer(offset) and offset >= 0

  @doc """
  The sha256 digest of the file at `path`, read in 64 KiB pieces, or the
  file error.
  """
  @spec sha256(Path.t()) :: {:ok, String.t()} | {:error, term()}
  def sha256(path) do
    with {:ok, file} <- :file.open(path, [:read, :raw, :binary]) do
      try do
        hash_file(file)
      after
        :file.close(file)
      end
    end
  end

  @doc false
  def hash_file(file), do: hash_file(file, :crypto.hash_init(:sha256))

  defp hash_file(file, hash) do
    case :file.read(file, @read_bytes) do
      {:ok, bytes} -> hash_file(file, :crypto.hash_update(hash, bytes))
      :eof -> {:ok, hash |> :crypto.hash_final() |> Base.encode16(case: :lower)}
      error -> error
    end
  end

  @doc """
  The projects that already hold each of `shas` in an archive, as
  `%{sha256 => %{id:, name:}}`.
  """
  @spec owners([String.t()]) :: %{String.t() => %{id: String.t(), name: String.t()}}
  def owners([]), do: %{}

  def owners(shas) do
    Repo.all(
      from f in ArchiveFile,
        join: p in Project,
        on: p.id == f.project_id,
        where: f.sha256 in ^shas,
        select: {f.sha256, %{id: p.id, name: p.name}}
    )
    |> Map.new()
  end

  ## Orphans

  @doc """
  Removes every file in an archive dir that no `archive_files` row names,
  thawed first: a copy or part file an import left when the node stopped
  between the copy and its record, which would otherwise refuse the next
  import of that name. With `:slug` it sweeps only that project's dir.
  With `:before` (a `DateTime`) it takes only files last written before
  it, so a copy an import is writing now stays. Returns the paths it
  removed.
  """
  @spec sweep_orphans(keyword()) :: [Path.t()]
  def sweep_orphans(opts \\ []) do
    freeze = Keyword.get_lazy(opts, :freeze, &Freeze.impl/0)
    root = Paths.roots().archive
    before = if at = opts[:before], do: DateTime.to_unix(at), else: :infinity

    dirs =
      case Keyword.get(opts, :slug) do
        nil -> root |> ls() |> Enum.map(&Path.join(root, &1))
        slug -> [Paths.archive_dir(slug)]
      end

    Enum.flat_map(dirs, fn dir ->
      with_archive_lock(dir, fn ->
        case Storage.directory(dir) do
          :ok -> sweep_directory(dir, before, freeze)
          _ -> []
        end
      end)
    end)
  end

  defp sweep_directory(dir, before, freeze) do
    names = ls(dir)
    recovered = Storage.recover_claims(dir, names, before)

    files =
      for name <- names,
          path = Path.join(dir, name),
          {:ok, %{mtime: mtime} = stat} <- [Storage.stat(path)],
          before == :infinity or mtime < before,
          do: {path, Storage.identity(stat)}

    paths = Enum.map(files, &elem(&1, 0))

    known =
      Repo.all(from f in ArchiveFile, where: f.path in ^paths, select: f.path) |> MapSet.new()

    removed =
      for {path, id} <- files,
          not MapSet.member?(known, path),
          discard_copy(path, id, freeze) == :ok,
          do: path

    recovered ++ removed
  end

  defp ls(dir) do
    case File.ls(dir) do
      {:ok, names} -> names
      {:error, _} -> []
    end
  end

  @doc """
  How an import error reads on the Archive row. A date reads in the host's
  time zone (`Ontic.Ops.LocalZone`), as the page's dates do.
  """
  @spec message(error()) :: String.t()
  def message({:already_imported, _name, %DateTime{} = at}),
    do: "You imported a file with the same content on #{local_day(at)}. Nothing changed."

  def message({:already_imported, name, nil}),
    do: "#{name} has the same bytes as another file you picked. Nothing changed."

  def message({:not_local, path}),
    do: "#{path} is not a file on this Mac. Import takes files from Downloads."

  def message({:not_jsonl, path}), do: "#{Path.basename(path)} is not a .jsonl file."

  def message({:name_taken, name}),
    do: "The archive already holds a file named #{name}. Rename the new one and import it again."

  def message({:same_name, name}),
    do: "You picked two files named #{name}. Rename one and import them again."

  def message({:read_failed, name, reason}),
    do: "Could not read #{name}: #{Disk.format_error(reason)}. Nothing was imported."

  def message({:copy_failed, name, reason}),
    do: "Could not copy #{name}: #{words(reason)}. Nothing was imported."

  def message({:freeze_failed, name, reason}),
    do:
      "Could not make #{name} read-only: #{words(reason)}. Nothing was imported. " <>
        "Check the file's permissions and import it again."

  def message(:immutability_unavailable), do: "This storage cannot make archive copies immutable."

  def message(:no_files), do: "Pick at least one .jsonl file."

  def message({:too_large, name}),
    do: "#{name} is over 512 MB, so it was not imported. Nothing changed."

  def message(:batch_too_large),
    do: "Those files add up to more than 2 GB. Import fewer at a time."

  def message({:bad_name, _name}),
    do: "A session's host, profile or id is not a plain name, so nothing was imported."

  def message(:run_exists),
    do: "A backfill pass is running. Import more sessions once it finishes."

  # A file error in words; any other term reads plainly, never as an Elixir term.
  defp words(reason) when is_atom(reason), do: Disk.format_error(reason)
  defp words({:stalled, _ms} = reason), do: Disk.format_error(reason)
  defp words(_reason), do: "an unexpected error"

  defp local_day(at) do
    local =
      case DateTime.shift_zone(at, LocalZone.name(), LocalZone) do
        {:ok, local} -> local
        {:error, _reason} -> at
      end

    Calendar.strftime(local, "%b %-d")
  end
end
