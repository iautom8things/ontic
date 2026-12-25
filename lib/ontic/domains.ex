defmodule Ontic.Domains do
  @moduledoc """
  Work profiles need owner permission to run a personal project.

  The owner's accounts fall into two domains. A personal profile may serve a
  work project; a work profile may also read the one personal project its owner
  explicitly shared with it. An agent with no project, such as the
  chief of staff, reads both domains, so it runs only on personal profiles.
  On a host that serves work only (`Ontic.Instances.work_default?/0`) there
  is no personal data to read, so no project counts as work there
  (ontic.domains.req.work_host_no_project).

    * `domain_of/1` answers from `profile_domains`, seeded from the owner's
      table of 2026-12-04. An unmapped profile counts as work, so it can
      still serve triage and never a personal project by accident.
    * `allowed?/2` decides for a project (or none) and a profile, from the
      domains as stored when it runs. `Ontic.Runtime.start_session/2` asks
      it before every launch; the Runs on grid and the Retry list ask it
      too, and saves refuse what it forbids (`refusal/2`).
    * A profile-domain change by an agent widens or moves the rule, so it
      leaves the stored value alone and waits as a `field_change` hold with a
      pending item (`set_profile_domain/3`). The owner's change applies at once.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Ledger, Pending, Repo}
  alias Ontic.Domains.ProfileDomain
  alias Ontic.Holds.Hold
  alias Ontic.Projects.Project

  @type domain :: :work | :personal
  @type profile :: {harness :: atom() | String.t(), name :: String.t()}

  @type snapshot :: %{
          allow_work_profiles: boolean(),
          project_domain: domain() | nil,
          profiles: %{profile() => domain()},
          settings: %{profile() => map()}
        }

  @rule "Work profiles never run personal projects."
  @chief "An agent with no project reads both domains, so it runs only on personal profiles."
  @harnesses %{
    "claude" => :claude,
    "codex" => :codex,
    "antigravity" => :antigravity,
    "grok" => :grok
  }

  @doc "The rule as the owner reads it: \"#{@rule}\""
  @spec rule() :: String.t()
  def rule, do: @rule

  @doc "The refusal of a work profile for an agent with no project: \"#{@chief}\""
  @spec no_project_rule() :: String.t()
  def no_project_rule, do: @chief

  @doc "The seeded profile table for this host's seed set: `{harness, profile, domain}`."
  @spec table() :: [{atom(), String.t(), domain()}]
  defdelegate table, to: ProfileDomain

  @doc "The domain of a harness profile; an unmapped profile counts as work."
  @spec domain_of(profile()) :: domain()
  def domain_of(profile), do: mapping(profile).domain || :work

  @doc "Read the profile once while a shared lock prevents changes during a side chat launch."
  def with_profile_lock({harness, name} = profile, fun) do
    Repo.with_session_lock(
      "profile_domain:#{harness}:#{name}",
      fn ->
        key = {__MODULE__, profile}
        previous = Process.put(key, read_mapping(profile))

        try do
          fun.()
        after
          if previous, do: Process.put(key, previous), else: Process.delete(key)
        end
      end,
      shared: true
    )
  end

  defp mapping(profile), do: Process.get({__MODULE__, profile}) || read_mapping(profile)

  defp read_mapping({harness, name}) do
    with {:ok, harness} <- harness(harness),
         %{} = mapping <-
           Repo.one(
             from p in ProfileDomain,
               where: p.harness == ^harness and p.profile == ^name,
               select: %{domain: p.domain, disabled: p.disabled}
           ) do
      mapping
    else
      _ -> %{domain: nil, disabled: false}
    end
  end

  @doc "Every explicitly mapped profile, as `{harness, profile}`, mapped by hand ones included."
  @spec mapped() :: [{atom(), String.t()}]
  def mapped,
    do:
      Repo.all(
        from p in ProfileDomain,
          where: not is_nil(p.domain),
          order_by: [asc: p.profile],
          select: {p.harness, p.profile}
      )

  @doc "Whether a profile has an explicit domain."
  @spec mapped?(profile()) :: boolean()
  def mapped?(profile), do: mapping(profile).domain != nil

  @doc "Reads the current domains for one grid or form evaluation."
  @spec snapshot(Project.t() | domain() | nil) :: snapshot()
  def snapshot(project), do: build_snapshot(policy(project))

  @doc "Uses the project already loaded for display. Use snapshot/1 to refresh grants."
  @spec snapshot_loaded(Project.t() | nil) :: snapshot()
  def snapshot_loaded(nil), do: snapshot(nil)

  def snapshot_loaded(%Project{} = project),
    do: build_snapshot(project_policy(project.domain, project.allow_work_profiles))

  defp build_snapshot({domain, allowed}) do
    rows =
      Repo.all(
        from p in ProfileDomain, select: {p.harness, p.profile, p.domain, p.disabled, p.note}
      )

    profiles = for {h, p, d, _, _} <- rows, d != nil, into: %{}, do: {{h, p}, d}

    settings =
      Map.new(rows, fn {h, p, _, disabled, note} ->
        {{h, p}, %{disabled: disabled, note: note}}
      end)

    %{
      project_domain: domain,
      allow_work_profiles: allowed,
      profiles: profiles,
      settings: settings
    }
  end

  def disabled?(snapshot, {h, name}) do
    with {:ok, key} <- harness(h) do
      get_in(snapshot, [:settings, {key, name}, :disabled]) == true
    else
      _ -> false
    end
  end

  @doc "The mapped domain in this snapshot, or nil when the profile has no mapping."
  @spec mapped_domain(snapshot(), profile()) :: domain() | nil
  def mapped_domain(%{profiles: profiles}, {harness, name}) do
    with {:ok, harness} <- harness(harness) do
      Map.get(profiles, {harness, name})
    else
      _ -> nil
    end
  end

  @doc """
  Whether an enabled `profile` may run an agent of `project`: always for a work
  project or a personal project shared by its owner. Other personal projects require a personal profile.
  `project` is a project (its domain read as stored now), a domain, or nil.

  `:plain` stands for a project-less thread on the plain chat agent
  (ontic.domains.req.plain_thread_any_profile), which may run on any enabled mapped
  profile: it has no read tools or mcpd mounts, `Ontic.Context.build/2`
  scopes its context to the session's own domain, and a handoff never
  crosses domains, so nothing it reads leaves the profile's domain.
  Attaching it to a project applies that project's rule. It also runs
  wherever an agent with no project may, so a profileless work host's
  `"default"` profile, which has no domain row, still runs it.
  """
  @spec allowed?(Project.t() | domain() | :plain | nil, profile()) :: boolean()
  def allowed?(project, profile), do: is_nil(refusal(project, profile))

  @default_runtimes %{
    work: {:claude, "opus", Ontic.Compat.HostDefaults.profile()},
    personal: {:claude, "opus", "personal"}
  }

  @doc """
  The runtime a new agent of `project` (a project, a domain, or nil for no
  project) starts on.

  On Home and Work-only installs this checks `config :ontic, Ontic.Domains,
  defaults: %{work: {harness, model, profile}, personal: ...}` (default Claude
  Opus on each domain's configured profile), then the first
  profile of `table/0` that passes `allowed?/2` and `Profiles.installed?/2`,
  the project's own domain first.

  On starter installs (`Ontic.Instances.starter?/0`) it never proposes
  hardcoded private profiles; it checks explicit `:defaults` config first,
  then stored `profile_domains` rows the owner mapped. A host where none
  passes answers `{:error, {:no_allowed_profile, domain}}`.
  """
  @spec default_runtime(Project.t() | domain() | nil) ::
          {:ok, %{harness: atom(), model: String.t(), profile: String.t()}}
          | {:error, {:no_allowed_profile, domain()}}
  def default_runtime(project), do: default_runtime_from_snapshot(snapshot(project))

  def default_runtime_from_snapshot(snapshot) do
    domain = snapshot.project_domain || :personal
    configured = Ontic.Env.get(__MODULE__, [])[:defaults] || %{}

    candidates =
      if Ontic.Instances.starter?() do
        harness_rank =
          Ontic.Instances.enabled_harnesses()
          |> Enum.with_index()
          |> Map.new()

        stored =
          Enum.map(snapshot.profiles, fn {{h, p}, d} -> {h, p, d} end)
          |> Enum.sort_by(fn {harness, profile, profile_domain} ->
            {profile_domain != domain, Map.get(harness_rank, harness, 999), profile}
          end)

        table =
          for {harness, profile, _profile_domain} <- stored,
              do: {harness, Ontic.Harness.Models.default_model(harness), profile}

        [Map.get(configured, domain) | table]
      else
        defaults = Map.merge(@default_runtimes, configured)

        table =
          for {harness, profile, profile_domain} <- table(),
              do: {harness, Ontic.Harness.Models.default_model(harness), profile, profile_domain}

        [defaults[domain]] ++
          for(
            {h, m, p, _d} <- Enum.sort_by(table, &(elem(&1, 3) != domain)),
            do: {h, m, p}
          )
      end

    candidates
    |> Enum.find(fn
      {harness, _model, profile} ->
        (not Ontic.Instances.starter?() or Ontic.Instances.harness_enabled?(harness)) and
          snapshot_allowed?(snapshot, {harness, profile}) and
          Ontic.Runtime.Profiles.installed?(harness, profile)

      nil ->
        false
    end)
    |> case do
      {harness, model, profile} -> {:ok, %{harness: harness, model: model, profile: profile}}
      nil -> {:error, {:no_allowed_profile, domain}}
    end
  end

  @doc "Whether the snapshot allows this profile."
  @spec snapshot_allowed?(snapshot(), profile()) :: boolean()
  def snapshot_allowed?(snapshot, profile),
    do: is_nil(snapshot_refusal(snapshot, profile))

  @doc """
  Why `profile` may not run an agent of `project`, or nil when it may:

    * "<profile> has no domain yet, so it counts as work." for an unmapped
      profile;
    * "#{@chief}" for an agent with no project;
    * "#{@rule}" for a personal project.
  """
  @spec refusal(Project.t() | domain() | :plain | nil, profile()) :: String.t() | nil
  def refusal(project, profile) do
    %{domain: domain, disabled: disabled} = mapping(profile)

    cond do
      disabled ->
        disabled_reason(profile)

      project == :plain and domain != nil ->
        nil

      true ->
        {target, shared} = policy(if(project == :plain, do: nil, else: project))
        unless shared, do: refusal_reason(target, profile, domain)
    end
  end

  defp disabled_reason(profile),
    do: "#{label_profile(profile)} is disabled. Enable it in Settings → Profiles and models."

  @doc "The refusal using the mapping and project already loaded for this view."
  @spec snapshot_refusal(snapshot(), profile()) :: String.t() | nil
  def snapshot_refusal(snapshot, profile) do
    cond do
      disabled?(snapshot, profile) -> disabled_reason(profile)
      snapshot.allow_work_profiles -> nil
      true -> refusal_reason(snapshot.project_domain, profile, mapped_domain(snapshot, profile))
    end
  end

  defp refusal_reason(:work, _profile, _profile_domain), do: nil
  defp refusal_reason(_project, _profile, :personal), do: nil
  defp refusal_reason(_project, profile, nil), do: unmapped_reason(profile)
  defp refusal_reason(nil, _profile, :work), do: @chief
  defp refusal_reason(:personal, _profile, :work), do: @rule

  defp unmapped_reason({_harness, name}), do: "#{name} has no domain yet, so it counts as work."

  @doc """
  Sets a profile's domain. Applies directly for owner, system, and agent
  actors; agent-driven changes open a non-blocking report item and are audited
  in the ledger.
  """
  @spec set_profile_domain(Ledger.actor(), profile(), domain()) ::
          {:ok, ProfileDomain.t()} | {:error, term()}
  def set_profile_domain(actor, {harness, name}, domain)
      when domain in [:work, :personal] do
    with {:ok, harness} <- harness(harness) do
      if owner_or_system_actor?(actor) or agent?(actor) do
        in_transaction(fn ->
          lock_mapping!(harness, name)

          case row({harness, name}) do
            %ProfileDomain{domain: ^domain} = existing ->
              {:ok, existing}

            current ->
              label = "#{label(harness)} #{name}"

              actor
              |> Ledger.transact("Mapped #{label} to #{domain}", fn change ->
                with {:ok, mapping} <- save_mapping(current, harness, name, domain, change.id) do
                  if agent?(actor) do
                    Pending.open!(actor, %{
                      kind: :report,
                      summary: "#{Pending.who(actor)} mapped #{label} to #{domain}.",
                      refs: %{
                        "harness" => to_string(harness),
                        "profile" => name,
                        "domain" => to_string(domain)
                      }
                    })
                  end

                  {:ok, mapping}
                end
              end)
              |> unwrap()
          end
        end)
      else
        {:error, {:unauthorized_actor, actor}}
      end
    end
  end

  def set_profile_domain(_actor, _profile, domain), do: {:error, {:invalid_domain, domain}}

  def set_profile_disabled(actor, profile, disabled) when is_boolean(disabled),
    do: set_option(actor, profile, :disabled, disabled)

  def set_profile_note(actor, profile, note) when is_binary(note) or is_nil(note) do
    note = String.trim(note || "")
    set_option(actor, profile, :note, if(note != "", do: note))
  end

  defp set_option(actor, {h, name}, field, value) do
    with true <- owner_or_system_actor?(actor) || {:error, {:unauthorized_actor, actor}},
         {:ok, h} <- harness(h) do
      in_transaction(fn ->
        lock_mapping!(h, name)
        current = row({h, name}) || %ProfileDomain{harness: h, profile: name}

        if current.id && Map.fetch!(current, field) == value do
          {:ok, current}
        else
          actor
          |> Ledger.transact("Changed #{label(h)} #{name} #{field}", fn _ ->
            current |> Ecto.Changeset.change([{field, value}]) |> Repo.insert_or_update()
          end)
          |> unwrap()
        end
      end)
    end
  end

  @doc false
  def lock_mapping!(harness, name), do: Repo.advisory_lock!("profile_domain:#{harness}:#{name}")

  # Held changes already locked the mapping before checking the requesting session.
  def apply_mapping!(harness, name, domain, change_id) do
    current = row({harness, name})
    {:ok, mapping} = save_mapping(current, harness, name, domain, change_id)
    mapping
  end

  defp save_mapping(current, harness, name, domain, change_id) do
    with {:ok, mapping} <-
           (current || %ProfileDomain{harness: harness, profile: name})
           |> Ecto.Changeset.change(domain: domain)
           |> Repo.insert_or_update() do
      Ontic.Ontology.Impact.remapped(harness, name, current && current.domain, domain, change_id)
      {:ok, mapping}
    end
  end

  @doc """
  Atomically ensures `{harness, name}` has a `profile_domains` row mapped to
  `domain`, for owner or system actors only.

  Serializes per `{harness, name}` under a transaction advisory lock and uses
  an insert-only conflict-safe write (`on_conflict: :nothing`) inside a SQL
  savepoint so a concurrent owner edit is never overwritten, never raises a
  unique constraint error, writes no phantom ledger change, and never aborts an
  enclosing `Repo.transaction`. If a row already exists with the same domain,
  returns `{:ok, existing}`; if it exists with a different domain, preserves it
  and returns `{:error, {:profile_domain_mismatch, existing.domain, domain}}`.
  """
  @spec ensure_profile_domain(Ledger.actor(), profile(), domain()) ::
          {:ok, ProfileDomain.t()} | {:error, term()}
  def ensure_profile_domain(actor, {harness, name}, domain)
      when domain in [:work, :personal] do
    cond do
      not owner_or_system_actor?(actor) ->
        {:error, {:unauthorized_actor, actor}}

      true ->
        with {:ok, harness} <- harness(harness) do
          in_transaction(fn ->
            do_ensure_profile_domain(actor, harness, name, domain)
          end)
        end
    end
  end

  def ensure_profile_domain(_actor, _profile, domain), do: {:error, {:invalid_domain, domain}}

  defp in_transaction(fun) do
    if Repo.in_transaction?() do
      fun.()
    else
      case Repo.transaction(fn ->
             case fun.() do
               {:ok, value} -> value
               {:error, reason} -> Repo.rollback(reason)
             end
           end) do
        {:ok, value} -> {:ok, value}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp do_ensure_profile_domain(actor, harness, name, domain) do
    lock_mapping!(harness, name)

    case row({harness, name}) do
      %ProfileDomain{domain: ^domain} = existing ->
        {:ok, existing}

      %ProfileDomain{domain: nil} ->
        set_profile_domain(actor, {harness, name}, domain)

      %ProfileDomain{domain: other} ->
        {:error, {:profile_domain_mismatch, other, domain}}

      nil ->
        insert_profile_domain_if_absent(actor, harness, name, domain)
    end
  end

  # Atomic insert-only write guarded by a SQL savepoint rather than
  # `Repo.rollback/1`, so an unlocked concurrent insert caught by
  # `on_conflict: :nothing` drops only the unused ledger change and leaves any
  # outer `Repo.transaction` (such as starter activation) healthy.
  defp insert_profile_domain_if_absent(actor, harness, name, domain) do
    reason = "Mapped #{label(harness)} #{name} to #{domain}"
    savepoint = "ontic_ensure_profile_domain"

    Repo.query!("SAVEPOINT #{savepoint}")

    case Ledger.transact(actor, reason, fn _change ->
           id = Ecto.UUID.generate(version: 7)

           _ =
             Repo.insert!(
               %ProfileDomain{id: id, harness: harness, profile: name, domain: domain},
               on_conflict: :nothing,
               conflict_target: [:harness, :profile]
             )

           case row({harness, name}) do
             %ProfileDomain{id: ^id} = inserted -> {:ok, {:inserted, inserted}}
             %ProfileDomain{} = existing -> {:ok, {:existing, existing}}
           end
         end) do
      {:ok, {_change, {:inserted, inserted}}} ->
        Repo.query!("RELEASE SAVEPOINT #{savepoint}")
        {:ok, inserted}

      {:ok, {_change, {:existing, %ProfileDomain{domain: ^domain} = existing}}} ->
        Repo.query!("ROLLBACK TO SAVEPOINT #{savepoint}")
        Repo.query!("RELEASE SAVEPOINT #{savepoint}")
        {:ok, existing}

      {:ok, {_change, {:existing, %ProfileDomain{domain: other}}}} ->
        Repo.query!("ROLLBACK TO SAVEPOINT #{savepoint}")
        Repo.query!("RELEASE SAVEPOINT #{savepoint}")
        {:error, {:profile_domain_mismatch, other, domain}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp owner_or_system_actor?(:owner), do: true
  defp owner_or_system_actor?({:owner, _}), do: true
  defp owner_or_system_actor?({:system, system}) when system in [:bootstrap, :seeds], do: true
  defp owner_or_system_actor?(_), do: false

  @doc """
  Writes the profile table for `seed_set` where a profile has no row yet, as
  one change. Starter installs write no private profiles; Home and Work-only
  installs seed the owner's table. Rows that exist keep their domain, so a second
  run writes nothing.
  """
  @spec seed!(Ontic.Instances.Config.seed_set()) :: :ok
  def seed!(seed_set \\ Ontic.Instances.seed_set()) do
    missing = for {h, p, d} <- ProfileDomain.table(seed_set), row({h, p}) == nil, do: {h, p, d}

    if missing != [] do
      {:ok, _} =
        Ledger.transact({:system, :seeds}, "Seeded profile domains", fn _change ->
          {:ok,
           Enum.each(missing, fn {h, p, d} ->
             Repo.insert!(%ProfileDomain{harness: h, profile: p, domain: d})
           end)}
        end)
    end

    :ok
  end

  @doc false
  # A field_change hold and its pending item, inside the running ledger
  # change. attrs: target, payload, summary and project_id.
  @spec hold!(Ledger.actor(), map()) :: %{hold: Hold.t(), item: Pending.Item.t()}
  def hold!(actor, attrs) do
    Repo.advisory_lock!("holds")
    n = Repo.one(from h in Hold, select: coalesce(max(h.n), 0)) + 1
    {:agent, _agent, session_id, _turn} = actor

    hold =
      Repo.insert!(%Hold{
        n: n,
        ref: Hold.ref(n),
        kind: :field_change,
        agent_id: Pending.agent_id(actor),
        session_id: session_id(session_id),
        project_id: Map.get(attrs, :project_id),
        target: attrs.target,
        payload: attrs.payload
      })

    Ontic.Ontology.Impact.bind_session(:hold, hold.id, hold.session_id)

    item =
      Pending.open!(actor, %{
        kind: :hold,
        summary: attrs.summary,
        refs: %{"hold_id" => hold.id, "hold" => hold.ref},
        offers: ["approve", "deny"],
        project_id: hold.project_id
      })

    %{hold: hold, item: item}
  end

  @doc false
  def held_message(%Hold{ref: ref, target: target}),
    do:
      "Held as #{ref}: the change to #{target} waits for #{Ontic.Identity.display_name()}'s approval and nothing changed yet."

  defp policy(%Project{id: id} = project) when is_binary(id) do
    case Repo.one(
           from p in Project, where: p.id == ^id, select: {p.domain, p.allow_work_profiles}
         ) do
      {domain, allowed} ->
        project_policy(domain, allowed)

      nil ->
        {project.domain, false}
    end
  end

  defp policy(project), do: {domain(project), false}

  defp project_policy(:personal, true), do: {:personal, not Ontic.Instances.work_default?()}
  defp project_policy(domain, _), do: {domain, false}

  @doc "Whether a loaded personal project admits work profiles on this instance."
  def shared_personal?(%Project{} = project),
    do: project_policy(project.domain, project.allow_work_profiles) == {:personal, true}

  def shared_project_id(:work, id) when is_binary(id) do
    if policy(%Project{id: id}) == {:personal, true}, do: id
  end

  def shared_project_id(_, _), do: nil

  defp domain(%Project{id: id} = project) when is_binary(id), do: elem(policy(project), 0)

  defp domain(%Project{domain: domain}), do: domain
  defp domain(nil), do: if(Ontic.Instances.work_default?(), do: :work)
  defp domain(domain) when domain in [:work, :personal], do: domain

  defp row({harness, name}) do
    case harness(harness) do
      {:ok, harness} -> Repo.get_by(ProfileDomain, harness: harness, profile: name)
      {:error, _} -> nil
    end
  end

  defp harness(harness) when is_atom(harness) do
    if harness in Map.values(@harnesses),
      do: {:ok, harness},
      else: {:error, {:unknown_harness, harness}}
  end

  defp harness(harness) when is_binary(harness) do
    case Map.fetch(@harnesses, harness) do
      {:ok, atom} -> {:ok, atom}
      :error -> {:error, {:unknown_harness, harness}}
    end
  end

  defp label(:claude), do: "Claude"
  defp label(:codex), do: "Codex"
  defp label(:antigravity), do: "Antigravity"
  defp label(:grok), do: "Grok"

  @doc false
  def label_profile({harness, name}) do
    case harness(harness) do
      {:ok, h} -> "#{label(h)} #{name}"
      {:error, _} -> "#{harness} #{name}"
    end
  end

  defp agent?({:agent, _agent, _session, _turn}), do: true
  defp agent?(_actor), do: false

  # A session id that names a session record, else nil.
  defp session_id(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> if Repo.exists?(from s in Ontic.Sessions.Session, where: s.id == ^id), do: id
      :error -> nil
    end
  end

  defp unwrap({:ok, {_change, result}}), do: {:ok, result}
  defp unwrap({:error, _reason} = error), do: error
end
