defmodule Ontic.Tools.Projects do
  @moduledoc """
  The projects family, under the domain rule as the owner ruled it on
  2026-12-04: a project an agent creates starts personal, whatever domain
  the call names, and a move from personal to work waits for the owner as a
  `field_change` hold. Every other change applies at once and reaches them
  as an `agent_changed` item with Restore.
  """
  @behaviour Ontic.Tools

  import Ecto.Query, only: [from: 2]
  import Ontic.Tools.Schema

  alias Ontic.{Agents, Helpers, Ledger, Projects, Repo, Repos}
  alias Ontic.Agents.Agent
  alias Ontic.Pending.Item
  alias Ontic.Projects.Project
  alias Ontic.Tools.{Context, Render}
  alias Ontic.Tools.Status.Elsewhere

  defp fields_text,
    do: %{
      "name" => str("The project's name."),
      "description" =>
        str("One or two sentences on what the project is for, at most 280 characters."),
      "slug" => str("Lowercase letters, digits and dashes. Default: from the name."),
      "domain" => enum(~w(work personal), "work or personal."),
      "kind" => enum(~w(unit initiative program), "unit, initiative or program."),
      "workdir" => str("The project's working directory, an absolute path.")
    }

  @list_limit 50
  @list_max 100

  @impl Ontic.Tools
  def tools do
    [
      tool(
        "projects.list",
        "List the projects you can see, each with its description, repo, working folder and PM (lead agent). With include_unopened_repos, also list local repos no project tracks yet, as materialized false. Name instance for the projects on another of #{Ontic.Identity.display_name()}'s machines. One with shared true is of the other domain, and only its name and its lead are told.",
        %{
          "instance" => Elsewhere.instance(),
          "query" => str("Words to find in a project's name, slug, repo or folder."),
          "include_unopened_repos" =>
            bool("Also list local repos that no project tracks yet. Default false."),
          "limit" => int("At most this many, up to #{@list_max}. Default #{@list_limit}.")
        }
      ),
      tool(
        "projects.create",
        "Create a project, with its PM. Defaults to your session's domain when domain is omitted; #{Ontic.Identity.display_name()} hears about it in a report.",
        fields_text(),
        ["name"]
      ),
      tool(
        "projects.update",
        "Change a project. Changes apply at once, and #{Ontic.Identity.display_name()} sees them with Restore.",
        Map.merge(fields_text(), %{
          "project" => str("The project's slug or id."),
          "lead_agent" => str("The slug of the agent that is its PM.")
        }),
        ["project"]
      )
    ]
  end

  @impl Ontic.Tools
  def call("projects.list", args, ctx) do
    Elsewhere.read("projects.list", args, ctx, "projects", fn ->
      projects = Projects.list(as: Context.read_scope(ctx))
      folders = MapSet.new(projects, & &1.workdir)
      domain = if Context.work?(ctx), do: :work

      unopened =
        if args["include_unopened_repos"] == true, do: unopened(folders, domain), else: []

      {:ok, page(rows(projects) ++ unopened, args)}
    end)
  end

  def call("projects.create", args, ctx) do
    with {:ok, _name} <- required(args, "name") do
      attrs = take(args, [:name, :slug, :description, :domain, :kind, :workdir])

      case Projects.create(ctx.actor, attrs) do
        {:ok, project} ->
          {:ok,
           %{
             project: Render.project(project),
             message:
               "Created #{project.name} (#{project.domain}). #{pm(project, ctx)} " <>
                 "#{Ontic.Identity.display_name()} hears about it in a report."
           }}

        {:error, reason} ->
          {:error, Render.error(reason)}
      end
    end
  end

  def call("projects.update", %{"autonomy" => _}, _ctx) do
    {:error, "Only #{Ontic.Identity.display_name()} can change project autonomy."}
  end

  def call("projects.update", args, ctx) do
    with {:ok, key} <- required(args, "project"),
         {:ok, project} <- project(key, ctx),
         {:ok, attrs} <- attrs(args, ctx) do
      case Ledger.collect(fn -> Projects.update(ctx.actor, project, attrs) end) do
        {{:ok, updated}, changes} ->
          item = changed_item(changes)

          {:ok,
           %{
             project: Render.project(updated),
             message:
               if(item,
                 do: "Applied. #{Ontic.Identity.display_name()} sees the change with Restore.",
                 else: "Nothing changed: the project already holds those values."
               )
           }
           |> then(&if(item, do: Map.put(&1, :item, item.id), else: &1))}

        {{:held, %{hold: hold, item: item, message: message, project: unchanged}}, _changes} ->
          {:ok,
           %{
             held: true,
             hold: hold.ref,
             item: item.id,
             message: message,
             project: Render.project(unchanged)
           }}

        {{:error, reason}, _changes} ->
          {:error, Render.error(reason)}
      end
    end
  end

  @doc "The rows of `projects`, as `projects.list` has them."
  @spec rows([Project.t()]) :: [map()]
  def rows(projects) do
    leads = lead_slugs(projects)

    Enum.map(projects, fn p ->
      %{
        slug: p.slug,
        path: Render.path(:project, p.slug),
        name: p.name,
        description: p.description,
        kind: p.kind,
        domain: p.domain,
        repo_key: p.repo_key,
        workdir: p.workdir,
        lead_agent_slug: leads[p.lead_agent_id],
        rail_pinned: p.rail_pinned,
        materialized: true
      }
    end)
  end

  @doc "Those of `rows` that `args` ask for, at most `limit`, and how many more there are."
  @spec page([map()], map()) :: %{projects: [map()], more: non_neg_integer()}
  def page(rows, args) do
    query = optional(args, "query")
    limit = (integer(args, "limit") || @list_limit) |> max(1) |> min(@list_max)
    matching = Enum.filter(rows, &matches?(&1, query))

    %{
      projects:
        Enum.map(Enum.take(matching, limit), &Map.reject(&1, fn {_k, v} -> is_nil(v) end)),
      more: max(length(matching) - limit, 0)
    }
  end

  defp lead_slugs(projects) do
    ids = for p <- projects, p.lead_agent_id, uniq: true, do: p.lead_agent_id
    Map.new(Repo.all(from a in Agent, where: a.id in ^ids, select: {a.id, a.slug}))
  end

  @doc "Catalog repos of `domain`, or of both for nil, that no project tracks and that are in none of `folders`."
  @spec unopened(MapSet.t(String.t()), :work | :personal | nil) :: [map()]
  def unopened(folders, domain) do
    tracked =
      MapSet.new(Repo.all(from p in Project, where: not is_nil(p.repo_key), select: p.repo_key))

    for entry <- Repos.list(domain: domain),
        not MapSet.member?(tracked, entry.repo_key),
        not MapSet.member?(folders, entry.path),
        do: %{
          name: entry.display_name,
          kind: :unit,
          domain: entry.domain,
          repo_key: entry.repo_key,
          workdir: entry.path,
          materialized: false
        }
  end

  defp matches?(_row, nil), do: true

  defp matches?(row, query) do
    query = String.downcase(query)

    [row[:name], row[:slug], row[:repo_key], row[:workdir] && Path.basename(row[:workdir])]
    |> Enum.any?(&(is_binary(&1) and String.contains?(String.downcase(&1), query)))
  end

  # Its PM may do no more than the agent that made the project.
  defp pm(project, ctx) do
    opts = if ctx.session && Helpers.permission(ctx.session) == :ask, do: [permission: :ask]
    {:system, :projects} |> Projects.Lead.ensure(project, opts || []) |> Projects.Lead.outcome()
  end

  defp project(key, ctx) do
    project = Projects.get_by_id_or_slug(key, as: Context.read_scope(ctx))

    if project, do: {:ok, project}, else: {:error, "Unknown project #{key}."}
  end

  defp attrs(args, ctx) do
    attrs = take(args, [:name, :slug, :description, :domain, :kind, :workdir], [:workdir])

    case optional(args, "lead_agent") do
      nil ->
        {:ok, attrs}

      slug ->
        case visible_agent(slug, ctx) do
          nil -> {:error, "Unknown agent #{slug}."}
          agent -> {:ok, Map.put(attrs, :lead_agent_id, agent.id)}
        end
    end
  end

  defp visible_agent(slug_or_id, ctx) do
    with %{} = agent <- Agents.get(slug_or_id) do
      project = agent.project_id && Repo.get(Project, agent.project_id)

      if (Context.work?(ctx) and project) && project.domain == :personal &&
           project.id != ctx.shared_project_id, do: nil, else: agent
    end
  end

  # The agent_changed item this call's own change opened, if it opened one,
  # read through the change's change_rows, so a parallel call's item for the
  # same project never comes back.
  defp changed_item([]), do: nil

  defp changed_item(changes) do
    ids = Enum.map(changes, & &1.id)

    Repo.one(
      from i in Item,
        join: r in "change_rows",
        on: r.row_id == type(i.id, :string) and r.table_name == "pending_items",
        where:
          r.change_id in subquery(from c in Ledger.Change, where: c.id in ^ids, select: c.id),
        where: i.kind == :agent_changed,
        limit: 1
    )
  end
end
