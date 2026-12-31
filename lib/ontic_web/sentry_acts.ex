defmodule OnticWeb.SentryActs do
  @moduledoc """
  What the owner does on the Sentry tab of a project of this machine
  (ontic.web.project.req.sentry_tab). The page here and the one on a linked machine
  (`OnticWeb.LinkedSentry`) send the same map, so both do the same.

  Each act can come twice, as after an answer that got lost. A question takes one answer, what is
  on or stopped stays so, and a place that is watched is not watched again.
  """
  alias Ontic.Bw.Boards
  alias Ontic.{Events, Fleet, Repo, Sentry}
  alias Ontic.Events.Linked
  alias Ontic.Projects.Project
  alias Ontic.Sentry.{Answers, Link, Setup}

  # "start_agent" is for the PM alone until something starts a worker for it.
  @answers %{
    "have_it" => %{"answer" => "have_it"},
    "later" => %{"answer" => "later", "hours" => 24},
    "noise" => %{"answer" => "noise"}
  }

  @doc "Does what `params` say, and answers what to tell the owner, if anything."
  @spec run(Project.t(), map()) :: {:ok, String.t() | nil} | {:error, String.t()}
  def run(
        project,
        %{"act" => "answer", "code" => code, "issue" => issue, "answer" => answer} = params
      )
      when is_binary(code) and is_binary(issue) and is_map_key(@answers, answer) do
    with {:ok, link} <- link(project, params),
         answers = [Map.put(@answers[answer], "incident", issue)],
         {:ok, %{"lines" => lines}} <- Answers.take({:owner, link}, code, answers),
         do: {:ok, Enum.join(lines, " ")}
  end

  def run(project, %{"act" => "turn_on"} = params) do
    with {:ok, link} <- link(project, params) do
      case link.status != :active && Sentry.activate(link.id, link.home_gen) do
        {:ok, {:error, why}} -> {:error, why}
        {:error, :not_home} -> {:error, "Another machine watches this Sentry project now."}
        _on -> {:ok, nil}
      end
    end
  end

  def run(project, %{"act" => "stop"} = params) do
    with {:ok, link} <- link(project, params),
         {:ok, _ended} <- Setup.stop(link, "Stopped by the owner."),
         do: {:ok, nil}
  end

  def run(project, %{"act" => "watch", "login" => login, "place" => place, "board" => board})
      when is_binary(place) do
    path = Enum.find_value(work_boards(), &(&1.slug == board && &1.path))

    with %{} = login <- login(login),
         "" <> _ <- path,
         {:ok, _link} <- Setup.watch(project, login, String.trim(place), path) do
      {:ok, nil}
    else
      nil -> {:error, "Pick a Sentry login and a board."}
      {:error, why} -> {:error, why}
    end
  end

  def run(_project, _params), do: {:error, "This machine does not know that action."}

  defp link(%{id: project_id}, %{"id" => id}) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Link{} = link <- Repo.get_by(Link, id: id, project_id: project_id) do
      {:ok, link}
    else
      _gone -> {:error, "This watch is not there any more."}
    end
  end

  defp login(%{
         "machine" => machine,
         "workspace" => "" <> _ = workspace,
         "login" => "" <> _ = login
       }) do
    if machine == "" or machine in machines(),
      do: %{machine: machine, provider: "sentry", workspace: workspace, login: login}
  end

  defp login(_none), do: nil

  @doc """
  What a watch can be made of: the logins and boards here, and the linked machines that can have
  more logins (`logins/1`).
  """
  @spec choices() :: map()
  def choices do
    here =
      for %{provider: "sentry", domain: :work, reader: ""} = source <- Events.connected(),
          do: login_json(source)

    boards = for board <- work_boards(), do: %{"slug" => board.slug, "name" => board.name}
    %{"logins" => here, "boards" => boards, "machines" => machines()}
  end

  @doc "The Sentry logins of the linked `machine`. One that does not answer has none."
  @spec logins(String.t()) :: [map()]
  def logins(machine) do
    with true <- machine in machines(),
         {:ok, logins} <- Linked.logins(machine, :work) do
      for %{provider: "sentry"} = login <- logins, do: login_json(login)
    else
      _silent -> []
    end
  end

  defp login_json(login),
    do: %{"machine" => login.machine, "workspace" => login.workspace, "login" => login.login}

  defp machines do
    for %{enabled: true, name: name, allowed_domains: domains} <- Fleet.Store.list(),
        :work in domains,
        do: name
  end

  defp work_boards, do: Enum.filter(Boards.entries(), &(&1.domain == :work))
end
