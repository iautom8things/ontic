defmodule Ontic.Threads.PMPilot do
  @moduledoc """
  PM workspace eligibility across projects.

  By default (`:all`), every project with a non-`chief-of-staff` lead PM has
  PM commitments and proposals enabled. Tests may override
  `:pm_workspace_project_id` to `nil` (disabled) or a specific project UUID.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Env, Repo}
  alias Ontic.Agents.Agent
  alias Ontic.Projects.Project

  @doc "Whether project `id` has the PM workspace enabled."
  @spec enabled?(String.t() | nil) :: boolean()
  def enabled?(id) when is_binary(id) do
    case mode() do
      :all -> project_has_lead?(id)
      nil -> false
      configured when is_binary(configured) -> id == configured
    end
  end

  def enabled?(_), do: false

  @doc "Whether any project has the PM workspace enabled."
  @spec any_enabled?() :: boolean()
  def any_enabled? do
    case mode() do
      :all -> true
      nil -> false
      id when is_binary(id) -> true
    end
  end

  @doc """
  Active workspace selection mode: `:all` (every project with a lead PM),
  a single project UUID string, or `nil` when explicitly disabled.
  """
  @spec project_id() :: :all | String.t() | nil
  def project_id, do: mode()

  @doc "All projects presently eligible for the PM workspace."
  @spec enabled_projects() :: [Project.t()]
  def enabled_projects do
    case mode() do
      :all ->
        Repo.all(
          from p in Project,
            join: a in Agent,
            on: a.id == p.lead_agent_id,
            where:
              not is_nil(p.lead_agent_id) and a.project_id == p.id and a.slug != "chief-of-staff",
            order_by: [asc: p.inserted_at]
        )

      nil ->
        []

      id when is_binary(id) ->
        case workspace_project(id) do
          %Project{} = project -> [project]
          nil -> []
        end
    end
  end

  @doc "Returns `project` if `project_id` is enabled and has a non-chief lead agent, else nil."
  @spec workspace_project(String.t() | Project.t() | nil) :: Project.t() | nil
  def workspace_project(%Project{id: id}), do: workspace_project(id)

  def workspace_project(id) when is_binary(id) do
    with true <- enabled?(id),
         {:ok, uuid} <- Ecto.UUID.cast(id),
         %Project{lead_agent_id: lead} = project when is_binary(lead) <- Repo.get(Project, uuid),
         %{project_id: ^uuid, slug: slug} when slug != "chief-of-staff" <- Ontic.Agents.get(lead) do
      project
    else
      _ -> nil
    end
  end

  def workspace_project(_), do: nil

  defp mode do
    case Env.get(:pm_workspace_project_id, :all) do
      :stored -> nil
      value -> value
    end
  end

  defp project_has_lead?(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        Repo.exists?(
          from p in Project,
            join: a in Agent,
            on: a.id == p.lead_agent_id,
            where:
              p.id == ^uuid and not is_nil(p.lead_agent_id) and a.project_id == p.id and
                a.slug != "chief-of-staff"
        )

      :error ->
        false
    end
  end
end
