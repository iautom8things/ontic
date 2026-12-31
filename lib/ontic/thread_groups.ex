defmodule Ontic.ThreadGroups do
  @moduledoc """
  Thread groups (ontic.thread_groups): the owner or an agent gathers related
  threads under one name, and the rail and /threads draw them as one
  collapsible tree.

  A member is a thread's stable target, never its slug: a chat agent's
  canonical chat (`{:agent, agent_id}`, so a slug rename keeps it), a
  project thread (`{:thread, thread_id}`) or a worker (`{:worker,
  ticket_ref}`), or a thread on another of the owner's machines (`{:peer,
  peer, key}`, its stable key in that machine's snapshot: `chat:<agent
  id>`, `thread:<thread id>` or `worker:<ticket ref>`). A thread sits in
  at most one group, so adding it to another moves it. A remote member is
  only a name: nothing here reads the fleet, and the rail draws it from the
  machine's last snapshot (ontic.thread_groups.req.remote_members). A helper
  never gets a member row: it draws under its parent.
  Deleting an agent or a project thread drops its membership with it.

  Every list orders by `inserted_at` (ontic.platform.list_ordering). A
  change to a group's name or members broadcasts `{:thread_changed,
  {:group, id}}` on the threads topic (`Ontic.Agents.Presence.topic/0`), so
  every open rail reads the groups again with its rows. Folding a group is
  one device's view of it and broadcasts nothing.

  A worker an agent starts joins the group its starter sits in
  (`inherit/2`), in the same transaction that writes the worker's row, so
  its first row already draws inside the group.
  """
  import Ecto.Query

  alias Ontic.Agents.{Agent, Presence, Version}
  alias Ontic.Domains.ProfileDomain
  alias Ontic.Projects.Project
  alias Ontic.Repo
  alias Ontic.Sessions.Session
  alias Ontic.ThreadGroups.{Group, Member}
  alias Ontic.Threads.Thread
  alias Ontic.Workers.Worker

  @type target ::
          {:agent, Ecto.UUID.t()}
          | {:thread, Ecto.UUID.t()}
          | {:worker, String.t()}
          | {:peer, String.t(), String.t()}
  @type index :: %{
          groups: [%{id: Ecto.UUID.t(), name: String.t(), collapsed: boolean()}],
          by_slug: %{String.t() => Ecto.UUID.t()},
          remote: [%{group_id: Ecto.UUID.t(), peer: String.t(), peer_key: String.t()}]
        }

  # A remote member's key as an agent names it: <machine>:<snapshot key>.
  @remote ~r/\A([A-Za-z0-9][A-Za-z0-9._-]{0,63}):((?:chat|thread|worker):\S{1,200})\z/

  @doc """
  Every group oldest first, and the group of each member by the slug its
  thread row carries (an agent's current slug, a project thread's id, a
  worker's ticket ref), and the members on other machines as `remote`,
  oldest first. One query.
  """
  @spec index() :: index()
  def index do
    rows =
      Repo.all(
        from g in Group,
          left_join: m in Member,
          on: m.group_id == g.id,
          left_join: a in Agent,
          on: a.id == m.agent_id,
          order_by: [asc: g.inserted_at, asc: m.inserted_at],
          select:
            {g.id, g.name, g.collapsed, a.slug, m.thread_id, m.ticket_ref, m.peer, m.peer_key}
      )

    %{
      groups:
        rows
        |> Enum.map(fn {id, name, collapsed, _, _, _, _, _} ->
          %{id: id, name: name, collapsed: collapsed}
        end)
        |> Enum.uniq_by(& &1.id),
      by_slug:
        for(
          {id, _, _, slug, thread, ref, _, _} <- rows,
          key = slug || thread || ref,
          into: %{},
          do: {key, id}
        ),
      remote:
        for(
          {id, _, _, _, _, _, peer, key} <- rows,
          is_binary(peer),
          do: %{group_id: id, peer: peer, peer_key: key}
        )
    }
  end

  @doc "The index with no groups, for a page that has not read them yet."
  @spec empty() :: index()
  def empty, do: %{groups: [], by_slug: %{}, remote: []}

  @doc """
  Every group oldest first with its members oldest first, each member as
  `%{key, kind, label, domain}`: `key` is what `resolve/1` reads back, and
  `domain` the member's project domain (or its agent's profile's), nil
  when it has none. With `work: true` a personal member is left out, and
  so is a group whose every member is.
  """
  @spec list(keyword()) :: [map()]
  def list(opts \\ []) do
    work? = Keyword.get(opts, :work, false)
    members = members()
    domains = agent_domains(for m <- members, m.agent_id, do: m.agent_id)
    members = Enum.map(members, &member(&1, domains))

    for group <- Repo.all(from g in Group, order_by: [asc: g.inserted_at]),
        all = Enum.filter(members, &(&1.group_id == group.id)),
        shown = Enum.reject(all, &hidden?(&1.domain, work?)),
        all == [] or shown != [] do
      %{
        id: group.id,
        name: group.name,
        collapsed: group.collapsed,
        members: Enum.map(shown, &Map.delete(&1, :group_id))
      }
    end
  end

  defp members do
    Repo.all(
      from m in Member,
        left_join: a in Agent,
        on: a.id == m.agent_id,
        left_join: t in Thread,
        on: t.id == m.thread_id,
        left_join: ta in Agent,
        on: ta.id == t.agent_id,
        left_join: tp in Project,
        on: tp.id == t.project_id,
        left_join: w in Worker,
        on: w.ticket_ref == m.ticket_ref,
        left_join: wp in Project,
        on: wp.id == w.project_id,
        order_by: [asc: m.inserted_at],
        select: %{
          group_id: m.group_id,
          agent_id: m.agent_id,
          slug: a.slug,
          name: a.name,
          thread_id: m.thread_id,
          title: t.title,
          thread_agent: ta.name,
          thread_domain: tp.domain,
          ref: m.ticket_ref,
          worker_title: w.title,
          worker_domain: w.domain,
          worker_project_domain: wp.domain,
          peer: m.peer,
          peer_key: m.peer_key
        }
    )
  end

  defp member(%{agent_id: id} = m, domains) when is_binary(id),
    do: %{group_id: m.group_id, key: m.slug, kind: :agent, label: m.name, domain: domains[id]}

  defp member(%{thread_id: id} = m, _domains) when is_binary(id),
    do: %{
      group_id: m.group_id,
      key: id,
      kind: :thread,
      label: m.title || m.thread_agent,
      domain: m.thread_domain
    }

  # A remote member's domain lives on its machine, which nothing here
  # reads, so it has none.
  defp member(%{peer: peer} = m, _domains) when is_binary(peer),
    do: %{
      group_id: m.group_id,
      key: peer <> ":" <> m.peer_key,
      kind: :remote,
      label: m.peer_key <> " on " <> peer,
      domain: nil
    }

  defp member(m, _domains),
    do: %{
      group_id: m.group_id,
      key: m.ref,
      kind: :worker,
      label: m.worker_title || m.ref,
      domain: m.worker_project_domain || m.worker_domain
    }

  # A chat agent's domain: its project's, the project it leads, else its
  # profile's, as the domain focus reads it.
  @doc "The domain of each agent of `ids` by its id, nil or missing where it has none."
  @spec agent_domains([String.t()]) :: %{String.t() => :work | :personal | nil}
  def agent_domains([]), do: %{}

  def agent_domains(ids) do
    Repo.all(
      from a in Agent,
        where: a.id in ^ids,
        left_join: p in Project,
        on: p.id == a.project_id,
        left_join: l in Project,
        on: l.lead_agent_id == a.id,
        left_join: v in Version,
        on: v.agent_id == a.id and v.n == a.version,
        left_join: d in ProfileDomain,
        on: d.harness == v.harness and d.profile == v.profile,
        # The map keeps the last row, so an agent that leads several goes by the oldest,
        # as status.threads reads it.
        order_by: [desc: l.inserted_at],
        select: {a.id, p.domain, l.domain, d.domain}
    )
    |> Map.new(fn {id, project, lead, profile} -> {id, project || lead || profile} end)
  end

  defp hidden?(domain, work?), do: work? and domain == :personal

  @doc """
  The domain of the thread `target` names, as `list/1` reads a member's.
  """
  @spec domain(target()) :: :work | :personal | nil
  def domain({:agent, id}), do: agent_domains([id])[id]

  def domain({:thread, id}) do
    Repo.one(
      from t in Thread,
        join: p in Project,
        on: p.id == t.project_id,
        where: t.id == ^id,
        select: p.domain
    )
  end

  def domain({:peer, _peer, _key}), do: nil

  def domain({:worker, ref}) do
    case Repo.one(
           from w in Worker,
             left_join: p in Project,
             on: p.id == w.project_id,
             where: w.ticket_ref == ^ref,
             select: {p.domain, w.domain}
         ) do
      {project, own} -> project || own
      nil -> nil
    end
  end

  @doc """
  The thread a row's key names: a chat agent's slug, a project thread's
  id, a worker's ticket ref, or `<machine>:<key>` for a thread on another
  machine (`peer:thread:<id>`), taken as given since its machine holds
  it. A helper's session id answers `{:error, :helper}`, since it draws
  under its parent, and anything else `{:error, :unknown}`.
  """
  @spec resolve(String.t()) :: {:ok, target()} | {:error, :helper | :unknown}
  def resolve(key) when is_binary(key) do
    id =
      case Ontic.UUID.cast_text(key) do
        {:ok, uuid} -> uuid
        :error -> nil
      end

    cond do
      ref = Regex.run(@remote, key, capture: :all_but_first) ->
        [peer, peer_key] = ref
        {:ok, {:peer, peer, peer_key}}

      agent_id =
          Repo.one(from a in Agent, where: a.slug == ^key and a.kind == :chat, select: a.id) ||
            (key == "diagnose" && Map.get(Ontic.Operator.renamed() || %{}, :id)) ->
        {:ok, {:agent, agent_id}}

      id && Repo.exists?(from t in Thread, where: t.id == ^id) ->
        {:ok, {:thread, id}}

      id && Repo.exists?(from s in Session, where: s.id == ^id and s.kind == :helper) ->
        {:error, :helper}

      Repo.exists?(from w in Worker, where: w.ticket_ref == ^key) ->
        {:ok, {:worker, key}}

      true ->
        {:error, :unknown}
    end
  end

  def resolve(_key), do: {:error, :unknown}

  @doc """
  The keys (`<machine>:<key>`) of the threads that the linked machines list, from their last
  snapshots. With `work: true` a personal one is left out, unless the owner opened its project
  to this machine.
  """
  @spec listed_there(keyword()) :: MapSet.t(String.t())
  def listed_there(opts \\ []) do
    for %{peer_key: key} = row when is_binary(key) <- Ontic.Fleet.Remote.agents(),
        row.shared? or
          (not hidden?(row.domain, opts[:work] == true) and
             (row.domain == nil or row.domain in Ontic.Fleet.Shown.agents(row.instance))),
        into: MapSet.new(),
        do: "#{row.instance}:#{key}"
  end

  @doc """
  The names of the groups here that hold threads of the linked `machine`, by the handle each
  thread has there. `:work` as `list/1` takes it.
  """
  @spec there(String.t(), keyword()) :: %{String.t() => String.t()}
  def there(machine, opts \\ []) do
    held =
      for %{name: name, members: members} <- list(opts),
          %{kind: :remote, key: key} <- members,
          [^machine, key] <- [String.split(key, ":", parts: 2)],
          into: %{},
          do: {key, name}

    # A chat goes by its agent's id in a group, and by its slug in a list.
    chats =
      if held == %{},
        do: %{},
        else:
          for(
            %{instance: ^machine, peer_key: "chat:" <> _ = key, slug: slug} <-
              Ontic.Fleet.Remote.agents(),
            name = held[key],
            into: %{},
            do: {slug, name}
          )

    for {key, name} <- held,
        [kind, to] when kind in ["thread", "worker"] <- [String.split(key, ":", parts: 2)],
        into: chats,
        do: {to, name}
  end

  defp uuid?(key), do: match?({:ok, _}, Ontic.UUID.cast_text(key))

  @doc """
  The thread a session belongs to: a worker's ticket, a project thread, or
  its agent's canonical chat. A helper answers for its parent, since it
  draws under it. A session with no thread of its own (an extractor, an
  eval) answers nil.
  """
  @spec target_of(Session.t() | Ecto.UUID.t() | nil) :: target() | nil
  def target_of(id) when is_binary(id), do: target_of(Repo.get(Session, id))
  def target_of(%Session{kind: :helper, parent_session_id: parent}), do: target_of(parent)
  def target_of(%Session{kind: :worker, ticket_ref: ref}) when is_binary(ref), do: {:worker, ref}
  def target_of(%Session{kind: :chat, thread_id: id}) when is_binary(id), do: {:thread, id}
  def target_of(%Session{kind: :chat, agent_id: id}) when is_binary(id), do: {:agent, id}
  def target_of(_session), do: nil

  @doc "The id of the group `target` sits in, or nil."
  @spec group_of(target() | nil) :: Ecto.UUID.t() | nil
  def group_of(nil), do: nil

  def group_of(target),
    do: Repo.one(from m in Member, where: ^on_target(target), select: m.group_id)

  @doc "The group with `id`, or nil."
  @spec get(Ecto.UUID.t()) :: Group.t() | nil
  def get(id) do
    if uuid?(id), do: Repo.get(Group, id)
  end

  @doc """
  Makes a group named `name` holding `targets`, each moved from any group
  it sat in.
  """
  @spec create(String.t(), [target()]) :: {:ok, Group.t()} | {:error, Ecto.Changeset.t()}
  def create(name, targets \\ []) do
    Repo.transaction(fn ->
      with {:ok, group} <- %Group{} |> Group.changeset(%{name: name}) |> Repo.insert(),
           :ok <- put_all(group.id, targets) do
        group
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> tap(&changed/1)
  end

  defp put_all(id, targets) do
    Enum.reduce_while(targets, :ok, fn target, :ok ->
      case insert_member(id, target) do
        {:ok, _member} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  @doc "Renames group `id`."
  @spec rename(Ecto.UUID.t(), String.t()) ::
          {:ok, Group.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def rename(id, name) do
    case get(id) do
      nil -> {:error, :not_found}
      group -> group |> Group.changeset(%{name: name}) |> Repo.update() |> tap(&changed/1)
    end
  end

  @doc """
  Puts `target` in group `id`, moving it out of any group it sat in; it
  goes last in its new group.
  """
  @spec put_member(Ecto.UUID.t(), target()) :: {:ok, Member.t()} | {:error, term()}
  def put_member(id, target) do
    case insert_member(id, target) do
      {:ok, member} ->
        changed({:ok, %{id: id}})
        {:ok, member}

      error ->
        error
    end
  end

  defp insert_member(id, target) do
    now = DateTime.utc_now()
    member = Member.new(id, target)

    member
    |> Ecto.Changeset.change(inserted_at: now, updated_at: now)
    |> Ecto.Changeset.foreign_key_constraint(:group_id)
    |> Ecto.Changeset.foreign_key_constraint(:agent_id)
    |> Ecto.Changeset.foreign_key_constraint(:thread_id)
    |> Repo.check_reference(:group_id, Group, member.group_id)
    |> Repo.check_reference(:agent_id, Agent, member.agent_id)
    |> Repo.check_reference(:thread_id, Thread, member.thread_id)
    |> Repo.insert(
      on_conflict: {:replace, [:group_id, :inserted_at, :updated_at]},
      conflict_target: conflict_target(target)
    )
  end

  defp conflict_target({:agent, _}),
    do: {:unsafe_fragment, "(agent_id) WHERE agent_id IS NOT NULL"}

  defp conflict_target({:thread, _}),
    do: {:unsafe_fragment, "(thread_id) WHERE thread_id IS NOT NULL"}

  defp conflict_target({:worker, _}),
    do: {:unsafe_fragment, "(ticket_ref) WHERE ticket_ref IS NOT NULL"}

  defp conflict_target({:peer, _, _}),
    do: {:unsafe_fragment, "(peer, peer_key) WHERE peer IS NOT NULL"}

  defp on_target({:agent, id}), do: dynamic([m], m.agent_id == ^id)
  defp on_target({:thread, id}), do: dynamic([m], m.thread_id == ^id)
  defp on_target({:worker, ref}), do: dynamic([m], m.ticket_ref == ^ref)

  defp on_target({:peer, peer, key}),
    do: dynamic([m], m.peer == ^peer and m.peer_key == ^key)

  @doc "Takes `target` out of its group. Answers the group it left, or nil."
  @spec remove_member(target()) :: Ecto.UUID.t() | nil
  def remove_member(target) do
    case Repo.delete_all(from m in Member, where: ^on_target(target), select: m.group_id) do
      {_n, [id | _]} ->
        changed({:ok, %{id: id}})
        id

      {_n, _none} ->
        nil
    end
  end

  @doc "Ends group `id`; its threads go back to their own rows."
  @spec ungroup(Ecto.UUID.t()) :: :ok | {:error, :not_found}
  def ungroup(id) do
    if uuid?(id) do
      case Repo.delete_all(from g in Group, where: g.id == ^id) do
        {1, _} -> changed({:ok, %{id: id}})
        {0, _} -> {:error, :not_found}
      end
    else
      {:error, :not_found}
    end
  end

  @doc """
  Folds or unfolds group `id`'s rows under its heading. A view change, so
  it broadcasts nothing. Answers the new state.
  """
  @spec toggle_collapsed(Ecto.UUID.t()) :: {:ok, boolean()} | {:error, :not_found}
  def toggle_collapsed(id) do
    # Postgres flips it in place, so two quick taps never read a stale value.
    query =
      from g in Group,
        where: g.id == ^id,
        select: g.collapsed,
        update: [set: [collapsed: fragment("NOT ?", g.collapsed)]]

    with true <- uuid?(id),
         {1, [collapsed]} <- Repo.update_all(query, []) do
      {:ok, collapsed}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Puts the worker on `ref` in the group its starter sits in (`caller`'s
  session, a helper's parent, or its agent's canonical chat). One INSERT
  ... SELECT that locks the group row it reads, so a group ungrouped at the
  same moment adds nothing and never fails the start. A worker already in
  a group stays there. Runs inside the start's transaction, before its
  session launches, so its first row draws in the group.
  """
  @spec inherit(map(), String.t()) :: :ok
  def inherit(caller, ref) when is_binary(ref) do
    case caller_target(caller) do
      nil ->
        :ok

      {:worker, ^ref} ->
        :ok

      target ->
        id = Ecto.UUID.generate(version: 7)
        now = DateTime.utc_now()

        query =
          from m in Member,
            join: g in Group,
            on: g.id == m.group_id,
            where: ^on_target(target),
            lock: "FOR KEY SHARE",
            select: %{
              id: type(^id, Ecto.UUID),
              group_id: m.group_id,
              ticket_ref: type(^ref, :string),
              inserted_at: type(^now, :utc_datetime_usec),
              updated_at: type(^now, :utc_datetime_usec)
            }

        _ = Repo.insert_all(Member, query, on_conflict: :nothing)
        :ok
    end
  end

  @doc """
  Puts `opened`, a thread `thread.open` just opened, in the group its call
  named (ontic.thread_groups.req.auto_group). `caller` is the opening
  session; `name` is a group's id or name. The group takes it when it exists.
  Else a new group of that name holds the caller first and then `opened`.
  A call that names no group makes none: the rail shows the thread under its
  opener (`OnticWeb.RailTree`).

  One advisory lock per caller (`"thread_groups:" <> <caller key>`) holds
  the read and the writes, so two threads the same caller opens at once
  land in one group. Broadcasts the change once it commits. Answers the
  group's id and name.
  """
  @spec gather(Session.t() | nil, target(), String.t()) ::
          {:ok, %{id: Ecto.UUID.t(), name: String.t()}} | {:error, term()}
  def gather(caller, opened, name) do
    lead = target_of(caller)

    Repo.transaction(fn ->
      Repo.advisory_lock!("thread_groups:" <> lock_key(lead, caller))

      result =
        case named(name) do
          %Group{} = group ->
            with {:ok, _member} <- insert_member(group.id, opened), do: {:ok, group}

          nil ->
            with {:ok, group} <-
                   %Group{} |> Group.changeset(%{name: Group.fit_name(name)}) |> Repo.insert(),
                 :ok <- put_all(group.id, Enum.reject([lead, opened], &is_nil/1)) do
              {:ok, group}
            end
        end

      case result do
        {:ok, group} -> %{id: group.id, name: group.name}
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> tap(&changed/1)
  end

  defp lock_key(nil, %Session{id: id}), do: "session:" <> id
  defp lock_key(nil, _caller), do: "none"
  defp lock_key(target, _caller), do: target |> Tuple.to_list() |> Enum.join(":")

  defp named(name) do
    case get(name) do
      %Group{} = group ->
        group

      nil ->
        wanted = String.downcase(String.trim(name))

        Repo.one(
          from g in Group,
            where: fragment("lower(?)", g.name) == ^wanted,
            order_by: [asc: g.inserted_at],
            limit: 1
        )
    end
  end

  defp caller_target(%{session_id: id}) when is_binary(id), do: target_of(id)
  defp caller_target(%{agent_id: id}) when is_binary(id), do: {:agent, id}
  defp caller_target(_caller), do: nil

  defp changed({:ok, %{id: id}}) do
    Phoenix.PubSub.broadcast(Ontic.PubSub, Presence.topic(), {:thread_changed, {:group, id}})
  end

  defp changed(_result), do: :ok
end
