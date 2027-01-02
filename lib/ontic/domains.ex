defmodule Ontic.Domains do
  @moduledoc """
  Which of the owner's logins serves which work, by default.

  The owner's accounts and projects fall into two domains, work and personal.
  The marks pick a default and stop nobody: the owner runs any agent, thread,
  worker or project on any login of the machine.

    * `domain_of/1` answers from `profile_domains`, seeded from the owner's
      table of 2026-12-04. An unmarked profile counts as work where a session
      needs a domain to read in.
    * `default_runtime/1` picks where something new starts: a login of the
      project's domain when this machine has one, else an unmarked one, else
      the one that is there.
    * `agent_refusal/3` is the one rule left, and it is for agents. One that
      saves a definition may not send a personal project to a login that is not
      marked personal and that the owner did not pick for it. One that starts something is cautioned instead
      (`Ontic.Domains.Crossing`). A machine with no other login has nothing to
      keep apart.
    * `reads/1` is the domain a session reads in. A work login reads work and
      the personal project it was started for.
    * `refusal/1` answers for a profile the owner turned off, which nothing
      runs on until they turn it on again.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{HostCatalog, Instances, Ledger, Pending, Repo}
  alias Ontic.Agents.{Agent, Version}
  alias Ontic.Domains.ProfileDomain
  alias Ontic.Harness.Models
  alias Ontic.Holds.Hold
  alias Ontic.Projects.Project
  alias Ontic.Runtime.Profiles
  alias Ontic.Sessions.Session

  @type domain :: :work | :personal
  @type profile :: {harness :: atom() | String.t(), name :: String.t()}

  @type snapshot :: %{
          project_domain: domain() | nil,
          profiles: %{profile() => domain()},
          settings: %{profile() => map()}
        }

  @rule "A session on a work login reads work and its own project, no other personal one."
  @harnesses %{
    "claude" => :claude,
    "codex" => :codex,
    "antigravity" => :antigravity,
    "grok" => :grok
  }

  @doc "What a session on a work login hears about another personal project: \"#{@rule}\""
  @spec rule() :: String.t()
  def rule, do: @rule

  @doc "The seeded profile table for this host's seed set: `{harness, profile, domain}`."
  @spec table() :: [{atom(), String.t(), domain()}]
  defdelegate table, to: ProfileDomain

  @doc "The domain of a harness profile; an unmapped profile counts as work."
  @spec domain_of(profile()) :: domain()
  def domain_of(profile), do: mapping(profile).domain || :work

  defp mapping(profile) do
    case row(profile) || row(login(profile)) do
      nil -> %{domain: nil, disabled: false}
      row -> Map.take(row, [:domain, :disabled])
    end
  end

  # Antigravity's one login by its name. An old name keeps a row with the same mark where
  # something from before still reads it (`Ontic.Domains.Antigravity`).
  defp login({"antigravity", name}), do: login({:antigravity, name})
  defp login({harness, name}), do: {harness, Profiles.current_name(harness, name)}

  @doc """
  The name `profile` starts under: `default` for the old name of Antigravity's login, once
  `Ontic.Domains.Antigravity` wrote its mark down.
  """
  @spec name_here({atom(), String.t()}) :: String.t()
  def name_here({harness, name} = profile) do
    {_, current} = login(profile)

    if current != name and row(profile) != nil and row({harness, current}) == nil,
      do: name,
      else: current
  end

  @doc "The profile of a changeset with `harness` and `profile`, under the name it starts by here."
  @spec put_name_here(Ecto.Changeset.t()) :: Ecto.Changeset.t()
  def put_name_here(changeset) do
    harness = Ecto.Changeset.get_field(changeset, :harness)

    Ecto.Changeset.update_change(changeset, :profile, fn name ->
      if is_binary(name), do: name_here({harness, name})
    end)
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

  @doc """
  Whether Ontic knows the domain of a login and does not guess it: the owner marked it, or this
  machine is for work alone.
  """
  @spec known?(profile()) :: boolean()
  def known?(profile), do: Instances.work_default?() or mapped?(profile)

  @doc "Reads the current domains for one grid or form evaluation."
  @spec snapshot(Project.t() | domain() | nil) :: snapshot()
  def snapshot(project), do: build_snapshot(domain(project))

  @doc "Uses the project already loaded for display. Use snapshot/1 to read it again."
  @spec snapshot_loaded(Project.t() | nil) :: snapshot()
  def snapshot_loaded(nil), do: snapshot(nil)
  def snapshot_loaded(%Project{domain: domain}), do: build_snapshot(domain)

  defp build_snapshot(domain) do
    rows =
      Repo.all(
        from p in ProfileDomain, select: {p.harness, p.profile, p.domain, p.disabled, p.note}
      )

    profiles = for {h, p, d, _, _} <- rows, d != nil, into: %{}, do: {{h, p}, d}

    settings =
      Map.new(rows, fn {h, p, _, disabled, note} ->
        {{h, p}, %{disabled: disabled, note: note}}
      end)

    %{project_domain: domain, profiles: profiles, settings: settings}
  end

  def disabled?(snapshot, {h, name}) do
    with {:ok, key} <- harness(h) do
      settings = snapshot.settings
      row = settings[{key, name}] || settings[login({key, name})]
      row != nil and row.disabled == true
    else
      _ -> false
    end
  end

  @doc "The mapped domain in this snapshot, or nil when the profile has no mapping."
  @spec mapped_domain(snapshot(), profile()) :: domain() | nil
  def mapped_domain(%{profiles: profiles}, {harness, name}) do
    with {:ok, harness} <- harness(harness) do
      profiles[{harness, name}] || profiles[login({harness, name})]
    else
      _ -> nil
    end
  end

  @doc "Whether the owner left `profile` on (`refusal/1`)."
  @spec enabled?(profile()) :: boolean()
  def enabled?(profile), do: turned_off(profile) == nil

  # A name that launches on the default account is off with that one too.
  defp turned_off({harness, name} = profile) do
    default = {harness, "default"}

    cond do
      mapping(profile).disabled -> profile
      Profiles.default_account?(harness, name) and mapping(default).disabled -> default
      true -> nil
    end
  end

  @doc "Why nothing runs on `profile`: the owner turned it or its program off. Nil when they did not."
  @spec refusal(profile()) :: String.t() | nil
  def refusal({harness, _name} = profile) do
    cond do
      reason = Instances.Harnesses.refusal(harness) ->
        reason

      off = turned_off(profile) ->
        "#{label_profile(off)} is disabled. Enable it in Settings → Profiles and models."

      true ->
        nil
    end
  end

  @doc """
  Whether something may start on `login` when nobody named a program. One that is on only
  because it was found (`Ontic.Instances.Harnesses.found?/1`) needs a login that works, and on
  a machine with both domains the owner's mark. Whoever picks takes it after every other.
  """
  @spec automatic?(snapshot(), profile()) :: boolean()
  def automatic?(snapshot, {harness, name} = login) do
    not Instances.Harnesses.found?(harness) or
      (HostCatalog.signed_in?(HostCatalog.snapshot(), harness, name) and
         (length(Instances.local_domains()) < 2 or mapped_domain(snapshot, login) != nil))
  end

  @doc """
  Whether `profile` is a default for `project` (a project, a domain or nil):
  any login for work, and one not marked Work for personal. An agent with no
  project counts as personal, except on a host that serves work only.
  """
  @spec default?(Project.t() | domain() | nil, profile()) :: boolean()
  def default?(project, profile),
    do: domain(project) == :work or mapping(profile).domain != :work

  @doc """
  Whether `profile` is marked with the domain of `project` or not at all, so work that
  another machine starts may take it for the account it has there.
  """
  @spec fits?(Project.t() | domain() | nil, profile()) :: boolean()
  def fits?(project, profile),
    do: mapping(profile).domain in [nil, domain(project) || :personal]

  @doc """
  Why nothing that another machine asks for runs on `profile` when its link serves `domain`
  alone, or nil. A login marked with no domain serves both. A link with both has no `domain`.
  """
  @spec link_refusal(domain() | nil, profile()) :: String.t() | nil
  def link_refusal(domain, profile) do
    unless domain == nil or fits?(domain, profile) do
      mark = domain |> to_string() |> String.capitalize()
      "This link is for #{mark} only. Name a #{domain} login, or none."
    end
  end

  @doc """
  What starts here for a link that serves `domain` alone, when nobody named a login: `profile`
  when the link may use it, else a login of the same program that it may, else the default of that
  domain. Nil when this machine has none.
  """
  @spec for_link(domain(), profile()) :: profile() | nil
  def for_link(domain, {harness, _name} = profile) do
    other = {harness, default_profile(harness, domain)}

    serves? = fn {_harness, name} = login ->
      name != nil and link_refusal(domain, login) == nil
    end

    cond do
      serves?.(profile) -> profile
      serves?.(other) -> other
      true -> default_for_link(domain, serves?)
    end
  end

  defp default_for_link(domain, serves?) do
    with {:ok, %{harness: harness, profile: name}} <- default_runtime(domain),
         true <- serves?.({harness, name}),
         do: {harness, name},
         else: (_none -> nil)
  end

  @doc """
  Whether a link that serves `only` this domain may hear of the login `profile`. A link with
  both domains has no `only` and hears of every one. An unmapped login counts as work.
  """
  @spec shown?(domain() | nil, profile()) :: boolean()
  def shown?(only, profile), do: only == nil or domain_of(profile) == only

  @doc """
  Why an agent may not pick `profile` for `project` on its own, or nil when it
  may. The one login it may not pick is one marked work, or on a machine with both
  domains not marked at all, for a personal project, while the machine has
  another of the same tool that fits. `own` is the login the calling session runs
  on, and what the project's agents run on counts as the owner's pick too.
  The owner's own picks never come here.
  """
  @spec agent_refusal(Project.t() | domain() | nil, profile(), profile() | nil) ::
          String.t() | nil
  def agent_refusal(project, profile, own \\ nil) do
    cond do
      reason = refusal(profile) -> reason
      profile == own or sure?(project, profile) or picked?(project, profile) -> nil
      not Enum.any?(logins(), &(same_tool?(&1, profile) and sure?(project, &1))) -> nil
      true -> agent_rule(project, profile)
    end
  end

  @doc """
  Whether nobody said that `profile` may run the personal `project`: it has no mark on a machine
  with both domains, no agent of the project runs on it, and it is not `own`. An agent asks
  before it starts something there, also when the machine has no other login.
  """
  @spec unsure?(Project.t() | domain() | nil, profile(), profile() | nil) :: boolean()
  def unsure?(project, profile, own),
    do: profile != own and unmarked_for?(project, profile) and not picked?(project, profile)

  defp sure?(project, profile),
    do: default?(project, profile) and not unmarked_for?(project, profile)

  defp unmarked_for?(project, profile),
    do:
      domain(project) == :personal and mapping(profile).domain == nil and
        length(Instances.local_domains()) > 1

  defp same_tool?({harness, _}, {harness, _}), do: true
  defp same_tool?(_login, _profile), do: false

  @doc """
  Whether Ontic itself may send text of `project` to `profile` when it picks the
  tool too: a default login, or any when no tool on this machine has one.
  """
  @spec serves?(Project.t() | domain() | nil, profile()) :: boolean()
  def serves?(project, profile) do
    enabled?(profile) and
      (default?(project, profile) or not Enum.any?(logins(), &default?(project, &1)))
  end

  defp agent_rule(project, profile) do
    kind = if unmarked_for?(project, profile), do: "login like that", else: "work login"

    "#{work_login(project, profile)}. " <>
      "Only #{Ontic.Identity.display_name()} can pick a #{kind} for it."
  end

  @doc """
  What crosses when `project` runs on `profile`: "Garden is personal and Claude work is a work
  login", or that the login has no mark.
  """
  @spec work_login(Project.t() | domain() | nil, profile()) :: String.t()
  def work_login(project, profile) do
    what = if match?(%Project{}, project), do: project.name, else: "This"

    login =
      if unmarked_for?(project, profile),
        do: "is marked neither work nor personal",
        else: "is a work login"

    "#{what} is personal and #{label_profile(profile)} #{login}"
  end

  # What an agent of the project runs on, its lead included.
  defp picked?(%Project{id: id, lead_agent_id: lead}, {harness, name}) when is_binary(id) do
    lead = lead || Ecto.UUID.generate()

    Repo.exists?(
      from a in Agent,
        join: v in Version,
        on: v.agent_id == a.id and v.n == a.version,
        where: a.project_id == ^id or a.id == ^lead,
        where: v.harness == ^harness and v.profile == ^name
    )
  end

  defp picked?(_project, _profile), do: false

  @doc """
  The profiles of `harness` this machine can launch: the owner's table in its
  order, then the marked ones, then any other.
  """
  @spec names(atom()) :: [String.t()]
  def names(harness) do
    table = for {^harness, name, _domain} <- table(), do: name
    mapped = for {^harness, name} <- mapped(), do: name

    (table ++ mapped ++ Profiles.list(harness))
    |> Enum.map(&elem(login({harness, &1}), 1))
    |> Enum.uniq()
    |> Enum.filter(&Profiles.installed?(harness, &1))
  end

  # The logins something can start on now.
  defp logins do
    for h <- Instances.enabled_harnesses(),
        login <- Enum.map(names(h), &{h, &1}),
        ready?(login),
        do: login
  end

  defp ready?({harness, name} = profile) do
    enabled?(profile) and
      not HostCatalog.signed_out?(HostCatalog.snapshot(), harness, name)
  end

  @doc """
  The login `harness` starts on for `project` when nobody named one: the first
  marked with the project's domain, else an unmarked one, else the one that is
  there. Nil when this machine has none.
  """
  @spec default_profile(atom(), Project.t() | domain() | nil) :: String.t() | nil
  def default_profile(harness, project) do
    snapshot = snapshot(project)

    logins()
    |> Enum.filter(&(elem(&1, 0) == harness))
    |> Enum.min_by(&rank(snapshot, &1), fn -> {harness, nil} end)
    |> elem(1)
  end

  @doc """
  The runtime a new agent of `project` (a project, a domain, or nil for no
  project) starts on: a signed-in login of this machine, one marked with the
  project's domain before an unmarked one before any other. A
  configured one comes first unless it is marked with the other domain:
  `config :ontic, Ontic.Domains, defaults: %{work: {harness, model, profile},
  personal: ...}` (Claude Opus on each domain's configured profile on hosts that
  are no starter). Then the order of the enabled harnesses counts. A
  machine with no login answers `{:error, {:no_allowed_profile, domain}}`.
  """
  @spec default_runtime(Project.t() | domain() | nil) ::
          {:ok, %{harness: atom(), model: String.t(), profile: String.t()}}
          | {:error, {:no_allowed_profile, domain()}}
  def default_runtime(project), do: default_runtime_from_snapshot(snapshot(project))

  def default_runtime_from_snapshot(snapshot) do
    domain = snapshot.project_domain || :personal
    configured = defaults()[domain]
    first = configured && {elem(configured, 0), elem(configured, 2)}
    logins = if first && launches?(first), do: Enum.uniq([first | logins()]), else: logins()
    logins = Enum.filter(logins, &automatic?(snapshot, &1))

    # The configured one stands first, so it wins when it ties. Without a mark
    # it counts as marked. A program that a scan found stands behind the others.
    order = fn {harness, _name} = login ->
      rank =
        case rank(snapshot, login) do
          1 when login == first -> 0
          rank -> rank
        end

      {Instances.Harnesses.found?(harness), rank}
    end

    case Enum.sort_by(logins, order) do
      [] ->
        {:error, {:no_allowed_profile, domain}}

      [^first | _] ->
        {harness, model, profile} = configured
        {:ok, %{harness: harness, model: model, profile: profile}}

      [{harness, profile} | _] ->
        {:ok, %{harness: harness, model: Models.default_model(harness), profile: profile}}
    end
  end

  # A configured default may be a profile nobody marked yet.
  defp launches?({harness, name} = profile) do
    Instances.harness_enabled?(harness) and Profiles.installed?(harness, name) and
      ready?(profile)
  end

  defp defaults do
    configured = Ontic.Env.get(__MODULE__, [])[:defaults] || %{}

    if Instances.starter?() do
      configured
    else
      Map.merge(
        %{
          work: {:claude, "opus", Ontic.Compat.HostDefaults.profile()},
          personal: {:claude, "opus", "personal"}
        },
        configured
      )
    end
  end

  defp rank(snapshot, login) do
    wanted = snapshot.project_domain || :personal

    case mapped_domain(snapshot, login) do
      ^wanted -> 0
      nil -> 1
      _other -> 2
    end
  end

  @doc """
  The domain `session` reads in, from its profile's mark now: `:personal` reads
  both domains, `:work` reads work and `shared_project_id/2`. An agent with no
  project, such as the chief of staff, reads both on any login the owner put
  it on, and so does a helper it asks on that same login. A plain thread reads
  what its login's domain does. Takes a session or a map with its fields.
  """
  @spec reads(map()) :: domain()
  def reads(%{harness: harness, profile: profile} = session) do
    with :work <- domain_of({harness, profile}),
         false <- Instances.work_default?(),
         true <- both?(session) do
      :personal
    else
      :personal -> :personal
      _ -> :work
    end
  end

  defp both?(%{kind: :helper, parent_session_id: id} = helper) when is_binary(id) do
    case Repo.get(Session, id) do
      %Session{} = parent ->
        {parent.harness, parent.profile} == {helper.harness, helper.profile} and both?(parent)

      nil ->
        false
    end
  end

  defp both?(%{project_id: nil, agent_id: id}) when is_binary(id) do
    Repo.exists?(
      from a in Agent,
        where: a.id == ^id and a.kind == :chat and is_nil(a.project_id) and a.slug != "plain"
    )
  end

  defp both?(_session), do: false

  @doc """
  Sets a profile's domain. Applies directly for owner, system, and agent
  actors; agent-driven changes open a non-blocking report item and are audited
  in the ledger. The mark belongs to the profile's account, which
  `Ontic.Domains.AccountMarks` gives it to.
  """
  @spec set_profile_domain(Ledger.actor(), profile(), domain()) ::
          {:ok, ProfileDomain.t()} | {:error, term()}
  def set_profile_domain(actor, profile, domain), do: mark(actor, profile, domain, "Mapped")

  # `did` starts the reason. AccountMarks reads who marked a profile by "Mapped".
  defp mark(actor, profile, domain, did) when domain in [:work, :personal] do
    {harness, name} = login(profile)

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
              |> Ledger.transact("#{did} #{label} to #{domain}", fn _change ->
                with {:ok, mapping} <- save_mapping(current, harness, name, domain) do
                  follow_name!(mapping, domain: domain, account_key: nil)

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

  defp mark(_actor, _profile, domain, _did), do: {:error, {:invalid_domain, domain}}

  def set_profile_disabled(actor, profile, disabled) when is_boolean(disabled),
    do: set_option(actor, profile, :disabled, disabled)

  def set_profile_note(actor, profile, note) when is_binary(note) or is_nil(note) do
    note = String.trim(note || "")
    set_option(actor, profile, :note, if(note != "", do: note))
  end

  defp set_option(actor, profile, field, value) do
    {h, name} = login(profile)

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
            with {:ok, row} <-
                   current |> Ecto.Changeset.change([{field, value}]) |> Repo.insert_or_update() do
              follow_name!(row, [{field, value}])
              {:ok, row}
            end
          end)
          |> unwrap()
        end
      end)
    end
  end

  # The row of an old name of the login goes along, so the two never have two marks.
  defp follow_name!(%ProfileDomain{harness: :antigravity} = row, changes) do
    for %{} = old <- [row({:antigravity, "personal"})],
        old.id != row.id,
        do: old |> Ecto.Changeset.change(changes) |> Repo.update!()

    :ok
  end

  defp follow_name!(_row, _changes), do: :ok

  @doc false
  def lock_mapping!(harness, name), do: Repo.advisory_lock!("profile_domain:#{harness}:#{name}")

  @doc "Keeps the profile's mapping as it is until the open transaction ends."
  def share_mapping!(%{harness: harness, profile: name}),
    do: Repo.advisory_shared_lock!("profile_domain:#{harness}:#{name}")

  # Held changes already locked the mapping before checking the requesting session.
  def apply_mapping!(harness, name, domain) do
    {harness, name} = login({harness, name})
    lock_mapping!(harness, name)
    current = row({harness, name})
    {:ok, mapping} = save_mapping(current, harness, name, domain)
    follow_name!(mapping, domain: domain, account_key: nil)
    mapping
  end

  defp save_mapping(current, harness, name, domain) do
    (current || %ProfileDomain{harness: harness, profile: name})
    |> Ecto.Changeset.change(domain: domain, account_key: nil)
    |> Repo.insert_or_update()
  end

  @doc """
  Gives a profile the mark of the account it is signed in to, or none when that has none.
  `seen` is the row the mark was worked out from. A profile the owner marked since then
  stays as it is.
  """
  @spec follow_account(profile(), ProfileDomain.t() | nil, String.t(), domain() | nil) :: :ok
  def follow_account(_profile, nil, _key, nil), do: :ok
  def follow_account(_profile, %{domain: nil, account_key: nil}, _key, nil), do: :ok
  def follow_account(_profile, %{domain: domain, account_key: key}, key, domain), do: :ok

  def follow_account({harness, name}, seen, key, domain) do
    {:ok, _} =
      Repo.transact(fn ->
        lock_mapping!(harness, name)
        current = row({harness, name})

        if version(current) == version(seen) do
          reason = "Gave #{label(harness)} #{name} the mark of its account, #{domain || "none"}"

          Ledger.transact({:system, :accounts}, reason, fn _change ->
            changes = [domain: domain, account_key: key]

            with {:ok, row} <-
                   (current || %ProfileDomain{harness: harness, profile: name})
                   |> Ecto.Changeset.change(changes)
                   |> Repo.insert_or_update() do
              follow_name!(row, changes)
              {:ok, row}
            end
          end)
        else
          {:ok, :changed}
        end
      end)

    :ok
  end

  defp version(row), do: row && {row.id, row.domain, row.account_key, row.updated_at}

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
        with {harness, name} = login({harness, name}),
             {:ok, harness} <- harness(harness) do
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
        mark(actor, {harness, name}, domain, "Set")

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
    reason = "Set #{label(harness)} #{name} to #{domain}"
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

  @doc "The personal project `id` a session on a work login reads because it was started for it."
  def shared_project_id(:work, id) when is_binary(id) do
    Repo.one(from p in Project, where: p.id == ^id and p.domain == :personal, select: p.id)
  end

  def shared_project_id(_, _), do: nil

  defp domain(%Project{id: id, domain: domain}) when is_binary(id),
    do: Repo.one(from p in Project, where: p.id == ^id, select: p.domain) || domain

  defp domain(%Project{domain: domain}), do: domain
  defp domain(nil), do: if(Instances.work_default?(), do: :work)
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
