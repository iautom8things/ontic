defmodule OnticWeb.LinkedCliSessions do
  @moduledoc """
  Import CLI session for a linked machine (ontic.web.shell.req.linked_import).

  `OnticWeb.Peer.CliSessionController` answers with `search/2`, `find/2` and `attach/2`, which read
  the transcripts on the disk there, and the functions below them ask from the other side. What
  comes back has the shape of `Ontic.ExternalSessions`, so the same sheet draws both. No path
  crosses: a folder is its last name, and `ref` is the transcript's path encrypted.
  """
  alias Ontic.{Domains, ExternalSessions, Instances, Paths, Projects, Repo}
  alias Ontic.ExternalSessions.Attach
  alias Ontic.Fleet.Remote
  alias Ontic.Sessions.Session
  alias OnticWeb.LinkedAsk
  alias OnticWeb.Peer.Scope

  import Ecto.Query, only: [from: 2]

  @path "/peer/v1/operator/cli_sessions"
  @what "CLI sessions"
  @harnesses ~w(claude codex antigravity grok)a
  @limit 30
  @salt "linked cli session"
  @day 86_400

  ## The machine that answers

  @doc "The newest CLI sessions here that the link of `conn` may see, and the projects they can go to."
  @spec search(Plug.Conn.t(), map()) :: map()
  def search(conn, params) do
    only = Scope.one(conn)
    focus = Enum.find([:work, :personal], &(to_string(&1) == params["focus"]))

    entries =
      if only && focus && only != focus do
        []
      else
        more = [limit: @limit, domain: only || focus]
        {:ok, entries} = ExternalSessions.discover(more ++ opts(conn))
        entries
      end

    %{"sessions" => Enum.map(entries, &json/1), "projects" => projects(only)}
  end

  @doc "The CLI session here that the owner named by its file or id."
  @spec find(Plug.Conn.t(), map()) :: map()
  def find(conn, %{"source" => source} = params) do
    harnesses = Enum.filter(@harnesses, &(to_string(&1) == params["harness"]))
    named = if harnesses == [], do: [], else: [harnesses: harnesses]

    case inspect_source(conn, source, named) do
      {:ok, entry} ->
        %{"sessions" => [json(entry)], "projects" => conn |> Scope.one() |> projects()}

      {:error, reason} ->
        %{"refused" => words(reason)}
    end
  end

  @doc "Opens the CLI session of `ref` as a thread here."
  @spec attach(Plug.Conn.t(), map()) :: map()
  def attach(conn, params) do
    mode = if params["mode"] == "handoff", do: :handoff, else: :native

    with {:ok, path} <- path(params["ref"]),
         {:ok, entry} <- inspect_source(conn, path, []),
         {:ok, project} <- project(Scope.one(conn), params["project"], mode),
         {:ok, thread} <- Attach.attach(entry, mode: mode, project_id: project) do
      OnticWeb.Live.Shell.moved(thread)
      %{"thread" => thread.id}
    else
      {:error, reason} -> %{"refused" => words(reason)}
    end
  end

  # A link with one domain hears the same of a session that it may not see and of none.
  defp inspect_source(conn, source, more) do
    only = Scope.one(conn)

    case ExternalSessions.inspect_source(source, more ++ opts(conn)) do
      {:ok, entry} -> if shown?(conn, entry), do: {:ok, entry}, else: {:error, :not_found}
      {:error, reason} when only == nil or reason == :empty_input -> {:error, reason}
      {:error, _hidden} -> {:error, :not_found}
    end
  end

  defp opts(conn) do
    if Scope.one(conn), do: [known: true, keep: &shown?(conn, &1)], else: []
  end

  # A link with one domain gets a session of a login that is known to be of that domain
  # (`Ontic.Domains.known?/1`), in a folder that no project of the other one has. What Ontic knows
  # of the session counts too.
  defp shown?(conn, entry) do
    case Scope.one(conn) do
      nil ->
        true

      only ->
        login = {entry.harness, entry.profile}

        entry.profile_home != nil and Domains.known?(login) and Domains.domain_of(login) == only and
          folder?(only, entry.cwd) and known?(conn, entry)
    end
  end

  defp folder?(only, "/" <> _ = cwd) do
    folders = cwd |> Path.expand() |> parents()

    Enum.all?(folders, &Scope.folder?(only, &1)) and
      not Enum.any?(Projects.list(as: :owner), fn project ->
        project.domain != only and is_binary(project.workdir) and
          Path.expand(project.workdir) in folders
      end)
  end

  defp folder?(_only, _none), do: true

  defp parents("/"), do: []
  defp parents(folder), do: [folder | folder |> Path.dirname() |> parents()]

  defp known?(conn, entry) do
    sessions =
      Repo.all(
        from s in Session,
          where:
            (s.harness == ^entry.harness and s.harness_session_id == ^entry.session_id) or
              s.external_path == ^entry.path
      )

    length(Scope.sessions(conn, sessions)) == length(sessions)
  end

  defp projects(only) do
    for project <- open_projects(only), do: %{"slug" => project.slug, "name" => project.name}
  end

  defp open_projects(only) do
    for project <- Projects.list(as: :owner),
        project.archived_at == nil,
        only in [nil, project.domain],
        do: project
  end

  # Without a project a handoff goes on with the login of this machine's own chat agent.
  defp project(only, slug, mode) when slug in [nil, ""] do
    if only && mode == :handoff && Ontic.Threads.standalone_domain() != only,
      do: {:error, :needs_project},
      else: {:ok, nil}
  end

  defp project(only, slug, _mode) do
    case Enum.find(open_projects(only), &(&1.slug == slug)) do
      nil -> {:error, :no_project}
      project -> {:ok, project.id}
    end
  end

  defp json(entry) do
    %{
      "ref" => Phoenix.Token.encrypt(OnticWeb.Endpoint, @salt, entry.path),
      "harness" => entry.harness,
      "profile" => entry.profile,
      "session_id" => entry.session_id,
      "folder" => entry.cwd && Path.basename(entry.cwd),
      "first_prompt" => entry.first_prompt && Paths.names_only(entry.first_prompt),
      "turn_count" => entry.turn_count,
      "modified_at" => entry.modified_at,
      "live" => entry.live?
    }
  end

  defp path(ref) when is_binary(ref) do
    case Phoenix.Token.decrypt(OnticWeb.Endpoint, @salt, ref, max_age: @day) do
      {:ok, path} -> {:ok, path}
      {:error, _old_or_unreadable} -> {:error, :old}
    end
  end

  defp path(_none), do: {:error, :old}

  defp words(:empty_input), do: "Paste a transcript file path or session ID first."

  defp words(:not_found),
    do: "No CLI session matched that path or ID on #{Instances.name()}."

  defp words(:forbidden_path), do: "That path is in a protected folder and cannot be imported."
  defp words(:unreadable), do: "Could not read that transcript file."

  defp words(:no_project),
    do: "That project is not on #{Instances.name()} any more. Pick another."

  defp words(:needs_project), do: "Pick a project for the handoff, or use Resume."
  defp words(:old), do: "This list is old. Search again."
  defp words({kind, "" <> why}) when kind in [:domain_rule, :refused], do: Paths.names_only(why)
  defp words(_reason), do: "Could not import that CLI session. Try another file or mode."

  ## The machine the owner looks from

  @doc "Every linked machine, with nil when its CLI sessions can come now, else why not."
  @spec machines() :: [{String.t(), String.t() | nil}]
  def machines, do: LinkedAsk.machines("cli_sessions", @what, @what)

  @typedoc "What `ask_search/2` and `ask_find/3` bring: entries as the sheet draws them, and projects."
  @type found :: %{entries: [map()], projects: [%{id: String.t(), name: String.t()}]}

  @typedoc "`:closed` when the machine refuses the link itself, so nothing of it may stay in sight."
  @type refusal :: {:closed | :error, String.t()}

  @doc "Has the machine `name` search its disk."
  @spec ask_search(String.t(), atom()) :: {:ok, found()} | refusal()
  def ask_search(name, focus) do
    params = if focus in [:work, :personal], do: [focus: focus], else: []
    name |> LinkedAsk.get(@path, params, wait: :long) |> found(name)
  end

  @doc "Has the machine `name` look for the session of a file path or an id there."
  @spec ask_find(String.t(), String.t(), String.t()) :: {:ok, found()} | refusal()
  def ask_find(name, source, harness) do
    name
    |> LinkedAsk.get(@path, [source: source, harness: harness], wait: :long)
    |> found(name)
  end

  @doc "Has the machine `name` open a session as a thread, and gives the thread's path here."
  @spec ask_attach(String.t(), map(), atom(), String.t()) :: {:ok, String.t()} | refusal()
  def ask_attach(name, %{ref: ref}, mode, project) do
    body = %{"ref" => ref, "mode" => mode, "project" => project}

    case LinkedAsk.post(name, @path, body, wait: :long) do
      {:ok, %{"thread" => "" <> _ = slug}} ->
        {:ok, Remote.thread_path(name, slug)}

      {:error, :late} ->
        {:error, "#{name} did not answer in time. Try again. It does not open a second thread."}

      other ->
        refused(other, name)
    end
  end

  defp found({:ok, %{"sessions" => sessions} = body}, _name) when is_list(sessions) do
    projects =
      for %{"slug" => "" <> _ = slug, "name" => "" <> _ = title} <- List.wrap(body["projects"]),
          do: %{id: slug, name: title}

    {:ok, %{entries: Enum.flat_map(sessions, &entry/1), projects: projects}}
  end

  defp found(other, name), do: refused(other, name)

  defp refused({:ok, %{"refused" => "" <> _ = why}}, _name), do: {:error, why}

  defp refused({:ok, _unknown}, _name),
    do: {:error, "It answered in a way Ontic could not read."}

  defp refused({:error, {:refused, why}}, _name), do: {:closed, why}
  defp refused({:error, why}, name), do: {:error, LinkedAsk.unread(name, why, @what)}

  # A harness of a newer Ontic has no words here.
  defp entry(%{"ref" => "" <> _ = ref} = json) do
    case Enum.find(@harnesses, &(to_string(&1) == json["harness"])) do
      nil ->
        []

      harness ->
        [
          %{
            ref: ref,
            harness: harness,
            profile: text(json["profile"]),
            session_id: text(json["session_id"]),
            cwd: text(json["folder"]),
            path: nil,
            first_prompt: text(json["first_prompt"]),
            turn_count: if(is_integer(json["turn_count"]), do: json["turn_count"]),
            modified_at: time(json["modified_at"]),
            live?: json["live"] == true
          }
        ]
    end
  end

  defp entry(_not_whole), do: []

  defp time("" <> _ = text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _unreadable -> nil
    end
  end

  defp time(_none), do: nil

  defp text("" <> _ = text) when text != "", do: text
  defp text(_none), do: nil
end
