defmodule OnticWeb.ThreadLive.PlaceAct do
  @moduledoc """
  The acts behind the place menu (ontic.web.threads.req.place_button), on the machine
  that runs the thread. `OnticWeb.PlaceMenu` asks for them through
  `OnticWeb.ThreadLive.Act`, here or over the link.

    * `place` answers where the thread runs, the projects and what of the conversation
      a move takes along.
    * `place_folders` answers the folders of a project.
    * `place_left` answers what the person reads before the move: how many files stay
      behind, and at most one line of caution.
    * `place_go` moves the thread (`Ontic.Threads.Place.go/3`).
    * `place_leave` marks it as moving to another machine, and `place_stay` takes that back
      (`Ontic.Threads.Away`). `place_repo` answers where the project's repository is cloned from.
      `place_run`, `place_waits`, `place_pack`, `place_gone` and `place_failed` are the steps of
      that move, which `Ontic.Jobs.ThreadAway` asks for.

  A linked machine sees and picks only projects of the domains it may see.
  """
  import OnticWeb.Components.Marks, only: [domain_word: 1, harness_text: 1]

  alias Ontic.{Domains, Paths, Projects}
  alias Ontic.Jobs.ThreadAway
  alias Ontic.Projects.Clones
  alias Ontic.Threads.{Away, Place, Thread}
  alias OnticWeb.Live.Shell

  @key "folder:"
  @elsewhere "That project does not take this thread from here."

  @spec run(Thread.t(), String.t(), map(), (atom() -> boolean())) ::
          {:ok, map() | Thread.t()} | {:error, String.t()} | :unknown
  def run(%Thread{} = record, "place", _params, offered?) do
    path = Place.path(record)

    projects =
      for p <- Projects.list(as: :owner),
          p.id == record.project_id or offered?.(p.domain),
          do: %{"id" => p.id, "name" => p.name, "domain" => p.domain && to_string(p.domain)}

    {:ok,
     %{
       "projects" => projects,
       "project" => record.project_id,
       "domain" => to_string(Ontic.Threads.domain(record)),
       "path" => path,
       "name" => Place.name(path),
       "own" => path != nil and Place.own?(path),
       "comes" => comes(record),
       "away" => away(record)
     }}
  end

  # What a move to another machine leaves behind. The project there comes with its name and mark.
  def run(record, "place_left", %{"machine" => machine} = params, _offered?)
      when is_binary(machine) do
    path = Place.path(record)

    notes = [
      left_words(Place.left_behind(path), path),
      unpushed_words(Place.unpushed(path)),
      watches(Away.watches(record)),
      away_caution(record, params["name"], domain(params["domain"]))
    ]

    {:ok, %{"notes" => Enum.filter(notes, &is_binary/1)}}
  end

  def run(record, "place_leave", %{"move" => move, "machine" => machine} = params, _offered?)
      when is_binary(move) and is_binary(machine),
      do:
        Away.leave(record, %{
          move: move,
          instance: machine,
          project: params["name"],
          adds: if(params["adds"] in ~w(repo project), do: params["adds"])
        })

  # Where another machine can clone the repository of its project from, and how big that is.
  def run(record, "place_repo", _params, _offered?) do
    project = record.project_id && Projects.get(record.project_id, as: :owner)

    case Clones.source(project) do
      nil -> {:ok, %{}}
      source -> {:ok, %{"url" => source.url, "bytes" => source.bytes}}
    end
  end

  def run(record, "place_stay", _params, _offered?), do: Away.stay(record)

  def run(record, "place_" <> step, params, _offered?)
      when step in ~w(run waits pack gone failed),
      do: ThreadAway.step(record, step, params)

  def run(record, name, params, offered?) when name in ~w(place_folders place_left place_go) do
    with {:ok, project} <- project(record, params["project"], offered?),
         {:ok, params} <- unkeyed(params, record, project),
         do: act(record, name, project, params)
  end

  def run(_record, _name, _params, _offered?), do: :unknown

  defp unkeyed(%{"path" => @key <> _ = key} = params, record, project) do
    paths = [Place.path(record) | Enum.map(Place.folders(project), & &1.path)]

    case Enum.find(paths, &(key(&1) == key)) do
      nil -> {:error, "That folder is not there any more. Open the menu again."}
      path -> {:ok, %{params | "path" => path}}
    end
  end

  defp unkeyed(params, _record, _project), do: {:ok, params}

  defp project(_record, none, _offered?) when none in [nil, ""], do: {:ok, nil}

  defp project(record, id, offered?) do
    case Enum.find(Projects.list(as: :owner), &(&1.id == id)) do
      %{} = project ->
        if project.id == record.project_id or offered?.(project.domain),
          do: {:ok, project},
          else: {:error, @elsewhere}

      nil ->
        {:error, @elsewhere}
    end
  end

  @doc """
  An answer of `run/4` to a link that serves one domain: it tells no full path. A folder goes by a
  key, which that machine sends back for its path. Words about a path they typed name it as typed.
  """
  @spec unplaced(term(), map()) :: term()
  def unplaced({:ok, %{"path" => path} = place}, _params),
    do: {:ok, %{place | "path" => key(path)}}

  def unplaced({:ok, %{"folders" => folders} = answer}, _params) do
    folders = for folder <- folders, do: %{folder | "path" => key(folder["path"])}
    {:ok, %{answer | "folders" => folders}}
  end

  def unplaced({:error, _words} = error, %{"path" => "/" <> _}), do: error
  def unplaced({:error, "" <> words}, _params), do: {:error, Paths.names_only(words)}
  def unplaced(answer, _params), do: answer

  defp key(nil), do: nil
  defp key(path), do: @key <> (:sha256 |> :crypto.hash(path) |> Base.url_encode64(padding: false))

  defp act(_record, "place_folders", project, _params) do
    folders =
      for f <- Place.folders(project),
          do: %{"path" => f.path, "name" => f.name, "branch" => f.branch}

    {:ok, %{"repo" => project != nil and Place.repo(project) != nil, "folders" => folders}}
  end

  defp act(record, "place_left", project, params) do
    path = Place.path(record)

    left =
      if folder(params) in [:keep, {:path, path}], do: 0, else: Place.left_behind(path)

    {:ok, %{"notes" => List.wrap(left_words(left, path)) ++ List.wrap(caution(record, project))}}
  end

  defp act(record, "place_go", project, params) do
    with {:ok, moved} <- Place.go(record, project, folder(params)) do
      Shell.moved(moved)
      {:ok, moved}
    end
  end

  defp folder(%{"folder" => "new"}), do: :new
  defp folder(%{"folder" => "own"}), do: :own
  defp folder(%{"path" => path}) when is_binary(path), do: {:path, path}
  defp folder(_keep), do: :keep

  @doc "What of the conversation a move takes along, in words."
  @spec comes(Thread.t()) :: String.t()
  def comes(record) do
    case Place.comes(record) do
      :all -> "The whole conversation comes along."
      :summary -> "#{harness_text(record.harness)} takes a summary of the conversation along."
      :none -> "No conversation comes along."
    end
  end

  @doc "What of the conversation a move to another machine takes along, in words."
  @spec away(Thread.t()) :: String.t()
  def away(record) do
    case Away.comes(record) do
      :all ->
        "The whole conversation comes along."

      :same_login ->
        "The whole conversation comes along, or a summary if that machine uses another login."

      :summary ->
        "#{harness_text(record.harness)} takes a summary of the conversation along."

      :none ->
        "No conversation comes along."
    end
  end

  @doc """
  What a move to another machine changes for the thread's timers and for a project it leads,
  `name` being its project there.
  """
  @spec changes(Thread.t(), String.t() | nil) :: [String.t()]
  def changes(record, name),
    do:
      Enum.filter([watches(Away.watches(record)), away_caution(record, name, nil)], &is_binary/1)

  defp watches(0), do: nil
  defp watches(1), do: "Its timer stays here with the old thread."
  defp watches(n), do: "Its #{n} timers stay here with the old thread."

  defp away_caution(record, name, domain) do
    login = Domains.domain_of({record.harness, record.profile})

    cond do
      Place.leads?(record) and is_binary(name) ->
        "This thread is the PM of #{led(record)}. After the move it is the PM of #{name} there, unless that has one."

      Place.leads?(record) ->
        "This thread is the PM of #{led(record)}. With no project there it is the PM of none."

      is_binary(name) and domain not in [nil, Ontic.Threads.domain(record), login] and
          login != nil ->
        "#{name} is #{domain_word(domain)}, but this login is #{domain_word(login)}."

      true ->
        nil
    end
  end

  defp domain("work"), do: :work
  defp domain("personal"), do: :personal
  defp domain(_none), do: nil

  defp left_words(0, _path), do: nil

  defp left_words(:unknown, path),
    do: "Ontic could not count the uncommitted files in #{Place.words(path)}. They stay there."

  defp left_words(n, path) do
    {files, stay} = if n == 1, do: {"1 file", "stays"}, else: {"#{n} files", "stay"}

    if Place.own?(path),
      do: "#{files} #{stay} behind in the thread's own folder.",
      else: "#{files} with uncommitted changes #{stay} behind in #{Path.basename(path)}."
  end

  # A thread's work reaches the other machine only over origin.
  defp unpushed_words(nil), do: nil

  defp unpushed_words({branch, n}) do
    {commits, stay} = if n == 1, do: {"1 commit", "is"}, else: {"#{n} commits", "are"}
    on = if branch, do: " on #{branch}", else: ""

    "#{commits}#{on} #{stay} not pushed. That machine does not get #{if n == 1, do: "it", else: "them"}."
  end

  # At most one line. A lead's says more than a mark.
  defp caution(record, target) do
    case Place.lead_there(record, target) do
      :leads ->
        "This thread is the PM of #{led(record)}. After the move it is the PM of #{target.name}."

      :has_lead ->
        "#{target.name} has its own PM, so this thread is no longer the PM of #{led(record)}."

      nil ->
        login = {record.harness, record.profile}

        if target && target.id != record.project_id && not Domains.fits?(target, login),
          do:
            "#{target.name} is #{domain_word(target.domain)}, but this login is #{domain_word(Domains.domain_of(login))}."
    end
  end

  defp led(record), do: Projects.get(record.project_id, as: :owner).name
end
