defmodule Ontic.Projects.Repository do
  @moduledoc """
  Which repository a project is (ontic.agents.project_repository), so that every machine
  finds the same one.

  A project tracked from a repo has it as `repo_key`. One made with only a folder takes the
  remote its checkout there names, read from the Git files and never written to `repo_key`,
  which is unique and belongs to the tracked project. One open project here stands for a
  repository: the tracked one, else the oldest whose folder is a checkout of it.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Projects.Project
  alias Ontic.Repo
  alias Ontic.Repos.GitMeta

  # The thread rows ask on every change, so what a folder says is kept this long.
  @keep_ms to_timeout(second: 30)

  @key ~r{\A[\w-][\w.-]*(/[\w-][\w.-]*)+\z}

  @typedoc "`:none` without a shared repository, `:unknown` when another project stands for it or its folder cannot be read."
  @type t :: {:ok, String.t()} | :none | :unknown

  @doc "Makes the table. `Ontic.Application` calls it once at boot."
  @spec init() :: :ok
  def init do
    :ets.new(__MODULE__, [:named_table, :public, read_concurrency: true])
    :ok
  end

  @spec of(Project.t()) :: t()
  def of(%Project{id: id} = project), do: all([project])[id]

  @doc "The repository of each project, by its id, in one query at most."
  @spec all([Project.t()]) :: %{(String.t() | nil) => t()}
  def all(projects) do
    found = Map.new(projects, &{&1.id, read(&1)})
    keys = for {_id, {:folder, key}} <- found, uniq: true, do: key
    holders = if keys == [], do: %{}, else: holders(keys)

    Map.new(found, fn
      {id, {:folder, key}} -> {id, if(holders[key].id == id, do: {:ok, key}, else: :unknown)}
      other -> other
    end)
  end

  @doc """
  How a linked machine reads it, in the fields of the project. Neither field when another project
  here stands for the same repository.
  """
  @spec wire(t()) :: map()
  def wire({:ok, key}), do: %{"repo" => key}
  def wire(:none), do: %{"no_repo" => true}
  def wire(:unknown), do: %{}

  @doc "Whether `key` names a repository every machine can share, not a folder of this one."
  @spec shared?(String.t() | nil) :: boolean()
  def shared?(key), do: is_binary(key) and key =~ @key

  defp holders(keys) do
    open =
      Repo.all(
        from p in Project,
          where: is_nil(p.archived_at) and (p.repo_key in ^keys or not is_nil(p.workdir)),
          order_by: [asc: p.inserted_at]
      )

    folders = for p <- open, {:folder, key} <- [read(p)], do: {key, p}
    tracked = for p <- open, p.repo_key in keys, do: {p.repo_key, p}

    Map.new(keys, fn key ->
      {_key, project} =
        List.keyfind(tracked, key, 0) || List.keyfind(folders, key, 0) || {key, %{id: nil}}

      {key, project}
    end)
  end

  defp read(%{repo_key: key, workdir: workdir}) do
    cond do
      shared?(key) -> {:ok, key}
      is_binary(workdir) and Path.type(workdir) == :absolute -> origin(workdir)
      true -> :none
    end
  end

  defp origin(folder) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(__MODULE__, folder) do
      [{_folder, origin, until}] when now < until ->
        origin

      _old ->
        origin =
          case GitMeta.read(folder) do
            {:ok, %{repo_key: key}} -> if shared?(key), do: {:folder, key}, else: :none
            :ignored -> :none
            {:error, _reason} -> :unknown
          end

        :ets.insert(__MODULE__, {folder, origin, now + @keep_ms})
        origin
    end
  end
end
