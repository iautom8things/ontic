defmodule Ontic.Projects.Clones do
  @moduledoc """
  Clones the repository of a project that comes to this machine and has no checkout here
  (ontic.agents.project_clone), and makes the project in it.

  The clone uses the git login of this machine. It lies in `.ontic-clones` under the folder of
  repos until it is whole, where the repo catalog does not look, and is then renamed to its place.
  What is not whole goes: when git fails, when the clone is stopped and when Ontic starts.

  This process keeps which clones run and why one failed. A restart forgets both, and the
  machine that asked then asks again.
  """
  use GenServer

  require Logger

  alias Ontic.{Domains, Instances, Repos, Worktrees}
  alias Ontic.Bw.Boards
  alias Ontic.Ops.{Disk, DiskWatch}
  alias Ontic.Ops.Capacity.Readings
  alias Ontic.Projects.{Project, Repository}
  alias Ontic.Repos.{Catalog, Domain, GitMeta}

  @unfinished ".ontic-clones"
  # What must be free after the clone.
  @left 5_000_000_000
  @timeout to_timeout(hour: 1)
  @quick to_timeout(second: 20)
  # The group of a stopped git is gone after 5 seconds at the latest.
  @again to_timeout(second: 10)
  @address ~r{\A(https://|ssh://git@|git@)[\w.-]+(:\d+)?[/:][\w./~-]+\z}

  @typedoc "Where a repository is cloned from, and about how much room it takes."
  @type source :: %{url: String.t(), bytes: non_neg_integer()}
  @typedoc "The project that `Ontic.Projects.Setup` read from a request."
  @type wanted :: map()

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  ## The machine that has the project

  @doc "Where another machine can clone the repository of `project` from, or nil."
  @spec source(Project.t() | nil) :: source() | nil
  def source(%Project{} = project) do
    with {:ok, key} <- Repository.of(project),
         path when is_binary(path) <- project.workdir || (Catalog.by_key(key) || %{})[:path],
         {:ok, url} <- git(path, ~w(config --get remote.origin.url)),
         url when is_binary(url) <- address(String.trim(url)),
         {:ok, counted} <- git(path, ~w(count-objects -v)),
         {:ok, files} <- git(path, ~w(ls-tree -r -l HEAD)) do
      %{url: url, bytes: packed(counted) + sizes(files)}
    else
      _none -> nil
    end
  end

  def source(nil), do: nil

  defp git(path, args),
    do: Worktrees.run("git " <> hd(args), "git", args, path, @quick, max_bytes: 32_000_000)

  # A login in the address stays here.
  @doc false
  def address(url) when is_binary(url) do
    url = String.replace(url, ~r{\Ahttps://[^/@]*@}, "https://")
    if url =~ @address and not String.contains?(url, ".."), do: url
  end

  def address(_none), do: nil

  defp packed(text) do
    for [_all, kb] <- Regex.scan(~r/^size(?:-pack)?: (\d+)$/m, text), reduce: 0 do
      sum -> sum + String.to_integer(kb) * 1024
    end
  end

  defp sizes(text) do
    for [_all, bytes] <- Regex.scan(~r/^\d+ blob \w+ +(\d+)\t/m, text), reduce: 0 do
      sum -> sum + String.to_integer(bytes)
    end
  end

  ## The machine it comes to

  @doc "Whether `wanted` can be cloned here, or a sentence that says why not."
  @spec offer(wanted()) :: :clone | {:cannot, String.t()}
  def offer(%{clone: %{bytes: bytes}} = wanted) do
    with {:ok, path} <- place(wanted),
         :ok <- login(wanted.domain),
         :ok <- room(Path.dirname(path), bytes, wanted.repo),
         do: :clone
  end

  # The first folder of repos in which the rules give this one the domain of the project.
  defp place(%{repo: repo, domain: domain}) do
    [owner | _] = String.split(repo, "/")
    boards = Boards.entries()

    found =
      Enum.find_value(roots(), fn root ->
        path = Path.join(root, Path.basename(repo))
        if match?({^domain, _why}, Domain.classify(path, owner, boards)), do: path
      end)

    cond do
      found == nil ->
        {:cannot, "#{Instances.name()} has no folder for the repos of #{domain} projects."}

      File.exists?(found) ->
        {:cannot,
         "#{Instances.name()} has a folder #{Path.basename(found)} already, and it is not this repo."}

      true ->
        {:ok, found}
    end
  end

  # The catalog reads no folder behind a symlink, so a clone there would not be found again.
  defp roots do
    for root <- Keyword.get(Repos.config(), :roots, []),
        root = Path.expand(root),
        File.dir?(root),
        Disk.realpath(root) == {:ok, root},
        do: root
  end

  defp login(domain) do
    case Domains.default_runtime(domain) do
      {:ok, _runtime} -> :ok
      _none -> {:cannot, "#{Instances.name()} has no agent login for #{domain} projects."}
    end
  end

  defp room(root, bytes, repo) do
    df = Keyword.get(config(), :df, &Readings.df/2)

    case [root] |> df.(@quick) |> DiskWatch.parse() do
      [%{free: free} | _] when free - bytes < @left ->
        {:cannot,
         "#{repo} needs #{size(bytes)} and #{Instances.name()} has #{size(free)} free. 5 GB must stay free."}

      _room_or_unknown ->
        :ok
    end
  end

  @doc "A size in words, in GB from a tenth of one on."
  @spec size(non_neg_integer()) :: String.t()
  def size(bytes) when bytes >= 100_000_000, do: "#{Float.round(bytes / 1_000_000_000, 1)} GB"
  def size(bytes), do: "#{max(round(bytes / 1_000_000), 1)} MB"

  @doc """
  Whether the clone `id` runs. Why one failed is told once, so that a next try starts anew.
  """
  @spec state(String.t()) :: :cloning | {:failed, String.t()} | nil
  def state(id), do: GenServer.call(__MODULE__, {:state, id})

  @doc "Starts the clone `id`. The project is there once it is done."
  @spec start(String.t(), wanted(), Ontic.Ledger.actor()) :: :cloning | {:cannot, String.t()}
  def start(id, wanted, actor) do
    with {:ok, path} <- place(wanted) do
      # Two names on one disk, and no name of another machine in a path.
      part = Path.join([Path.dirname(path), @unfinished, Ecto.UUID.generate()])
      job = %{wanted: wanted, actor: actor, path: path, part: part}
      job = Map.put(job, :callers, Ontic.Env.test_callers())
      GenServer.call(__MODULE__, {:start, id, job})
    end
  end

  @doc "Stops the clone `id` and deletes what it has. One that is whole by now stays."
  @spec stop(String.t()) :: :ok
  def stop(id), do: GenServer.call(__MODULE__, {:stop, id}, to_timeout(second: 15))

  @impl GenServer
  def init(nil), do: {:ok, %{running: %{}, failed: %{}}, {:continue, :left_over}}

  @impl GenServer
  def handle_continue(:left_over, state) do
    unless Ontic.Application.quiet?(),
      do: for(root <- roots(), do: File.rm_rf(Path.join(root, @unfinished)))

    {:noreply, state}
  end

  @impl GenServer
  def handle_call({:state, id}, _from, state) do
    case state do
      %{running: %{^id => _job}} -> {:reply, :cloning, state}
      %{failed: %{^id => why}} -> {:reply, {:failed, why}, pop_in(state.failed[id]) |> elem(1)}
      _none -> {:reply, nil, state}
    end
  end

  def handle_call({:start, id, job}, _from, state) do
    if Enum.any?(state.running, fn {key, other} -> key == id or other.path == job.path end) do
      {:reply, :cloning, state}
    else
      server = self()
      task = Task.Supervisor.async_nolink(Ontic.Repos.Tasks, fn -> work(job, id, server) end)
      job = Map.merge(job, %{task: task, whole?: false})
      {:reply, :cloning, put_in(state.running[id], job)}
    end
  end

  def handle_call({:whole, id}, _from, state) do
    case state.running do
      %{^id => job} -> {:reply, :ok, put_in(state.running[id], %{job | whole?: true})}
      _stopped -> {:reply, :stopped, state}
    end
  end

  def handle_call({:stop, id}, _from, state) do
    case state.running do
      %{^id => %{whole?: false} = job} ->
        Task.shutdown(job.task, to_timeout(second: 5))
        clear(job.part)
        # git can write on for a moment.
        Process.send_after(self(), {:clear, job.part}, @again)
        {:reply, :ok, %{state | running: Map.delete(state.running, id)}}

      _none_or_whole ->
        {:reply, :ok, state}
    end
  end

  @impl GenServer
  def handle_info({:clear, part}, state) do
    clear(part)
    {:noreply, state}
  end

  def handle_info({ref, result}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, ended(state, ref, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state),
    do: {:noreply, ended(state, ref, {:error, "The clone on #{Instances.name()} stopped."})}

  def handle_info(_other, state), do: {:noreply, state}

  defp ended(state, ref, result) do
    case Enum.find(state.running, fn {_id, job} -> job.task.ref == ref end) do
      nil ->
        state

      {id, job} ->
        clear(job.part)
        state = %{state | running: Map.delete(state.running, id)}

        case result do
          :ok -> state
          {:error, why} -> put_in(state.failed[id], why)
        end
    end
  end

  # The folder of all of them goes with the last one.
  defp clear(part) do
    File.rm_rf(part)
    File.rmdir(Path.dirname(part))
  end

  defp work(%{wanted: wanted, path: path, part: part} = job, id, server) do
    Ontic.Env.adopt_callers(job.callers)
    clone = Keyword.get(config(), :clone, &clone/2)
    File.mkdir_p!(Path.dirname(part))

    with :ok <- clone.(wanted.clone.url, part),
         {:ok, meta} <- read(part, wanted.repo),
         :ok <- GenServer.call(server, {:whole, id}),
         :ok <- rename(part, path) do
      make(job, %{meta | path: path, basename: Path.basename(path)})
    end
  end

  defp clone(url, part) do
    # Nobody sits there to type a password, and no other way to fetch is meant.
    args =
      ~w(-c core.askPass= -c credential.interactive=never -c protocol.allow=never) ++
        ~w(-c protocol.https.allow=always -c protocol.ssh.allow=always clone --quiet --) ++
        [url, part]

    case Worktrees.run("git clone", "git", args, Path.dirname(part), @timeout) do
      {:ok, _output} ->
        :ok

      {:error, failure} ->
        Logger.warning("could not clone #{url}: #{failure.log}")
        {:error, "The repo could not be cloned on #{Instances.name()}. #{said(failure)}"}
    end
  end

  defp said(%{lines: lines}) do
    line = Enum.find(lines, List.last(lines), &(&1 =~ ~r/fatal:|ERROR:|denied/)) || ""
    line |> String.replace(~r/\A(fatal|ERROR): /, "") |> String.slice(0, 200)
  end

  defp read(part, repo) do
    case GitMeta.read(part) do
      {:ok, %{repo_key: ^repo} = meta} -> {:ok, meta}
      _other -> {:error, "What was cloned on #{Instances.name()} is not #{repo}."}
    end
  end

  defp rename(part, path) do
    with false <- File.exists?(path), :ok <- File.rename(part, path) do
      :ok
    else
      _taken -> {:error, "The folder #{Path.basename(path)} was taken in between."}
    end
  end

  defp make(%{wanted: wanted, actor: actor, path: path}, meta) do
    entry = Map.put(meta, :domain, wanted.domain)
    opts = [entry: entry, as: Map.take(wanted, [:slug, :name])]

    case Repos.ensure_project(actor, wanted.repo, opts) do
      {:ok, _project} ->
        Catalog.refresh()
        :ok

      _refused ->
        File.rm_rf(path)
        {:error, "#{wanted.name} could not be made on #{Instances.name()}."}
    end
  end

  defp config, do: Ontic.Env.get(__MODULE__, [])
end
