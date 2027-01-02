defmodule Ontic.Projects.Setup do
  @moduledoc """
  Sets up here a project that another of the owner's machines has
  (ontic.agents.project_setup): the project, its lead and the ticket board its
  repository already carries.

  `Ontic.Projects.Repository` decides which project here is the same one. With no
  repository on either side, the short name in the same domain does. The asking
  machine's domains are checked before anything is read out or made, and a refusal
  names nothing of a domain that machine is not linked for.
  """
  alias Ontic.{Agents, Bw, Instances, Projects, Repo, Repos}
  alias Ontic.Bw.{Boards, Provision}
  alias Ontic.Projects.{BoardLinks, Clones, Lead, LeadPin, Project, Repository, VaultFolder}
  alias Ontic.Safety.AskFirst
  alias Ontic.Repos.{Browser, Catalog, Domain, GitMeta}

  @typedoc "The project as the asking machine has it, as JSON gives it."
  @type request :: %{optional(String.t()) => term()}

  # How old the scan of the repo folders may be before an offer starts another.
  @fresh_ms to_timeout(minute: 1)

  @doc """
  Whether the project is here, can be set up here, or cannot, with the sentence that says why.
  `:clone` when its repository would be cloned first, for a request that says where from.
  """
  @spec offer(request(), [atom()]) ::
          {:there, Project.t()} | :can | :clone | {:cannot, String.t()}
  def offer(request, domains) do
    with {:ok, wanted} <- read(request),
         {:taken, slug} <- find(wanted, domains),
         do: {:cannot, not_free(slug)}
  end

  @doc """
  Makes what is missing and answers the project, with a sentence when its lead or
  its board did not work. A second call finds the same project and the same lead.

  With a `pin` from the machine `from` the project learns who leads it first. While another
  machine leads it, no lead is made here (ontic.agents.lead_pin).

  `:cloning` while its repository is on its way (`Ontic.Projects.Clones`). The asking machine
  then calls again with the same `clone_id`.
  """
  @spec run(request(), [atom()], Ontic.Ledger.actor(), String.t()) ::
          {:ok, Project.t(), String.t() | nil} | :cloning | {:refused, String.t()}
  def run(request, domains, actor, from) do
    with {:ok, wanted} <- read(request),
         {:ok, project} <- found_or_made(wanted, domains, actor),
         {:ok, project} <- LeadPin.learn(project, request["pin"], from, actor) do
      finish(project, wanted, actor)
    else
      :cloning -> :cloning
      {:cannot, why} -> {:refused, why}
    end
  end

  @doc "The project that `request` names, when it is here and in a domain of `domains`."
  @spec here(request(), [atom()]) :: {:ok, Project.t()} | {:cannot, String.t()}
  def here(request, domains) do
    with {:ok, wanted} <- read(request) do
      case find(wanted, domains) do
        {:there, project} -> {:ok, project}
        {:cannot, _why} = cannot -> cannot
        _can_or_taken -> {:cannot, "#{Instances.name()} does not have that project."}
      end
    end
  end

  # A clone that runs comes first, since it takes the room and the folder that a new one needs.
  defp found_or_made(%{clone: %{id: id}, domain: domain} = wanted, domains, actor) do
    case if(domain in domains, do: Clones.state(id)) do
      :cloning -> :cloning
      {:failed, why} -> {:cannot, why}
      nil -> find_or_make(wanted, domains, actor)
    end
  end

  defp found_or_made(wanted, domains, actor), do: find_or_make(wanted, domains, actor)

  defp find_or_make(wanted, domains, actor) do
    with :can <- find(wanted, domains),
         {:error, _reason} <- create(actor, wanted, domains),
         # Another call may have made it in between.
         :can <- find(wanted, domains) do
      {:cannot, "#{wanted.name} could not be made on #{Instances.name()}."}
    else
      {:there, project} -> {:ok, project}
      {:taken, slug} -> {:cannot, not_free(slug)}
      :clone -> start_clone(wanted, actor)
      made_or_refused -> made_or_refused
    end
  end

  defp start_clone(%{clone: %{id: id}} = wanted, actor), do: Clones.start(id, wanted, actor)
  defp start_clone(wanted, _actor), do: no_checkout_here(wanted)

  # One short name stands for one project, so a new one cannot take it. This is the one answer
  # that tells a machine of a name in a domain it is not linked for, and it says no more.
  defp not_free(slug), do: "The short name #{slug} is not free on #{Instances.name()}."

  defp read(%{"slug" => slug, "name" => name, "domain" => domain} = request)
       when is_binary(slug) and is_binary(name) and domain in ["work", "personal"] do
    repo = request["repo"]
    name = name |> String.trim() |> String.slice(0, 80)

    if slug =~ ~r/\A[a-z0-9][a-z0-9-]{0,79}\z/ and name != "" and
         (is_nil(repo) or Repository.shared?(repo)),
       do:
         {:ok,
          %{
            repo: repo,
            slug: slug,
            name: name,
            domain: String.to_existing_atom(domain),
            permission: request["permission"],
            clone: clone(request),
            folder: folder(request),
            no_pm?: request["no_pm"] == true
          }},
       else: unreadable()
  end

  defp read(_request), do: unreadable()

  # A query sends the number as text.
  defp clone(%{"clone_url" => url, "clone_bytes" => bytes} = request) do
    with url when is_binary(url) <- Clones.address(url),
         {bytes, ""} when bytes >= 0 <- Integer.parse(to_string(bytes)) do
      id = request["clone_id"]
      if is_binary(id), do: %{url: url, bytes: bytes, id: id}, else: %{url: url, bytes: bytes}
    else
      _none -> nil
    end
  end

  defp clone(_request), do: nil

  # A project without a shared repository can say in which folder here it starts.
  defp folder(%{"folder" => "/" <> _ = folder}), do: folder
  defp folder(_request), do: nil

  defp unreadable, do: {:cannot, "#{Instances.name()} could not read which project this is."}

  defp find(%{domain: domain} = wanted, domains) do
    if domain in domains,
      do: match(wanted, domains),
      else: {:cannot, "#{Instances.name()} is not linked for #{domain} projects."}
  end

  defp match(%{repo: nil} = wanted, domains) do
    project = Repo.get_by(Project, slug: wanted.slug)

    cond do
      project == nil ->
        :can

      project.domain == wanted.domain and Repository.of(project) == :none ->
        there(project)

      # Of another domain or repository. It says no more than that.
      project.domain in domains ->
        {:cannot, "#{Instances.name()} has another project with the short name #{wanted.slug}."}

      true ->
        {:taken, wanted.slug}
    end
  end

  defp match(%{repo: repo, domain: domain} = wanted, domains) do
    :ok = Catalog.ensure_fresh(@fresh_ms)

    case stands_for(repo) || checkout(repo) do
      %Project{domain: ^domain} = project ->
        there(project)

      %{domain: ^domain} ->
        :can

      %{domain: other} ->
        if other in domains, do: other_domain(repo), else: no_checkout_here(wanted)

      nil ->
        no_checkout(wanted)
    end
  end

  # The catalog's checkout of `repo`. Two checkouts of one repository can sit in
  # different domains, and the catalog then calls the first one personal, so the
  # rules are asked about its own path. Where the two differ, neither domain gets it.
  defp checkout(repo) do
    with %{} = entry <- Catalog.by_key(repo) do
      if classified(entry.path, entry[:remote_owner]) == entry.domain,
        do: entry,
        else: %{entry | domain: :unsettled}
    end
  end

  defp classified(path, remote_owner) do
    {domain, _source} = Domain.classify(path, remote_owner, Boards.entries())
    domain
  end

  # The open project that is the repository, else the archived one that tracks it.
  defp stands_for(repo) do
    open = Projects.list(as: :owner)
    keys = Repository.all(open)
    Enum.find(open, &(keys[&1.id] == {:ok, repo})) || Repo.get_by(Project, repo_key: repo)
  end

  defp there(%Project{archived_at: nil} = project), do: {:there, project}

  defp there(project),
    do:
      {:cannot, "#{project.name} is archived on #{Instances.name()}. Bring it back there first."}

  defp other_domain(repo),
    do:
      {:cannot,
       "#{repo} belongs to the other domain on #{Instances.name()}. Change that there first."}

  defp no_checkout(wanted) do
    cond do
      Catalog.status().refreshing? ->
        {:cannot, "#{Instances.name()} is still looking through its folders. Try again shortly."}

      wanted.clone ->
        Clones.offer(wanted)

      true ->
        no_checkout_here(wanted)
    end
  end

  defp no_checkout_here(%{repo: repo, domain: domain}),
    do: {:cannot, "#{Instances.name()} has no checkout of #{repo} for #{domain} projects."}

  # With no repository it gets a folder only when the owner picked one here.
  defp create(actor, %{repo: nil, folder: nil} = wanted, _domains),
    do: Projects.create(actor, Map.take(wanted, [:slug, :name, :domain]))

  defp create(actor, %{repo: nil, folder: folder, domain: domain} = wanted, domains) do
    seen = if both?(domains), do: :all, else: domains

    with {:ok, %{folder: %{domain: of, path: path}}} when of in [nil, domain] <-
           Browser.list(folder, domains: seen),
         :ok <- known(of, path, domains),
         :ok <- clear_of_vault(path, domains) do
      Projects.create(
        actor,
        wanted |> Map.take([:slug, :name, :domain]) |> Map.put(:workdir, path)
      )
    else
      {:ok, _other_domain} ->
        {:cannot, "That folder on #{Instances.name()} is not for #{domain} projects."}

      {:error, why} ->
        {:cannot, why}

      not_over_link ->
        not_over_link
    end
  end

  # The very checkout that was looked at, so a new scan cannot change its domain.
  defp create(actor, %{repo: repo, domain: domain} = wanted, domains) do
    with %{domain: ^domain} = entry <- checkout(repo),
         :ok <- clear_of_vault(entry.path, domains),
         opts = [entry: entry, as: Map.take(wanted, [:slug, :name])],
         {:ok, %Project{domain: ^domain, archived_at: nil} = project} <-
           Repos.ensure_project(actor, repo, opts) do
      {:ok, project}
    else
      {:cannot, _why} = near_vault -> near_vault
      _changed_or_refused -> {:error, :not_made}
    end
  end

  # A link for one domain sees a folder on the way to its own by name. Nobody knows whose that is,
  # and one of its own can have a folder of the other domain inside.
  defp known(domain, path, domains) do
    if both?(domains) or (domain != nil and not Browser.mixed?(path, domain)),
      do: :ok,
      else: not_over_link()
  end

  defp clear_of_vault(path, domains) do
    if both?(domains) or not VaultFolder.near?(path), do: :ok, else: not_over_link()
  end

  defp not_over_link,
    do:
      {:cannot,
       "That folder on #{Instances.name()} cannot be used over this link. Pick another one, or set it on the machine itself."}

  defp both?(domains), do: Enum.sort(domains) == [:personal, :work]

  defp finish(project, wanted, actor) do
    notes = [lead(project, wanted, actor), board(project, wanted, actor)]
    # The asking machine reads this one again when it hears of a change here.
    Phoenix.PubSub.broadcast(Ontic.PubSub, Agents.Presence.topic(), {:thread_changed, :lead})

    note =
      case Enum.reject(notes, &is_nil/1) do
        [] -> nil
        said -> Enum.join(said, " ")
      end

    {:ok, Projects.get(project.id, as: :owner), note}
  end

  defp lead(_project, %{no_pm?: true}, _actor), do: nil

  defp lead(project, wanted, actor) do
    if match?(%{here?: false}, LeadPin.read(project)),
      do: nil,
      else: own_lead(project, wanted, actor)
  end

  defp own_lead(project, wanted, actor) do
    new? = Lead.lead(project) == nil

    case Lead.ensure(actor, project) do
      {:ok, agent} ->
        if new?, do: permit(agent, wanted.permission, actor)
        nil

      # A linked machine has one, so it needs none here.
      {:error, {:led_elsewhere, _machine}} ->
        nil

      {:error, {:no_allowed_profile, domain}} ->
        "It has no PM yet, because #{Instances.name()} has no login for #{domain} projects."

      {:error, _reason} ->
        "Its PM could not be made on #{Instances.name()}."
    end
  end

  # A new lead may do what the project's lead on the asking machine may. Only its
  # first version takes this, so a later pick of the owner stays. Once they picked how agents run
  # here, the other machine brings no Run free.
  defp permit(agent, permission, actor) when permission in ["run_free", "ask"] do
    if permission == "ask" or not AskFirst.picked?(),
      do: Agents.update(actor, agent, %{permission: String.to_existing_atom(permission)}, 1)
  end

  defp permit(_agent, _unknown, _actor), do: :ok

  # With no repository to carry a board, the listed one whose folder has the
  # project's short name is its board. With two of them the owner has to say which.
  defp board(project, %{repo: nil}, actor) do
    %{slug: slug, domain: domain} = project
    here = Instances.name()
    named = &(&1.domain == domain and Path.basename(&1.path) == slug)

    with [] <- BoardLinks.for_project(project),
         {:named, [%{path: path}]} <- {:named, Enum.filter(Boards.entries(), named)},
         {:read, :ok} <- {:read, Boards.check_board(path)},
         {:ok, _} <- BoardLinks.link(project, path, by: actor) do
      "Its ticket board #{slug} on #{here} is linked."
    else
      [%{name: name} | _] ->
        "It has the ticket board #{name} on #{here} already."

      # A board of the other domain counts as none, and is not named.
      {:named, []} ->
        "No ticket board was linked: #{here} lists none for #{domain} named #{slug}."

      {:named, _several} ->
        "No ticket board was linked: #{here} lists several named #{slug}."

      {:read, _error} ->
        "Its ticket board #{slug} on #{here} could not be read."

      {:error, _reason} ->
        "Its ticket board #{slug} on #{here} could not be linked."
    end
  end

  defp board(project, %{repo: repo, domain: domain}, actor) do
    entry = Catalog.by_key(repo)
    path = project.workdir || (entry && entry.path)

    # The project's folder can hold another repository by now, or one of the other domain.
    with [] <- BoardLinks.for_project(project),
         path when is_binary(path) <- path || {:error, :no_board},
         {:ok, %{repo_key: ^repo, remote_owner: owner}} <- GitMeta.read(path),
         ^domain <- classified(path, owner),
         {:ok, board} <- Provision.attach(path),
         {:ok, _} <- Bw.add_board_path(actor, board, project.domain, watch_on_home: false),
         {:ok, _} <- BoardLinks.link(project, board, by: actor) do
      Catalog.refresh()
      Bw.Store.warm()
      nil
    else
      [_ | _] -> nil
      {:error, :no_board} -> "Its repository has no ticket board on #{Instances.name()}."
      _refused -> "Its ticket board could not be added on #{Instances.name()}."
    end
  end
end
