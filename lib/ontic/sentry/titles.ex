defmodule Ontic.Sentry.Titles do
  @moduledoc """
  The titles of the issues of a watch, for the owner's page alone (ontic.sentry.titles). A title can
  hold what a visitor typed. So it is read from Sentry each time the page opens, on the machine
  with the login, and it is in no row, no log, no message and no answer to an agent.
  """
  alias Ontic.Events.Linked
  alias Ontic.Events.Sentry.Places
  alias Ontic.Events.Source
  alias Ontic.Repo
  alias Ontic.Sentry.Link

  @most 300

  @type titles :: %{String.t() => String.t()}

  @doc "The titles that `source`, a login of this machine, gives for the place of a watch."
  @spec here(Source.t(), String.t(), String.t()) :: {:ok, titles()} | {:error, String.t()}
  def here(%Source{machine: ""} = source, project, environment) do
    account = Map.take(source, [:workspace, :login])

    with {:ok, titles} <- Places.titles(account, project, environment) do
      {:ok, Map.new(titles, fn {id, title} -> {id, String.slice(title, 0, @most)} end)}
    end
  end

  @doc """
  The titles for `link`, whose login is here or on a linked machine. `far` asks that one with the
  machine, the login and the place, since only the owner's pages reach it.
  """
  @spec read(Link.t(), (String.t(), map() -> {:ok, titles()} | {:error, String.t()})) ::
          {:ok, titles()} | {:error, String.t()}
  def read(%Link{} = link, far) do
    case Repo.preload(link, :source).source do
      %{machine: "", reader: ""} = source ->
        here(source, link.sentry_project_id, link.environment)

      # The login is on a linked machine, or on one that this machine keeps it for.
      %{machine: machine, reader: reader} = source ->
        far.(if(machine == "", do: reader, else: machine), %{
          "workspace" => source.workspace,
          "login" => Linked.login(source),
          "project" => link.sentry_project_id,
          "environment" => link.environment
        })
    end
  end
end
