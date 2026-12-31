defmodule OnticWeb.LinkedSentry do
  @moduledoc """
  The Sentry tab of a project between two machines (ontic.web.project.req.sentry_tab): the machine
  of the project answers its chart and the titles, and the one with the Sentry login answers the
  titles to it. The titles go straight to the owner's page and are kept on none of them.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Events.Source
  alias Ontic.Projects.Project
  alias Ontic.Repo
  alias Ontic.Sentry.{Chart, Link, Titles}
  alias OnticWeb.{LinkedAsk, LinkedProjects, SentryActs}
  alias OnticWeb.Peer.Scope

  @what "Sentry errors"
  @titles "titles"
  @watching [:seeding, :shadow, :active, :paused]

  @type found :: %{titles: Titles.titles(), silent: [String.t()]}

  ## The machine that answers

  @doc "The chart of the project `slug` here, for a link that serves `domains`."
  @spec answer(String.t(), LinkedProjects.domains()) :: {:ok, map()} | :none
  def answer(slug, domains),
    do:
      with(
        {:ok, project} <- LinkedProjects.shared(slug, domains),
        do: {:ok, project |> Chart.read() |> Map.put("acts", true)}
      )

  @doc "The titles of its issues, as `titles/1` reads them."
  @spec answer_titles(String.t(), LinkedProjects.domains()) :: {:ok, map()} | :none
  def answer_titles(slug, domains) do
    with {:ok, project} <- LinkedProjects.shared(slug, domains) do
      found = titles(project)
      {:ok, %{"titles" => found.titles, "silent" => found.silent}}
    end
  end

  @doc "Does what the owner tapped on the page there (`OnticWeb.SentryActs`)."
  @spec run(String.t(), map(), LinkedProjects.domains()) ::
          {:ok, map()} | {:error, String.t()} | :none
  def run(slug, params, domains) do
    with {:ok, project} <- LinkedProjects.shared(slug, domains),
         {:ok, said} <- SentryActs.run(project, params),
         do: {:ok, %{"said" => said}}
  end

  @doc """
  What a watch of the project can be made of, or with `machine` the logins of that linked one. Over
  a link for one domain nothing tells of other machines.
  """
  @spec answer_choices(String.t(), map(), LinkedProjects.domains()) :: {:ok, map()} | :none
  def answer_choices(slug, params, domains) do
    with {:ok, _project} <- LinkedProjects.shared(slug, domains) do
      case {Scope.whole_machine?(domains), params["machine"]} do
        {true, "" <> _ = machine} -> {:ok, %{"logins" => SentryActs.logins(machine)}}
        {false, "" <> _} -> {:ok, %{"logins" => []}}
        {true, _none} -> {:ok, SentryActs.choices()}
        {false, _none} -> {:ok, %{SentryActs.choices() | "machines" => []}}
      end
    end
  end

  @doc "What a Sentry login of this machine says to the machine that keeps the watch."
  @spec answer_login(map(), LinkedProjects.domains()) :: {:ok, map()} | {:error, String.t()}
  def answer_login(%{"project" => project, "environment" => environment} = params, domains)
      when is_binary(project) and is_binary(environment) do
    login =
      from s in Source,
        where: s.provider == "sentry" and s.connected and s.machine == "" and s.reader == "",
        where:
          s.workspace == ^to_string(params["workspace"]) and
            s.login == ^to_string(params["login"]),
        where: s.domain in ^domains,
        limit: 1

    case Repo.one(login) do
      nil ->
        {:error, "That Sentry login is not connected here."}

      source ->
        with {:ok, titles} <- Titles.here(source, project, environment),
             do: {:ok, %{"titles" => titles}}
    end
  end

  def answer_login(_params, _domains), do: {:error, "Name the project and its environment."}

  ## The machine the owner looks from

  @doc "The chart of project `slug` on the machine `name`."
  @spec read(String.t(), String.t()) :: {:ok, map()} | {:gone, String.t()} | {:error, String.t()}
  def read(name, slug) do
    case LinkedProjects.ask(name, slug, "sentry", @what) do
      {:ok, %{"lanes" => lanes, "watches" => watches} = chart}
      when is_list(lanes) and is_list(watches) ->
        {:ok, chart}

      {:ok, _unreadable} ->
        {:error, LinkedAsk.unread(name, :late, @what)}

      failed ->
        failed
    end
  end

  @doc "The titles for it, which that machine may have to ask another one for."
  @spec read_titles(String.t(), String.t()) :: found()
  def read_titles(name, slug) do
    case LinkedAsk.get(name, LinkedProjects.path(slug, "sentry/titles"), [], wait: :long) do
      {:ok, %{"titles" => %{} = titles} = json} ->
        %{titles: text(titles), silent: for("" <> why <- List.wrap(json["silent"]), do: why)}

      _failed ->
        %{titles: %{}, silent: [LinkedAsk.away(name, @titles)]}
    end
  end

  @doc "Sends what the owner tapped to the machine `name`, once. Answers what to say."
  @spec act(String.t(), String.t(), map()) :: {:ok, String.t() | nil} | {:error, String.t()}
  def act(name, slug, params) do
    case LinkedAsk.post(name, LinkedProjects.path(slug, "sentry"), params, wait: :long) do
      {:ok, json} -> {:ok, with(said when not is_binary(said) <- json["said"], do: nil)}
      {:error, why} -> {:error, LinkedAsk.undone(name, why)}
    end
  end

  @doc "What a watch of its project `slug` can be made of (`SentryActs.choices/0`)."
  @spec choices(String.t(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def choices(name, slug) do
    case LinkedAsk.get(name, LinkedProjects.path(slug, "sentry/choices")) do
      {:ok, %{"logins" => logins, "boards" => boards, "machines" => machines}}
      when is_list(logins) and is_list(boards) and is_list(machines) ->
        {:ok,
         %{
           "logins" => Enum.filter(logins, &login?/1),
           "boards" => Enum.filter(boards, &match?(%{"slug" => "" <> _, "name" => "" <> _}, &1)),
           "machines" => Enum.filter(machines, &is_binary/1)
         }}

      {:error, why} ->
        {:error, LinkedAsk.unread(name, why, "Sentry logins")}

      _unreadable ->
        {:error, LinkedAsk.unread(name, :late, "Sentry logins")}
    end
  end

  @doc "The Sentry logins that `machine` gives to the machine `name`."
  @spec logins(String.t(), String.t(), String.t()) :: [map()]
  def logins(name, slug, machine) do
    path = LinkedProjects.path(slug, "sentry/choices")

    case LinkedAsk.get(name, path, [machine: machine], wait: :long) do
      {:ok, %{"logins" => logins}} when is_list(logins) -> Enum.filter(logins, &login?/1)
      _silent -> []
    end
  end

  defp login?(login),
    do:
      match?(
        %{"machine" => <<_::binary>>, "workspace" => <<_::binary>>, "login" => <<_::binary>>},
        login
      )

  @doc "The titles of all watches of a project of this machine. It can take seconds."
  @spec titles(Project.t()) :: found()
  def titles(%Project{id: id}) do
    links = Repo.all(from l in Link, where: l.project_id == ^id and l.status in ^@watching)

    Enum.reduce(links, %{titles: %{}, silent: []}, fn link, found ->
      case Titles.read(link, &far/2) do
        {:ok, titles} -> %{found | titles: Map.merge(found.titles, titles)}
        {:error, why} -> %{found | silent: Enum.uniq(found.silent ++ [why])}
      end
    end)
  end

  defp far(machine, params) do
    case LinkedAsk.get(machine, "/peer/v1/operator/sentry_titles", params, wait: :long) do
      {:ok, %{"titles" => %{} = titles}} ->
        {:ok, text(titles)}

      {:error, {:refused, why}} ->
        {:error, "#{machine}: #{why}"}

      {:error, why} when is_atom(why) or is_binary(why) ->
        {:error, LinkedAsk.unread(machine, why, @titles)}

      _unreadable ->
        {:error, LinkedAsk.unread(machine, :late, @titles)}
    end
  end

  # Another machine sent it.
  defp text(titles), do: for({id, "" <> title} <- titles, into: %{}, do: {id, title})
end
