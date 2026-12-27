defmodule Ontic.Repos do
  @moduledoc """
  Local Git checkouts: read-only discovery through `Ontic.Repos.Catalog`,
  and `ensure_project/3`, which tracks one as a project.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Ledger, Ontology, Projects, Repo}
  alias Ontic.Bw.Boards
  alias Ontic.Ontology.Node
  alias Ontic.Projects.Project
  alias Ontic.Repos.{Catalog, Domain}

  defdelegate list(opts \\ []), to: Catalog
  defdelegate by_key(repo_key), to: Catalog
  defdelegate by_path(path), to: Catalog
  defdelegate refresh(), to: Catalog
  defdelegate ensure_fresh(max_age_ms), to: Catalog
  defdelegate status(), to: Catalog

  @doc false
  def config, do: Ontic.Env.get(__MODULE__, [])

  @doc """
  The project that tracks the repo `repo_key`, made on the first call
  (ontic.ontology.req.repo_node_reconciled). It runs as one change under a
  transaction lock on the repo key, so concurrent calls make one project.

    * A project that already holds the repo key comes back as it is, with
      nothing written.
    * A project whose working folder is the checkout is adopted only when
      its domain is the repo's; otherwise the call answers
      `{:error, {:domain_mismatch, project}}`.
    * Otherwise a unit project is made in the repo's domain, unpinned, named
      for the checkout's folder, or for the repo key when that name is taken
      or held in the other domain.
    * The project points at the repo's node in its own domain: one matched
      by repo key, by path, or by the folder name when neither disagrees. It
      adopts an unowned node, writing the catalog's repo key and path over
      what the node held, and leaves another project's node with that
      project. With no match, it makes one. It writes no fact.

  The repo comes from the catalog, or from option `:entry`, a catalog entry
  whose work domain must hold up under `Ontic.Repos.Domain.classify/3`.
  Option `:as` (`%{name: name, slug: slug}`) is what a new project is called
  when both are free, before the names above.
  """
  @spec ensure_project(Ledger.actor(), String.t(), keyword()) ::
          {:ok, Project.t()} | {:error, term()}
  def ensure_project(actor, repo_key, opts \\ []) do
    # A tracked repo keeps its project even when the catalog does not list it.
    tracked = is_nil(opts[:entry]) && Repo.get_by(Project, repo_key: repo_key)

    with nil <- tracked || nil,
         {:ok, entry} <- entry(repo_key, opts[:entry]) do
      case Repo.get_by(Project, repo_key: entry.repo_key) do
        %Project{} = project ->
          {:ok, project}

        nil ->
          actor
          |> Ledger.transact("Tracked the repo #{entry.repo_key} as a project", fn change ->
            lock!(entry.repo_key)
            ensure(change, actor, entry, opts[:as])
          end)
          |> case do
            {:ok, {_change, project}} -> {:ok, project}
            {:error, {:exists, project}} -> {:ok, project}
            error -> error
          end
      end
    else
      %Project{} = project -> {:ok, project}
      error -> error
    end
  end

  defp entry(repo_key, nil) do
    case Catalog.by_key(repo_key) do
      nil -> {:error, :unknown_repo}
      entry -> {:ok, entry}
    end
  end

  defp entry(repo_key, %{repo_key: repo_key, path: path, domain: domain} = entry) do
    path = Path.expand(path)
    {classified, _source} = Domain.classify(path, entry[:remote_owner], Boards.entries())

    if domain == :personal or classified == domain,
      do: {:ok, %{entry | path: path}},
      else: {:error, :domain_mismatch}
  end

  defp entry(_repo_key, _entry), do: {:error, :unknown_repo}

  defp lock!(repo_key) do
    Repo.advisory_lock!("repo_project:" <> repo_key)
  end

  # Rolling back leaves no empty change when another call made it first.
  defp ensure(change, actor, entry, as) do
    case Repo.get_by(Project, repo_key: entry.repo_key) do
      %Project{} = project ->
        {:error, {:exists, project}}

      nil ->
        with {:ok, project} <- project(change, actor, entry, as),
             {:ok, node} <- repo_node(project, entry) do
          project |> Ecto.Changeset.change(repo_node_id: node.id) |> Repo.update()
        end
    end
  end

  # The project that already works in the checkout, adopted in its own
  # domain, or a new one.
  defp project(change, actor, entry, as) do
    existing =
      Repo.one(
        from p in Project,
          where: p.workdir == ^entry.path and is_nil(p.repo_key),
          order_by: [asc: p.inserted_at],
          limit: 1
      )

    case existing do
      %Project{domain: domain} = project when domain == entry.domain ->
        Projects.update_in_tx(change, actor, project, %{
          repo_key: entry.repo_key,
          workdir: entry.path
        })

      %Project{} = project ->
        {:error, {:domain_mismatch, project}}

      nil ->
        with {name, slug} <- free_name(entry, as) || {:error, :no_free_name} do
          Projects.insert_in_tx(change, actor, %{
            name: name,
            slug: slug,
            kind: :unit,
            domain: entry.domain,
            workdir: entry.path,
            repo_key: entry.repo_key,
            rail_pinned: false
          })
        end
    end
  end

  # The name asked for, then the checkout's folder name, then the repo key, then the repo key
  # numbered: the first no project's slug holds and whose project node, if
  # one stands, is unowned and in the repo's domain.
  defp free_name(entry, as) do
    own = [entry.basename, entry.repo_key | Enum.map(2..20, &"#{entry.repo_key}-#{&1}")]
    own = for name <- Enum.uniq(own), do: {name, Project.slugify(name)}

    Enum.find(if(as, do: [{as.name, as.slug} | own], else: own), &free_name?(&1, entry.domain))
  end

  defp free_name?({name, slug}, domain) do
    not Repo.exists?(from p in Project, where: p.slug == ^slug) and
      case Ontology.node_named("project", name, domain: domain, aliases: false) do
        nil -> true
        node -> is_nil(node.project_id) and node.domain == domain
      end
  end

  # The repo's node in the project's domain, matched by repo key, then by
  # path, then by folder name where its repo key and path agree; never a
  # node of the other domain.
  defp repo_node(project, entry) do
    name_key = Node.normalize(entry.basename)

    same_domain =
      from n in Node,
        where: n.kind_key == "repo" and is_nil(n.retired_at) and n.domain == ^project.domain,
        order_by: [asc: n.inserted_at],
        limit: 1,
        lock: "FOR NO KEY UPDATE"

    matched =
      Repo.one(
        from n in same_domain, where: fragment("?->>'repo_key'", n.props) == ^entry.repo_key
      ) ||
        Repo.one(from n in same_domain, where: fragment("?->>'path'", n.props) == ^entry.path) ||
        Repo.one(
          from n in same_domain,
            where:
              n.name_key == ^name_key and
                (is_nil(fragment("?->>'repo_key'", n.props)) or
                   fragment("?->>'repo_key'", n.props) == ^entry.repo_key) and
                (is_nil(fragment("?->>'path'", n.props)) or
                   fragment("?->>'path'", n.props) == ^entry.path)
        )

    case matched do
      nil -> new_repo_node(project, entry)
      node -> link_repo_node(node, project, entry)
    end
  end

  # An unowned node becomes the project's, with the catalog's repo key and
  # path, so a path an agent wrote never widens the project's files.
  defp link_repo_node(%Node{project_id: owner} = node, project, entry)
       when owner in [nil, project.id] do
    node
    |> Ecto.Changeset.change(
      project_id: project.id,
      props: Map.merge(node.props, %{"repo_key" => entry.repo_key, "path" => entry.path}),
      aliases: aliases(node.aliases, entry),
      alias_keys: Node.alias_keys(aliases(node.aliases, entry))
    )
    |> Repo.update()
  end

  # Another project's node stays with it: the project only points at it.
  defp link_repo_node(node, _project, entry) do
    node
    |> Ecto.Changeset.change(
      props: Map.put_new(node.props, "repo_key", entry.repo_key),
      aliases: aliases(node.aliases, entry),
      alias_keys: Node.alias_keys(aliases(node.aliases, entry))
    )
    |> Repo.update()
  end

  defp new_repo_node(project, entry) do
    id = Ecto.UUID.generate(version: 7)

    [entry.basename, entry.repo_key | Enum.map(2..20, &"#{entry.repo_key}-#{&1}")]
    |> Enum.uniq()
    |> Enum.find_value({:error, :repo_node_name_taken}, fn name ->
      node =
        Ontology.insert_node!(%{
          id: id,
          kind_key: "repo",
          name: name,
          domain: project.domain,
          project_id: project.id,
          props: %{"repo_key" => entry.repo_key, "path" => entry.path},
          aliases: aliases([], entry) -- [name]
        })

      if node.id == id, do: {:ok, node}
    end)
  end

  defp aliases(aliases, entry), do: Enum.uniq(aliases ++ [entry.basename, entry.repo_key])
end
