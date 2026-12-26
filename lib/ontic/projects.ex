defmodule Ontic.Projects do
  @moduledoc """
  Projects, each with a node of kind project in the ontology and a home
  instance.

    * A project an agent creates is stored personal, whatever domain the call
      names, and opens one report item so the owner hears about it. The owner's
      projects keep the domain they pick.
    * `update/4` by an agent that moves a project from personal to work
      widens the domain rule, so the stored domain stays and the call writes
      one `field_change` hold and one pending item, answering
      `{:held, ...}`. Its other changes, a move from work to personal
      included, apply at once and open one `agent_changed` item that holds
      the fields' values before and after and offers Restore. The owner's
      changes apply at once.
    * Only the owner can allow work profiles for a personal project. Without
      that permission, a new lead and a move to personal must pass the domain rule.
    * A rename to a name another project's node holds is a changeset error
      on name. Attrs may have atom or string keys.

  Reads take `as:` like `Ontic.Ontology`: `{:agent, :work}` (the default)
  sees no personal project, `{:agent, :personal}` and `:owner` see all.
  """
  import Ecto.Query, only: [from: 2]
  import Ontic.Compat.LegacyOwner, only: [by_owner?: 1]
  import Ontic.Repo.Dialect, only: [current_change_id: 0]

  alias Ontic.{Agents, Autonomy, Domains, Instances, Ledger, Ontology, Pending, Repo}
  alias Ontic.Agents.{Agent, Version}
  alias Ontic.Ledger.Change
  alias Ontic.Mcpd.Sync, as: McpdSync
  alias Ontic.Ontology.{Impact, Node}
  alias Ontic.Projects.Project
  alias Ontic.Runtime.Gate.Rows, as: GateRows
  alias Ontic.Sessions.Session
  alias Ontic.Spaces.Space

  # The agent-writable text fields, screened before they are stored.
  @texts [:name, :slug, :workdir, :description]

  @doc """
  Creates a project and its node. Attributes: `name`, `slug` (default from
  the name), `domain`, `kind`, `workdir`, `handover_from`, `parent_id`
  and `spun_out_of_id`.
  """
  @spec create(Ledger.actor(), map()) :: {:ok, Project.t()} | {:error, term()}
  def create(actor, attrs) do
    changeset = create_changeset(actor, attrs)

    if changeset.valid? do
      Ledger.transact(
        actor,
        "Created project #{Ecto.Changeset.get_field(changeset, :name)}",
        fn change -> insert(actor, changeset, change.texts) end,
        texts: texts(changeset)
      )
      |> unwrap()
    else
      {:error, changeset}
    end
  end

  @doc false
  # Inserts a project and its node inside `change`'s transaction, for a
  # caller that composes it with other writes in one change. It stores the
  # text fields as given, so the caller screens any agent text first.
  @spec insert_in_tx(Ledger.Change.t(), Ledger.actor(), map()) ::
          {:ok, Project.t()} | {:error, term()}
  def insert_in_tx(%Change{}, actor, attrs) do
    changeset = create_changeset(actor, attrs)

    if changeset.valid?,
      do: insert(actor, changeset, raw_texts(changeset)),
      else: {:error, changeset}
  end

  defp create_changeset(actor, attrs) do
    attrs = normalize(attrs)
    attrs = Map.put_new_lazy(attrs, :slug, fn -> Project.slugify(attrs[:name]) end)

    attrs =
      if agent?(actor) and not Map.has_key?(attrs, :domain),
        do: Map.put(attrs, :domain, agent_domain(actor)),
        else: attrs

    %Project{home_instance_id: Instances.local!().id}
    |> Project.changeset(Map.delete(attrs, :lead_agent_id))
    |> work_profiles(actor, attrs)
    |> autonomy_change(actor, attrs)
    |> described_by(actor)
    |> free_folder()
  end

  # A new project under a slug another one had before never shares its folders.
  defp free_folder(changeset) do
    slug = Ecto.Changeset.get_field(changeset, :slug)

    if changeset.valid? and folder_taken?(slug) do
      folder =
        2
        |> Stream.iterate(&(&1 + 1))
        |> Stream.map(&"#{slug}-#{&1}")
        |> Enum.find(&(not folder_taken?(&1)))

      Ecto.Changeset.put_change(changeset, :folder, folder)
    else
      changeset
    end
  end

  defp folder_taken?(name),
    do: Repo.exists?(from p in Project, where: coalesce(p.folder, p.slug) == ^name)

  # When an agent creates a project without naming a domain, default to the
  # calling session's domain (or work on a work-only host, else personal).
  defp agent_domain({:agent, _agent_id, session_id, _turn}) when is_binary(session_id) do
    case Repo.one(from s in Session, where: s.id == ^session_id, select: s.domain) do
      domain when domain in [:work, :personal] -> domain
      _ -> default_agent_domain()
    end
  end

  defp agent_domain(_actor), do: default_agent_domain()

  defp default_agent_domain, do: if(Instances.work_default?(), do: :work, else: :personal)

  defp insert(actor, changeset, texts) do
    node_id = Ecto.UUID.generate(version: 7)

    with {:ok, project} <-
           changeset
           |> Ecto.Changeset.change(Map.put(Map.take(texts, @texts), :node_id, node_id))
           |> check_references(nil)
           |> Repo.insert(),
         {:ok, project} <- attach_node(project, node_id) do
      # Ontic's own model describes it (ontic.house.req.jobs).
      :ok = Ontic.House.project_created(project)

      if agent?(actor) do
        Pending.open!(actor, %{
          kind: :report,
          summary:
            "#{Pending.who(actor)} created the project #{project.name}. It starts #{project.domain}.",
          refs: %{"project_id" => project.id},
          project_id: project.id
        })
      end

      {:ok, project}
    end
  end

  # The project's node: a new one, or an unattached project node of the
  # same name, adopted.
  defp attach_node(project, node_id) do
    node =
      Ontology.insert_node!(%{
        id: node_id,
        kind_key: "project",
        name: project.name,
        domain: project.domain,
        project_id: project.id
      })

    if node.id == node_id, do: {:ok, project}, else: adopt_node(project, node.id)
  end

  defp adopt_node(project, node_id) do
    # Serialize adoption attempts that use different project slugs for this node.
    node = Repo.one!(from n in Node, where: n.id == ^node_id, lock: "FOR NO KEY UPDATE")

    cond do
      Repo.exists?(from p in Project, where: p.node_id == ^node.id and p.id != ^project.id) ->
        node_name_error(project, "already names another project")

      node.domain != project.domain and not owner_change?() ->
        node_name_error(
          project,
          "is already used in another domain. Ask #{Ontic.Identity.display_name()} to create the project."
        )

      true ->
        node
        |> Ecto.Changeset.change(
          project_id: project.id,
          domain: project.domain,
          name: project.name
        )
        |> Repo.update!()

        {:ok, project |> Ecto.Changeset.change(node_id: node.id) |> Repo.update!()}
    end
  end

  defp owner_change? do
    Repo.exists?(
      from c in Change,
        where: c.id == current_change_id(),
        where: by_owner?(c.actor_kind)
    )
  end

  defp node_name_error(project, message) do
    {:error, project |> Ecto.Changeset.change() |> Ecto.Changeset.add_error(:name, message)}
  end

  @doc """
  Updates a project's default autonomy grants. Owner-only: agents cannot
  self-grant or edit autonomy. Refreshes live session gate rows and triggers
  an immediate `mcpd` session sync so changes take effect on running sessions.
  """
  @spec update_autonomy(Project.t() | String.t(), map()) ::
          {:ok, Project.t()} | {:error, term()}
  def update_autonomy(project, autonomy)
      when is_struct(project, Project) or is_binary(project),
      do: update_autonomy(:owner, project, autonomy)

  @doc "Owner-only variant of `update_autonomy/2` taking an explicit ledger actor."
  @spec update_autonomy(Ledger.actor(), Project.t() | String.t(), map()) ::
          {:ok, Project.t()} | {:error, term()}
  def update_autonomy(actor, project, autonomy) do
    if owner?(actor) do
      case Autonomy.validate(autonomy) do
        {:ok, normalized} -> update(actor, project, %{autonomy: normalized})
        {:error, reason} -> {:error, reason}
      end
    else
      {:error, :owner_only}
    end
  end

  @doc """
  Updates a project as `actor`. Returns `{:ok, project}` or `{:error, reason}`.
  Option `:item` settles that pending item in the same change (Restore on an
  `agent_changed` item). Updating `:autonomy` is owner-only and refreshes
  running sessions immediately.
  """
  @spec update(Ledger.actor(), Project.t() | String.t(), map(), keyword()) ::
          {:ok, Project.t()} | {:held, map()} | {:error, term()}
  def update(actor, project, attrs, opts \\ []) do
    project = reload(project)

    case prepare(actor, project, attrs, opts) do
      {:write, changeset, held?} ->
        autonomy_changed? = Map.has_key?(changeset.changes, :autonomy)

        result =
          Ledger.transact(
            actor,
            "Updated project #{project.name}",
            fn change -> write(change, actor, project, changeset, held?, opts) end,
            texts: Map.merge(texts(changeset), hold_texts(held?, project))
          )
          |> unwrap()
          |> case do
            {:ok, {:held, held}} -> {:held, held}
            other -> other
          end

        case result do
          {:ok, %Project{} = updated} when autonomy_changed? ->
            GateRows.refresh_for_project(updated)
            McpdSync.trigger()
            {:ok, updated}

          other ->
            other
        end

      other ->
        other
    end
  end

  @doc false
  # `update/4` inside `change`'s transaction, for a caller that composes it
  # with other writes in one change. It stores the text fields as given, so
  # the caller screens any agent text first.
  @spec update_in_tx(Ledger.Change.t(), Ledger.actor(), Project.t(), map()) ::
          {:ok, Project.t()} | {:held, map()} | {:error, term()}
  def update_in_tx(%Change{} = change, actor, %Project{} = project, attrs) do
    project = reload(project)

    case prepare(actor, project, attrs, []) do
      {:write, changeset, held?} ->
        change = %{
          change
          | texts: Map.merge(raw_texts(changeset), raw_hold_texts(held?, project))
        }

        case write(change, actor, project, changeset, held?, []) do
          {:ok, {:held, held}} -> {:held, held}
          other -> other
        end

      other ->
        other
    end
  end

  # The changeset to write and whether it waits as a hold, or the answer
  # when there is nothing to write.
  defp prepare(actor, project, attrs, opts) do
    attrs = normalize(attrs)

    changeset =
      project
      |> Project.changeset(attrs)
      |> lock_repo_workdir(actor, project)
      |> lock_shared_slug(actor, project)
      |> keep_folder(project)
      |> described_by(actor)

    to = Ecto.Changeset.get_change(changeset, :domain)
    held? = false

    changeset =
      changeset
      |> Project.leave_space()
      |> work_profiles(actor, attrs)
      |> autonomy_change(actor, attrs)

    checks_rule? =
      Ecto.Changeset.get_field(changeset, :domain) == :personal and
        Ecto.Changeset.get_field(changeset, :allow_work_profiles) != true and
        (to == :personal or Map.has_key?(changeset.changes, :lead_agent_id))

    cond do
      not changeset.valid? ->
        {:error, changeset}

      reason =
          checks_rule? &&
            personal_refusal(project, Ecto.Changeset.get_field(changeset, :lead_agent_id)) ->
        {:error, {:domain_rule, reason}}

      changeset.changes == %{} and not held? and opts[:item] == nil ->
        {:ok, project}

      true ->
        {:write, changeset, held?}
    end
  end

  defp work_profiles(changeset, actor, attrs) do
    cond do
      Ecto.Changeset.get_field(changeset, :domain) == :work ->
        Ecto.Changeset.put_change(changeset, :allow_work_profiles, false)

      not Map.has_key?(attrs, :allow_work_profiles) ->
        changeset

      owner?(actor) ->
        changeset
        |> Ecto.Changeset.cast(attrs, [:allow_work_profiles])
        |> Ecto.Changeset.validate_required([:allow_work_profiles])

      true ->
        Ecto.Changeset.add_error(
          changeset,
          :allow_work_profiles,
          "Only the owner can change this"
        )
    end
  end

  defp autonomy_change(changeset, actor, attrs) do
    cond do
      not Map.has_key?(attrs, :autonomy) ->
        changeset

      not owner?(actor) ->
        Ecto.Changeset.add_error(changeset, :autonomy, "Only the owner can change autonomy")

      true ->
        case Autonomy.validate(attrs[:autonomy]) do
          {:ok, normalized} ->
            if normalized == (changeset.data.autonomy || %{}),
              do: changeset,
              else: Ecto.Changeset.put_change(changeset, :autonomy, normalized)

          {:error, reason} ->
            Ecto.Changeset.add_error(changeset, :autonomy, reason)
        end
    end
  end

  defp owner?(:owner), do: true
  defp owner?({:owner, _}), do: true
  defp owner?(_actor), do: false

  # A configured board resolves by slug, even before a project claims it.
  defp lock_shared_slug(changeset, actor, %Project{allow_work_profiles: true}) do
    if agent?(actor) and Ecto.Changeset.changed?(changeset, :slug),
      do:
        Ecto.Changeset.add_error(
          changeset,
          :slug,
          "only the owner can change a shared project's slug"
        ),
      else: changeset
  end

  defp lock_shared_slug(changeset, _, _), do: changeset

  # A new slug moves no file: the project keeps its folders under their name,
  # so stored paths and sessions that ran there still find them.
  defp keep_folder(changeset, project) do
    if Ecto.Changeset.changed?(changeset, :slug),
      do: Ecto.Changeset.put_change(changeset, :folder, Project.folder(project)),
      else: changeset
  end

  # A repo project's working folder is its git checkout, so only the owner
  # moves it (ontic.domains.req.other_fields_act).
  defp lock_repo_workdir(changeset, actor, %Project{repo_key: key, allow_work_profiles: shared})
       when is_binary(key) or shared do
    if agent?(actor) and Map.has_key?(changeset.changes, :workdir),
      do:
        Ecto.Changeset.add_error(
          changeset,
          :workdir,
          "is the repo's checkout. Only #{Ontic.Identity.display_name()} can change it"
        ),
      else: changeset
  end

  defp lock_repo_workdir(changeset, _actor, _project), do: changeset

  # A description records who wrote it (ontic.house.req.sources), so Ontic's
  # own model never rewrites the owner's or an agent's.
  defp described_by(changeset, actor) do
    if Map.has_key?(changeset.changes, :description) do
      changeset
      |> Ecto.Changeset.put_change(:description_source, description_source(actor))
      |> Ecto.Changeset.put_change(:described_at, DateTime.utc_now())
    else
      changeset
    end
  end

  defp description_source(:owner), do: :manual
  defp description_source({:owner, _}), do: :manual
  defp description_source({:system, :house}), do: :ontic
  defp description_source(_actor), do: :agent

  defp write(change, actor, project, changeset, held?, opts) do
    # Decision inserts take the owner lock before the project FK lock.
    # A slug change can take a conflicting row lock in the same update.
    previous =
      if Enum.any?([:domain, :allow_work_profiles], &Ecto.Changeset.changed?(changeset, &1)) do
        Ontology.lock_decision_domains!(project.id)
        Repo.get!(Project, project.id)
      end

    with :ok <- Pending.lock_open(opts[:item]),
         {:ok, updated} <-
           changeset
           |> Ecto.Changeset.change(Map.take(change.texts, @texts))
           |> check_references(previous)
           |> Repo.update(),
         :ok <- sync_node(updated, changeset) do
      if previous, do: Impact.project_changed(previous, updated, change.id)
      fields = changed_fields(changeset)

      if agent?(actor) and fields != [] do
        Pending.open!(actor, %{
          kind: :agent_changed,
          summary: changed_summary(actor, project, updated, fields),
          refs: %{
            "project_id" => updated.id,
            "fields" => Enum.map(fields, &Atom.to_string/1),
            "from" => values(project, fields),
            "to" => values(updated, fields)
          },
          offers: ["restore"],
          project_id: updated.id
        })
      end

      if (item = opts[:item]) && not held?,
        do: Pending.settle!(change, item, "Restored #{updated.name} as it was.")

      if held? do
        held =
          Domains.hold!(actor, %{
            target: change.texts.hold_target,
            payload: change.texts.hold_payload,
            project_id: updated.id,
            summary: "#{Pending.who(actor)} asks to move #{updated.name} from personal to work."
          })

        {:ok,
         {:held,
          held |> Map.put(:project, updated) |> Map.put(:message, Domains.held_message(held.hold))}}
      else
        {:ok, updated}
      end
    end
  end

  # `previous` is the row as it stands when the domain changes, so a space it
  # joined since the changeset was made is checked too.
  defp check_references(changeset, previous) do
    domain = Ecto.Changeset.get_field(changeset, :domain)
    space_id = Ecto.Changeset.get_change(changeset, :space_id, previous && previous.space_id)

    changeset
    |> Repo.check_reference(
      :repo_node_id,
      Node,
      Ecto.Changeset.get_change(changeset, :repo_node_id)
    )
    |> Repo.check_reference(:space_id, from(s in Space, where: s.domain == ^domain), space_id)
  end

  @labels %{
    name: "name",
    slug: "slug",
    kind: "kind",
    domain: "domain",
    workdir: "workdir",
    lead_agent_id: "lead agent",
    parent_id: "parent",
    spun_out_of_id: "origin",
    handover_from: "handover",
    description: "description"
  }

  defp changed_fields(changeset),
    do:
      for(field <- Map.keys(@labels), Map.has_key?(changeset.changes, field), do: field)
      |> Enum.sort()

  defp changed_summary(actor, %Project{domain: :work}, %Project{domain: :personal} = updated, [
         :domain
       ]),
       do: "#{Pending.who(actor)} moved #{updated.name} from work to personal."

  defp changed_summary(actor, project, _updated, fields) do
    labels =
      case Enum.map(fields, &Map.fetch!(@labels, &1)) do
        [one] -> one
        many -> Enum.join(Enum.drop(many, -1), ", ") <> " and " <> List.last(many)
      end

    "#{Pending.who(actor)} changed #{project.name}'s #{labels}."
  end

  defp values(project, fields) do
    Map.new(fields, fn field ->
      value = Map.fetch!(project, field)

      {Atom.to_string(field),
       if(is_atom(value) and value != nil, do: Atom.to_string(value), else: value)}
    end)
  end

  # The project's node follows its name and domain. A name another project's
  # node already holds is a changeset error on name, never a raise.
  defp sync_node(project, changeset) do
    with :ok <- sync_project_node(project, changeset) do
      if Ecto.Changeset.changed?(changeset, :domain), do: sync_node_domains(project)
      :ok
    end
  end

  defp sync_project_node(%Project{node_id: nil}, _changeset), do: :ok

  defp sync_project_node(project, changeset) do
    node = Repo.get!(Node, project.node_id)
    wanted = %{name: project.name, name_key: Node.normalize(project.name), domain: project.domain}

    cond do
      Map.take(node, Map.keys(wanted)) == wanted ->
        :ok

      Ontology.node_named(node.kind_key, project.name,
        domain: project.domain,
        aliases: false,
        except: node.id
      ) ->
        {:error, Ecto.Changeset.add_error(changeset, :name, "already names another project")}

      true ->
        node |> Ecto.Changeset.change(wanted) |> Repo.update!()
        :ok
    end
  end

  @doc false
  def sync_node_domains(%Project{} = project) do
    repo_node_ids = List.wrap(project.repo_node_id)

    owned =
      from n in Node,
        where: n.project_id == ^project.id and (is_nil(n.retired_at) or n.id in ^repo_node_ids)

    nodes =
      case project.node_id do
        nil -> owned
        id -> from n in owned, or_where: n.id == ^id
      end

    Repo.update_all(
      from(n in nodes, where: n.domain != ^project.domain),
      set: [domain: project.domain, updated_at: DateTime.utc_now()]
    )

    :ok
  end

  # The project's agents, its lead agent and its open threads that run on a
  # work profile, as a refusal.
  defp personal_refusal(project, lead_agent_id) do
    agents = Agents.of_project(project.id)

    lead =
      if lead_agent_id && not Enum.any?(agents, &(&1.agent.id == lead_agent_id)) do
        case Agents.get(lead_agent_id) do
          nil -> []
          agent -> [%{agent: agent, version: Agents.current_version(agent)}]
        end
      else
        []
      end

    agent_blockers =
      for %{agent: agent, version: version} <- agents ++ lead,
          Domains.domain_of({version.harness, version.profile}) == :work,
          do:
            "#{agent.name} runs on #{Domains.label_profile({version.harness, version.profile})}."

    case agent_blockers ++ thread_blockers(project) do
      [] -> nil
      blockers -> Enum.join([Domains.rule() | blockers], " ")
    end
  end

  # Each open thread on a work profile, then the way out.
  defp thread_blockers(project) do
    threads =
      for {title, harness, profile} <-
            Repo.all(
              from t in Ontic.Threads.Thread,
                where: t.project_id == ^project.id and is_nil(t.archived_at),
                order_by: [asc: t.inserted_at],
                select: {t.title, t.harness, t.profile}
            ),
          Domains.domain_of({harness, profile}) == :work,
          do: "#{thread_name(title)} runs on #{Domains.label_profile({harness, profile})}."

    case threads do
      [] -> []
      [_one] -> threads ++ ["Archive that thread or switch it to a personal profile first."]
      _many -> threads ++ ["Archive those threads or switch them to a personal profile first."]
    end
  end

  defp thread_name(nil), do: "An untitled thread"
  defp thread_name(title), do: ~s(The thread "#{title}")

  @doc """
  The owner's one tap for a work repo project whose bw board they made
  personal: moves the project, the nodes it owns and every agent of it
  that runs on a work profile to personal, in one change. Each such
  agent, its lead included, saves a new version on the runtime
  `Ontic.Domains.default_runtime/1` picks for personal. A host with no
  personal profile answers `{:error, {:no_allowed_profile, :personal}}`
  with nothing written. Anyone but the owner is refused.
  """
  @spec align_personal(Ledger.actor(), Project.t() | String.t()) ::
          {:ok, Project.t()} | {:error, term()}
  def align_personal(:owner, project) do
    project = reload(project)

    with {:ok, runtime} <- Domains.default_runtime(:personal) do
      :owner
      |> Ledger.transact("Moved #{project.name} and its agents to personal", fn change ->
        # The lock Ontic.Projects.Lead takes, so no new lead lands on work mid-move.
        Repo.advisory_lock!("project_lead:" <> project.id)
        project = reload(project)
        Enum.each(work_agents(project), &move_agent!(change, &1, runtime))
        update_in_tx(change, :owner, project, %{domain: :personal})
      end)
      |> unwrap()
    end
  end

  def align_personal(_actor, _project), do: {:error, :owner_only}

  @doc """
  Whether `project` is a work repo project whose lead agent runs on a work
  profile while its board, `board_domain`, is personal: the state
  `align_personal/2` fixes.
  """
  @spec misaligned?(Project.t(), Agent.t() | nil, atom() | nil) :: boolean()
  def misaligned?(%Project{repo_key: key, domain: :work}, %Agent{} = lead, :personal)
      when is_binary(key) do
    version = Agents.current_version(lead)
    Domains.domain_of({version.harness, version.profile}) == :work
  end

  def misaligned?(_project, _lead, _board_domain), do: false

  defp work_agents(project) do
    agents = Agents.of_project(project.id)

    lead =
      with id when is_binary(id) <- project.lead_agent_id,
           false <- Enum.any?(agents, &(&1.agent.id == id)),
           %Agent{} = agent <- Agents.get(id) do
        [%{agent: agent, version: Agents.current_version(agent)}]
      else
        _ -> []
      end

    for %{version: version} = row <- agents ++ lead,
        Domains.domain_of({version.harness, version.profile}) == :work,
        do: row
  end

  # The agent's next version on `runtime`, with the rest of its definition.
  defp move_agent!(change, %{agent: agent, version: current}, runtime) do
    version =
      %Version{agent_id: agent.id, n: agent.version + 1}
      |> Version.changeset(Map.merge(Version.definition(current), runtime))
      |> Ecto.Changeset.change(change_id: change.id)
      |> Repo.insert!()

    agent |> Ecto.Changeset.change(version: version.n) |> Repo.update!()
  end

  @doc """
  The live repo node that stands for `repo_key`, in either domain, if one
  does: for reading what the ontology already holds about a repo before
  it is tracked.
  """
  @spec repo_node(String.t()) :: Node.t() | nil
  def repo_node(repo_key) when is_binary(repo_key) do
    Repo.one(
      from n in Node,
        where:
          n.kind_key == "repo" and is_nil(n.retired_at) and
            fragment("?->>'repo_key'", n.props) == ^repo_key,
        order_by: [asc: n.inserted_at],
        limit: 1
    )
  end

  @doc """
  Archives a project so it leaves default lists and the sidebar while keeping
  its facts, threads and history intact. Owner-only.
  """
  @spec archive(Ledger.actor(), Project.t() | String.t()) ::
          {:ok, Project.t()} | {:error, term()}
  def archive(actor, project) do
    if owner?(actor) do
      case fetch_for_archive(project) do
        nil ->
          {:error, :not_found}

        %Project{archived_at: %DateTime{}} = existing ->
          {:ok, existing}

        %Project{} = existing ->
          Ledger.transact(actor, "Archived project #{existing.name}", fn _change ->
            existing
            |> Ecto.Changeset.change(archived_at: DateTime.utc_now(), rail_pinned: false)
            |> Repo.update()
          end)
          |> unwrap()
      end
    else
      {:error, :owner_only}
    end
  end

  @doc """
  Restores an archived project to active lists. Owner-only.
  """
  @spec unarchive(Ledger.actor(), Project.t() | String.t()) ::
          {:ok, Project.t()} | {:error, term()}
  def unarchive(actor, project) do
    if owner?(actor) do
      case fetch_for_archive(project) do
        nil ->
          {:error, :not_found}

        %Project{archived_at: nil} = existing ->
          {:ok, existing}

        %Project{} = existing ->
          Ledger.transact(actor, "Restored project #{existing.name}", fn _change ->
            existing
            |> Ecto.Changeset.change(archived_at: nil)
            |> Repo.update()
          end)
          |> unwrap()
      end
    else
      {:error, :owner_only}
    end
  end

  defp fetch_for_archive(%Project{id: id}), do: Repo.get(Project, id)

  defp fetch_for_archive(id_or_slug) when is_binary(id_or_slug),
    do: get_by_id_or_slug(id_or_slug, as: :owner)

  defp fetch_for_archive(_), do: nil

  @doc """
  Projects `as:` may see, in the order they were made. Archived projects are
  filtered out by default; pass `include_archived: true` to include them.
  """
  @spec list(keyword()) :: [Project.t()]
  def list(opts \\ []) do
    from(p in Project, order_by: [asc: p.inserted_at])
    |> maybe_exclude_archived(opts)
    |> scoped(opts)
    |> Repo.all()
  end

  defp maybe_exclude_archived(query, opts) do
    if Keyword.get(opts, :include_archived, false),
      do: query,
      else: from(p in query, where: is_nil(p.archived_at))
  end

  @doc "A project by textual UUID or slug, if `as:` may see it."
  @spec get_by_id_or_slug(String.t(), keyword()) :: Project.t() | nil
  def get_by_id_or_slug(key, opts) do
    case Ontic.UUID.cast_text(key) do
      {:ok, id} -> get(id, opts)
      :error -> get_by_slug(key, opts)
    end
  end

  @doc "A project by slug, if `as:` may see it."
  @spec get_by_slug(String.t(), keyword()) :: Project.t() | nil
  def get_by_slug(slug, opts \\ []) do
    from(p in Project, where: p.slug == ^slug) |> scoped(opts) |> Repo.one()
  end

  @doc "A project by id, if `as:` may see it."
  @spec get(String.t(), keyword()) :: Project.t() | nil
  def get(id, opts \\ []) do
    from(p in Project, where: p.id == ^id) |> scoped(opts) |> Repo.one()
  end

  @doc """
  The ids of the nodes that stand for a project: its own node and the repo
  node it points at, the ones present. Every read of a project's facts
  takes a fact about either.
  """
  @spec node_ids(Project.t()) :: [Ecto.UUID.t()]
  def node_ids(%Project{node_id: node_id, repo_node_id: repo_node_id}),
    do: Enum.reject([node_id, repo_node_id], &is_nil/1)

  defp scoped(query, opts) do
    case Keyword.get(opts, :as, {:agent, :work}) do
      {:agent, :work, id} ->
        from p in query, where: p.domain == :work or (p.id == ^id and p.allow_work_profiles)

      {:agent, :work} ->
        from p in query, where: p.domain == :work

      _all ->
        query
    end
  end

  defp reload(%Project{id: id}), do: Repo.get!(Project, id)
  defp reload(id) when is_binary(id), do: Repo.get!(Project, id)

  defp texts(changeset) do
    for field <- @texts,
        Map.has_key?(changeset.changes, field),
        into: %{},
        do: {field, {Project, field, Ecto.Changeset.get_change(changeset, field)}}
  end

  defp raw_texts(changeset),
    do: Map.new(texts(changeset), fn {k, {_s, _f, text}} -> {k, text} end)

  defp raw_hold_texts(held?, project),
    do: Map.new(hold_texts(held?, project), fn {k, {_s, _f, text}} -> {k, text} end)

  defp hold_texts(false, _project), do: %{}

  defp hold_texts(true, project) do
    %{
      hold_target: {Ontic.Holds.Hold, :target, project.name},
      hold_payload:
        {Ontic.Holds.Hold, :payload,
         %{
           "table" => "projects",
           "id" => project.id,
           "field" => "domain",
           "from" => "personal",
           "to" => "work"
         }}
    }
  end

  @attrs [
    :name,
    :slug,
    :description,
    :domain,
    :kind,
    :workdir,
    :repo_key,
    :repo_node_id,
    :allow_work_profiles,
    :rail_pinned,
    :handover_from,
    :parent_id,
    :spun_out_of_id,
    :lead_agent_id,
    :autonomy
  ]

  # Attrs with atom keys, from a form's or a tool's string keys; only the
  # project's own fields become atoms.
  defp normalize(attrs) do
    Enum.reduce(attrs, %{}, fn
      {key, value}, acc when is_atom(key) ->
        Map.put(acc, key, value)

      {key, value}, acc when is_binary(key) ->
        case Enum.find(@attrs, &(Atom.to_string(&1) == key)) do
          nil -> acc
          field -> Map.put(acc, field, value)
        end
    end)
  end

  defp agent?({:agent, _agent, _session, _turn}), do: true
  defp agent?(_actor), do: false

  defp unwrap({:ok, {_change, result}}), do: {:ok, result}
  defp unwrap({:error, _reason} = error), do: error
end
