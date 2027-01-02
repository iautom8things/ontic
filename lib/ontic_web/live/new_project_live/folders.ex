defmodule OnticWeb.NewProjectLive.Folders do
  @moduledoc """
  The folders that a new project can start in (ontic.web.project.req.new_project): the repos found on
  this machine, and one folder of this machine or a linked one.
  """
  alias Ontic.Fleet.{Protocol, Remote, Store}
  alias Ontic.{Instances, Projects, Repos}
  alias Ontic.Repos.Browser
  alias OnticWeb.LinkedFolders
  alias OnticWeb.NewProjectLive.Wizard

  @doc """
  The repos found here, those no project has first and the last active on top, and the folder that
  a new one goes in until the owner picks another: the one around the first repo, or home.
  """
  @spec detected() :: %{repos: [Browser.entry()], parent: map() | nil}
  def detected do
    repos = Repos.list()

    # The catalog has no branch and no .spec folder. The folder around a repo says both.
    around = repos |> Enum.map(&Path.dirname(&1.path)) |> Enum.uniq()
    found = for folder <- around, {:ok, list} <- [Browser.list(folder)], do: list
    read = for list <- found, entry <- list.entries, into: %{}, do: {entry.path, entry}

    entries =
      repos
      |> Enum.sort_by(&active/1, :desc)
      |> Enum.map(&(read[&1.path] || plain(&1)))
      |> Enum.sort_by(& &1.already_in_ontic?)

    %{repos: entries, parent: parent(entries, found)}
  end

  defp active(%{last_activity_at: %DateTime{} = at}), do: DateTime.to_unix(at)
  defp active(_unknown), do: 0

  defp parent(entries, found) do
    first = with [entry | _rest] <- entries, do: Path.dirname(entry.path), else: (_none -> nil)

    case Enum.find(found, &(&1.folder.path == first)) || Browser.list(nil) do
      %{} = list -> parent(list)
      {:ok, list} -> parent(list)
      {:error, _why} -> nil
    end
  end

  defp parent(list), do: %{machine: Instances.name(), entry: list.folder, names: names(list)}

  @doc "The names that are taken in a folder that was read."
  @spec names(Browser.listing()) :: [String.t()]
  def names(list), do: Enum.map(list.entries, & &1.name)

  # A repo whose folder the disk did not give in time.
  defp plain(repo) do
    %{
      name: repo.basename,
      path: repo.path,
      display_path: Ontic.Paths.condense(repo.path),
      git?: true,
      branch: nil,
      remote: nil,
      bw?: repo[:has_bw_board?] == true,
      spec?: false,
      domain: if(repo[:domain_source] != :default_personal, do: repo.domain),
      already_in_ontic?: tracked?(repo)
    }
  end

  defp tracked?(repo) do
    Enum.any?(
      Projects.list(as: :owner),
      &(&1.repo_key == repo.repo_key or &1.workdir == repo.path)
    )
  end

  @doc "Reads the folder `path` of `machine`, nil for where browsing starts."
  @spec list(String.t(), String.t() | nil, boolean()) ::
          {:ok, Browser.listing()} | {:error, String.t()}
  def list(machine, path, hidden? \\ false) do
    if machine == Instances.name(),
      do: Browser.list(path, show_hidden: hidden?),
      else: LinkedFolders.read(machine, path, show_hidden: hidden?)
  end

  @doc "Makes the folder `name` in `parent` on `machine`."
  @spec make(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, Browser.entry(), String.t() | nil} | {:error, String.t()}
  def make(machine, parent, name, opts \\ []) do
    if machine == Instances.name(),
      do: Browser.create_folder(parent, name, opts),
      else: LinkedFolders.create(machine, parent, name, opts)
  end

  @doc "The machines whose folders can be picked, this one first."
  @spec machines() :: [String.t()]
  def machines do
    there =
      for name <- Remote.thread_machines(:all),
          Protocol.knows?(Store.get(name), :folders),
          do: name

    [Instances.name() | there]
  end

  @doc """
  Why a project cannot start in `entry`, or with `:parent` why no new folder can go in it, in one
  sentence, or nil. `top?` says that it is a place where browsing starts.
  """
  @spec refusal(:source | :parent, String.t(), Browser.entry(), boolean()) :: String.t() | nil
  def refusal(use, machine, entry, top?) do
    cond do
      use == :parent and entry.git? ->
        "Pick a folder outside the repo #{entry.name}."

      machine != Instances.name() and (use == :parent or Wizard.key(entry) == nil) and
          not Protocol.knows?(Store.get(machine), :project_folder) ->
        "Update Ontic on #{machine} to start a project there."

      use == :source and top? ->
        "Pick a folder inside this one."

      use == :source and entry[:way_only?] == true ->
        "Pick a folder inside this one, or set this one on #{machine} itself."

      use == :source and (entry.already_in_ontic? or tracked_here?(machine, entry)) ->
        "#{entry.name} is already in Ontic."

      true ->
        nil
    end
  end

  # That machine does not know which repos have a project here.
  defp tracked_here?(machine, entry) do
    key = machine != Instances.name() && Wizard.key(entry)
    is_binary(key) and Enum.any?(Projects.list(as: :owner), &(&1.repo_key == key))
  end
end
