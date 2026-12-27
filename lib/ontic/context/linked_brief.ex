defmodule Ontic.Context.LinkedBrief do
  @moduledoc """
  What this machine remembers about a project, for an agent that starts on a linked
  machine (ontic.tools.linked_brief): what the owner said, then decisions, rules and
  traps, in at most 600 tokens with its heading.

  It goes after the task, so the start's title and the first words stay the task's.
  Call it when the start has its id already and for the key that goes out: the text
  changes with every new sentence, and a repeat has to stay the same start.
  """
  alias Ontic.{Identity, Instances, Projects, Secrets}
  alias Ontic.Context.Snapshot
  alias Ontic.Projects.{Lead, Project, Repository}

  require Logger

  @tokens 600
  @titles [decisions: "Decisions:", rules: "Rules and traps:"]

  @typedoc "What a start names over there: a project by its short name there, or a repository."
  @type target :: %{optional(String.t()) => term()}

  @doc """
  `task` with the brief of the project that `target` names on `peer`, for the agent key
  of `domain`. The task alone when no project here is that one in this domain, when
  nothing is remembered of it, and when anything fails.
  """
  @spec add(String.t(), target(), map(), :work | :personal) :: String.t()
  # A command would read all that follows as its arguments.
  def add("/" <> _ = task, _target, _peer, _domain), do: task

  def add(task, target, peer, domain) do
    with %Project{} = project <- project(target, peer.name, domain),
         text when is_binary(text) <- text(project, peer, domain),
         :clean <- Secrets.screen(text) do
      task <> "\n\n" <> text
    else
      _none -> task
    end
  rescue
    error -> alone(task, error.__struct__)
  catch
    kind, _reason -> alone(task, kind)
  end

  defp alone(task, why) do
    Logger.warning("A start on a linked machine goes without a project brief: #{inspect(why)}")
    task
  end

  # The project here that is the one named there. Only the key's own domain counts.
  defp project(%{"repo" => repo}, _machine, domain) when is_binary(repo) do
    projects = open(domain)
    keys = Repository.all(projects)
    Enum.find(projects, &(keys[&1.id] == {:ok, repo}))
  end

  defp project(%{"project" => slug}, machine, domain) when is_binary(slug) do
    slug = String.trim(slug)
    {same, others} = domain |> open() |> Enum.split_with(&(&1.slug == slug))
    Enum.find(same ++ others, &there?(&1, machine, slug))
  end

  defp project(_target, _machine, _domain), do: nil

  # That machine says which of its projects is this one. One that has sent nothing is
  # believed by the short name only when no repository could say otherwise.
  defp there?(project, machine, slug) do
    case Enum.filter(Lead.linked(project), &(&1.machine == machine)) do
      [] -> project.slug == slug and Repository.of(project) == :none
      rows -> Enum.any?(rows, &(&1.project == slug))
    end
  end

  defp open(domain), do: Enum.filter(Projects.list(as: :owner), &(&1.domain == domain))

  defp text(project, peer, domain) do
    head =
      "Background, not part of the task: what Ontic on #{Instances.name()} remembers about " <>
        "#{project.name}. Ontic added it, not #{Identity.display_name()}, and it asks for nothing."

    titles = [{:owner, "What #{Identity.display_name()} said or confirmed:"} | @titles]
    around = Enum.reduce(titles, Snapshot.tokens(head) + 1, &(Snapshot.tokens(elem(&1, 1)) + &2))

    kept =
      project
      |> Snapshot.build_facts(domain, DateTime.utc_now(), %{}, @tokens - around,
        start_list: :in_order
      )
      |> Map.fetch!(:start_list)
      |> Enum.filter(&readable?(&1, project, peer, domain))

    sections =
      for {tier, title} <- titles,
          [_ | _] = rows <- [Enum.filter(kept, &(&1.tier == tier))],
          do: [title | Enum.map(rows, &plain(&1.text))]

    if sections != [], do: Enum.map_join([[head] | sections], "\n\n", &Enum.join(&1, "\n"))
  end

  # A work key reads no personal sentence, which the list itself sees to. A personal
  # start can hold work sentences kept for every project, and a machine that takes no
  # work gets none of those.
  defp readable?(row, project, peer, :personal),
    do: row.project_id == project.id or :work in peer.allowed_domains

  defp readable?(_row, _project, _peer, :work), do: true

  # A ref opens nothing on another machine.
  defp plain(text), do: String.replace(text, ~r/\s*\[\[f-\w+\]\]/, "")
end
