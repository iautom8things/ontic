defmodule OnticWeb.LinkedRepos do
  @moduledoc """
  The repositories of a linked machine that no project tracks yet, for Projects
  (ontic.web.project.req.linked_repos).

  `OnticWeb.Peer.RepoController` answers with `answer/1`, `sheet/2` and `run/2`, in the domains the
  link serves. `read/1`, `open/2` and `act/3` ask from the other side. A repository goes by a hash
  of its key, since the key of one without a remote names its folder. No path crosses.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Instances, Ontology, Paths, Projects, Repo, Repos}
  alias Ontic.Bw.Boards
  alias Ontic.Fleet.Remote
  alias Ontic.Ontology.{Fact, Node}
  alias Ontic.Projects.{Lead, LinkedFolder, Project, Repository}
  alias Ontic.Repos.{Catalog, Domain}
  alias OnticWeb.LinkedAsk
  alias OnticWeb.ProjectLive.Facts

  @what "repos"
  @fresh_ms to_timeout(second: 30)
  # A first scan can take a while, and the page asks again on Refresh.
  @scan_ms :ontic |> Application.compile_env(__MODULE__, []) |> Keyword.get(:scan_ms, 3_000)
  @gone "That repo is not there any more. Refresh the list."

  @type domains :: [:work | :personal]
  @type repo :: %{
          id: String.t(),
          instance: String.t(),
          name: String.t(),
          key: String.t() | nil,
          domain: :work | :personal,
          bw_listed?: boolean(),
          has_bw_board?: boolean()
        }
  @type refusal :: {:closed | :error, String.t()}

  ## The machine that answers

  @doc "The repositories here that no project tracks, the last active first, for a link that serves `domains`."
  @spec answer(domains()) :: map()
  def answer(domains) do
    _loaded_or_late = Catalog.ensure_loaded(@scan_ms)
    Repos.ensure_fresh(@fresh_ms)
    %{"repos" => for(entry <- open(domains), do: json(entry))}
  end

  @doc "One of them with what Ontic knows about it, or :none."
  @spec sheet(String.t(), domains()) :: {:ok, map()} | :none
  def sheet(id, domains) do
    with %{} = entry <- find(id, domains) do
      %{facts: facts, more: more} = known(entry.repo_key, one(domains))

      said =
        for fact <- facts,
            do: %{"ref" => fact.ref, "statement" => Paths.names_only(fact.statement)}

      {:ok, entry |> json() |> Map.merge(%{"facts" => said, "more" => more})}
    end
  end

  @doc "Makes one of them a project here, with its PM, as the buttons of its sheet do."
  @spec run(map(), domains()) :: {:ok, map()} | :none
  def run(%{"id" => id}, domains) do
    with %{} = entry <- find(id, domains) do
      with true <- LinkedFolder.clear?(entry.path, domains),
           {:ok, project} <- Repos.ensure_project(:owner, entry.repo_key) do
        {:ok, made(project, domains)}
      else
        false ->
          why =
            "That repo cannot be tracked over this link. Track it on #{Instances.name()} itself."

          {:ok, %{"refused" => why}}

        {:error, _why} ->
          {:ok, %{"refused" => "#{Instances.name()} could not track that repo."}}
      end
    end
  end

  def run(_params, _domains), do: :none

  defp made(project, domains) do
    ensured = Lead.ensure(:owner, project)
    # The machines linked here read their lists again.
    Phoenix.PubSub.broadcast(Ontic.PubSub, Agents.Presence.topic(), {:thread_changed, :lead})
    project = Projects.get(project.id, as: :owner)
    lead = Lead.chat_for(project, domains)

    %{
      "slug" => project.slug,
      "name" => project.name,
      "lead" => lead && %{"slug" => lead.slug, "name" => lead.name},
      "no_lead" => no_lead(ensured, one(domains))
    }
  end

  defp no_lead({:ok, _lead}, _only), do: nil

  defp no_lead({:error, {:no_allowed_profile, _domain}}, _only),
    do: "#{Instances.name()} has no login that can run it."

  defp no_lead({:error, {:led_elsewhere, machine}}, nil), do: "Its PM runs on #{machine}."
  defp no_lead({:error, {:led_elsewhere, _machine}}, _only), do: "Its PM runs on another machine."
  defp no_lead({:error, _why}, _only), do: "Making it failed."

  defp one(domains) do
    case Enum.uniq(domains) do
      [only] -> only
      _both -> nil
    end
  end

  defp find(id, domains), do: Enum.find(open(domains), :none, &(id(&1) == id))

  defp open(domains) do
    projects = Repo.all(from p in Project, select: map(p, [:repo_key, :workdir, :domain]))
    tracked = MapSet.new(projects, & &1.repo_key)
    only = one(domains)
    boards = if only, do: Boards.entries()

    # A project of the other domain can work in a folder without tracking its repository.
    shut =
      for %{workdir: "" <> _ = folder, domain: domain} <- projects,
          domain not in domains,
          into: MapSet.new(),
          do: Path.expand(folder)

    Repos.list()
    |> Enum.filter(fn entry ->
      entry.domain in domains and entry.repo_key not in tracked and entry.path not in shut and
        (only == nil or settled?(entry, only, boards))
    end)
    |> Enum.sort_by(&{active(&1), &1.repo_key}, :desc)
  end

  defp active(%{last_activity_at: %DateTime{} = at}), do: DateTime.to_unix(at)
  defp active(_unknown), do: 0

  # Checkouts of one repository can sit in both domains. Then the link gets none of it.
  defp settled?(entry, only, boards) do
    Enum.all?([entry.path | entry[:alternate_paths] || []], fn path ->
      {domain, _source} = Domain.classify(path, entry[:remote_owner], boards)
      domain == only
    end)
  end

  defp id(%{repo_key: key}),
    do: :sha256 |> :crypto.hash(key) |> Base.encode16(case: :lower) |> binary_part(0, 16)

  defp json(entry) do
    %{
      "id" => id(entry),
      "name" => entry.display_name,
      "key" => if(Repository.shared?(entry.repo_key), do: entry.repo_key),
      "domain" => entry.domain,
      "bw_listed" => entry[:bw_listed?] == true,
      "bw_board" => entry[:has_bw_board?] == true
    }
  end

  @doc "What Ontic here knows about the repository `key`, for `only` one domain or for both with nil."
  @spec known(String.t(), :work | :personal | nil) :: %{facts: [map()], more: non_neg_integer()}
  def known(key, only) do
    case Projects.repo_node(key) do
      nil ->
        %{facts: [], more: 0}

      node ->
        from(f in Fact,
          as: :fact,
          join: s in Node,
          as: :subject,
          on: s.id == f.subject_id,
          left_join: o in Node,
          as: :object,
          on: o.id == f.object_node_id,
          where: f.subject_id == ^node.id or f.object_node_id == ^node.id,
          where: is_nil(f.retired_at) and f.status != :replaced,
          order_by: [desc: f.inserted_at],
          preload: [:subject, :object_node]
        )
        |> Ontology.of_domain(only)
        |> Repo.all()
        |> Facts.brief()
    end
  end

  ## The machine the owner looks from

  @doc "The linked machines, each with nil when it sends its repositories or why it does not."
  @spec machines() :: [{String.t(), String.t() | nil}]
  def machines, do: LinkedAsk.machines(@what)

  @doc "The repositories of the machine `name` that no project there tracks."
  @spec read(String.t()) :: {:ok, [repo()]} | refusal()
  def read(name) do
    case LinkedAsk.get(name, "/peer/v1/operator/repos", [], wait: :long) do
      {:ok, %{"repos" => repos}} when is_list(repos) ->
        {:ok, for(json <- repos, repo = repo(json, name), do: repo)}

      other ->
        refused(other, name)
    end
  end

  @doc "One of them with the facts that machine holds about it."
  @spec open(String.t(), String.t()) :: {:ok, map()} | refusal()
  def open(name, id) do
    case LinkedAsk.get(name, "/peer/v1/operator/repos/#{URI.encode(id, &URI.char_unreserved?/1)}") do
      {:ok, %{"facts" => facts} = json} when is_list(facts) ->
        said =
          for %{"ref" => "" <> _ = ref, "statement" => "" <> _ = statement} <- facts,
              do: %{ref: ref, statement: statement}

        more = if is_integer(json["more"]), do: json["more"], else: 0
        {:ok, %{entry: repo(json, name), facts: said, more: more}}

      other ->
        refused(other, name)
    end
  end

  @doc """
  Has the machine `name` make the repository `id` a project with its PM: where the project and the
  chat of its PM stand here, and why there is no PM.
  """
  @spec act(String.t(), String.t()) ::
          {:ok,
           %{name: String.t(), path: String.t(), chat: String.t() | nil, no_pm: String.t() | nil}}
          | refusal()
  def act(name, id) do
    case LinkedAsk.post(name, "/peer/v1/operator/repos", %{"id" => id}, wait: :long) do
      {:ok, %{"slug" => "" <> _ = slug, "name" => "" <> _ = title} = json} ->
        chat =
          with %{"slug" => "" <> _ = lead} <- json["lead"], do: Remote.thread_path(name, lead)

        no_pm = if is_binary(json["no_lead"]), do: json["no_lead"]
        {:ok, %{name: title, path: Remote.project_path(name, slug), chat: chat, no_pm: no_pm}}

      {:error, :late} ->
        {:error, "#{name} did not answer in time. Try again. It does not make a second project."}

      other ->
        refused(other, name)
    end
  end

  defp repo(%{"id" => "" <> _ = id, "name" => "" <> _ = title, "domain" => domain} = json, name)
       when domain in ["work", "personal"] do
    %{
      id: id,
      instance: name,
      name: title,
      key: if(is_binary(json["key"]), do: json["key"]),
      domain: String.to_existing_atom(domain),
      bw_listed?: json["bw_listed"] == true,
      has_bw_board?: json["bw_board"] == true
    }
  end

  defp repo(_unknown, _name), do: nil

  defp refused({:ok, %{"refused" => "" <> _ = why}}, _name), do: {:error, why}
  defp refused({:ok, _unknown}, _name), do: {:error, "It answered in a way Ontic could not read."}
  defp refused({:error, {:refused, why}}, _name), do: {:closed, why}
  defp refused({:error, why}, name), do: {:error, LinkedAsk.unread(name, why, @what)}

  @doc "What a machine says of a repository it does not have or may not show."
  @spec gone() :: String.t()
  def gone, do: @gone
end
