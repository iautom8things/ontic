defmodule OnticWeb.AgentLive.NewProject do
  @moduledoc """
  New agent with a new project (ontic.agents.new_agent_inline_project), for /agents/new here and
  for the sheet of a linked machine (`OnticWeb.ThreadLive.RemoteAgent`).

  The project's name and the agent are checked first, so a refusal writes nothing. Then come
  three writes, each its own change: the project, the agent in it, and the agent as its PM. One
  that fails after the project exists says what was made and what was not.
  """
  alias Ontic.{Agents, Domains, Projects}
  alias Ontic.Agents.{Agent, Version}
  alias Ontic.Projects.{Lead, Project}
  alias OnticWeb.AgentLive

  require Logger

  @typedoc "`closed?` when who asks may not hear the name of a third machine."
  @type wanted :: %{
          required(:name) => String.t(),
          required(:domain) => Domains.domain(),
          required(:lead?) => boolean(),
          optional(:closed?) => boolean()
        }
  @type result ::
          {:ok, Project.t(), Agent.t(), String.t()}
          | {:partly, Project.t(), String.t()}
          | {:refused, :name | :project | :agent | :login, term()}

  @doc "Makes the project `wanted` and the agent `attrs` in it, as `actor`."
  @spec create(Ontic.Ledger.actor(), map(), wanted()) :: result()
  def create(actor, attrs, wanted) do
    with nil <- name_error(wanted.name, :submit),
         :ok <- check(attrs),
         {:ok, project} <- project(actor, wanted) do
      made(actor, project, attrs, wanted)
    else
      words when is_binary(words) -> {:refused, :name, words}
      refused -> refused
    end
  end

  @doc """
  What stands in the way of a new project named `name`, or nil. While they type, an empty name
  says nothing, and a submit says it is missing.
  """
  @spec name_error(String.t(), :typing | :submit) :: String.t() | nil
  def name_error(name, moment) do
    name = String.trim(name)
    slug = Project.slugify(name)

    cond do
      name == "" and moment == :submit -> "Name the new project."
      name == "" -> nil
      slug in [nil, ""] -> "Add a letter or a digit to the project's name."
      Projects.get_by_slug(slug, as: :owner) -> slug_taken(slug)
      true -> nil
    end
  end

  defp check(attrs) do
    agent = Agent.changeset(%Agent{version: 1}, attrs)
    version = Version.changeset(%Version{n: 1}, attrs)

    off =
      if attrs.kind != :worker_template,
        do: Domains.refusal({attrs.harness, attrs.profile})

    cond do
      not agent.valid? -> {:refused, :agent, agent}
      not version.valid? -> {:refused, :agent, version}
      Agents.get(attrs.slug) -> {:refused, :agent, taken(agent)}
      off -> {:refused, :login, {:domain_rule, off}}
      true -> :ok
    end
  end

  defp taken(changeset),
    do: Ecto.Changeset.add_error(changeset, :slug, "has already been taken")

  defp project(actor, wanted) do
    case Projects.create(actor, %{name: String.trim(wanted.name), domain: wanted.domain}) do
      {:ok, project} -> {:ok, project}
      {:error, reason} -> {:refused, :project, project_reason(reason)}
    end
  end

  defp made(actor, project, attrs, wanted) do
    with {:ok, %{agent: agent}} <- Agents.create(actor, Map.put(attrs, :project_id, project.id)),
         {:ok, lead} <- lead(actor, project, agent, wanted) do
      words =
        if lead == true,
          do: "Created #{project.name} with #{agent.name} as its PM.",
          else: "Created #{project.name} and #{agent.name}. For #{project.name}: #{lead}"

      {:ok, project, agent, words}
    else
      {:error, reason} ->
        Logger.warning("new agent: #{project.slug} made, agent failed: #{inspect(reason)}")
        {:partly, project, "Created #{project.name}, but not #{attrs.name}. #{late(reason)}"}

      {:error, agent, reason} ->
        Logger.warning("new agent: #{agent.slug} made, lead failed: #{inspect(reason)}")

        {:partly, project,
         "Created #{project.name} and #{agent.name}, but #{agent.name} is not its PM yet. " <>
           "Pick it with Edit project."}
    end
  end

  defp lead(actor, project, %{kind: :chat} = agent, %{lead?: true}) do
    case Projects.update(actor, project, %{lead_agent_id: agent.id}) do
      {:ok, _project} -> {:ok, true}
      {:error, reason} -> {:error, agent, reason}
    end
  end

  # Every project has a PM, so one that this agent is not gets its own.
  defp lead(actor, project, _agent, wanted) do
    case Lead.ensure(actor, project) do
      {:error, {:led_elsewhere, _machine}} when is_map_key(wanted, :closed?) and wanted.closed? ->
        {:ok, "Its PM runs on another machine."}

      result ->
        {:ok, Lead.outcome(result)}
    end
  end

  defp late({:domain_rule, reason}), do: reason
  defp late(%Ecto.Changeset{} = changeset), do: AgentLive.changeset_words(changeset)
  defp late(_reason), do: "Create the agent again from New agent."

  defp project_reason(%Ecto.Changeset{errors: errors} = changeset) do
    cond do
      Keyword.has_key?(errors, :slug) ->
        slug_taken(Ecto.Changeset.get_field(changeset, :slug))

      Keyword.has_key?(errors, :name) ->
        "A project named #{Ecto.Changeset.get_field(changeset, :name)} already exists. Pick another name."

      true ->
        "The project did not save. Check its name and domain."
    end
  end

  defp project_reason({:domain_rule, reason}), do: reason
  defp project_reason(_reason), do: "The project did not save. Try again."

  # The form has no short name field, so a taken one names the project that
  # holds it and the address they would share.
  defp slug_taken(slug) do
    case Projects.get_by_slug(slug, as: :owner) do
      nil -> "Another project already uses /projects/#{slug}. Pick another name."
      project -> "#{project.name} already uses /projects/#{slug}. Pick another name."
    end
  end
end
