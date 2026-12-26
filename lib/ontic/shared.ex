defmodule Ontic.Shared do
  @moduledoc "Project documents and the writer records for their current contents."

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Attention, Files, Ledger, Paths, Repo, Stamp}
  alias Ontic.Agents.Agent
  alias Ontic.Ops.Disk
  alias Ontic.Projects.Project
  alias Ontic.Sessions.Session
  alias Ontic.Shared.Doc
  alias Ontic.Tools.{Context, Render}

  @bad_name "Name a file inside the shared folder, such as plans/rollout.md."
  @changed "Changed outside shared_write"

  @doc "Write the file and record who wrote it, keeping the previous writer in the ledger."
  @spec write(Project.t(), String.t(), binary(), Context.t()) ::
          {:ok, map()} | {:error, String.t()}
  def write(project, name, text, ctx) do
    with {:ok, name} <- relative_name(name) do
      root = Paths.shared_dir(Project.folder(project))
      path = Path.join(root, name)

      # One write at a time in the project, so the last file written and the
      # last record are the same writer's.
      :global.trans(
        {{__MODULE__, project.id}, self()},
        fn ->
          with {:ok, real, key} <- target(root, path) do
            Ledger.transact(
              ctx.actor,
              "Wrote shared/#{name}",
              fn _change -> {:ok, record(project, key, text, ctx)} end,
              before: fn -> put_file(root, path, real, text) end
            )
          end
        end,
        [node()],
        :infinity
      )
      |> case do
        {:ok, {_change, {doc, previous}}} ->
          result = %{path: path, name: name, sha: short(doc.sha256), bytes: doc.bytes}
          {:ok, replacement(result, previous, ctx)}

        {:error, :outside} ->
          {:error, @bad_name}

        {:error, reason} when is_atom(reason) or elem(reason, 0) == :stalled ->
          {:error, "Could not write shared/#{name}: #{Disk.format_error(reason)}."}

        {:error, reason} ->
          {:error, Render.error(reason)}
      end
    end
  end

  # A stop between the file and its record leaves the old record or none, whose
  # SHA no longer matches, so the file reads as changed outside shared_write.
  defp put_file(root, path, real, text) do
    # The screen took time, so look again at where the path leads.
    with {:ok, ^real, _key} <- target(root, path),
         :ok <- regular_or_missing(real),
         :ok <- File.mkdir_p(Path.dirname(real)) do
      File.write(real, text)
    else
      {:ok, _moved, _key} -> {:error, :outside}
      error -> error
    end
  end

  defp record(project, key, text, ctx) do
    previous = Doc.get(project.id, key)

    doc =
      (previous || %Doc{project_id: project.id, name: key})
      |> Ecto.Changeset.change(%{
        sha256: digest(text),
        bytes: byte_size(text),
        agent_id: ctx.agent.id,
        session_id: ctx.session.id,
        turn_seq: ctx.turn,
        written_at: DateTime.utc_now()
      })
      |> Repo.insert_or_update!()

    {doc, previous}
  end

  @doc "List the regular files in the folder, with a writer only for matching contents."
  @spec list(Project.t()) :: {:ok, map()} | {:error, String.t()}
  def list(project) do
    root = Paths.shared_dir(Project.folder(project))

    with {:ok, real} <- Files.realpath(root),
         {:ok, entries} <- Disk.ls(real) do
      docs = Repo.all(writer_query(project.id)) |> Map.new(&{&1.name, &1})

      writers = Attention.worker_who(Enum.map(docs, fn {_name, doc} -> doc.session_id end))
      now = DateTime.utc_now()

      entries
      |> walk(real)
      |> Enum.flat_map(&describe(&1, real, root, docs, writers, now))
      |> Enum.sort_by(& &1.name)
      |> listing()
    else
      {:error, :enoent} ->
        listing([])

      {:error, reason} ->
        {:error, "Could not list the shared folder: #{Disk.format_error(reason)}."}
    end
  end

  @doc "The name of a shown file whose real path is in a project shared folder."
  @spec display_name(Path.t()) :: String.t() | nil
  def display_name(path) do
    case locate(path) do
      {_slug, name} -> "shared/" <> name
      nil -> nil
    end
  end

  @doc "The writer of the current contents at a real path, if it is a shared file."
  @spec writer(Path.t()) :: {:written, String.t(), DateTime.t()} | :changed | nil
  def writer(path) do
    case writer_actor(path) do
      {:written, agent, at} -> {:written, agent.name, at}
      other -> other
    end
  end

  @doc "The current writer with the fields needed to render its identity mark."
  @spec writer_actor(Path.t()) :: {:written, map(), DateTime.t()} | :changed | nil
  def writer_actor(path) do
    case locate(path) do
      {slug, name} ->
        with %Project{} = project <- Ontic.Projects.get_by_slug(slug, as: :owner),
             %{sha256: sha, session_id: session_id, agent: agent, written_at: at} <-
               Repo.one(from d in writer_query(project.id), where: d.name == ^name),
             {:ok, text} <- Disk.read(path),
             true <- digest(text) == sha do
          {:written, Map.get(Attention.worker_who([session_id]), session_id, agent), at}
        else
          _ -> :changed
        end

      nil ->
        nil
    end
  end

  @doc "Current writers for a batch of paths that have readable excerpts."
  def writer_actors(paths) do
    locations =
      for path <- Enum.uniq(paths), location = locate(path), into: %{}, do: {path, location}

    if map_size(locations) == 0 do
      %{}
    else
      slugs = for {slug, _name} <- Map.values(locations), uniq: true, do: slug
      names = for {_slug, name} <- Map.values(locations), uniq: true, do: name

      records =
        Repo.all(
          from d in Doc,
            join: p in Project,
            on: p.id == d.project_id,
            join: a in Agent,
            on: a.id == d.agent_id,
            where: p.slug in ^slugs and d.name in ^names,
            select:
              {{p.slug, d.name},
               {d.sha256, d.session_id, map(a, [:name, :kind, :slug, :icon_shape, :icon_hue]),
                d.written_at}}
        )
        |> Map.new()

      current =
        for {path, location} <- locations,
            {sha, session_id, agent, at} <- List.wrap(records[location]),
            {:ok, text} <- [Disk.read(path)],
            digest(text) == sha,
            into: %{},
            do: {path, {session_id, agent, at}}

      session_ids = for {_path, {id, _, _}} <- current, id != nil, uniq: true, do: id
      writers = if session_ids == [], do: %{}, else: Attention.worker_who(session_ids)

      Map.new(locations, fn {path, _} ->
        case current[path] do
          {id, agent, at} -> {path, {:written, Map.get(writers, id, agent), at}}
          nil -> {path, :changed}
        end
      end)
    end
  end

  defp locate(path) do
    with {:ok, projects} <- Files.realpath(Paths.roots().projects),
         [slug, "shared", first | rest] <- Path.split(Path.relative_to(path, projects)),
         true <- String.starts_with?(path, projects <> "/") do
      {slug, Path.join([first | rest])}
    else
      _ -> nil
    end
  end

  defp relative_name(name) when is_binary(name) and name != "" do
    parts = Path.split(name)

    if Path.type(name) == :relative and ".." not in parts and
         not String.contains?(name, <<0>>) do
      case Enum.reject(parts, &(&1 == ".")) do
        [] -> {:error, @bad_name}
        parts -> {:ok, Path.join(parts)}
      end
    else
      {:error, @bad_name}
    end
  end

  defp relative_name(_name), do: {:error, @bad_name}

  defp target(root, path) do
    with {:ok, real_root} <- resolve_new(root),
         {:ok, real} <- resolve_new(path),
         true <- String.starts_with?(real, real_root <> "/") do
      {:ok, real, Path.relative_to(real, real_root)}
    else
      false -> {:error, :outside}
      error -> error
    end
  end

  # A missing suffix is fine, but a dangling symlink is not a missing entry.
  defp resolve_new(path) do
    case Files.realpath(path) do
      {:error, :enoent} ->
        case Disk.read_link(path) do
          {:error, :enoent} ->
            with {:ok, parent} <- resolve_new(Path.dirname(path)),
                 do: {:ok, Path.join(parent, Path.basename(path))}

          _ ->
            {:error, :outside}
        end

      {:error, :eloop} ->
        {:error, :outside}

      result ->
        result
    end
  end

  defp regular_or_missing(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} -> :ok
      {:error, :enoent} -> :ok
      {:ok, %File.Stat{type: :directory}} -> {:error, :eisdir}
      {:ok, _} -> {:error, :outside}
      {:error, reason} -> {:error, reason}
    end
  end

  defp replacement(result, nil, _ctx), do: result

  defp replacement(result, previous, ctx) do
    if same_writer?(previous, ctx.session) do
      result
    else
      agent = Map.get(Attention.worker_who([previous.session_id]), previous.session_id)
      agent = agent || Agents.get(previous.agent_id)
      name = if agent, do: agent.name, else: "Unknown agent"

      Map.put(
        result,
        :replaced,
        "Replaced the version #{name} wrote #{Stamp.at(previous.written_at, ctx.now)}."
      )
    end
  end

  defp same_writer?(%Doc{session_id: id}, %Session{id: id}), do: true

  defp same_writer?(previous, current) do
    case {Repo.get(Session, previous.session_id), current} do
      {%Session{kind: :worker, ticket_ref: ref}, %Session{kind: :worker, ticket_ref: ref}}
      when is_binary(ref) ->
        true

      {%Session{kind: kind}, %Session{kind: current_kind}}
      when kind in [:worker, :helper] or current_kind in [:worker, :helper] ->
        false

      # The PM's canonical chat and each of its project threads are
      # separate writers, though they share the agent.
      {%Session{thread_id: thread_id}, %Session{thread_id: thread_id}} ->
        previous.agent_id == current.agent_id

      {nil, %Session{thread_id: nil}} ->
        previous.agent_id == current.agent_id

      _ ->
        false
    end
  end

  defp walk(entries, dir) do
    Enum.flat_map(entries, fn entry ->
      path = Path.join(dir, entry)

      case File.lstat(path, time: :posix) do
        {:ok, %File.Stat{type: :regular, mtime: at}} ->
          [{path, at}]

        {:ok, %File.Stat{type: :directory}} ->
          case Disk.ls(path) do
            {:ok, entries} -> walk(entries, path)
            {:error, _} -> []
          end

        _ ->
          []
      end
    end)
  end

  defp describe({path, at}, real_root, root, docs, writers, now) do
    with {:ok, text} <- Disk.read(path) do
      name = Path.relative_to(path, real_root)
      sha = digest(text)

      file = %{
        name: name,
        path: Path.join(root, name),
        sha: short(sha),
        bytes: byte_size(text),
        modified_at: at |> DateTime.from_unix!() |> Stamp.stamp(now)
      }

      case docs[name] do
        %{sha256: ^sha, session_id: session_id, agent: agent, written_at: written_at} ->
          writer = Map.get(writers, session_id, agent)
          [Map.merge(file, %{written_by: writer.name, written_at: Stamp.stamp(written_at, now)})]

        _ ->
          [Map.put(file, :note, @changed)]
      end
    else
      {:error, _} -> []
    end
  end

  defp writer_query(project_id) do
    from d in Doc,
      join: a in Agent,
      on: a.id == d.agent_id,
      where: d.project_id == ^project_id,
      select: %{
        name: d.name,
        sha256: d.sha256,
        session_id: d.session_id,
        agent: map(a, [:name, :kind, :slug, :icon_shape, :icon_hue]),
        written_at: d.written_at
      }
  end

  defp listing([]), do: {:ok, %{files: [], note: "Nothing shared yet."}}
  defp listing(files), do: {:ok, %{files: files}}

  defp digest(text), do: :sha256 |> :crypto.hash(text) |> Base.encode16(case: :lower)
  defp short(sha), do: binary_part(sha, 0, 12)
end
