defmodule OnticWeb.ThreadLive.Thread do
  @moduledoc """
  What a thread is about, read from Ontic's records: the agent or worker a
  slug names, its live session key, the since card, the harness and
  profile pairs its select offers, the Retry list of a turn that ended
  early, and the items a deep link or an approval object loads. It reads
  only; `OnticWeb.ThreadLive` acts.

  A chat agent's thread is `/chat/<slug>`,
  keyed `{:chat, agent_id}`. `operator?` marks the Operator's own chat. A worker's thread is `/chat/<ticket ref>`,
  keyed `{:worker, ticket_ref}`. A helper's thread is `/chat/<session id>`,
  keyed `{:session, id}`, as the helper's session registers: it wears its
  parent agent's mark, reads its title or model label and links
  back to its parent's thread (`parent`).

  A project thread (`Ontic.Threads`) is `/chat/<thread id>`, keyed
  `{:thread, id}` (`thread_id/1`): a chat with its project's PM that
  carries its record (`record`) and runs on the thread's own picks over
  the PM's definition. Its `name` is the PM's, who speaks in it, or its title when it leads
  its project; its header
  reads its title (`title/1`) and links to its project. A standalone thread
  is the same with no project (`project` nil) and the general chat agent
  speaking, titled "New thread" until it has one. Every other thread's
  `record` is nil.
  """
  require Logger

  import Ecto.Query,
    only: [dynamic: 2, from: 2, recursive_ctes: 2, select: 3, union: 2, with_cte: 3, subquery: 1]

  import Ontic.Repo.Dialect, only: [boolean: 1, json_text: 2]

  import Ontic.Compat.LegacyOwner, only: [by_owner?: 1]

  require Logger

  alias Ontic.{Activity, Agents, Context, Domains, Harness, Holds, Logins, Repo, Runtime, Usage}
  alias Ontic.Agents.{Agent, Icon, Presence, Version}
  alias Ontic.Fleet.Copies.Unpacked
  alias Ontic.Harness.ACP.AgyStore
  alias Ontic.Harness.Grok.Store, as: GrokStore
  alias Ontic.Harness.Models
  alias Ontic.Harness.History.{OffsetIndex, Search}
  alias Ontic.Harness.History.Claude, as: ClaudeHistory
  alias Ontic.Harness.History.Codex, as: CodexHistory
  alias Ontic.Domains.ProfileDomain
  alias Ontic.Holds.Hold
  alias Ontic.Ontology.Fact
  alias Ontic.Projects.Project
  alias Ontic.Runtime.Launch
  alias Ontic.Sessions.{Compactions, Session, Turn}
  alias Ontic.Workers.Worker
  alias OnticWeb.AgentLive.Grid
  alias OnticWeb.Components.Marks
  alias OnticWeb.ShellCache
  alias OnticWeb.ThreadComponents
  alias OnticWeb.ThreadLive.{Entries, Kept}

  # mark: what Ontic.Agents.Icon.mark_for/1 draws for it. ref: a worker's
  # ticket ref, which reads muted after its title. runs: the facts
  # <.runs_on> draws, from the agent's definition or the worker's session.
  defstruct [
    :slug,
    :kind,
    :agent,
    :version,
    :project,
    :mark,
    :ref,
    :runs,
    :key,
    :name,
    :helper_title,
    :picks,
    :parent,
    :record,
    :cwd,
    operator?: false
  ]

  @type t :: %__MODULE__{}

  @doc """
  The end reasons a turn-end object renders for, after which it says what
  the next message does: the ones that leave a thread stuck.
  """
  @spec turn_ends() :: [atom()]
  defdelegate turn_ends, to: Ontic.Agents.Presence, as: :stuck_ends

  @doc """
  The thread `slug` names, or nil: a chat agent first, then a worker's
  ticket, then a helper's session, then a project thread, so opening a
  helper reads no thread.
  """
  @spec load(String.t()) :: t() | nil
  def load(slug) when is_binary(slug) do
    case chat_record(slug) || renamed(slug) do
      {agent, version, project, domain} -> chat(agent, version, project, domain)
      nil -> worker(slug) || helper(slug) || project_thread(slug)
    end
  end

  def load(_slug), do: nil

  # The Operator under the slug it had as Diagnose.
  defp renamed("diagnose"),
    do: if(agent = Ontic.Operator.renamed(), do: chat_record(agent.id))

  defp renamed(_slug), do: nil

  defp chat_record(slug) do
    {key, value} =
      case Ontic.UUID.cast_text(slug) do
        {:ok, id} -> {:id, id}
        :error -> {:slug, slug}
      end

    Repo.one(
      from a in Agent,
        where: a.kind == :chat and field(a, ^key) == ^value,
        join: v in Version,
        on: v.agent_id == a.id and v.n == a.version,
        left_join: p in Project,
        on: p.id == a.project_id,
        left_join: d in ProfileDomain,
        on: d.harness == v.harness and d.profile == v.profile,
        select: {a, v, p, d.domain}
    )
  end

  defp chat(agent, version, project, domain) do
    runs =
      version
      |> Map.take([:harness, :model, :profile, :permission])
      |> Map.put(:domain, domain || :work)

    %__MODULE__{
      slug: agent.slug,
      kind: :chat,
      agent: agent,
      version: version,
      project: project,
      mark: Icon.mark_for(agent),
      runs: runs,
      key: {:chat, agent.id},
      name: agent.name,
      operator?: Ontic.Operator.operator?(agent)
    }
  end

  defp project_thread(id) do
    with %Ontic.Threads.Thread{} = record <- Ontic.Threads.get(id),
         %Agent{} = agent <- Agents.get(record.agent_id) do
      project = record.project_id && Repo.get(Project, record.project_id)
      version = picks(Agents.current_version(agent), record)
      domain = Domains.domain_of({record.harness, record.profile})

      runs =
        version
        |> Map.take([:harness, :model, :profile, :permission])
        |> Map.put(:domain, domain)

      %__MODULE__{
        slug: record.id,
        kind: :chat,
        agent: agent,
        version: version,
        project: project,
        mark: Icon.mark_for(agent),
        runs: runs,
        key: {:thread, record.id},
        name: speaker(agent, project, record),
        record: record
      }
    end
  end

  # The thread that leads its project speaks by its title, as the project's page and every list
  # name it.
  defp speaker(_agent, %Project{lead_thread_id: id}, %{id: id, title: title})
       when is_binary(title),
       do: Ontic.Threads.Thread.display_title(title)

  # A plain thread speaks as its harness ("Claude"), since the plain chat
  # agent is no one the owner named.
  defp speaker(%Agent{slug: "plain"}, _project, record), do: Marks.harness_text(record.harness)
  defp speaker(agent, _project, _record), do: agent.name

  # A project thread runs its own picks over its PM's definition.
  defp picks(version, record) do
    %{
      version
      | harness: record.harness,
        profile: record.profile,
        model: record.model,
        permission: record.permission
    }
  end

  defp worker(ref) do
    session =
      Repo.one(
        from s in Session,
          where: s.kind == :worker and s.ticket_ref == ^ref,
          order_by: [desc: s.inserted_at],
          limit: 1
      )

    if session do
      agent = Agents.get(session.agent_id)
      version = agent && Agents.current_version(agent)
      worker = Repo.get_by(Worker, ticket_ref: ref)

      # A worker runs where its own session runs. The owner's pick says how
      # it asks, then its session's mode, then the template.
      permission =
        (worker && worker.permission) ||
          (session.mode && Ontic.Helpers.follow(session.mode)) ||
          (version && version.permission)

      runs = session |> Marks.runs() |> Map.put(:permission, permission)

      %__MODULE__{
        slug: ref,
        kind: :worker,
        agent: agent,
        version: version && %{version | permission: permission},
        project: session.project_id && Repo.get(Project, session.project_id),
        mark: Icon.mark_for(worker || session),
        ref: ref,
        runs: runs,
        key: {:worker, ref},
        cwd: cwd(nil, session),
        name: (worker && worker.title) || ref
      }
    end
  end

  defp helper(id) do
    with {:ok, uuid} <- Ontic.UUID.cast_text(id),
         %Session{kind: :helper} = session <- Repo.get(Session, uuid) do
      parent = session.parent_session_id && Repo.get(Session, session.parent_session_id)
      owner = parent && parent.agent_id && Agents.get(parent.agent_id)
      version = Repo.get(Ontic.Agents.Version, session.agent_version_id)

      %__MODULE__{
        slug: session.id,
        kind: :helper,
        agent: Agents.get(session.agent_id),
        version: version && runs_as(version, session),
        project: session.project_id && Repo.get(Project, session.project_id),
        mark: Icon.mark_for(owner || session),
        runs: Marks.runs(session),
        key: {:session, session.id},
        cwd: cwd(nil, session),
        helper_title: session.title,
        picks: picks(session),
        name: Ontic.Helpers.label(session),
        parent: owner && %{name: owner.name, path: parent_path(parent, owner)}
      }
    else
      _ -> nil
    end
  end

  # What its next turn runs on: the pick that waits for the running turn, or its row's.
  defp picks(session) do
    with true <- session.status in [:starting, :running, :waiting],
         %{pick: %{} = pick} <- Runtime.info(session.id) do
      pick
    else
      _none -> Map.take(session, [:model, :effort, :access_program])
    end
  end

  # A helper runs the template on its own harness, profile and model, in
  # the mode its row holds, which its Run free switch reads with no live
  # session.
  defp runs_as(version, session) do
    %{
      version
      | harness: session.harness,
        profile: session.profile,
        model: session.model,
        permission: Ontic.Helpers.follow(session.mode || version.permission)
    }
  end

  defp parent_path(%Session{thread_id: id}, _owner) when is_binary(id), do: "/chat/" <> id

  defp parent_path(%Session{kind: :worker, ticket_ref: ref}, _owner) when is_binary(ref),
    do: "/chat/" <> ref

  defp parent_path(_parent, %Agent{slug: slug}), do: "/chat/" <> slug

  @doc """
  How the thread names its agent in a sentence: "the Triage PM", "the chief of staff", or the
  title of a thread that leads its project.
  """
  @spec the(t()) :: String.t()
  def the(%__MODULE__{slug: "chief-of-staff"}), do: "the chief of staff"
  def the(%__MODULE__{operator?: true}), do: "the Operator"
  def the(%__MODULE__{kind: :worker, ref: ref}), do: ref

  def the(%__MODULE__{name: name} = thread),
    do: if(leads?(thread), do: name, else: "the " <> name)

  @doc "Whether the thread leads its project and goes by its own title there."
  @spec leads?(t()) :: boolean()
  def leads?(%__MODULE__{project: %{lead_thread_id: id}, record: %{id: id, title: title}}),
    do: is_binary(title)

  def leads?(_thread), do: false

  @doc """
  The topic the thread's pages share, from its key: thread:chat:<agent
  id>, thread:project:<thread id>, thread:worker:<ref> or
  thread:helper:<session id>.
  """
  @spec topic(t()) :: String.t()
  def topic(%__MODULE__{key: key}), do: Ontic.Env.test_topic(topic_name(key))

  @doc "Has every open page of the thread `key` draw `hold` as it is now."
  @spec tell_hold(term(), Ontic.Holds.Hold.t()) :: :ok | {:error, term()}
  def tell_hold(key, hold) do
    topic = topic(%__MODULE__{key: key})
    Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:thread, topic, {:hold, hold}})
  end

  @doc "Takes back the owner's message that waits for the turn's end or for an update."
  @spec cancel_queued(t(), String.t() | nil, String.t()) ::
          {:ok, String.t()} | :gone | {:error, :not_live} | nil
  def cancel_queued(thread, session_id, mid) do
    with :gone <- Kept.cancel(mid),
         id when is_binary(id) <- session_id,
         {:ok, text} <- Runtime.cancel_queued(id, mid) do
      topic = topic(thread)
      Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:thread, topic, {:unsaid, mid}})
      {:ok, text}
    end
  end

  defp topic_name({:chat, id}), do: "thread:chat:" <> id
  defp topic_name({:thread, id}), do: "thread:project:" <> id
  defp topic_name({:worker, ref}), do: "thread:worker:" <> ref
  defp topic_name({:session, id}), do: "thread:helper:" <> id

  @doc "What the header calls the thread: a helper or project thread's title, else its name."
  @spec title(t()) :: String.t()
  def title(%__MODULE__{record: %Ontic.Threads.Thread{} = record, name: name}),
    do: Ontic.Threads.label(record, name)

  def title(%__MODULE__{helper_title: title}) when is_binary(title), do: title
  def title(%__MODULE__{name: name}), do: name

  @doc "Why a permission pick on the Operator does nothing while no session of it is live."
  @spec operator_not_running() :: String.t()
  def operator_not_running,
    do: "The Operator is not running. Send it a message first, then change this."

  @doc "A project thread's id, from its key; nil for every other thread."
  @spec thread_id(t()) :: String.t() | nil
  def thread_id(%__MODULE__{key: {:thread, id}}), do: id
  def thread_id(_thread), do: nil

  @doc "The key that its terminals go by (`Ontic.Terminals`), or nil for a helper, which has none."
  @spec conversation(t() | nil) :: Ontic.Terminals.key() | nil
  def conversation(%__MODULE__{key: {:thread, id}}), do: "thread:" <> id
  def conversation(%__MODULE__{key: {:chat, id}}), do: "chat:" <> id
  def conversation(%__MODULE__{key: {:worker, ref}}), do: "worker:" <> ref
  def conversation(_helper), do: nil

  @doc """
  The domain, folder and project of a new terminal of the thread, whose live or newest session is
  `session`. The worktree of a worker can be gone, and no shell starts anywhere else then.
  """
  @spec terminal_place(t(), Session.t() | nil) ::
          {:ok, :work | :personal, %{cwd: Path.t(), project_id: Ecto.UUID.t() | nil}}
          | {:error, :no_folder | :not_allowed}
  def terminal_place(%__MODULE__{} = thread, session) do
    with "/" <> _ = cwd <- cwd(thread, session) || {:error, :no_folder},
         true <- (thread.kind != :worker or File.dir?(cwd)) || {:error, :no_folder},
         domain when domain != nil <- lives_in(thread) do
      {:ok, domain, %{cwd: cwd, project_id: thread.project && thread.project.id}}
    else
      nil -> {:error, :not_allowed}
      no -> no
    end
  end

  defp lives_in(%__MODULE__{record: %{} = record}), do: Ontic.Threads.domain(record)
  defp lives_in(%__MODULE__{project: %{domain: domain}}), do: domain
  defp lives_in(%__MODULE__{runs: runs}), do: runs[:domain] || :work

  @doc ~s(The plain name of the harness the thread runs on, for a brief or a flash: Claude.)
  @spec harness(t()) :: String.t()
  def harness(%__MODULE__{runs: %{harness: harness}}), do: Marks.harness_text(harness)
  def harness(_thread), do: "its harness"

  @doc """
  Whether the thread's harness is installed: its agent shim exists.
  """
  @spec installed?(t()) :: boolean()
  def installed?(%__MODULE__{version: %{harness: harness}}) do
    case Launch.executable(harness) do
      {:ok, path} -> File.exists?(path)
      _error -> false
    end
  end

  def installed?(_thread), do: false

  @doc "The domain of the thread's current profile."
  @spec domain(t()) :: :work | :personal
  def domain(%__MODULE__{version: %{harness: h, profile: p}}), do: Domains.domain_of({h, p})

  @doc """
  The `{domain, thread}` scope an attachment of this thread's composer is
  stored in: its live session's, else the one its next session gets.
  """
  @spec image_scope(t(), String.t() | nil) :: {atom() | String.t(), String.t()}
  def image_scope(%__MODULE__{kind: :chat, agent: agent} = thread, session_id) do
    case session(session_id) do
      %Session{} = session -> Ontic.Attachments.scope(session)
      nil -> {next_domain(thread), thread_id(thread) || agent.id}
    end
  end

  def image_scope(%__MODULE__{kind: :helper, slug: slug}, session_id),
    do: Ontic.Attachments.scope(session(session_id || slug))

  def image_scope(thread, session_id),
    do:
      Ontic.Attachments.scope(if(session_id, do: session(session_id), else: last_session(thread)))

  # What its next session reads. An agent with no project reads both domains on a work login.
  defp next_domain(%__MODULE__{agent: agent, version: version, project: project}) do
    Domains.reads(%{
      kind: :chat,
      harness: version.harness,
      profile: version.profile,
      agent_id: agent.id,
      project_id: project && project.id
    })
  end

  @doc """
  The since card's data: `Ontic.Context`'s since list at `now`, the
  agent's last chat session (for its reader link) and the project's name.
  Reading it starts nothing and writes nothing.
  """
  @spec since(t(), DateTime.t(), String.t() | nil, keyword()) :: map() | nil
  def since(thread, now, live_id \\ nil, opts \\ [])

  def since(%__MODULE__{kind: :chat} = t, now, live_id, opts) do
    %{
      list: Context.Since.build(t.agent, now, domain(t), thread_id(t), opts),
      last: last_session(t, live_id),
      project: t.project && t.project.name
    }
  end

  def since(_thread, _now, _live_id, _opts), do: nil

  @doc """
  The folder the thread works in: a bound thread's worktree, nil while that
  worktree is not made yet, whatever folder its sessions ran in before the
  thread was bound. Any other thread's is where `session`, its live or newest
  one, runs, else where its first session will (`Launch.cwd/2`).
  """
  @spec cwd(t() | nil, Session.t() | nil) :: Path.t() | nil
  def cwd(%__MODULE__{record: %{worktree: "/" <> _ = worktree}}, _session), do: worktree

  def cwd(%__MODULE__{record: %{worktree_state: state}}, _session)
      when state in [:pending, :failed],
      do: nil

  def cwd(_thread, %Session{cwd: "/" <> _ = cwd}), do: cwd
  def cwd(_thread, %Session{worktree: "/" <> _ = worktree}), do: worktree

  def cwd(%__MODULE__{kind: :chat} = thread, _session) do
    {:ok, cwd} = Launch.cwd(%{kind: :chat, thread_id: thread_id(thread)}, thread.project)
    cwd
  end

  def cwd(%__MODULE__{cwd: cwd}, _session), do: cwd
  def cwd(nil, _session), do: nil

  @doc "The thread's newest session record other than `except`, live or ended, or nil."
  @spec last_session(t(), String.t() | nil) :: Session.t() | nil
  def last_session(thread, except \\ nil)

  def last_session(%__MODULE__{kind: :chat, agent: agent} = thread, except) do
    from(s in Session,
      where: s.agent_id == ^agent.id and s.kind == :chat,
      where: ^Ontic.Sessions.thread_filter(thread_id(thread)),
      order_by: [desc: s.inserted_at],
      limit: 1
    )
    |> without(except)
    |> Repo.one()
  end

  def last_session(%__MODULE__{kind: :worker, slug: ref}, except) do
    from(s in Session,
      where: s.kind == :worker and s.ticket_ref == ^ref,
      order_by: [desc: s.inserted_at],
      limit: 1
    )
    |> without(except)
    |> Repo.one()
  end

  defp without(query, nil), do: query
  defp without(query, id), do: from(s in query, where: s.id != ^id)

  # The ends of a start that failed before the harness answered, when the
  # session holds no harness id and no pointer.
  @failed_starts [:crashed, :error, :hung, :quota, :login_expired]

  @doc """
  The session whose conversation the thread shows when none is live: its
  newest session, passing over starts that failed before the harness
  answered (ended with no harness id or pointer, crashed or in error), so
  a failed start never hides the history of the session before it. With
  nothing else, the newest.
  """
  @spec history_session(t()) :: Session.t() | nil
  def history_session(thread), do: thread |> history_sessions() |> elem(0)

  @doc """
  `history_session/1` with the newer failed start it passed over, or nil,
  so the thread can still draw that start's turn end under the history.
  The last value tells the caller whether to look for citation receipts.
  """
  @spec history_sessions(t()) :: {Session.t() | nil, Session.t() | nil, boolean()}
  def history_sessions(%__MODULE__{kind: kind} = thread) when kind in [:chat, :worker] do
    {newest, receipts?} = history_with_receipts(sessions(thread))

    if newest && failed_start?(newest) do
      held =
        from(s in sessions(thread),
          where:
            not (s.status == :ended and is_nil(s.pointer) and is_nil(s.harness_session_id) and
                   s.end_reason in ^@failed_starts)
        )

      case history_with_receipts(held) do
        {nil, _} -> {newest, nil, receipts?}
        {session, held_receipts?} -> {session, newest, held_receipts?}
      end
    else
      {newest, nil, receipts?}
    end
  end

  def history_sessions(thread), do: {last_session(thread), nil, true}

  # A stored conversation can predate receipts. Check the index in the
  # session read so opening it needs no extra turn lookup.
  defp history_with_receipts(query) do
    refs = from e in Ontic.Turns.Evidence, where: e.session_id == parent_as(:history).id

    Repo.one(
      from s in query,
        as: :history,
        order_by: [desc: s.inserted_at],
        limit: 1,
        select: {s, boolean(exists(refs))}
    ) || {nil, false}
  end

  defp failed_start?(%Session{status: :ended, pointer: nil, harness_session_id: nil} = s),
    do: s.end_reason in @failed_starts

  defp failed_start?(_session), do: false

  def council_seats(%__MODULE__{kind: kind} = thread, id) when kind in [:chat, :worker] do
    from s in Session,
      join: parent in subquery(sessions(thread)),
      on: s.parent_session_id == parent.id,
      where:
        s.domain == parent.domain and
          (s.project_id == parent.project_id or
             (is_nil(s.project_id) and is_nil(parent.project_id))),
      where: s.kind == :helper and s.council_id == ^id,
      order_by: s.council_position
  end

  def council_seats(_, _), do: from(s in Session, where: false)

  defp sessions(%__MODULE__{kind: :chat, agent: agent} = thread),
    do:
      from(s in Session,
        where: s.agent_id == ^agent.id and s.kind == :chat,
        where: ^Ontic.Sessions.thread_filter(thread_id(thread))
      )

  defp sessions(%__MODULE__{kind: :worker, slug: ref}),
    do: from(s in Session, where: s.kind == :worker and s.ticket_ref == ^ref)

  @doc """
  The harness and profile pairs the thread's select offers: every signed-in
  one of this machine, with the current pair first in its harness's place.
  """
  @spec pairs(t()) :: [%{harness: atom(), profile: String.t(), label: String.t()}]
  def pairs(thread), do: elem(picker(thread), 0)

  def picker(%__MODULE__{kind: :chat} = thread) do
    {pairs, _refused, domains} = choices(thread)
    {pairs, domains}
  end

  def picker(_thread), do: {[], %{}}

  @doc """
  The pairs the thread may run on, those with no login here with the way out
  in words (`{harness, profile, reason}`), and the profile domains read for
  them. A pair names the account its CLI is signed in with, and each account
  comes once, on the profile the thread runs on when it has several.
  """
  @spec choices(t()) :: {[map()], [{atom(), String.t(), String.t()}], map()}
  def choices(%__MODULE__{kind: :chat} = thread) do
    {snapshot, used} =
      Repo.read_many([fn -> Domains.snapshot_loaded(thread.project) end, &in_use/0])

    host = Ontic.HostCatalog.snapshot()
    here = for {harness, names} <- host.profiles, name <- names, do: {harness, name}
    known = used ++ Map.keys(snapshot.profiles) ++ here
    on = Ontic.Instances.enabled_harnesses()

    {pairs, refused} =
      for %{key: harness} <- Grid.harnesses(),
          harness in on,
          profile <- Grid.profiles(harness, known),
          not Domains.disabled?(snapshot, {harness, profile}),
          Ontic.HostCatalog.installed?(host, harness, profile) != false,
          reduce: {[], []} do
        {pairs, refused} ->
          if Ontic.HostCatalog.signed_out?(host, harness, profile) do
            {pairs, [{harness, profile, Grid.signed_out(harness)} | refused]}
          else
            account = Ontic.HostCatalog.account(host, harness, profile)

            pair = %{
              harness: harness,
              profile: profile,
              label: pair_label(harness, profile, account && account.name),
              account: account && account.name
            }

            {[pair | pairs], refused}
          end
      end

    runs = with %{} = version <- thread.version, do: {version.harness, version.profile}
    {pairs |> Enum.reverse() |> Logins.one_each(runs), Enum.reverse(refused), snapshot.profiles}
  end

  # A helper keeps its conversation, which is on its own login.
  def choices(%__MODULE__{kind: :helper, version: %{}} = thread) do
    {pairs, _refused, domains} = choices(%{thread | kind: :chat})
    {Enum.filter(pairs, &own_login?(&1, thread.version)), [], domains}
  end

  def choices(_thread), do: {[], [], %{}}

  defp own_login?(%{harness: harness, profile: profile}, %{harness: harness, profile: own}),
    do: Ontic.Runtime.Profiles.same_login?(harness, profile, own)

  defp own_login?(_pair, _runs), do: false

  @doc """
  Whether the thread is a plain one: a standalone thread on the plain chat
  agent, which belongs to no project and may run on any mapped profile.
  """
  @spec plain?(t()) :: boolean()
  def plain?(%__MODULE__{agent: %Agent{slug: "plain"}, project: nil}), do: true
  def plain?(_thread), do: false

  defp in_use do
    Repo.all(from v in Ontic.Agents.Version, distinct: true, select: {v.harness, v.profile})
  end

  @doc ~s(How a pair reads: its account's name after the harness, "Claude, personal" when that is not known; Antigravity has one login, so without its account it reads "Antigravity".)
  @spec pair_label(atom(), String.t(), String.t() | nil) :: String.t()
  def pair_label(harness, profile, account \\ nil)
  def pair_label(:antigravity, _profile, nil), do: "Antigravity"

  def pair_label(harness, profile, account),
    do: "#{Marks.harness_text(harness)}, #{account || profile}"

  @doc ~s(The profile tag beside a harness's name in the picker: "personal"; none for Antigravity's one login.)
  @spec pair_tag(atom(), String.t()) :: String.t() | nil
  def pair_tag(:antigravity, _profile), do: nil
  def pair_tag(_harness, profile), do: profile

  @doc """
  Retry on `pair` after a turn ended early, from the thread page and from
  Home alike (ontic.web.threads.req.retry_allowed_profiles). It saves the
  pair as the thread's pick the way a composer switch does: a project
  thread's picks through `Ontic.Threads.update/3`, a chat agent's as a new
  version through `Agents.update/4`. The model is the one the harness select maps the saved model
  to, and the effort carries over when that model's catalog takes it. A
  harness that cannot use the thread's permission on this machine is
  refused before anything saves, as the composer's switch refuses it. A
  session live on another pair ends as harness_switched and the thread's
  pages reload. Then the thread's session starts on the saved pick, runs
  the interrupted turn again from its handoff, and the thread's pages and
  remote streams attach to it.

  One retry of a thread runs at a time, and one that finds a turn already
  running is refused, so two clicks never run the turn twice. With
  `stuck: session_id`, as a row's own Retry passes (`true` when the row does
  not know the session), it is also refused once the thread is no longer stuck
  on that session, or the owner settled it since.
  """
  @spec retry_on(Agent.t(), String.t() | nil, {atom(), String.t()}, keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def retry_on(%Agent{} = agent, thread_id, pair, opts \\ []) do
    key = if thread_id, do: {:thread, thread_id}, else: {:chat, agent.id}

    Runtime.with_launch_lock(key, fn -> locked_retry(agent, thread_id, key, pair, opts) end)
  end

  defp locked_retry(agent, thread_id, key, {harness, profile}, opts) do
    with :ok <- retryable(key, last_run(agent, thread_id), opts[:stuck]),
         :ok <- save_retry_pick(agent, thread_id, harness, profile),
         :ok <- end_elsewhere(key, {harness, profile}),
         :ok <- broadcast(key, :switched),
         {:ok, id} <- Runtime.start_session(agent.id, kind: :chat, thread_id: thread_id) do
      _ = Runtime.send_system(id, OnticWeb.ThreadLive.retry_text(), "retry")
      _ = broadcast(key, {:session, id})
      {:ok, id}
    end
  end

  @doc """
  What a tap on the quick switches picks, from the thread's own page and from
  another machine's alike: `"pick"` is "harness:profile:model" and keeps the
  effort and the speed tier the new model takes, `"effort"` is a level the
  model takes, `"tier"` a speed tier, or "" for its default, and `"daybreak"` is "on" or "". A model
  pick keeps Daybreak where the login has it for that model. `:error` for a pick no switch
  offers, and for another login or a speed tier on a helper, which keeps its conversation.
  """
  @spec picked(t(), map()) :: {:ok, map()} | :error
  def picked(thread, %{"pick" => pick}) when is_binary(pick) do
    current = ThreadComponents.current_runs(thread)

    with [h, profile, model] <- String.split(pick, ":", parts: 3),
         harness when not is_nil(harness) <- Grid.harness(h),
         true <-
           thread.kind != :helper or own_login?(%{harness: harness, profile: profile}, current),
         true <- offered?(harness, profile, model, current) do
      effort =
        if to_string(current.effort) in Models.efforts(harness, profile, model),
          do: current.effort

      tiers = Models.tiers(harness, profile, model)
      tier = if Enum.any?(tiers, &(&1.id == current.service_tier)), do: current.service_tier

      program = current.access_program && Models.daybreak(harness, profile, model)

      {:ok,
       %{
         harness: harness,
         profile: profile,
         model: model,
         effort: effort,
         service_tier: tier,
         access_program: program
       }}
    else
      _ -> :error
    end
  end

  def picked(thread, %{"effort" => level}) when is_binary(level) do
    current = ThreadComponents.current_runs(thread)

    if level == "" or level in Models.efforts(current.harness, current.profile, current.model),
      do: {:ok, %{current | effort: Ontic.Helpers.effort(level)}},
      else: :error
  end

  def picked(%__MODULE__{record: %{}} = thread, %{"tier" => tier}) when is_binary(tier) do
    current = ThreadComponents.current_runs(thread)
    tiers = Models.tiers(current.harness, current.profile, current.model)

    if tier == "" or Enum.any?(tiers, &(&1.id == tier)),
      do: {:ok, %{current | service_tier: if(tier != "", do: tier)}},
      else: :error
  end

  def picked(%__MODULE__{record: record, kind: kind} = thread, %{"daybreak" => ""})
      when is_map(record) or kind == :helper,
      do: {:ok, %{ThreadComponents.current_runs(thread) | access_program: nil}}

  def picked(%__MODULE__{record: record, kind: kind} = thread, %{"daybreak" => "on"})
      when is_map(record) or kind == :helper do
    current = ThreadComponents.current_runs(thread)

    case Models.daybreak(current.harness, current.profile, current.model) do
      nil -> :error
      program -> {:ok, %{current | access_program: program}}
    end
  end

  def picked(_thread, _params), do: :error

  # A model the profile's catalog or the static list offers, or the one
  # the thread runs now.
  defp offered?(harness, profile, model, current) do
    model == current.model or model in Models.models(harness, profile) or
      model in Models.models(harness)
  end

  @doc """
  Saves `picked` as what the thread runs on: a project thread's own picks, a
  new version of a chat agent's definition, or a helper's next turn. A refusal comes back in words.
  """
  @spec save_switch(t(), map(), term()) ::
          :ok | {:error, :no_change | {:refused | :stale, String.t()}}
  def save_switch(%__MODULE__{kind: :chat} = thread, picked, actor),
    do: thread |> save_picks(picked, actor) |> saved_switch()

  def save_switch(%__MODULE__{kind: :helper, slug: id} = thread, picked, _actor) do
    with true <- own_login?(picked, thread.version),
         :ok <- Ontic.Helpers.switch(id, picked) do
      :ok
    else
      false -> {:error, {:refused, "A helper stays on its own login."}}
      {:error, :not_found} -> {:error, {:refused, start_refusal(thread, :gone, nil)}}
    end
  end

  defp save_picks(%{record: %Ontic.Threads.Thread{} = record}, picked, actor),
    do: Ontic.Threads.update(record, picked, by: actor)

  defp save_picks(%{agent: agent}, picked, actor),
    do:
      Agents.update(
        actor,
        agent,
        Map.drop(picked, [:service_tier, :access_program]),
        agent.version
      )

  defp saved_switch({:ok, _saved}), do: :ok
  defp saved_switch({:error, :no_change}), do: {:error, :no_change}

  defp saved_switch({:error, {kind, reason}}) when kind in [:refused, :domain_rule],
    do: {:error, {:refused, reason}}

  defp saved_switch({:error, {:stale, _n}}),
    do: {:error, {:stale, "Nothing saved. This agent changed since the page loaded. Pick again."}}

  defp saved_switch({:error, reason}) when is_binary(reason), do: {:error, {:refused, reason}}

  defp saved_switch({:error, _reason}),
    do: {:error, {:refused, "Ontic could not save the switch. Pick again."}}

  @doc """
  Ends the live `session` for a saved pick once its turn is over. A pick of
  what the session runs already lets it go on.
  """
  @spec end_for_switch(Session.t(), map()) :: :ok | {:error, term()}
  def end_for_switch(%Session{} = session, picked) do
    thread = session.thread_id && Ontic.Threads.get(session.thread_id)

    if Ontic.Threads.switched?(session, picked) or Ontic.Threads.Place.moved?(thread, session),
      do: Runtime.switch_after_turn(session.id),
      else: Runtime.keep_harness(session.id)
  end

  defp last_run(agent, thread_id) do
    Repo.one(
      from s in Session,
        where: s.agent_id == ^agent.id and s.kind == :chat,
        where: ^Ontic.Sessions.thread_filter(thread_id),
        order_by: [desc: s.inserted_at],
        limit: 1
    )
  end

  # A retry that got here first has queued its turn on the session it started,
  # so for a row any live session means there is nothing left to retry.
  defp retryable(key, last, stuck) do
    cond do
      match?(%Session{status: status} when status in [:starting, :running, :waiting], last) ->
        {:error, {:refused, "This thread is already running."}}

      stuck && (Runtime.live?(key) or not still_stuck?(key, last, stuck)) ->
        {:error, {:refused, "This thread is not stuck any more, so nothing ran again."}}

      true ->
        :ok
    end
  end

  # The thread or agent is read again here, since another tab may have settled it.
  defp still_stuck?({kind, id}, last, stuck) do
    record = if kind == :thread, do: Ontic.Threads.get(id), else: Repo.get(Agent, id)
    Presence.unseen_stuck?(record, last) and stuck in [true, last.id]
  end

  defp save_retry_pick(agent, nil, harness, profile) do
    agent = Agents.get(agent.id)
    saved = Agents.current_version(agent)

    pick = retry_pick(saved, harness, profile)

    case Agents.update(:owner, agent, pick, agent.version, by_hand: false) do
      {:ok, _result} -> :ok
      {:error, :no_change} -> :ok
      {:error, {:domain_rule, reason}} -> {:error, {:refused, reason}}
      error -> error
    end
  end

  # A project thread's own update drops a tier the new model does not offer.
  defp save_retry_pick(_agent, thread_id, harness, profile) do
    with %Ontic.Threads.Thread{} = record <- Ontic.Threads.get(thread_id) || {:error, :no_thread},
         {:ok, _record} <-
           Ontic.Threads.update(record, retry_pick(record, harness, profile), by: :owner) do
      :ok
    end
  end

  # The model the harness select maps the saved one to, and the saved
  # effort when that model's catalog takes it, as a composer pick keeps it.
  defp retry_pick(saved, harness, profile) do
    model = Grid.model_for(harness, saved.model)

    effort =
      if to_string(saved.effort) in Harness.Models.efforts(harness, profile, model),
        do: saved.effort

    %{harness: harness, profile: profile, model: model, effort: effort}
  end

  defp end_elsewhere(key, pair) do
    with id when is_binary(id) <- Runtime.lookup(key),
         %Session{harness: harness, profile: profile} when {harness, profile} != pair <-
           session(id) do
      Runtime.switch_harness(id)
    end

    :ok
  end

  defp broadcast(key, message) do
    topic = topic(%__MODULE__{key: key})
    Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:thread, topic, message})
  end

  @doc """
  The "Run it again on" list for a session that ended early: every signed-in
  pair, those of the project's own domain first, then the other domain's. In each group the same
  program goes first, then the project's defaults, then the most headroom
  (`Ontic.Usage.headroom/2`), with the pair that ended last. Without a project the defaults and
  the headroom alone order them, with the pair that ended last. Each comes with its
  domain and headroom; and every pair that cannot run now, with its reason
  (ontic.domains.req.retry_list). When only a restart ended it, its own pair alone.
  """
  @spec retry(t(), Session.t()) :: %{allowed: [map()], refused: [map()]}
  def retry(%__MODULE__{} = t, %Session{} = ended) do
    rows = Grid.rows(t.project, in_use())

    candidates =
      for row <- rows, p <- row.profiles do
        %{
          harness: row.key,
          profile: p.name,
          label: pair_label(row.key, p.name, p.account),
          names: p.names,
          domain: Ontic.Domains.domain_of({row.key, p.name}),
          allowed?: p.allowed?,
          reason: p.reason
        }
      end

    {allowed, refused} = Enum.split_with(candidates, & &1.allowed?)
    headroom = headroom(allowed |> Enum.map(& &1.harness) |> Enum.uniq())

    spent? = &(&1.harness == ended.harness and ran_on?(&1.names, ended))

    allowed =
      allowed
      |> Enum.map(&Map.put(&1, :headroom, get_in(headroom, [&1.harness, &1.profile])))
      |> Enum.sort_by(
        &{own_domain?(t.project, &1), not spent?.(&1), own_program?(t.project, &1, ended),
         Ontic.Domains.default?(t.project, {&1.harness, &1.profile}), &1.headroom || -1},
        :desc
      )

    same = Enum.filter(allowed, spent?)

    # A restart says nothing against the login, so one button is enough.
    if ended.end_reason == :host_restarted and same != [],
      do: %{allowed: same, refused: []},
      else: %{allowed: allowed, refused: refused}
  end

  # One quick tap never moves a project's work to a login of the other domain. Without a project
  # neither the domain nor the program orders the list.
  defp own_domain?(nil, _login), do: true
  defp own_domain?(project, login), do: login.domain == project.domain

  defp own_program?(nil, _login, _ended), do: true
  defp own_program?(_project, login, ended), do: login.harness == ended.harness

  # Antigravity has one login, whatever name the session's project gave it.
  defp ran_on?(_names, %{harness: :antigravity}), do: true

  defp ran_on?(names, %{harness: harness, profile: profile}),
    do: Enum.any?(names, &Ontic.Runtime.Profiles.same_login?(harness, &1, profile))

  defp headroom(harnesses) do
    Map.new(harnesses, fn harness ->
      case Usage.headroom(harness) do
        {:ok, map} -> {harness, map}
        {:error, _reason} -> {harness, %{}}
      end
    end)
  end

  @doc """
  The session that takes the owner's next message: the live one, or the one a
  message starts. An archived thread comes back first, and a helper or a
  worker that ended is picked up again where its harness can.
  `start_refusal/3` has the words for a reason.
  """
  @spec wake(t()) :: {:ok, String.t()} | {:error, term()}
  def wake(%__MODULE__{} = thread) do
    case Runtime.lookup(thread.key) do
      nil ->
        with {:ok, id} <- start(thread) do
          _ = broadcast(thread.key, {:session, id})
          {:ok, id}
        end

      id ->
        {:ok, id}
    end
  end

  defp start(%__MODULE__{kind: :chat, record: record, agent: agent} = thread) do
    if record && record.archived_at, do: {:ok, _record} = Ontic.Threads.unarchive(record)
    Runtime.start_session(agent, kind: :chat, thread_id: thread_id(thread))
  end

  defp start(%__MODULE__{kind: :helper, slug: id, agent: agent}) do
    case session(id) do
      nil ->
        {:error, :gone}

      session ->
        if resumable?(session),
          do: Runtime.start_session(agent, resume: session),
          else: {:error, :not_resumable}
    end
  end

  defp start(%__MODULE__{kind: :worker} = thread) do
    case last_session(thread) do
      %Session{status: status} = session when status in [:idle, :starting] ->
        with :unchanged <- Runtime.wake_for_message(session), do: live(thread, session)

      %Session{status: :ended} = session ->
        with true <- resumable?(session) || {:error, :not_resumable},
             {:error, :live} <- Runtime.resume_for_message(session),
             do: live(thread, session)

      _none ->
        {:error, :not_running}
    end
  end

  defp live(thread, session) do
    case Runtime.lookup(thread.key) || (Runtime.whereis(session.id) && session.id) do
      nil -> {:error, :not_running}
      id -> {:ok, id}
    end
  end

  @doc "Whether the next session can resume `session`'s harness session by id."
  @spec resumable?(Session.t()) :: boolean()
  def resumable?(%Session{harness_session_id: nil}), do: false

  def resumable?(%Session{harness: harness, pointer: pointer}),
    do: Harness.module(harness).resumable?(pointer)

  @doc "The messages storage holds for a live session's pointer, or none."
  @spec history(Session.t() | nil) :: [map()]
  def history(%Session{pointer: pointer, harness: harness}) when is_map(pointer) do
    case Harness.module(harness).history(pointer) do
      {:ok, messages} -> messages
      _error -> []
    end
  rescue
    _error -> []
  end

  def history(_session), do: []

  @doc "The visit mark used to extend the latest history page."
  def last_visit(%__MODULE__{kind: :chat, agent: agent} = thread),
    do: Context.Since.last_visit(agent, thread_id(thread))

  def last_visit(_thread), do: nil

  # The session whose store holds the conversation. A session that goes on with
  # an ended one has no store until its harness answers, so until then the one
  # before it tells the history.
  defp told_by(%Session{pointer: nil, harness_session_id: nil, parent_session_id: id} = session)
       when is_binary(id) do
    with %Session{} = previous <- Repo.get(Session, id),
         true <- Session.resumed?(previous, session) do
      told_by(previous)
    else
      _ -> session
    end
  end

  defp told_by(session), do: Unpacked.file(session)

  @doc "One complete page of stored turns and the cursor for the previous page."
  def window(session, cursor, from) do
    session = told_by(session)

    case history_reader(session) do
      :history ->
        message_window(session, cursor, from)

      {:ok, reader} ->
        case reader.window(session.pointer, cursor, from) do
          {:ok, page} -> page
          {:error, _reason} -> empty_window()
        end
    end
  end

  @doc """
  Loads a bounded bidirectional window centered on `target` (`{:turn, n}`,
  `{:cursor, c}`, or a `Search.run/3` match map) via `Search.centered_window/3`.
  """
  def centered_window(session, target, opts \\ [])
  def centered_window(nil, _target, _opts), do: empty_centered_window()

  def centered_window(%Session{} = session, target, opts) do
    session = told_by(session)

    case history_reader(session) do
      {:ok, _reader} ->
        Search.centered_window(session, target, opts)

      :history ->
        Search.centered_window(&window(session, &1, nil), target, opts)
    end
  end

  @doc """
  The window around `target` as `centered_window/3` reads it, ten turns to each side, or as
  many fewer as it takes to draw at most `most` entries. The target's own turn always comes
  whole.
  """
  @spec window_around(Session.t() | nil, term(), pos_integer()) :: map()
  def window_around(session, target, most) do
    Enum.reduce_while([10, 5, 2, 1, 0], nil, fn radius, last ->
      page = centered_window(session, target, radius: radius)
      # A store that cannot read around a turn answers the same page again.
      if page == last or drawn(page) <= most, do: {:halt, page}, else: {:cont, page}
    end)
  end

  defp drawn(page) do
    {entries, _state} = Entries.reattach(page.messages, [], nil)
    length(entries)
  end

  @doc "How many prompts `session` stores."
  @spec prompt_total(Session.t()) :: non_neg_integer()
  def prompt_total(%Session{} = session) do
    session = told_by(session)

    case history_reader(session) do
      {:ok, _reader} -> Search.prompt_total(session)
      :history -> Enum.count(history(session), &(&1.role == :user))
    end
  end

  @doc "The prompts at `places` of what `session` stores, without the turns between them."
  @spec prompts_at(Session.t(), [pos_integer()]) :: %{pos_integer() => map()}
  def prompts_at(%Session{} = session, places) do
    session = told_by(session)

    case history_reader(session) do
      {:ok, _reader} ->
        Search.prompts_at(session, places)

      :history ->
        prompts = Enum.filter(history(session), &(&1.role == :user))

        for {prompt, place} <- Enum.with_index(prompts, 1),
            place in places,
            into: %{},
            do: {place, prompt}
    end
  end

  @doc """
  Loads the next forward page of turns after `newer_cursor` toward the live tail
  via `Search.window_after/3`.
  """
  def window_after(session, newer_cursor, opts \\ [])
  def window_after(nil, _newer_cursor, _opts), do: empty_centered_window()
  def window_after(_session, nil, _opts), do: empty_centered_window()

  def window_after(%Session{} = session, newer_cursor, opts) do
    session = told_by(session)

    case history_reader(session) do
      {:ok, _reader} ->
        Search.window_after(session, newer_cursor, opts)

      :history ->
        history_window_after(session, newer_cursor, Keyword.get(opts, :count, 10))
    end
  end

  defp history_window_after(session, newer_cursor, count) when is_integer(newer_cursor) do
    messages = history(session)
    indexed = Enum.with_index(messages)

    prompts =
      for {%{role: :user}, idx} <- indexed, idx >= newer_cursor do
        idx
      end

    case prompts do
      [] ->
        empty_centered_window()

      _ ->
        taken = Enum.take(prompts, count)
        rest = Enum.drop(prompts, count)
        start_idx = hd(taken)
        stop_idx = if rest == [], do: length(messages), else: hd(rest)
        visible = Enum.slice(messages, start_idx, stop_idx - start_idx)
        before_count = Enum.count(indexed, fn {m, idx} -> m.role == :user and idx < start_idx end)

        %{
          messages: visible,
          cursor: if(start_idx > 0, do: start_idx),
          newer_cursor: if(rest != [], do: hd(rest)),
          has_newer?: rest != [],
          prompts: length(taken),
          before: before_count,
          after: length(rest),
          total_prompts: before_count + length(prompts)
        }
    end
  end

  defp history_window_after(_session, _newer_cursor, _count), do: empty_centered_window()

  defp empty_centered_window do
    %{
      messages: [],
      cursor: nil,
      newer_cursor: nil,
      has_newer?: false,
      prompts: 0,
      before: 0,
      after: 0,
      total_prompts: 0
    }
  end

  @doc """
  Counts prompts strictly before `cursor` using `OffsetIndex` when Postgres
  holds zero `turns` rows (for example, attached external CLI sessions).
  """
  @spec prompt_count_before(Session.t() | nil, term()) :: non_neg_integer() | nil
  def prompt_count_before(%Session{harness: harness} = session, cursor)
      when is_integer(cursor) do
    with {:ok, path} <- locate_transcript(session),
         {:ok, _size, offsets} <- OffsetIndex.prompts(harness, path),
         total when total > 0 <- tuple_size(offsets) do
      count_before_cursor(offsets, total, cursor)
    else
      _ -> nil
    end
  end

  def prompt_count_before(_session, _cursor), do: nil

  defp count_before_cursor(offsets, total, cursor) do
    # Binary search for the first offset >= cursor.
    do_count_before(offsets, 0, total, cursor)
  end

  defp do_count_before(_offsets, low, high, _cursor) when low >= high, do: low

  defp do_count_before(offsets, low, high, cursor) do
    mid = div(low + high, 2)

    if offset_pos(elem(offsets, mid)) < cursor do
      do_count_before(offsets, mid + 1, high, cursor)
    else
      do_count_before(offsets, low, mid, cursor)
    end
  end

  defp offset_pos({pos, _len}) when is_integer(pos), do: pos
  defp offset_pos(pos) when is_integer(pos), do: pos

  defp locate_transcript(%Session{external_path: path})
       when is_binary(path) and path != "" do
    if File.regular?(path), do: {:ok, path}, else: :error
  end

  defp locate_transcript(%Session{pointer: %{} = pointer} = session) do
    case history_reader(session) do
      {:ok, ClaudeHistory} -> ClaudeHistory.locate(pointer)
      {:ok, CodexHistory} -> CodexHistory.locate(pointer)
      {:ok, GrokStore} -> GrokStore.locate(pointer)
      {:ok, AgyStore} -> AgyStore.locate(pointer)
      _ -> :error
    end
  end

  defp locate_transcript(_session), do: :error

  @doc """
  Reads a single assistant message's text on demand for Copy Reply when the
  message has aged out of the socket's bounded in-memory reply cache.
  """
  @spec stored_reply_text(Session.t() | nil, String.t() | nil) :: String.t() | nil
  def stored_reply_text(nil, _msg_id), do: nil
  def stored_reply_text(_session, nil), do: nil

  def stored_reply_text(%Session{} = session, "msg-" <> raw_id) do
    stored_reply_text(session, raw_id)
  end

  def stored_reply_text(%Session{} = session, message_id) when is_binary(message_id) do
    history(session)
    |> Enum.find_value(fn
      %{role: :assistant, message_id: ^message_id, text: text} when is_binary(text) -> text
      _ -> nil
    end)
  end

  defp message_window(session, cursor, from) do
    messages = history(session)
    indexed = Enum.with_index(messages)

    prompts =
      for {%{role: :user} = message, index} <- indexed, cursor == nil or index < cursor do
        {index, message.at}
      end

    latest = Enum.take(prompts, -10)
    older = Enum.drop(prompts, -10)

    page =
      Enum.reduce_while(Enum.reverse(Enum.take(older, -30)), latest, fn prompt, page ->
        case page do
          [{_, at} | _] ->
            if newer?(at, from), do: {:cont, [prompt | page]}, else: {:halt, page}

          [] ->
            {:halt, page}
        end
      end)

    count = length(page)
    start = if length(prompts) > count, do: page |> hd() |> elem(0)
    visible = Enum.slice(messages, start || 0, (cursor || length(messages)) - (start || 0))

    %{messages: visible, cursor: start, prompts: count, before: length(prompts) - count}
  end

  defp empty_window, do: %{messages: [], cursor: nil, prompts: 0, before: 0}

  defp newer?(at, %DateTime{} = from) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, time, _} -> newer?(time, from)
      _ -> false
    end
  end

  defp newer?(%DateTime{} = at, %DateTime{} = from), do: DateTime.compare(at, from) == :gt
  defp newer?(_at, _from), do: false

  @doc "The offset of the first displayed prompt in stored history."
  def window_offset(_session, %{cursor: nil}), do: 0
  def window_offset(_session, %{before: before}), do: before

  def window_offset(%Session{} = session, page) do
    others = if session.kind == :helper, do: [:system, :peer], else: [:system]

    last = Enum.find(Enum.reverse(page.messages), &(&1.role == :user))

    count =
      Repo.aggregate(
        from(t in Turn,
          where: by_owner?(t.by) or t.by in ^others,
          where: t.session_id in ^resumed(session, []) or t.session_id == ^session.id,
          where: t.started_at <= ^prompt_at(last)
        ),
        :count
      )

    if count == 0 do
      prompt_count_before(session, page.cursor) || 0
    else
      max(0, count - page.prompts)
    end
  end

  @doc """
  How many turns the page does not hold, for the strip beside it
  (ontic.web.threads.req.turn_spine): `{owner, agents}`, the owner's and those that an agent's
  message began (`Ontic.Sessions.Turn.agent?/2`). They are those among the first `before` prompts of `chain`, and
  all of the `earlier` sessions. One count, which reads no text. A conversation that Ontic
  did not run has no turns on record, so there each prompt counts as the owner's.
  """
  @spec earlier_turns([String.t()], non_neg_integer(), [String.t()]) ::
          {non_neg_integer(), non_neg_integer()}
  def earlier_turns(_chain, 0, []), do: {0, 0}

  def earlier_turns(chain, before, earlier) do
    first =
      from t in Turn,
        where: t.session_id in ^chain and (by_owner?(t.by) or t.by in [:system, :peer]),
        order_by: t.started_at,
        limit: ^before,
        select: %{by: t.by, via: t.via}

    {known, own, agents} = writers(subquery(first))

    {_known, own_before, agents_before} =
      if earlier == [],
        do: {0, 0, 0},
        else: writers(from t in Turn, where: t.session_id in ^earlier)

    {if(known == 0, do: before, else: own) + own_before, agents + agents_before}
  end

  defp writers(turns) do
    vias = Turn.agent_vias()

    Repo.one(
      from t in turns,
        select:
          {count(), filter(count(), by_owner?(t.by)),
           filter(count(), t.by == :peer and (is_nil(t.via) or t.via in ^vias))}
    )
  end

  defp prompt_at(%{at: at}) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, time, _} -> time
      _ -> DateTime.utc_now()
    end
  end

  defp prompt_at(%{at: %DateTime{} = at}), do: at
  defp prompt_at(_message), do: DateTime.utc_now()

  @doc "Find a call without building the rest of the conversation."
  def stored_call(session, id) do
    session = told_by(session)

    case history_reader(session) do
      :history ->
        Enum.find_value(history(session), fn message ->
          Enum.find(Map.get(message, :tools, []), &(&1.call_id == id))
        end)

      {:ok, reader} ->
        reader.call(session.pointer, id)
    end
  end

  @doc """
  One subagent's transcript, read lazily from the harness's storage for the
  thread's subagent drawer (ontic.web.threads.req.subagent_transcript).
  It reads the disk only and never the database.
  """
  @spec subagent_transcript(Session.t() | nil, String.t()) ::
          {:ok, Ontic.Harness.Subagent.transcript()} | {:error, term()}
  def subagent_transcript(session, work_id), do: Ontic.Harness.Subagent.read(session, work_id)

  @doc """
  The end of what one of the program's background commands printed so far:
  from the live session when the program told it, else from the program's
  own file.
  """
  @spec job_output(Session.t() | nil, String.t()) ::
          {:ok, {String.t(), boolean()}} | {:error, term()}
  def job_output(nil, _job_id), do: {:error, :gone}

  def job_output(session, job_id) do
    case Runtime.job_output(session.id, job_id) do
      {text, cut?} when is_binary(text) -> {:ok, {text, cut?}}
      _not_told -> Ontic.Harness.Subagent.output(session, job_id)
    end
  end

  @doc """
  The summary the harness wrote at compaction `id`
  (ontic.web.threads.req.compact_divider), read on demand from the
  session's own storage, as `Ontic.Sessions.Compactions.summary/2` answers.
  """
  @spec compaction(Session.t() | nil, String.t()) :: {:ok, map()} | {:error, term()}
  def compaction(nil, _id), do: {:error, :gone}
  def compaction(session, id), do: session |> told_by() |> Compactions.summary(id)

  @doc """
  `compaction/2` of `session`, else of an earlier session of its thread, whose divider the page
  shows too. Why `session` has none is the answer when nobody has it.
  """
  @spec find_compaction(Session.t() | nil, String.t()) :: {:ok, map()} | {:error, term()}
  def find_compaction(nil, _id), do: {:error, :gone}

  def find_compaction(session, id) do
    with {:error, reason} <- compaction(session, id) do
      session
      |> resume_sessions()
      |> Stream.drop(1)
      |> Stream.map(&compaction(session(&1.id), id))
      |> Enum.find({:error, reason}, &match?({:ok, _found}, &1))
    end
  end

  @doc """
  Reads the transcript of `session` for its compactions and keeps them
  (`Ontic.Sessions.Compactions.backfill/3`).
  """
  @spec read_compactions(Session.t()) :: :ok | {:error, term()}
  def read_compactions(session) do
    sessions = resume_sessions(session)
    own = store_chain(sessions)
    Compactions.backfill(session, told_by(session), Enum.filter(sessions, &(&1.id in own)))
  end

  defp history_reader(%Session{harness: harness, pointer: pointer}) when is_map(pointer) do
    case Harness.module(harness) do
      Ontic.Harness.Claude -> {:ok, ClaudeHistory}
      Ontic.Harness.Codex -> {:ok, CodexHistory}
      Ontic.Harness.Grok -> {:ok, GrokStore}
      Ontic.Harness.Antigravity -> {:ok, AgyStore}
      _override -> :history
    end
  end

  defp history_reader(_session), do: :history

  @doc """
  A refusal's reason for the server log in a word or two, never its terms:
  a launch that raised can carry the session's bearer in its arguments.
  """
  @spec reason_word(term()) :: String.t()
  def reason_word(reason) when is_atom(reason), do: Atom.to_string(reason)
  def reason_word({tag, _detail}) when is_atom(tag), do: Atom.to_string(tag)
  def reason_word({%{__exception__: true} = e, _stack}), do: inspect(e.__struct__)
  def reason_word(%{__exception__: true} = e), do: inspect(e.__struct__)
  def reason_word(_reason), do: "unexpected"

  @doc """
  What broke when a session did not start for `reason`, in a word for Ask Operator, or nil
  for a refusal that the owner reads in words and a race that the next try settles.
  """
  @spec broke(term()) :: String.t() | nil
  def broke({:refused, _text}), do: nil
  def broke({:unknown_profile, _harness, _name}), do: nil
  def broke(reason) when reason in [:live, :not_resumable, :not_running, :quiet], do: nil
  def broke(reason), do: reason_word(reason)

  @doc """
  Why a session of `thread` did not start and what to do about it, for its own
  page and for a linked machine's page. The linked page names this machine with
  `on`, since "this machine" would read there as the wrong one.
  """
  @spec start_refusal(t(), term(), String.t() | nil) :: String.t()
  def start_refusal(thread, reason, on \\ nil)

  def start_refusal(_thread, {:refused, text}, nil), do: text
  def start_refusal(_thread, {:refused, text}, on), do: "On #{on}: #{text}"

  def start_refusal(_thread, :live, _on),
    do: "This agent has a live session already. Send again."

  def start_refusal(_thread, :deploy_verifying, _on),
    do: "Ontic is verifying a deploy right now. Send again in a moment."

  def start_refusal(_thread, :quiet, _on),
    do: "Ontic is running for reading only, so no agent starts. Restart it normally first."

  def start_refusal(thread, {:unknown_profile, harness, name}, on) do
    harness = Marks.harness_text(harness)

    way_out =
      if pairs(thread) == [],
        do: "Sign in to #{harness} there first.",
        else: "Pick another one in the thread's model menu."

    "#{on || "This machine"} has no #{harness} profile named #{name}. #{way_out}"
  end

  def start_refusal(%{kind: :helper}, :gone, _on), do: "This helper's session is gone."

  def start_refusal(%{kind: :worker}, :not_running, _on),
    do: "This worker isn't running, so it can't take a message."

  def start_refusal(%{kind: :worker}, :not_resumable, _on),
    do: "This worker's harness cannot pick it up again. Retry it on another profile instead."

  def start_refusal(%{kind: :worker}, reason, _on) when reason in [:no_worktree, :worktree_gone],
    do:
      "This worker's worktree is gone and could not be brought back. Start a new worker on its ticket."

  def start_refusal(%{kind: :worker}, :worktree_busy, _on),
    do: "Another live session works in this worker's worktree. End that one, then send again."

  def start_refusal(_thread, :worktree_busy, _on),
    do: "Another live session works in this thread's worktree. End that one, then send again."

  def start_refusal(_thread, :worktree_pending, _on),
    do: "This thread's worktree is still being made. Send again when it is ready."

  def start_refusal(_thread, reason, _on)
      when reason in [:folder_gone, :worktree_gone, :worktree_failed],
      do: "This thread's folder is not there. Pick another one in the thread, next to the model."

  def start_refusal(thread, :not_resumable, _on) do
    words = "#{harness(thread)} can't resume this helper."
    if thread.parent, do: words <> " Ask #{thread.parent.name} instead.", else: words
  end

  def start_refusal(thread, reason, on) do
    Logger.warning("session start refused: #{reason_word(reason)}")

    signed_out(thread, on) || missing(reason, thread, on) ||
      "Ontic could not start a session on #{harness(thread)}#{on && " on #{on}"}."
  end

  # The CLI itself is not on the machine, or not one Ontic can run.
  defp missing({tag, harness}, _thread, on) when tag in [:native_unavailable, :no_executable],
    do: missing(harness, on)

  defp missing(:enoent, %__MODULE__{version: %{harness: harness}}, on), do: missing(harness, on)
  defp missing(_reason, _thread, _on), do: nil

  defp missing(harness, on) do
    name = Marks.harness_text(harness)

    "#{name} does not run on #{on || "this machine"}. Install it there and sign in, then send again."
  end

  defp signed_out(%__MODULE__{version: %{harness: harness, profile: profile}}, on) do
    if Ontic.HostCatalog.signed_out?(Ontic.HostCatalog.snapshot(), harness, profile),
      do:
        "#{profile} is not signed in. Sign in to #{Marks.harness_text(harness)} on #{on || "this machine"}, then send again."
  end

  @doc "A session record by id, or nil."
  @spec session(String.t() | nil) :: Session.t() | nil
  def session(nil), do: nil
  def session(id), do: Repo.get(Session, id)

  @doc """
  The place of turn `seq` of `session` among the prompts its harness
  session stores: one past the prompted turns before it, in this session
  and in the sessions it resumed by id (a harness stores one prompt per
  turn the owner or Ontic started, and none for a turn the agent started).
  """
  @spec prompt_number(Session.t(), pos_integer()) :: pos_integer()
  def prompt_number(%Session{} = session, seq) do
    resumed = resumed(session, [])

    before =
      Repo.aggregate(
        from(t in Turn,
          where: by_owner?(t.by) or t.by == :system,
          where: t.session_id in ^resumed or (t.session_id == ^session.id and t.seq < ^seq)
        ),
        :count
      )

    before + 1
  end

  # The sessions a session resumed by id, back to the one that started
  # fresh. A worker's parent can be the session that started it, which it
  # did not resume.
  defp resumed(%Session{parent_session_id: nil}, ids), do: ids

  defp resumed(%Session{parent_session_id: id} = session, ids) do
    with false <- id in ids,
         %Session{} = parent <- Repo.get(Session, id),
         true <- Session.resumed?(parent, session) do
      resumed(parent, [id | ids])
    else
      _ -> ids
    end
  end

  @doc """
  The turn `over` of a session (`turn_over/2`), or its newest ended one when `over` names none
  of it. The newest can be a later one: what waited behind a turn starts the next at once.
  """
  @spec ended_turn(String.t(), {String.t(), pos_integer()} | nil) :: Turn.t() | nil
  def ended_turn(session_id, {session_id, seq}),
    do: Repo.one(from t in Turn, where: t.session_id == ^session_id and t.seq == ^seq)

  def ended_turn(session_id, _none) do
    Repo.one(
      from t in Turn,
        where: t.session_id == ^session_id and not is_nil(t.ended_at),
        order_by: [desc: t.seq],
        limit: 1
    )
  end

  @doc "The session and number of the turn that the event `stamped` ends, else `was`."
  @spec turn_over(map(), {String.t(), pos_integer()} | nil) :: {String.t(), pos_integer()} | nil
  def turn_over(%{event: {kind, _info}, session_id: id, turn_seq: seq}, _was)
      when kind in [:turn_done, :turn_failed],
      do: {id, seq}

  def turn_over(_stamped, was), do: was

  @doc "Whether a restart stopped the newest turn of a session, and no other turn began since."
  @spec cut?(String.t()) :: boolean()
  def cut?(session_id) do
    query =
      from t in Turn,
        where: t.session_id == ^session_id,
        order_by: [desc: t.seq],
        limit: 1,
        select: {t.ended_at, t.stop_reason}

    case Repo.one(query) do
      nil -> false
      {ended_at, stop_reason} -> ended_at == nil or stop_reason == "host_restarted"
    end
  end

  @doc "The turns of a session that Recovery resumed by id after a restart, and those that ended with no answer."
  @spec marked_turns(String.t()) :: [map()]
  def marked_turns(session_id) do
    Repo.all(
      from t in Turn,
        where: t.session_id == ^session_id and t.stop_reason in ["host_restarted", "no_text"],
        order_by: [asc: t.seq],
        select: map(t, [:seq, :ended_at, :stop_reason])
    )
  end

  @doc """
  The turns that failed in the transcript of `session`, its own and those of the sessions
  it resumed by id, oldest first, each with its harness and the words it ended with.
  """
  @spec failed_turns(Session.t() | nil) :: [map()]
  def failed_turns(nil), do: []

  def failed_turns(%Session{} = session) do
    ids = [session.id | resumed(session, [])]

    Repo.all(
      from t in Turn,
        join: s in Session,
        on: s.id == t.session_id,
        where: t.session_id in ^ids and not is_nil(t.ended_at),
        where: t.stop_reason == "turn_error" or not is_nil(t.stop_detail),
        order_by: [asc: t.ended_at],
        select: %{
          session_id: t.session_id,
          seq: t.seq,
          started_at: t.started_at,
          ended_at: t.ended_at,
          stop_detail: t.stop_detail,
          harness: s.harness
        }
    )
  end

  @doc """
  Deploy receipt lines for `session_id` (both live and ended sessions),
  keyed by deploy id so ThreadLive renders one deploy outcome instead of a
  generic restart line for the same turn.
  """
  @spec ship_receipts(String.t() | [String.t()]) :: [map()]
  def ship_receipts(session_id) when is_binary(session_id), do: ship_receipts([session_id])

  def ship_receipts(session_ids) when is_list(session_ids) do
    ids = session_ids |> Enum.filter(&is_binary/1) |> Enum.uniq()

    if ids == [] do
      []
    else
      hold = Enum.find_value(ids, &Ontic.Ops.ShipReceipt.hold_for_session/1)

      terminal =
        ids
        |> Ontic.Ops.ShipReceipt.receipts_for_session()
        |> Enum.map(fn attempt ->
          line = Ontic.Ops.ShipReceipt.thread_line(attempt)

          if match?(%{deploy_id: did} when did == attempt.deploy_id, hold),
            do: Map.put(line, :verifying_session, hold[:session_id]),
            else: line
        end)

      verifying =
        case hold do
          %{deploy_id: deploy_id} = meta ->
            if Enum.any?(terminal, &(&1.deploy_id == deploy_id)),
              do: [],
              else: [Ontic.Ops.ShipReceipt.verifying_line(meta)]

          nil ->
            []
        end

      terminal ++ verifying
    end
  end

  def ship_receipts(_), do: []

  ## Items

  @doc """
  The open ask, tool and draft holds of a session (`Ontic.Agents.Presence.hold_kinds/0`,
  the kinds its presence counts), and of the helpers it has live
  (ontic.helpers), oldest first. A draft shows in its thread as the same
  sign-off object home shows (ontic.attention.signoff_lists_facts).
  """
  @spec open_holds(String.t()) :: [Hold.t()]
  def open_holds(session_id) do
    ids = with_helpers(session_id)

    Repo.all(
      from h in Hold,
        where: ^Hold.waiting(),
        where: h.session_id in ^ids and h.kind in ^Presence.hold_kinds(),
        order_by: [asc: h.n]
    )
    |> Enum.map(&Hold.current/1)
  end

  # The session and the helpers it has live, whose holds show in its thread.
  defp with_helpers(session_id),
    do: [session_id | Ontic.Helpers.live_below(session_id)]

  @doc "Whether `session_id` is a live helper of session `parent_id`."
  @spec helper_of?(String.t() | nil, String.t() | nil) :: boolean()
  def helper_of?(session_id, parent_id) when is_binary(session_id) and is_binary(parent_id),
    do: session_id in Ontic.Helpers.live_below(parent_id)

  def helper_of?(_session_id, _parent_id), do: false

  @doc """
  The helper sessions that `session` and the sessions it continues asked
  for (`helpers.ask` and `helpers.council`), oldest first, for the
  thread's tool lines and links. `chain` adds the thread's earlier
  sessions (`resume_chain/1`), so an ended thread keeps its helpers' links.
  """
  @spec helpers(Session.t() | nil, [String.t()]) :: [Session.t()]
  def helpers(session, chain \\ [])

  def helpers(nil, _chain), do: []

  def helpers(%Session{} = session, chain) do
    ids =
      case session.harness_session_id do
        nil ->
          [session.id]

        hid ->
          Repo.all(
            from s in Session,
              where: s.agent_id == ^session.agent_id and s.harness_session_id == ^hid,
              select: s.id
          )
      end

    Repo.all(
      from s in Session,
        where:
          s.kind == :helper and s.parent_session_id in ^Enum.uniq([session.id | ids] ++ chain),
        order_by: [asc: s.inserted_at]
    )
  end

  @doc """
  Every ask, tool and draft hold of a session, pending and settled, oldest
  first: a reattached page places each under its call's owner line, so a
  settled hold keeps its receipt where it showed live.
  """
  @spec holds(String.t()) :: [Hold.t()]
  def holds(session_id) do
    ids = with_helpers(session_id)

    Repo.all(
      from h in Hold,
        where: h.session_id in ^ids and h.kind in ^Presence.hold_kinds(),
        order_by: [asc: h.n]
    )
    |> Enum.map(&Hold.current/1)
  end

  @doc false
  def holds([id | _] = chain, messages, ring, opts \\ []) do
    chain = Enum.uniq(chain ++ with_helpers(id))
    tools = for message <- messages, tool <- Map.get(message, :tools, []), do: tool
    calls = Enum.map(tools, & &1.call_id)

    refs =
      for tool <- tools,
          Ontic.Activity.call(tool.name, nil).tool in ["outbox.draft", "decisions.ask"],
          words = tool |> Entries.stored_raw() |> Entries.raw_words(),
          ref = words[:hold_ref] || words[:asked_ref],
          do: ref

    calls =
      calls ++
        for %{event: {_, %{call_id: call_id}}} <- ring, is_binary(call_id), do: call_id

    pending = Keyword.get(opts, :pending, true)

    if pending or calls != [] or refs != [] do
      match =
        Enum.reduce(
          [
            pending && Hold.waiting(),
            refs != [] && dynamic([h], h.ref in ^refs),
            calls != [] && dynamic([h], fragment("?->>'tool_use_id'", h.payload) in ^calls)
          ]
          |> Enum.filter(& &1),
          fn cond_dyn, acc -> dynamic([h], ^acc or ^cond_dyn) end
        )

      own = dynamic([h], h.session_id in ^chain and ^match)

      Repo.all(
        from h in Hold,
          where: h.kind in ^Presence.hold_kinds(),
          where: ^elsewhere(own, opts[:thread], pending),
          order_by: [asc: h.n]
      )
      |> Enum.map(&Hold.current/1)
    else
      []
    end
  end

  @doc """
  The hold `ref` (h-42) that a session of `thread` or a helper of one opened, waiting or settled,
  or nil. A thread shows the kinds in `Ontic.Agents.Presence.hold_kinds/0`.
  """
  @spec hold(t(), String.t()) :: Hold.t() | nil
  def hold(%__MODULE__{} = thread, ref),
    do: thread |> own_holds(dynamic([h], h.ref == ^ref)) |> List.first()

  @doc """
  The newest `limit` holds of `kinds` in `thread` that wait no more, the newest first, below the
  number `before` when it is given.
  """
  @spec settled(t(), [atom()], pos_integer() | nil, pos_integer()) :: [Hold.t()]
  def settled(%__MODULE__{} = thread, kinds, before, limit) do
    older = if before, do: dynamic([h], h.n < ^before), else: true
    settled = dynamic([h], not (^Hold.waiting()))

    Repo.all(
      from h in Hold,
        where: h.kind in ^kinds,
        where: ^settled,
        where: ^opened_in(thread),
        where: ^older,
        order_by: [desc: h.n],
        limit: ^limit
    )
  end

  @doc "The holds of `thread` that own one of `calls`, by its call id or by the ref it answered."
  @spec call_holds(t(), [map()]) :: [Hold.t()]
  def call_holds(_thread, []), do: []

  def call_holds(thread, calls) do
    ids = Enum.map(calls, & &1.call_id)
    refs = for call <- calls, ref = call[:hold_ref] || call[:asked_ref], do: ref

    own_holds(
      thread,
      dynamic([h], h.ref in ^refs or fragment("?->>'tool_use_id'", h.payload) in ^ids)
    )
  end

  defp own_holds(thread, which) do
    Repo.all(
      from h in Hold,
        where: h.kind in ^Presence.hold_kinds(),
        where: ^which,
        where: ^opened_in(thread),
        order_by: [asc: h.n]
    )
    |> Enum.map(&Hold.current/1)
  end

  defp opened_in(%__MODULE__{kind: :helper, slug: id}), do: dynamic([h], h.session_id == ^id)

  defp opened_in(thread) do
    ids = from(s in sessions(thread), select: s.id)
    dynamic([h], h.session_id in subquery(ids) or h.session_id in subquery(helpers_of(ids)))
  end

  defp helpers_of(ids) do
    from(s in Session,
      where:
        s.kind == :helper and
          coalesce(s.root_session_id, s.parent_session_id) in subquery(ids),
      select: s.id
    )
  end

  # With `thread:`, the pending holds of all the thread's sessions and of
  # the helpers they started join the chain's, in the same read: what
  # `Ontic.Agents.Presence` counts for the thread, so an ask an earlier
  # session opened stays in the thread while the rail counts it.
  defp elsewhere(own, %__MODULE__{kind: kind} = thread, true) when kind in [:chat, :worker] do
    dynamic([h], ^own or (^Hold.waiting() and ^opened_in(thread)))
  end

  defp elsewhere(own, _thread, _pending), do: own

  @doc false
  def time_bounds([]), do: nil

  def time_bounds(times) do
    {first, last} = Enum.min_max_by(times, &DateTime.to_unix(&1, :microsecond))

    {DateTime.truncate(first, :second),
     DateTime.add(DateTime.truncate(DateTime.shift_zone!(last, "Etc/UTC"), :second), 1)}
  end

  @doc false
  def message_turns(ids, bounds) do
    turns =
      from t in Turn,
        where: t.session_id in ^ids,
        order_by: [asc: t.started_at],
        select: map(t, [:session_id, :seq, :by, :started_at, :ended_at, :plan])

    turns =
      case bounds do
        {first, last} ->
          from t in turns,
            where: t.started_at < ^last and (is_nil(t.ended_at) or t.ended_at >= ^first)

        nil ->
          turns
      end

    Repo.all(turns)
  end

  @doc """
  The runs of a page's `entries` with the step list their turn ended with, from `turns`
  (`message_turns/2`). A run that has one keeps it.
  """
  @spec put_plans([map()], [map()]) :: [map()]
  def put_plans(entries, turns) do
    if Enum.any?(turns, & &1.plan) do
      Enum.map(entries, fn
        %{type: :run, plan: []} = run ->
          turn = recorded_turn(run, turns)
          steps = turn && Activity.plan_steps(%{"plan" => turn.plan})
          %{run | plan: steps || []}

        entry ->
          entry
      end)
    else
      entries
    end
  end

  @doc "The one of `turns`, a thread's oldest first, that `run` came from, or nil."
  @spec recorded_turn(map(), [map()]) :: map() | nil
  def recorded_turn(%{turn_key: {id, seq}}, turns),
    do: Enum.find(turns, &(&1.session_id == id and &1.seq == seq))

  def recorded_turn(%{session_id: id, turn_seq: seq}, turns)
      when is_binary(id) and is_integer(seq),
      do: Enum.find(turns, &(&1.session_id == id and &1.seq == seq))

  def recorded_turn(%{turn_seq: seq} = run, turns) when is_integer(seq) do
    case Enum.filter(turns, &(&1.seq == seq)) do
      [turn] -> turn
      matches -> turn_at(run, matches)
    end
  end

  def recorded_turn(run, turns), do: turn_at(run, turns)

  defp turn_at(run, turns) do
    case run.at do
      %DateTime{microsecond: {_, precision}} = at ->
        # A queued turn starts at the preceding reply's end. The end
        # stamp belongs to the reply, even if we render it after dequeue.
        unit = timestamp_unit(precision)

        Enum.find(turns, fn turn ->
          turn.ended_at && DateTime.compare(DateTime.truncate(turn.ended_at, unit), at) == :eq
        end) ||
          Enum.find(Enum.reverse(turns), fn turn ->
            start = DateTime.truncate(turn.started_at, unit)
            finish = turn.ended_at && DateTime.truncate(turn.ended_at, unit)

            DateTime.compare(start, at) != :gt and
              (is_nil(finish) or DateTime.compare(finish, at) != :lt)
          end)

      nil when is_integer(run.turn) and run.turn > 0 ->
        turns
        |> Enum.filter(&(&1.by in [:owner, :system, :peer]))
        |> Enum.at(run.turn - 1)

      nil ->
        nil
    end
  end

  defp timestamp_unit(0), do: :second
  defp timestamp_unit(precision) when precision <= 3, do: :millisecond
  defp timestamp_unit(_precision), do: :microsecond

  @doc "Whether live session `session_id` has taken message id `message_id` already."
  @spec taken?(String.t(), String.t()) :: boolean()
  def taken?(session_id, message_id) do
    Repo.exists?(
      from r in Ontic.Runtime.Inbox.Row,
        where: r.session_id == ^session_id and r.message_id == ^message_id
    )
  end

  @doc """
  The turn a message belongs to, as `%{session: id, turn: seq}`: the session
  that actually ran it, among `session_id` and the sessions it resumed, and
  that turn's seq there, the number the session reader shows
  (ontic.web.threads.req.message_reference).

    * `:reply`, `at` its turn's end: the newest turn started by then.
    * `:prompt`, `at` the time the harness stored it: the newest turn they or
      a sender started by then, which took it.
    * `{:sent, message_id}`, a prompt sent on this page: the turn its inbox
      row went out in, nil while it waits.
  """
  @spec turn_ref(String.t() | nil, DateTime.t() | nil, :prompt | :reply | {:sent, String.t()}) ::
          %{session: String.t(), turn: pos_integer()} | nil
  def turn_ref(session_id, _at, {:sent, message_id})
      when is_binary(session_id) and is_binary(message_id) do
    chain = resume_chain(session(session_id))

    case Repo.one(
           from r in Ontic.Runtime.Inbox.Row,
             where: r.session_id in ^chain and r.message_id == ^message_id,
             where: not is_nil(r.delivered_at),
             limit: 1
         ) do
      nil ->
        nil

      row ->
        delivered_turn_ref(row)
    end
  end

  def turn_ref(session_id, %DateTime{} = at, side)
      when is_binary(session_id) and side in [:prompt, :reply] do
    case resume_chain(session(session_id)) do
      [] ->
        nil

      chain ->
        query =
          from t in Turn,
            where: t.session_id in ^chain,
            order_by: [desc: t.started_at],
            limit: 1

        query =
          case side do
            :reply ->
              from t in query, where: t.started_at <= ^at

            :prompt ->
              # The harness stores a prompt after Ontic started its turn,
              # stamped to the millisecond.
              from t in query,
                where: t.by != :agent,
                where: t.started_at < ^DateTime.add(at, 1, :millisecond)
          end

        query
        |> select([t], %{session: t.session_id, turn: t.seq})
        |> Repo.one()
    end
  end

  def turn_ref(_session_id, _at, _side), do: nil

  @doc "Find the turn for a delivered inbox row, including rows read from older sessions."
  def delivered_turn_ref(%Ontic.Runtime.Inbox.Row{} = row) do
    by =
      if row.by == :owner, do: dynamic([t], by_owner?(t.by)), else: dynamic([t], t.by == ^row.by)

    Repo.one(
      from t in Turn,
        where: t.session_id == ^row.session_id,
        where: ^by,
        where: t.started_at <= ^row.delivered_at,
        order_by: [desc: t.started_at],
        limit: 1,
        select: %{session: t.session_id, turn: t.seq}
    )
  end

  @doc "The current session and the ancestors whose prompts share its history or handoff chain."
  def resume_chain(session), do: Enum.map(resume_sessions(session), & &1.id)

  @doc """
  The sessions that write into one store with `session`, itself first: the ones it resumed by
  id. One that took over from another starts a store of its own, so a place among the stored
  prompts counts in these alone. It also takes the thread's `resume_sessions/1`.
  """
  @spec store_chain(Session.t() | [map()] | nil) :: [String.t()]
  def store_chain([newest | _] = sessions) do
    by_id = Map.new(sessions, &{&1.id, &1})

    Stream.unfold(newest, fn
      nil -> nil
      %{handoff_from_id: nil, parent_session_id: id} = one -> {one.id, by_id[id]}
      one -> {one.id, nil}
    end)
    |> Enum.take(length(sessions))
  end

  def store_chain([]), do: []
  def store_chain(session), do: session |> resume_sessions() |> store_chain()

  @doc """
  Sessions in a thread's continuity chain, newest first, walking BOTH
  `parent_session_id` (resumed transcripts) AND `handoff_from_id` (rotated or
  handed-off sessions). A session that names neither, as after one that ended before it
  stored a turn, goes on from the one its thread ran before it: the same agent's, in the same
  domain, and not one the owner ended or that finished, since the next starts anew on purpose.
  This is for reading. No agent gets more in its context.
  """
  def resume_sessions(nil), do: []

  def resume_sessions(%Session{} = session) do
    sessions = linked_sessions(session)

    case before_gap(session, List.last(sessions)) do
      nil ->
        sessions

      previous ->
        List.update_at(sessions, -1, &%{&1 | handoff_from_id: previous.id}) ++
          resume_sessions(previous)
    end
  end

  defp before_gap(
         %Session{thread_id: thread} = session,
         %{parent_session_id: nil, handoff_from_id: nil, started_at: %DateTime{} = at} = oldest
       )
       when is_binary(thread) do
    previous =
      Repo.one(
        from s in Session,
          where: s.thread_id == ^thread and s.kind == ^session.kind and s.started_at < ^at,
          order_by: [desc: s.started_at],
          limit: 1
      )

    %{agent_id: agent, domain: domain} = oldest

    case previous do
      %Session{end_reason: ended} when ended in [:ended_by_owner, :finished] -> nil
      %Session{agent_id: ^agent, domain: ^domain} -> previous
      _none_or_another -> nil
    end
  end

  defp before_gap(_session, _oldest), do: nil

  defp linked_sessions(%Session{parent_session_id: nil, handoff_from_id: nil} = session),
    do: [
      Map.take(session, [
        :id,
        :agent_id,
        :domain,
        :started_at,
        :handoff_from_id,
        :parent_session_id
      ])
    ]

  defp linked_sessions(%Session{id: id}) do
    seed = from s in Session, where: s.id == ^id, select: s

    parent =
      from p in Session,
        join: c in "resume_chain",
        on:
          p.id == c.handoff_from_id or
            (p.id == c.parent_session_id and p.agent_id == c.agent_id and p.kind == c.kind and
               c.kind != "helper" and
               fragment("? IS NOT DISTINCT FROM ?", p.ticket_ref, c.ticket_ref)),
        select: p

    chain = union(seed, ^parent)

    {current, ancestors} =
      from(c in {"resume_chain", Session},
        order_by: [desc_nulls_first: c.started_at],
        select:
          map(c, [:id, :agent_id, :domain, :started_at, :handoff_from_id, :parent_session_id])
      )
      |> recursive_ctes(true)
      |> with_cte("resume_chain", as: ^chain)
      |> Repo.all()
      |> Enum.split_with(&(&1.id == id))

    current ++ ancestors
  end

  @doc """
  Ordered list of prior handed-off session ids (`handoff_from_id` boundaries,
  newest first) that hold separate transcripts before `session`. Used by
  `show_earlier` to page seamlessly across rotated/handed-off sessions with an
  inline `<.continuity_divider>`.
  """
  @spec earlier_handoff_sessions([map()], Session.t() | nil) :: [String.t()]
  def earlier_handoff_sessions(_sessions, nil), do: []

  def earlier_handoff_sessions(sessions, %Session{id: current_id}) when is_list(sessions) do
    by_id = Map.new(sessions, &{&1.id, &1})
    walk_handoffs(by_id, current_id, MapSet.new([current_id]), [])
  end

  @doc """
  The conversations of a thread, the newest first, each as the sessions that write into its
  store (`store_chain/1`). `sessions` is `resume_sessions/1` of `session`.
  """
  @spec conversations([map()], Session.t() | nil) :: [[String.t()]]
  def conversations(_sessions, nil), do: []

  def conversations(sessions, %Session{id: current}) do
    for id <- [current | earlier_handoff_sessions(sessions, %Session{id: current})],
        one = Enum.find(sessions, &(&1.id == id)),
        do: store_chain([one | sessions])
  end

  defp walk_handoffs(by_id, id, visited, acc) do
    case Map.get(by_id, id) do
      %{handoff_from_id: from_id} when is_binary(from_id) ->
        if MapSet.member?(visited, from_id) do
          Enum.reverse(acc)
        else
          walk_handoffs(by_id, from_id, MapSet.put(visited, from_id), [from_id | acc])
        end

      %{parent_session_id: parent_id} when is_binary(parent_id) ->
        if MapSet.member?(visited, parent_id) do
          Enum.reverse(acc)
        else
          walk_handoffs(by_id, parent_id, MapSet.put(visited, parent_id), acc)
        end

      _ ->
        Enum.reverse(acc)
    end
  end

  ## Hot-window ETS Prefetch Cache (15 s TTL, bypassed/owner-scoped in tests)

  @prefetch_table :ontic_shell_cache
  @prefetch_ttl_ms 45_000
  @prefetch_max 24

  @doc """
  Whether hot-window thread prefetch caching is enabled for the current caller.
  Bypassed in `:test` unless opted in via `Ontic.TestEnv.put(:thread_prefetch_cache_enabled, true)`
  or `Ontic.TestEnv.put(:shell_cache_enabled, true)`.
  """
  @spec prefetch_enabled?() :: boolean()
  def prefetch_enabled? do
    (ShellCache.enabled?() or Ontic.Env.get(:thread_prefetch_cache_enabled, false) == true) and
      :ets.whereis(@prefetch_table) != :undefined
  end

  @doc """
  Warms the short-TTL ETS hot-window cache for `slug` (called on rail hover
  dwell or pointerdown) so switching threads paints synchronously with zero
  `#loading-history` flash.
  """
  @spec prefetch(String.t(), keyword()) :: {:ok, map()} | :skip
  def prefetch(slug, opts \\ []) when is_binary(slug) and slug != "" do
    if prefetch_enabled?() do
      case load(slug) do
        %__MODULE__{} = thread ->
          live_id = live_session_id(thread)
          payload = build_prefetch_payload(thread, live_id, opts)
          put_prefetch(slug, payload)
          {:ok, payload}

        nil ->
          :skip
      end
    else
      :skip
    end
  end

  @doc "Reads a fresh (<15 s) prefetched hot-window payload for `slug`, or `:miss`."
  @spec get_prefetched(String.t(), String.t() | nil) :: {:ok, map()} | :miss
  def get_prefetched(slug, expected_live_id \\ nil) when is_binary(slug) do
    if prefetch_enabled?() do
      scope = Ontic.Env.async_owner()
      now = System.monotonic_time(:millisecond)

      case :ets.lookup(@prefetch_table, {:thread_prefetch, scope, slug}) do
        [{{:thread_prefetch, ^scope, ^slug}, payload, stored_at}]
        when now - stored_at < @prefetch_ttl_ms ->
          if expected_live_id == nil or payload.live_id == expected_live_id do
            {:ok, payload}
          else
            :miss
          end

        _ ->
          :miss
      end
    else
      :miss
    end
  end

  @doc "Stores a prepared hot-window payload in ETS for fast revisits."
  @spec put_prefetch(String.t(), map()) :: :ok
  def put_prefetch(slug, payload) when is_binary(slug) and is_map(payload) do
    if prefetch_enabled?() do
      scope = Ontic.Env.async_owner()
      now = System.monotonic_time(:millisecond)
      evict_stale_prefetches(scope, now)
      :ets.insert(@prefetch_table, {{:thread_prefetch, scope, slug}, payload, now})
    end

    :ok
  end

  @doc "Removes any cached hot-window entry for `slug`."
  @spec invalidate_prefetch(String.t() | nil) :: :ok
  def invalidate_prefetch(nil), do: :ok

  def invalidate_prefetch(slug) when is_binary(slug) do
    if :ets.whereis(@prefetch_table) != :undefined do
      scope = Ontic.Env.async_owner()
      :ets.delete(@prefetch_table, {:thread_prefetch, scope, slug})
    end

    :ok
  end

  defp live_session_id(%__MODULE__{kind: :helper, slug: id}),
    do: if(Runtime.whereis(id), do: id)

  defp live_session_id(%__MODULE__{key: key}), do: Runtime.lookup(key)

  defp build_prefetch_payload(thread, live_id, _opts) do
    {{session, failed_start, receipts?}, from} =
      Repo.read_many([
        fn ->
          cond do
            is_binary(live_id) -> {session(live_id), nil, true}
            thread.kind == :helper -> {session(thread.slug), nil, true}
            true -> history_sessions(thread)
          end
        end,
        fn -> last_visit(thread) end
      ])

    sessions = resume_sessions(session)
    page = window(session, nil, from)

    %{
      thread: thread,
      live_id: live_id,
      session: session,
      failed_start: failed_start,
      receipts?: receipts?,
      from: from,
      sessions: sessions,
      page: page
    }
  end

  defp evict_stale_prefetches(scope, now) do
    entries = :ets.match(@prefetch_table, {{:thread_prefetch, scope, :"$1"}, :_, :"$2"})

    Enum.each(entries, fn [s, ts] ->
      if now - ts >= @prefetch_ttl_ms do
        :ets.delete(@prefetch_table, {:thread_prefetch, scope, s})
      end
    end)

    live = Enum.reject(entries, fn [_s, ts] -> now - ts >= @prefetch_ttl_ms end)

    if length(live) >= @prefetch_max do
      live
      |> Enum.sort_by(&Enum.at(&1, 1))
      |> Enum.take(length(live) - @prefetch_max + 1)
      |> Enum.each(fn [s, _ts] ->
        :ets.delete(@prefetch_table, {:thread_prefetch, scope, s})
      end)
    end
  end

  @doc """
  The usage of the whole thread up to `session` (ontic.web.threads.req.session_info_usage):
  `session` and every session it continued, through handoffs
  (`handoff_from_id`) and resumes (`parent_session_id` on the same agent
  and kind), summed in one statement. Returns the summed usage map, the
  same keys a session's own `usage` holds, and how many sessions it spans.
  """
  @spec whole_usage(Session.t()) :: %{usage: map(), sessions: pos_integer()}
  def whole_usage(%Session{} = session), do: session |> usage_chain() |> sum_usage()

  @doc "The sessions whose usage `whole_usage/1` sums, `session` among them."
  @spec usage_chain(Session.t()) :: [Session.t()]
  def usage_chain(%Session{id: id}) do
    seed = from s in Session, where: s.id == ^id, select: s

    earlier =
      from p in Session,
        join: c in "usage_chain",
        on:
          p.id == c.handoff_from_id or
            (p.id == c.parent_session_id and p.agent_id == c.agent_id and p.kind == c.kind and
               c.kind != "helper"),
        select: p

    from(c in {"usage_chain", Session}, select: c)
    |> recursive_ctes(true)
    |> with_cte("usage_chain", as: ^union(seed, ^earlier))
    |> Repo.all()
  end

  @doc "The usage of `sessions` together, and how many they are."
  @spec sum_usage([Session.t()]) :: %{usage: map(), sessions: pos_integer()}
  def sum_usage(sessions) do
    usages = Enum.map(sessions, & &1.usage)
    keys = ~w(input cache_read cache_write output cost_usd)

    usage =
      for key <- keys,
          values = for(u <- usages, is_map(u), is_number(u[key]), do: u[key]),
          values != [],
          into: %{},
          do: {key, Enum.sum(values)}

    %{usage: usage, sessions: max(length(usages), 1)}
  end

  @doc "The ask hold a harness request opened in a session, or nil."
  @spec ask(String.t(), term()) :: Hold.t() | nil
  def ask(session_id, request_id) do
    Repo.one(
      from h in Hold,
        where:
          h.session_id == ^session_id and h.kind == :ask and
            json_text(h.payload, "request_id") == ^to_string(request_id),
        order_by: [desc: h.n],
        limit: 1
    )
  end

  @doc """
  The item a deep link names (?item=<id>): a hold by ref (h-42) or id, or
  the hold a pending item refers to. nil when none matches.
  """
  @spec item(String.t()) :: Hold.t() | nil
  def item(id) when is_binary(id) do
    Holds.get(id) || pending_hold(id)
  rescue
    _error -> nil
  end

  def item(_id), do: nil

  defp pending_hold(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %{refs: %{"hold_id" => hold_id}} <- Ontic.Pending.get(uuid) do
      Holds.get(hold_id)
    else
      _ -> nil
    end
  end

  ## Facts

  @doc """
  The facts named by ref or ID, as key => %{fact: fact, href: link to its panel,
  source: its first outside source's label and time, or nil, agent: the
  agent whose turn asserted it, or nil}. The fact comes with its subject
  and object nodes, so a chip reads "{subject}: {value}". A fact's panel
  opens on its project's page; a fact with no project opens on
  `fallback`'s.
  """
  @spec facts([String.t()], Project.t() | nil) :: %{String.t() => map()}
  @spec facts([String.t()], Project.t() | nil, OnticWeb.DomainFocus.focus()) :: %{
          String.t() => map()
        }
  def facts(refs, fallback, focus \\ :all)
  def facts([], _fallback, _focus), do: %{}

  def facts(refs, fallback, focus) do
    query = if focus == :all, do: Fact, else: Ontic.Turns.Evidence.focused_facts(focus)

    load_facts(refs, fallback, query, :source)
  end

  def thread_facts(refs, thread, focus), do: facts(refs, thread && thread.project, focus)

  def session_facts(refs, session, agent, focus) do
    id = session.project_id || (agent && agent.project_id)
    facts(refs, id && Repo.get(Project, id), focus)
  end

  @doc "Load answer chips from facts and citations visible in the project domain."
  def project_facts([], _project), do: %{}

  def project_facts(refs, project) do
    sources = OnticWeb.ProjectLive.Facts.visible_sources(project)

    citations =
      from fs in Ontic.Ontology.FactSource,
        join: s in subquery(sources),
        on: s.id == fs.source_id,
        preload: [source: s]

    load_facts(refs, project, Ontic.Ontology.project_history_query(project.domain), citations)
  end

  defp fact_ids(refs), do: for(ref <- refs, {:ok, id} <- [Ontic.UUID.cast_text(ref)], do: id)

  defp load_facts(refs, fallback, query, citations) do
    rows =
      Repo.all(
        from f in query,
          where: f.ref in ^refs or f.id in ^fact_ids(refs),
          select: {f.id, f.ref, f},
          preload: [:subject, :object_node, fact_sources: ^citations]
      )

    chips(refs, fallback, query, rows)
  end

  defp chips(refs, fallback, query, rows) do
    facts = Enum.map(rows, &elem(&1, 2))
    ids = facts |> Enum.map(& &1.project_id) |> Enum.reject(&is_nil/1) |> Enum.uniq()
    slugs = Map.new(Repo.all(from p in Project, where: p.id in ^ids, select: {p.id, p.slug}))
    agents = turn_agents(facts)
    replacements = replacements(facts, query)

    keys = MapSet.new(refs)

    for {id, ref, fact} <- rows, key <- [ref, id], MapSet.member?(keys, key), into: %{} do
      slug = slugs[fact.project_id] || (fallback && fallback.slug)
      href = if slug, do: "/projects/#{slug}?fact=#{fact.ref}"

      sources = Enum.map(fact.fact_sources, & &1.source)
      outside = Enum.find(sources, &(&1.kind != :harness_turn))
      turn = Enum.find(sources, &(&1.kind == :harness_turn))

      {key,
       %{
         fact: fact,
         replacement: replacements[fact.id],
         href: href,
         source:
           outside &&
             %{
               label: OnticWeb.ProjectLive.Facts.source_label(outside),
               at: outside.observed_at || outside.inserted_at
             },
         agent: turn && agents[turn.locator["session_id"]],
         at: fact.inserted_at
       }}
    end
  end

  # Corrections point back to the retired fact. Timeline replacements point forward.
  defp replacements(facts, query) do
    retired = Enum.filter(facts, & &1.retired_at)
    ids = Enum.map(retired, & &1.id)
    successors = Enum.flat_map(retired, &List.wrap(&1.replaced_by_id))

    if ids == [] do
      %{}
    else
      rows =
        Repo.all(
          from f in query,
            left_join: object in assoc(f, :object_node),
            where: f.corrected_from_id in ^ids or f.id in ^successors,
            select: {f.id, f.corrected_from_id, coalesce(f.value_text, object.name)}
        )

      corrections = for {_, id, value} <- rows, id, into: %{}, do: {id, value}
      timeline = Map.new(rows, fn {id, _, value} -> {id, value} end)

      Map.new(retired, fn fact ->
        {fact.id, corrections[fact.id] || timeline[fact.replaced_by_id]}
      end)
    end
  end

  # The agent of each session whose turns asserted these facts.
  defp turn_agents(facts) do
    ids =
      for fact <- facts,
          %{source: %{kind: :harness_turn, locator: %{"session_id" => id}}} <- fact.fact_sources,
          uniq: true,
          do: id

    case Enum.flat_map(ids, &List.wrap(cast_uuid(&1))) do
      [] ->
        %{}

      ids ->
        query =
          from s in Session,
            join: a in Agent,
            on: a.id == s.agent_id,
            where: s.id in ^ids,
            select: {s.id, a.name}

        Map.new(Repo.all(query))
    end
  end

  defp cast_uuid(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end
end
