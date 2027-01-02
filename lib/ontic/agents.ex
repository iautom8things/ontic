defmodule Ontic.Agents do
  @moduledoc """
  Agent definitions with immutable versions.

  An agent is an `agents` row (slug, name, kind, project or none, current
  version number); its definition (instructions, tools, skills, mcpd mounts,
  built-in tools, harness, model, effort, profile, permission) lives in
  `agent_versions`. Every save, whether `create/2`, `update/5` or
  `restore_version/5`, inserts one version numbered one above the current
  and points the agent at it, inside one ledger change whose id the version
  records. Postgres refuses UPDATE and DELETE on `agent_versions`.

    * `update/5` and `restore_version/5` take `expected_version`. A stale
      call writes nothing and answers `{:error, {:stale, current}}`. A restore
      whose pending item has already settled answers `{:error, :settled}`.
    * Restore of vK writes vN+1 equal to vK and passes the same checks.
    * The owner saves any profile. An agent's save that would move a personal
      project, or no project, to a work profile the owner did not pick is
      refused with the reason and writes nothing (`Ontic.Domains.agent_refusal/3`).
    * An agent's save applies at once and opens one `agent_changed` item
      naming the agent and the fields, which offers Restore to the version
      before it. The owner's saves open nothing.
    * A new chat agent's row stores its icon pick (`Ontic.Agents.Icon`),
      taken against the chat agents there are as it is inserted
      (`Ontic.Agents.Agent.changeset/2`), so the pick never moves later.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Autonomy, Domains, Ledger, Pending, Repo, StartModels}
  alias Ontic.Agents.{Agent, Icon, Rest, Version}
  alias Ontic.Domains.ProfileDomain
  alias Ontic.Harness.Models
  alias Ontic.Mcp.Mounts
  alias Ontic.Mcpd.Sync, as: McpdSync
  alias Ontic.OwnServers.Allowances
  alias Ontic.Projects.Project
  alias Ontic.Runtime.Gate.Rows, as: GateRows
  alias Ontic.Safety.AskFirst

  @type result :: %{agent: Agent.t(), version: Version.t(), item: Pending.Item.t() | nil}

  @protected_slugs ~w(
    worker
    worker-template
    helper
    project-manager
    backfill-extractor
  )

  @labels %{
    instructions: "instructions",
    tools: "tools",
    tools_off: "tools switched off",
    skills: "skills",
    mcpd_mounts: "mcpd mounts",
    builtin_tools: "built-in tools",
    harness: "harness",
    model: "model",
    effort: "effort",
    profile: "profile",
    permission: "permission",
    autonomy: "autonomy",
    blueprint_role: "blueprint role",
    default_instance: "default instance",
    name: "name",
    project_id: "project"
  }

  @doc """
  Creates an agent at v1. Attributes: `slug`, `name`, `kind` (chat,
  worker_template or system), `project_id`, and the definition fields. Any
  other kind, harness or permission is a changeset error, and nothing is
  written.
  """
  @spec create(Ledger.actor(), map()) :: {:ok, result()} | {:error, term()}
  def create(actor, attrs) do
    with {:ok, agent_cs, version_cs} <- prepare_create(actor, attrs) do
      Ledger.transact(
        actor,
        "Created agent #{Ecto.Changeset.get_field(agent_cs, :name)}",
        fn change -> insert(change, actor, agent_cs, version_cs, change.texts) end,
        texts: Map.merge(texts(Agent, agent_cs), texts(Version, version_cs))
      )
      |> unwrap()
    end
  end

  @doc false
  # Creates an agent at v1 inside `change`'s transaction, for a caller that
  # composes it with other writes in one change, as `create/2` does. It
  # stores the text fields as given, so the caller screens any agent text
  # first.
  @spec insert_in_tx(Ledger.Change.t(), Ledger.actor(), map()) ::
          {:ok, result()} | {:error, term()}
  def insert_in_tx(%Ledger.Change{} = change, actor, attrs) do
    with {:ok, agent_cs, version_cs} <- prepare_create(actor, attrs) do
      raw =
        for {key, {_schema, _field, value}} <-
              Map.merge(texts(Agent, agent_cs), texts(Version, version_cs)),
            into: %{},
            do: {key, value}

      insert(change, actor, agent_cs, version_cs, raw)
    end
  end

  defp prepare_create(actor, attrs) do
    attrs = attrs |> normalize() |> Map.put_new(:tools_off, [])

    with :ok <- check_autonomy_actor(actor, attrs, nil) do
      agent_cs = Agent.changeset(%Agent{version: 1}, attrs)

      version_cs =
        %Version{n: 1}
        |> Version.changeset(attrs)
        |> validate_template_placeholders(agent_cs)

      # An agent that somebody made chose its login and model with it. Ontic says when it did.
      follows? = Map.get(attrs, :follows_pick, not StartModels.by_hand?(actor))
      agent_cs = Ecto.Changeset.change(agent_cs, follows_pick: follows?)

      with :ok <- valid(agent_cs),
           :ok <- valid(version_cs),
           do: {:ok, agent_cs, version_cs}
    end
  end

  defp insert(change, actor, agent_cs, version_cs, texts) do
    with {:ok, version_cs} <- check_profile(actor, agent_cs, version_cs, nil),
         {:ok, agent} <-
           agent_cs |> Ecto.Changeset.change(take(texts, Agent)) |> Repo.insert() do
      version = insert_version!(%{change | texts: texts}, agent, version_cs)

      item =
        if agent?(actor) do
          Pending.open!(actor, %{
            kind: :report,
            summary:
              "#{Pending.who(actor)} created the agent #{agent.name}. " <>
                runs(version, Domains.label_profile({version.harness, version.profile})),
            refs: %{"agent_id" => agent.id},
            project_id: agent.project_id
          })
        end

      {:ok, %{agent: agent, version: version, item: item}}
    end
  end

  @doc """
  Updates an agent's per-agent autonomy overrides as a new ledger-versioned
  `agent_versions` row. Owner-only: agents cannot self-grant or mutate
  autonomy. Refreshes live session gate rows and triggers `mcpd` sync.
  """
  @spec update_autonomy(Agent.t() | String.t(), map()) :: {:ok, result()} | {:error, term()}
  def update_autonomy(agent, autonomy) when is_struct(agent, Agent) or is_binary(agent),
    do: update_autonomy(:owner, agent, autonomy)

  @doc "Owner-only variant of `update_autonomy/2` taking an explicit ledger actor."
  @spec update_autonomy(Ledger.actor(), Agent.t() | String.t(), map()) ::
          {:ok, result()} | {:error, term()}
  def update_autonomy(actor, agent, autonomy) do
    if owner?(actor) do
      agent = fetch!(agent)

      case Autonomy.validate(autonomy) do
        {:ok, normalized} ->
          current = current_version(agent)

          if normalized == (current.autonomy || %{}) do
            {:ok, %{agent: agent, version: current, item: nil}}
          else
            update(actor, agent, %{autonomy: normalized}, agent.version)
          end

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:error, :owner_only}
    end
  end

  @doc """
  Saves a new version of `agent` (a struct, id or slug) from `attrs` over
  its current definition, when the agent is still at `expected_version`.
  `name` and `project_id` update the agent row. A move to another harness
  that names no effort keeps the current effort when the new harness takes
  it and drops it to the harness's default otherwise. A save that changes
  nothing answers `{:error, :no_change}`. Option `:item` settles a pending
  item in the same change. `by_hand: false` says that Ontic chose the login, as on a retry after a
  limit, so the agent goes on following the owner's pick for new threads.
  """
  @spec update(Ledger.actor(), Agent.t() | String.t(), map(), pos_integer(), keyword()) ::
          {:ok, result()} | {:error, term()}
  def update(actor, agent, attrs, expected_version, opts \\ []) do
    save(actor, agent, normalize(attrs), expected_version, opts, nil)
  end

  # A harness move that names no effort carries the current one over when
  # the new harness takes it.
  defp carry_effort(%{harness: harness} = attrs, current) when not is_map_key(attrs, :effort) do
    case Enum.find(Models.harnesses(), &(&1 == harness or Atom.to_string(&1) == harness)) do
      key when key not in [nil, current.harness] ->
        Map.put(attrs, :effort, Models.keep_effort(key, current.effort))

      _same_or_unknown ->
        attrs
    end
  end

  defp carry_effort(attrs, _current), do: attrs

  @doc """
  Restores version `k`: writes the next version with vK's definition, when
  the agent is still at `expected_version`. Versions vK to vN stay as they
  are. An agent's restore keeps the autonomy of today, and its permission too once the owner picked
  how agents run or while an agent that asks may not start a free one. Option `:agent_attrs` puts back the agent row's name and project too,
  which versions do not hold.
  """
  @spec restore_version(
          Ledger.actor(),
          Agent.t() | String.t(),
          pos_integer(),
          pos_integer(),
          keyword()
        ) ::
          {:ok, result()} | {:error, term()}
  def restore_version(actor, agent, k, expected_version, opts \\ []) do
    agent = fetch!(agent)

    case Repo.get_by(Version, agent_id: agent.id, n: k) do
      nil ->
        {:error, {:no_version, k}}

      old ->
        definition = %{Version.definition(old) | tools_off: tools_off(old)}
        definition = if agent?(actor), do: Map.drop(definition, kept()), else: definition

        attrs = Map.merge(definition, normalize(opts[:agent_attrs] || %{}))
        save(actor, agent, attrs, expected_version, opts, k)
    end
  end

  defp kept do
    if AskFirst.picked?() or not AskFirst.starts_free?(),
      do: [:autonomy, :permission],
      else: [:autonomy]
  end

  defp save(actor, agent, attrs, expected_version, opts, restores) do
    agent = fetch!(agent)
    current = current_version(agent)
    current = %{current | tools_off: tools_off(current)}
    attrs = switch_off(attrs, current)

    with :ok <- check_autonomy_actor(actor, attrs, current) do
      agent_cs = Agent.changeset(agent, Map.take(attrs, [:name, :project_id]))

      version_cs =
        %Version{agent_id: agent.id, n: agent.version + 1}
        |> Version.changeset(
          Map.merge(
            Version.definition(current),
            attrs |> carry_effort(current) |> Map.take(Version.definition())
          )
        )
        |> validate_template_placeholders(agent_cs)

      changed = changed_fields(agent_cs, version_cs, current)

      with :ok <- check_version(agent, expected_version, opts[:item]),
           :ok <- valid(agent_cs),
           :ok <- valid(version_cs),
           :ok <- if(changed == [] and restores == nil, do: {:error, :no_change}, else: :ok) do
        texts = Map.merge(texts(Agent, agent_cs), texts(Version, version_cs))

        reason =
          if restores,
            do: "Restored v#{restores}",
            else: "Changed #{labels(changed)}"

        ledger_opts =
          [texts: texts] ++
            if(restores, do: [restores_ref: "agent_versions:#{agent.id}:#{restores}"], else: [])

        result =
          Ledger.transact(
            actor,
            reason,
            fn change ->
              with :ok <- Pending.lock_open(opts[:item]),
                   {:ok, version_cs} <- check_profile(actor, agent_cs, version_cs, current),
                   # Not FOR UPDATE, which would hold up a session starting for the agent.
                   locked =
                     Repo.one!(
                       from a in Agent, where: a.id == ^agent.id, lock: "FOR NO KEY UPDATE"
                     ),
                   :ok <- check_version(locked, expected_version, opts[:item]) do
                write(change, actor, locked, agent_cs, version_cs, changed, restores, opts)
              end
            end,
            ledger_opts
          )
          |> unwrap()

        case result do
          {:ok, %{agent: updated_agent, version: updated_version} = saved} ->
            if :autonomy in changed or :project_id in changed do
              GateRows.refresh_for_agent(updated_agent, updated_version)
              McpdSync.trigger()
            end

            {:ok, saved}

          other ->
            other
        end
      end
    end
  end

  # A tool every agent has stays off once its grant was taken away, and a grant
  # that comes back turns it on.
  defp switch_off(%{tools: tools} = attrs, current) when not is_map_key(attrs, :tools_off) do
    now = Ontic.Tools.starts(tools)
    off = Enum.uniq(current.tools_off ++ Ontic.Tools.starts(current.tools)) -- now
    Map.put(attrs, :tools_off, off)
  end

  defp switch_off(attrs, _current), do: attrs

  @doc """
  The tools every agent has (`Ontic.Tools.starts/0`) that are switched off for
  `version`. A version from before they were for every agent says nothing about
  it, so its history does: a grant that an earlier version held and this one does
  not was taken away, and one that no version held was never a choice.
  """
  @spec tools_off(map()) :: [String.t()]
  def tools_off(%{tools_off: off}) when is_list(off), do: off

  def tools_off(%Version{agent_id: id, n: n, tools: tools}) when is_binary(id) do
    earlier =
      Repo.all(from v in Version, where: v.agent_id == ^id and v.n < ^n, select: v.tools)

    held = earlier |> Enum.flat_map(&held_before/1) |> Enum.uniq()
    held -- held_before(tools)
  end

  def tools_off(_definition), do: []

  # Flows came with helpers.ask then.
  defp held_before(tools) do
    starts = Ontic.Tools.starts(tools)
    if "helpers.ask" in starts, do: starts ++ Ontic.Tools.starts(["flows.*"]), else: starts
  end

  defp check_autonomy_actor(actor, attrs, current) do
    cond do
      not Map.has_key?(attrs, :autonomy) ->
        :ok

      owner?(actor) or system?(actor) ->
        :ok

      true ->
        current_autonomy = (current && current.autonomy) || %{}

        if attrs[:autonomy] in [nil, %{}] and current_autonomy == %{} do
          :ok
        else
          {:error, :owner_only}
        end
    end
  end

  defp owner?(:owner), do: true
  defp owner?({:owner, _}), do: true
  defp owner?(_actor), do: false

  defp system?({:system, _}), do: true
  defp system?(_actor), do: false

  defp write(change, actor, agent, agent_cs, version_cs, changed, restores, opts) do
    before = agent
    version = insert_version!(change, agent, version_cs)

    # Whoever changes what it runs on gives it a runtime of its own (ontic.agents.follows_pick).
    own? =
      opts[:by_hand] != false and StartModels.by_hand?(actor) and
        Enum.any?(StartModels.runtime(), &(&1 in changed))

    agent_cs = if own?, do: Ecto.Changeset.change(agent_cs, follows_pick: false), else: agent_cs

    agent =
      agent_cs
      |> Ecto.Changeset.change(Map.put(take(change.texts, Agent), :version, version.n))
      |> Repo.update!()

    item =
      if agent?(actor) do
        Pending.open!(actor, %{
          kind: :agent_changed,
          summary: changed_summary(actor, agent, changed, restores, version.n),
          refs: %{
            "agent_id" => agent.id,
            "fields" => Enum.map(changed, &Atom.to_string/1),
            "version" => version.n,
            "restore_to" => version.n - 1,
            "from" =>
              for(
                f <- [:name, :project_id],
                f in changed,
                into: %{},
                do: {Atom.to_string(f), Map.fetch!(before, f)}
              )
          },
          offers: ["restore"],
          project_id: agent.project_id
        })
      end

    if settled = opts[:item],
      do: Pending.settle!(change, settled, "Restored #{agent.name} as v#{version.n}.")

    {:ok, %{agent: agent, version: version, item: item}}
  end

  defp changed_summary(actor, agent, changed, restores, n) do
    who = Pending.who(actor)

    cond do
      restores -> "#{who} restored #{agent.name} to v#{restores} (now v#{n})."
      self?(actor, agent) -> "#{agent.name} changed its own #{labels(changed)} (now v#{n})."
      true -> "#{who} changed #{agent.name}'s #{labels(changed)} (now v#{n})."
    end
  end

  defp self?({:agent, id, _session, _turn}, %Agent{id: id}), do: true
  defp self?(_actor, _agent), do: false

  defp insert_version!(change, agent, version_cs) do
    tools = Ecto.Changeset.get_field(version_cs, :tools) || []

    # The texts were taken before the reads its login lacks were left out.
    texts =
      change.texts
      |> take(Version)
      |> Map.replace_lazy(:tools, fn asked -> Enum.filter(asked, &(&1 in tools)) end)

    version_cs
    |> Ecto.Changeset.change(Map.merge(texts, %{agent_id: agent.id, change_id: change.id}))
    |> Repo.insert!()
  end

  @doc "The agent by id or slug, or nil. `diagnose`, the Operator's old slug, still finds it."
  @spec get(String.t()) :: Agent.t() | nil
  def get(id_or_slug) when is_binary(id_or_slug),
    do: Repo.get_by(Agent, [lookup_key(id_or_slug)]) || renamed(id_or_slug)

  def get(_), do: nil

  defp renamed("diagnose"), do: Ontic.Operator.renamed()
  defp renamed(_ref), do: nil

  defp lookup_key(ref) do
    case Ontic.UUID.cast_text(ref) do
      {:ok, id} -> {:id, id}
      :error -> {:slug, ref}
    end
  end

  @doc "Whether `agent` is a protected core/system agent that cannot be archived."
  @spec protected?(Agent.t() | String.t()) :: boolean()
  def protected?(%Agent{kind: :system}), do: true
  def protected?(%Agent{slug: slug}), do: slug in @protected_slugs
  def protected?(slug) when is_binary(slug), do: slug in @protected_slugs
  def protected?(_), do: false

  @doc """
  Archives an agent so it leaves default lists while keeping its versions and
  threads intact. Owner-only; core seeded system agents are protected.
  """
  @spec archive(Ledger.actor(), Agent.t() | String.t()) :: {:ok, Agent.t()} | {:error, term()}
  def archive(actor, agent) do
    if owner?(actor) do
      case resolve_agent(agent) do
        nil ->
          {:error, :not_found}

        %Agent{} = existing ->
          cond do
            protected?(existing) ->
              {:error, :protected}

            not is_nil(existing.archived_at) ->
              {:ok, existing}

            true ->
              Ledger.transact(actor, "Archived agent #{existing.name}", fn _change ->
                existing
                |> Ecto.Changeset.change(archived_at: DateTime.utc_now())
                |> Repo.update()
              end)
              |> unwrap()
              |> tap(fn
                {:ok, _archived} -> Ontic.Terminals.end_all("chat:" <> existing.id)
                _error -> :ok
              end)
              |> tap(fn _archived -> Allowances.forget({:agent, existing.id}) end)
              |> tap_broadcast_presence()
          end
      end
    else
      {:error, :owner_only}
    end
  end

  @doc """
  Restores an archived agent to active lists. Owner-only. For a chief of staff that rests,
  what paused with it goes on (`Ontic.Agents.Rest`).
  """
  @spec unarchive(Ledger.actor(), Agent.t() | String.t()) :: {:ok, Agent.t()} | {:error, term()}
  def unarchive(actor, agent) do
    if owner?(actor) do
      case resolve_agent(agent) do
        nil ->
          {:error, :not_found}

        %Agent{archived_at: nil} = existing ->
          {:ok, existing}

        %Agent{} = existing ->
          Ledger.transact(actor, "Restored agent #{existing.name}", fn _change ->
            :ok = Rest.go_on(existing)

            existing
            |> Ecto.Changeset.change(archived_at: nil, rest: nil)
            |> Repo.update()
          end)
          |> unwrap()
          |> tap_broadcast_presence()
          |> tap(fn
            {:ok, agent} when existing.rest != nil -> Rest.tell(agent)
            _other -> :ok
          end)
      end
    else
      {:error, :owner_only}
    end
  end

  defp tap_broadcast_presence({:ok, %Agent{slug: slug}} = result) do
    Phoenix.PubSub.broadcast(
      Ontic.PubSub,
      Ontic.Agents.Presence.topic(),
      {:thread_changed, {:chat, slug}}
    )

    result
  end

  defp tap_broadcast_presence(other), do: other

  defp resolve_agent(%Agent{id: id}), do: Repo.get(Agent, id)
  defp resolve_agent(id_or_slug) when is_binary(id_or_slug), do: get(id_or_slug)
  defp resolve_agent(_), do: nil

  ## Settle, Snooze and Pin on a canonical chat (ontic.runtime.session.req.chat_settle_snooze)

  @doc "Whether the agent has a canonical chat to settle, snooze or pin. Plain has none, only threads."
  @spec tuckable?(Agent.t()) :: boolean()
  def tuckable?(%Agent{kind: :chat, archived_at: nil, slug: slug}), do: slug != "plain"
  def tuckable?(_agent), do: false

  @doc """
  Settles the agent's canonical chat, as `Ontic.Threads.settle/1` does a
  thread: its row leaves the lists until a message, a finished turn or a hold
  brings it back (`stir/1`). It ends no session and cancels no watch. A chat
  already settled keeps its first time and writes nothing. Only the owner's own
  settle says they saw a stuck end (`Ontic.Threads.quiet_settle_at/1`). An agent with no
  such chat (`tuckable?/1`) answers `{:error, :not_tuckable}`, here and in
  the calls below. `permit` gets the locked row and may refuse with an error of its own,
  here and in `unsettle/3`.
  """
  @spec settle(Agent.t(), Ledger.actor(), permit()) :: {:ok, Agent.t()} | {:error, term()}
  def settle(%Agent{} = agent, actor \\ :owner, permit \\ &permitted/1) do
    tuck(actor, agent, "Settled", fn current ->
      if_permitted(current, permit, fn ->
        [settled_at: current.settled_at || settle_time(actor, current), snoozed_until: nil]
      end)
    end)
  end

  @typep permit :: (Agent.t() -> :ok | {:error, term()})

  defp permitted(_agent), do: :ok

  defp if_permitted(agent, permit, fun),
    do: if_tuckable(agent, fn -> with :ok <- permit.(agent), do: fun.() end)

  defp settle_time(actor, agent) do
    if owner?(actor), do: DateTime.utc_now(), else: Ontic.Threads.quiet_settle_at(agent)
  end

  @doc "Brings a settled canonical chat back into the lists."
  @spec unsettle(Agent.t(), Ledger.actor(), permit()) :: {:ok, Agent.t()} | {:error, term()}
  def unsettle(%Agent{} = agent, actor \\ :owner, permit \\ &permitted/1) do
    tuck(actor, agent, "Brought back", fn current ->
      if_permitted(current, permit, fn -> [settled_at: nil] end)
    end)
  end

  @doc """
  Snoozes the agent's canonical chat until `until`, when
  `Ontic.Jobs.SnoozeWake` brings it back. It is no longer settled then. A time
  already past answers `{:error, :past}` and writes nothing.
  """
  @spec snooze(Agent.t(), DateTime.t(), Ledger.actor()) :: {:ok, Agent.t()} | {:error, term()}
  def snooze(%Agent{} = agent, %DateTime{} = until, actor \\ :owner) do
    # A pick at 9 AM carries whole seconds; the column keeps microseconds.
    until = %{until | microsecond: {elem(until.microsecond, 0), 6}}

    if DateTime.compare(until, DateTime.utc_now()) == :gt do
      tuck(actor, agent, "Snoozed", fn current ->
        if_tuckable(current, fn ->
          job = Ontic.Jobs.SnoozeWake.new(%{agent_id: current.id}, scheduled_at: until)
          {:ok, _job} = Oban.insert(job)
          [snoozed_until: until, settled_at: nil]
        end)
      end)
    else
      {:error, :past}
    end
  end

  @doc "Wakes a snoozed canonical chat now."
  @spec unsnooze(Agent.t(), Ledger.actor()) :: {:ok, Agent.t()} | {:error, term()}
  def unsnooze(%Agent{} = agent, actor \\ :owner),
    do: tuck(actor, agent, "Woke", &if_tuckable(&1, fn -> [snoozed_until: nil] end))

  @doc """
  Pins the agent's canonical chat, as `Ontic.Threads.pin/1` does a thread, so
  its row leads its section. A chat already pinned keeps its first time and
  writes nothing. `at` is the time an unpin took away, for its Undo.
  """
  @spec pin(Agent.t(), Ledger.actor(), DateTime.t() | nil) :: {:ok, Agent.t()} | {:error, term()}
  def pin(%Agent{} = agent, actor \\ :owner, at \\ nil) do
    tuck(actor, agent, "Pinned", fn current ->
      if_tuckable(current, fn -> [pinned_at: current.pinned_at || at || DateTime.utc_now()] end)
    end)
  end

  @doc "Unpins a canonical chat, so its row takes its place among the others again."
  @spec unpin(Agent.t(), Ledger.actor()) :: {:ok, Agent.t()} | {:error, term()}
  def unpin(%Agent{} = agent, actor \\ :owner),
    do: tuck(actor, agent, "Unpinned", &if_tuckable(&1, fn -> [pinned_at: nil] end))

  @doc """
  Wakes the canonical chat of agent `id` when its snooze has run out by
  `now`, as `Ontic.Jobs.SnoozeWake` does. One snoozed again to a later time
  stays snoozed.
  """
  @spec wake_due(String.t(), DateTime.t()) :: :ok | {:error, term()}
  def wake_due(id, now \\ DateTime.utc_now()) do
    with %Agent{snoozed_until: %DateTime{}} = agent <- Repo.get(Agent, id),
         {:ok, _agent} <-
           tuck({:system, :snooze}, agent, "Woke", fn %{snoozed_until: until} ->
             if until && DateTime.compare(until, now) != :gt, do: [snoozed_until: nil], else: []
           end) do
      :ok
    else
      {:error, _reason} = error -> error
      _not_snoozed -> :ok
    end
  end

  @doc """
  Something happened in `session`: a message came in, a turn finished or a
  hold opened. When it runs an agent's canonical chat, that chat is neither
  settled nor snoozed any more. A chat that was neither costs one read.
  """
  @spec stir(map()) :: :ok
  def stir(%{kind: :chat, thread_id: nil, agent_id: id}) when is_binary(id),
    do: untuck(from a in Agent, where: a.id == ^id)

  def stir(_session), do: :ok

  @doc "`stir/1` for a caller that holds only the session's id, in one read."
  @spec stir_session(String.t()) :: :ok
  def stir_session(session_id) do
    untuck(
      from a in Agent,
        join: s in Ontic.Sessions.Session,
        on: s.agent_id == a.id,
        where: s.id == ^session_id and s.kind == :chat and is_nil(s.thread_id)
    )
  end

  # A wake that finds nothing left to do rolls its own ledger change back, so
  # it waits until the caller's transaction, and the message in it, is safe.
  defp untuck(query) do
    tucked = from a in query, where: not is_nil(a.settled_at) or not is_nil(a.snoozed_until)

    Repo.after_commit(fn ->
      if agent = Repo.one(tucked) do
        {:ok, _agent} =
          tuck({:system, :presence}, agent, "Brought back", fn _current ->
            [settled_at: nil, snoozed_until: nil]
          end)
      end
    end)
  end

  @doc """
  Whether the agent's canonical chat is out of the lists at `now`: settled, or
  snoozed until a time still ahead, while its own session neither waits, is
  stuck nor runs a turn.
  """
  @spec tucked?(Agent.t(), atom(), DateTime.t()) :: boolean()
  def tucked?(agent, presence, now) do
    presence not in [:waiting, :stuck, :working] and tuckable?(agent) and
      (agent.settled_at != nil or
         (agent.snoozed_until != nil and DateTime.compare(agent.snoozed_until, now) == :gt))
  end

  defp if_tuckable(agent, fun),
    do: if(tuckable?(agent), do: fun.(), else: {:error, :not_tuckable})

  # `agents` is audited, so a tuck is a ledger change where a thread's is a
  # plain update. `fun` gives the changes, or refuses, from the row as it
  # stands under the lock, since the caller's copy may be old. A write that
  # would change nothing leaves no change behind.
  defp tuck(actor, %Agent{id: id, name: name}, verb, fun) do
    actor
    |> Ledger.transact("#{verb} #{name}'s chat", fn _change ->
      # Not FOR UPDATE, which would hold up a session starting for the agent.
      agent = Repo.one!(from a in Agent, where: a.id == ^id, lock: "FOR NO KEY UPDATE")

      with [_ | _] = changes <- fun.(agent),
           %{changes: changed} = changeset when changed != %{} <-
             Ecto.Changeset.change(agent, changes) do
        Repo.update(changeset)
      else
        {:error, _reason} = refused -> refused
        _nothing -> {:error, {:unchanged, agent}}
      end
    end)
    |> case do
      {:ok, {_change, agent}} ->
        :ok =
          Repo.after_commit(fn ->
            Phoenix.PubSub.broadcast(
              Ontic.PubSub,
              Ontic.Agents.Presence.topic(),
              {:thread_changed, {:chat, id}}
            )
          end)

        {:ok, agent}

      {:error, {:unchanged, agent}} ->
        {:ok, agent}

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Every active agent, in the order they were made. Pass `include_archived: true`
  to include archived agents.
  """
  @spec list(keyword()) :: [Agent.t()]
  def list(opts \\ []) do
    query = from a in Agent, order_by: [asc: a.inserted_at]

    query =
      if Keyword.get(opts, :include_archived, false),
        do: query,
        else: from(a in query, where: is_nil(a.archived_at))

    Repo.all(query)
  end

  @doc "The current definitions keyed by agent id."
  @spec current_versions([Agent.t()]) :: %{String.t() => Version.t()}
  def current_versions(agents) do
    ids = Enum.map(agents, & &1.id)

    Map.new(
      Repo.all(
        from v in Version,
          join: a in Agent,
          on: a.id == v.agent_id and a.version == v.n,
          where: v.agent_id in ^ids
      ),
      &{&1.agent_id, &1}
    )
  end

  @doc "The distinct harness and profile pairs used by current definitions."
  @spec active_profiles() :: [{atom(), String.t()}]
  def active_profiles do
    Repo.all(
      from v in Version,
        join: a in Agent,
        on: a.id == v.agent_id and a.version == v.n,
        where: is_nil(a.archived_at),
        distinct: true,
        select: {v.harness, v.profile}
    )
  end

  @doc "Ledger actors keyed by their original UUID spelling or slug, read in one query."
  @spec actors([String.t()]) :: %{String.t() => Agent.t()}
  def actors([]), do: %{}

  def actors(refs) do
    keys = for ref <- refs, is_binary(ref), into: %{}, do: {ref, lookup_key(ref)}
    ids = for {_, {:id, id}} <- keys, do: id
    slugs = for {_, {:slug, slug}} <- keys, do: slug

    index =
      Repo.all(from a in Agent, where: a.id in ^ids or a.slug in ^slugs)
      |> Enum.flat_map(&[{{:id, &1.id}, &1}, {{:slug, &1.slug}, &1}])
      |> Map.new()

    for {ref, key} <- keys, agent = index[key], into: %{}, do: {ref, agent}
  end

  @doc "Names of local agent actors keyed by the reference each change recorded."
  @spec actor_names([Ledger.Change.t()]) :: %{String.t() => String.t()}
  def actor_names(changes) do
    refs = for %Ledger.Change{actor_kind: :agent, actor_id: ref} <- changes, do: ref
    Map.new(actors(refs), fn {ref, agent} -> {ref, agent.name} end)
  end

  @doc "Agents by id for rendering historical actors."
  @spec by_ids([String.t()]) :: %{String.t() => Agent.t()}
  def by_ids(ids) do
    ids = for id <- ids, {:ok, uuid} <- [Ontic.UUID.cast_text(id)], uniq: true, do: uuid

    case ids do
      [] -> %{}
      _ -> Map.new(Repo.all(from a in Agent, where: a.id in ^ids), &{&1.id, &1})
    end
  end

  @doc "Previews a new agent's mark with the picks already in use."
  @spec preview_icon(String.t(), [Icon.pick()]) :: Icon.pick()
  def preview_icon(slug, held), do: Icon.pick(Icon.icon_id(slug), held)

  @doc "The agent's current version."
  @spec current_version(Agent.t()) :: Version.t()
  def current_version(%Agent{id: id, version: n}), do: Repo.get_by!(Version, agent_id: id, n: n)

  @doc "Every version of the agent, newest first."
  @spec versions(Agent.t()) :: [Version.t()]
  def versions(%Agent{id: id}),
    do: Repo.all(from v in Version, where: v.agent_id == ^id, order_by: [desc: v.n])

  @doc "The agents of a project with their current versions."
  @spec of_project(String.t()) :: [%{agent: Agent.t(), version: Version.t()}]
  def of_project(project_id) do
    Repo.all(
      from a in Agent,
        join: v in Version,
        on: v.agent_id == a.id and v.n == a.version,
        where: a.project_id == ^project_id and is_nil(a.archived_at),
        order_by: [asc: a.inserted_at],
        select: %{agent: a, version: v}
    )
  end

  defp fetch!(%Agent{id: id}), do: Repo.get!(Agent, id)
  defp fetch!(id_or_slug), do: get(id_or_slug) || raise(Ecto.NoResultsError, queryable: Agent)

  @doc """
  A competing Restore commits its version and settlement together. Recheck
  the item after seeing a new version to distinguish it from a separate edit.
  """
  @spec check_version(Agent.t(), pos_integer(), Pending.Item.t() | nil) ::
          :ok | {:error, :settled | {:stale, pos_integer()}}
  def check_version(%Agent{version: expected}, expected, _item), do: :ok

  def check_version(%Agent{version: current}, _expected, item) do
    if item && match?(%Pending.Item{status: :settled}, Pending.get(item.id)),
      do: {:error, :settled},
      else: {:error, {:stale, current}}
  end

  defp valid(%Ecto.Changeset{valid?: true}), do: :ok
  defp valid(changeset), do: {:error, changeset}

  defp validate_template_placeholders(version_cs, agent_cs) do
    agent = Ecto.Changeset.apply_changes(agent_cs)

    if agent.slug == Ontic.Projects.Lead.template_slug() and agent.kind == :worker_template and
         is_nil(agent.project_id) do
      case Ontic.Projects.Lead.unknown_placeholders(
             Ecto.Changeset.get_field(version_cs, :instructions)
           ) do
        [] ->
          version_cs

        unknown ->
          Ecto.Changeset.add_error(
            version_cs,
            :instructions,
            Ontic.Projects.Lead.unknown_placeholder_message(unknown),
            validation: :unknown_placeholder,
            placeholders: unknown
          )
      end
    else
      version_cs
    end
  end

  defp check_profile(actor, agent_cs, version_cs, current) do
    version = Ecto.Changeset.apply_changes(version_cs)
    domain = lock_profile(version.harness, version.profile)

    with :ok <- check_login(actor, agent_cs, version, current) do
      # A read the agent held stays through a move to a login that lacks it: Ontic.Mcp.Mounts
      # offers a session only what its domain has. A new one the login lacks is left out.
      tools = version.tools || []
      added = tools -- ((current && current.tools) || [])
      left_out = added -- Mounts.keep(added, Mounts.choices(domain))

      {:ok,
       if(left_out == [],
         do: version_cs,
         else: Ecto.Changeset.put_change(version_cs, :tools, tools -- left_out)
       )}
    end
  end

  defp lock_profile(harness, profile) do
    query =
      from p in ProfileDomain,
        where: p.harness == ^harness and p.profile == ^profile,
        select: p.domain,
        lock: "FOR SHARE"

    case Repo.one(query) do
      nil ->
        # No row to lock. Serialize first mapping with Domains.set_profile_domain/3.
        Repo.advisory_lock!("profile_domain:#{harness}:#{profile}")
        Repo.one(query) || :work

      domain ->
        domain
    end
  end

  # The owner picks any login. An agent that picks one, by a change of login or
  # of project, answers to Ontic.Domains.agent_refusal/3.
  defp check_login(actor, agent_cs, version, current) do
    pair = {version.harness, version.profile}
    moved? = is_nil(current) or {current.harness, current.profile} != pair
    agent = Ecto.Changeset.apply_changes(agent_cs)

    reason =
      if agent?(actor) and agent.kind != :worker_template and
           (moved? or Map.has_key?(agent_cs.changes, :project_id)) do
        project = agent.project_id && Repo.get(Project, agent.project_id)
        Domains.agent_refusal(project, pair)
      else
        moved? && Domains.refusal(pair)
      end

    if reason, do: {:error, {:domain_rule, reason}}, else: :ok
  end

  defp changed_fields(agent_cs, version_cs, current) do
    agent_fields = for f <- [:name, :project_id], Map.has_key?(agent_cs.changes, f), do: f

    version_fields =
      for f <- Version.definition(),
          Ecto.Changeset.get_field(version_cs, f) != Map.get(current, f),
          do: f

    version_fields ++ agent_fields
  end

  defp labels(fields) do
    case Enum.map(fields, &Map.fetch!(@labels, &1)) do
      [one] -> one
      many -> Enum.join(Enum.drop(many, -1), ", ") <> " and " <> List.last(many)
    end
  end

  defp runs(%Version{permission: :run_free}, profile), do: "It runs free on #{profile}."

  defp runs(%Version{permission: :ask}, profile),
    do: "It runs on #{profile} and asks you before each tool."

  defp texts(schema, changeset) do
    for field <- schema.__ledger__(:agent_writable),
        value = Ecto.Changeset.get_field(changeset, field),
        into: %{},
        do: {{schema, field}, {schema, field, value}}
  end

  defp take(texts, schema) do
    for {{^schema, field}, value} <- texts, into: %{}, do: {field, value}
  end

  @attrs [:slug, :name, :kind, :project_id | Version.definition()]

  # Attrs with atom keys, from a form's or a tool's string keys; only the
  # agent's own fields become atoms.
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
