defmodule Ontic.Agents.Presence do
  @moduledoc """
  An agent's presence: one value with one word each, which every surface
  that words agent state reads, and which the presence ring on a live row
  draws (ontic.web.shell.req.presence_ring, ontic.web.shell.req.presence_words).

    * `:working`, "Working": a turn runs, a worker's first turn is on its
      way (a worker's session always starts with its brief), or the program
      goes on by itself after its turn: a background agent, command or
      monitor, or a loop between two rounds. A timer only waits.
    * `:waiting`, "Waiting on you": an ask, a tool hold or a draft of the
      thread waits on the owner, from any of its sessions, or the live session
      waits. A pending hold wins over every other state: holds outlive
      their session, so a thread whose session ended, cleanly or not, still
      waits on them while one is open.
    * `:stuck`, "Stuck": the thread's newest session ended early (crashed,
      hung, cut mid-turn by a host restart, out of quota or logged out), so
      its thread shows a turn-end object, and nothing has started since.
    * `:idle`, "Idle": a session is live with no turn and nothing of its own running, a chat session that
      started with no prompt included.
    * `:off`, "Off": no live session.

  `threads/1` reads the chat agents' and workers' threads with each one's
  presence, so the rail, /threads and home's Your agents agree by
  construction. A chat agent's project threads (`Ontic.Threads`) each get a
  row of their own, keyed `{:thread, id}`, apart from the agent's canonical
  chat. Each thread also carries its live children: the sessions
  started from one of its sessions that still run, and among them its live
  helpers (`helpers.ask`, ontic.helpers), which the rail draws under it. A
  thread whose helper still owes it an answer is Working while its own
  session is idle or off, and a helper's holds count toward its parent's
  thread.

  A live session announces each change of its status on the threads topic
  (`topic/0`, `announce/1`) once its record holds the new status, and the
  Shell hook reads the rows again (ontic.web.shell.req.live_rail).
  """
  import Ecto.Query,
    only: [dynamic: 2, from: 2, recursive_ctes: 2, subquery: 1, union_all: 2, with_cte: 3]

  import Ontic.Compat.LegacyOwner, only: [by_owner?: 1]
  import Ontic.Repo.Dialect, only: [boolean: 1, query_error: 0]

  alias Ontic.Agents.{Agent, Icon}
  alias Ontic.Holds.Hold
  alias Ontic.Projects.{Project, Repository}
  alias Ontic.Repo
  alias Ontic.Runtime.Inbox.Row
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Threads.Thread
  alias Ontic.Workers.Worker

  @type t :: :working | :waiting | :stuck | :idle | :off

  @type key :: {:chat, String.t()} | {:thread, String.t()} | {:worker, String.t()}

  @type thread :: %{
          optional(:pinned?) => boolean(),
          optional(:pinned_at) => DateTime.t() | nil,
          optional(:blank?) => boolean(),
          optional(:project) => String.t() | nil,
          optional(:of_project) => project() | nil,
          optional(:standalone_profile) => Ontic.Domains.profile(),
          optional(:standalone_domain) => Ontic.Domains.domain() | nil,
          optional(:pr) => pos_integer(),
          optional(:checks) => :pending | :success | :failure,
          optional(:delegated_workers) => [map()],
          optional(:own_presence) => t(),
          optional(:delegated_count) => non_neg_integer(),
          optional(:delegated_waiting_count) => non_neg_integer(),
          optional(:awaiting_workers?) => boolean(),
          kind: :chat | :worker,
          key: key(),
          slug: String.t(),
          name: String.t(),
          ref: String.t() | nil,
          thread_id: String.t() | nil,
          agent: map() | nil,
          session: Session.t() | nil,
          tokens: non_neg_integer() | nil,
          harness: atom() | nil,
          waiting: non_neg_integer(),
          children: non_neg_integer(),
          helpers: [helper()],
          presence: t(),
          mark: Icon.mark(),
          last_active_at: DateTime.t(),
          finished_at: DateTime.t() | nil,
          no_answer?: boolean(),
          failed?: boolean(),
          unread?: boolean(),
          created_at: DateTime.t(),
          repo_project?: boolean(),
          rail_pinned?: boolean()
        }

  @typedoc "A project as its domain and slug: two machines may each have one of the same slug."
  @type project :: {:work | :personal | nil, String.t()}

  @type helper :: %{
          id: String.t(),
          title: String.t() | nil,
          label: String.t(),
          harness: atom(),
          presence: t(),
          answering: boolean(),
          started_at: DateTime.t() | nil,
          council: %{id: String.t(), topic: String.t() | nil, position: non_neg_integer()} | nil
        }

  @topic "threads"

  @words [
    working: "Working",
    waiting: "Waiting on you",
    stuck: "Stuck",
    idle: "Idle",
    off: "Off"
  ]

  @stuck_ends ~w(crashed hung host_restarted quota login_expired)a

  @hold_kinds [:ask, :question, :tool, :draft, :decision_ask, :routine_proposal]

  # How many off, unpinned repo project managers a list shows before it
  # folds the older ones away.
  @recent_pms 5
  @token_floor 100_000

  @doc "The pubsub topic where a live session announces a change of its status."
  @spec topic() :: String.t()
  def topic, do: Ontic.Env.test_topic(@topic)

  @doc """
  Announces on `topic/0` that `session`'s status changed, as
  `{:thread_changed, key}` with its thread's key, for a chat or worker
  session or one started from another session: the sessions a thread row
  or its live children count reads. An extractor or eval session on its
  own announces nothing.
  """
  @spec announce(map()) :: :ok
  def announce(%{kind: kind, parent_session_id: parent} = session)
      when kind in [:chat, :worker] or not is_nil(parent),
      do: Phoenix.PubSub.broadcast(Ontic.PubSub, topic(), {:thread_changed, key(session)})

  def announce(_session), do: :ok

  @doc """
  What stands in place of Replied and the presence word on a thread at rest whose last
  turn gave the owner no reply they have seen: Failed, No answer, or nil for any other.
  """
  @spec no_reply(map()) :: String.t() | nil
  def no_reply(%{failed?: true}), do: "Failed"
  def no_reply(%{no_answer?: true}), do: "No answer"
  def no_reply(_row), do: nil

  @doc "The presence values, in the order the words list them."
  @spec values() :: [t()]
  def values, do: Keyword.keys(@words)

  @doc ~s(A presence's one word: "Working", "Waiting on you", "Stuck", "Idle" or "Off".)
  @spec word(t()) :: String.t()
  def word(presence), do: Keyword.fetch!(@words, presence)

  @doc "The end reasons that leave a thread stuck, the ones a thread draws a turn-end object for."
  @spec stuck_ends() :: [atom()]
  def stuck_ends, do: @stuck_ends

  @doc """
  The hold kinds a thread shows and waits on the owner for: asks, an agent's
  questions, tool holds and drafts. Presence counts these, and the thread page lists these.
  """
  @spec hold_kinds() :: [atom()]
  def hold_kinds, do: @hold_kinds

  @doc "Whether a live row draws a ring for this presence: working, waiting and stuck do."
  @spec ring?(t() | nil) :: boolean()
  def ring?(presence), do: presence in [:working, :waiting, :stuck]

  @doc """
  The presence of a thread from its session (the live one, or the newest
  when none is live; nil with none) and the holds waiting on the owner. A
  pending hold wins over the session's state, ended or not.
  """
  @spec of(map() | nil, non_neg_integer()) :: t()
  def of(session, waiting \\ 0)
  def of(_session, waiting) when waiting > 0, do: :waiting
  def of(nil, _waiting), do: :off

  def of(session, _waiting) do
    case by_turn(session) do
      :waiting -> if all_snoozed?(Map.get(session, :id)), do: :working, else: :waiting
      :idle -> if own_work?(Map.get(session, :id)), do: :working, else: :idle
      presence -> presence
    end
  end

  @doc "Whether session `id` waits on nothing but what the owner snoozed, so it reads as at work."
  @spec all_snoozed?(String.t() | nil) :: boolean()
  def all_snoozed?(id) when is_binary(id) do
    open = Repo.all(from h in Hold, where: h.session_id == ^id, where: ^Hold.waiting())
    open != [] and Enum.all?(open, &Hold.snoozed?/1)
  end

  def all_snoozed?(_none), do: false

  @doc "A session's presence from its turns alone, without what its program runs by itself."
  @spec by_turn(map()) :: t()
  def by_turn(%{status: :ended, end_reason: reason}) when reason in @stuck_ends, do: :stuck
  def by_turn(%{status: :ended}), do: :off
  def by_turn(%{status: :waiting}), do: :waiting
  def by_turn(%{status: :running}), do: :working
  def by_turn(%{status: :starting, kind: kind}) when kind in [:worker, :helper], do: :working
  def by_turn(%{status: _starting_or_idle}), do: :idle

  @doc "What a live session registers while its program works by itself."
  @spec own_work_key(String.t()) :: {:own_work, String.t()}
  def own_work_key(session_id), do: {:own_work, session_id}

  @doc """
  When the newest subagent or workflow of live session `id` started, or nil
  when none runs. Its session registers it with `own_work_key/1`, so nobody asks the session.
  """
  @spec subagent_since(String.t()) :: DateTime.t() | nil
  def subagent_since(id) do
    case Registry.lookup(Ontic.Runtime.Registry, own_work_key(id)) do
      [{_pid, %DateTime{} = started_at}] -> started_at
      _none -> nil
    end
  end

  @doc "Whether the program of live session `id` works by itself."
  @spec own_work?(String.t() | nil) :: boolean()
  def own_work?(id), do: Registry.lookup(Ontic.Runtime.Registry, own_work_key(id)) != []

  @doc """
  A worker's presence: `of/2`, but one whose session ended stuck reads Off
  once its PR merged, unless it broke in its work after that, or it was stopped (`Ontic.Workers.stop/3`), since the
  owner is done with it. The rail, status.threads and the worker's own page
  all read this.
  """
  @spec of_worker(map() | nil, map() | nil, non_neg_integer()) :: t()
  def of_worker(session, worker, waiting \\ 0) do
    case of(session, waiting) do
      :stuck -> if over?(worker, session), do: :off, else: :stuck
      presence -> presence
    end
  end

  defp over?(%{stopped_at: %DateTime{}}, _session), do: true
  defp over?(%{stage: :merged} = worker, session), do: not Worker.worked_on?(worker, session)
  defp over?(_worker, _session), do: false

  @doc """
  Every chat agent's thread among `agents`, each followed by the agent's
  open project threads oldest first, then every worker thread whose newest
  session is live, or stuck and neither merged nor stopped (`of_worker/3`), or that
  has a pending hold, oldest first, each with its session (for a chat agent or a project thread, live or stuck,
  else nil), harness, pending holds (`waiting/1`), live children
  (`children/0`), presence and mark. A chat agent's own row reads only its
  canonical chat, the sessions with no thread. A project thread's row is
  keyed `{:thread, id}`, carries its `thread_id`, takes the thread's id as
  its slug and its title as its name (the agent's name while it has none),
  and draws its agent's mark. Each thread's newest session comes in the
  same read of sessions as each canonical chat's. A worker's name is its
  ticket's title, falling back to the ref, and its mark is its stored pick
  (`Ontic.Agents.Icon.mark_for/1` on its workers row).

  Each thread also carries `last_active_at`, when its newest session last
  did something: its newest turn's end, or the start of a turn still
  running, else that session's start, else the thread's or the agent's
  own. One query on turns, grouped by session, reads it for every newest
  session at once. `finished_at` is when that session's last turn ended
  (nil with none), `no_answer?` that its newest turn ended with nothing said or
  because the program stopped answering, `failed?` that it ended with an error, and `unread?` says a chat thread holds a reply the owner
  has not seen: the last turn that answered them ended strictly after their last visit to
  that thread (a turn that read a message of theirs or of their routine, or in which they
  answered a question, never one that only an agent asked for; the newest `last_visit_at` on any of its sessions, nil when they
  never visited), so a turn they watched end reads as seen. A worker is
  never unread: its thread stamps no visit. A chat thread the owner marked
  unread (`Ontic.Sessions.mark_unread/3`) reads unread until their next
  visit. Every row carries `pinned?`, which
  `OnticWeb.Live.Shell.order/2` puts first in its section, and `pinned_at`, when the owner
  pinned it. A pinned worker keeps its row after its session ended, until the owner dismisses
  it, and has it again once it runs again. `created_at` is when the
  thread, the agent or the worker was made, an order no turn moves.
  `project` names the project the thread belongs to (a lead's own, a
  project thread's, a worker's), nil with none, read in the same queries, and
  `project_slug` and `repository` its slug and `Ontic.Projects.Repository.of/1` on a chat agent's or a thread's row. `of_project` is the
  domain and slug of the project any row belongs to, which the rail's project filter reads: a worker's,
  and that of a chat agent, its own before one it leads, as its domain reads. `lead?` marks
  the one chat or thread that leads its project.
  `blank?` says a thread they opened has had no message yet: no title, no
  session, no pin and no worktree, so the lists leave it out
  (ontic.web.threads.req.blank_thread). `repo_project?` (the agent leads a
  project tracked from a repo) and `rail_pinned?` (the agent leads a
  project pinned to the rail) are read in one query on projects, which
  `fold/2` reads. The open project threads come in one query on threads
  inside the same savepoint.

  Each row also carries `tokens`, what its live or stuck session has used
  so far (`Ontic.Tokens.total/1`) once that reaches 100,000, else nil,
  read from the session it already holds. It counts this session, not
  the size of the harness's context.

  A settled thread, or one snoozed until a time still ahead, gets no row
  while its presence is neither waiting nor stuck (`Ontic.Threads.tucked?/3`):
  a hold always wins, and so does a stuck end unless the owner settled the
  thread after it, and a snooze that has run out shows the row again on the next read (ontic.web.threads.req.settle_snooze). A chat
  agent's canonical chat leaves the same way (`Ontic.Agents.tucked?/3`),
  unless a turn runs in it; its delegated workers do not hold it here, since
  each reports with a message that brings it back.
  """
  @spec threads([map()]) :: [thread()]
  def threads(agents) do
    chat_agents = Enum.filter(agents, &(&1.kind == :chat))

    {{held, hold_asks}, children, helpers, newest, {leads, open, asks, guards, homes}} =
      Repo.read_many([
        &held_asks/0,
        &children/0,
        &helpers/0,
        &newest_chat_sessions/0,
        fn -> leads(chat_agents) end
      ])

    chats = for s <- newest, is_nil(s.thread_id), into: %{}, do: {s.agent_id, s}
    in_threads = for s <- newest, s.thread_id, into: %{}, do: {s.thread_id, s}

    workers = held |> worker_sessions() |> Enum.sort_by(& &1.inserted_at, DateTime)
    waiting = Map.merge(held, asks, fn _key, a, b -> a + b end)
    now = DateTime.utc_now()
    drawn = drawn(newest, chat_agents, open, waiting, now)

    {{rows, local_delegated}, turns, remote_delegated} =
      Repo.read_many([
        fn -> worker_rows(workers, held) end,
        fn -> activity(Enum.map(drawn ++ workers, & &1.id)) end,
        &remote_delegated_workers/0
      ])

    activity = put_replies(turns, drawn)

    delegated_map = Enum.group_by(local_delegated ++ remote_delegated, &elem(&1, 0), &elem(&1, 1))

    delegated = decorate_delegated(delegated_map, waiting)

    counts = %{
      held: waiting,
      children: children,
      helpers: helpers,
      delegated: delegated,
      activity: activity,
      guards: guards,
      homes: homes
    }

    chat_rows =
      for agent <- chat_agents,
          row <- canonical(agent, chats, leads, counts) ++ (open[agent.id] || []),
          shown <- [shown_row(agent, row, in_threads, counts, now)],
          shown != nil,
          do: shown

    worker_rows =
      for session <- workers do
        key = {:worker, session.ticket_ref}
        row = rows[session.ticket_ref]
        worker = row && row.worker

        session
        |> thread(worker, Map.get(waiting, key, 0))
        |> Map.merge(%{
          children: Map.get(children, key, 0),
          created_at: (worker && worker.inserted_at) || session.inserted_at,
          project: row && row.project,
          of_project: row && row.of_project,
          repo_project?: false,
          rail_pinned?: false
        })
        |> Map.merge(pin(worker))
        |> Map.merge(%{active(session, session, activity) | unread?: false})
        |> with_helpers(Map.get(helpers, key, []))
        |> with_delegated(Map.get(delegated, key, []))
        |> put_guard(row && row.guard)
        |> put_pr(row)
      end

    Enum.map(chat_rows ++ worker_rows, &put_ask(&1, hold_asks))
  end

  @doc """
  How many threads of `agent` have a row in `threads/1`, which all leave with it when it is
  archived. Its own chat is not one of them, and neither is a thread with no message yet.
  """
  @spec thread_count(Agent.t()) :: non_neg_integer()
  def thread_count(%Agent{} = agent) do
    Enum.count(threads([agent]), &(match?({:thread, _id}, &1.key) and &1[:blank?] != true))
  end

  # What a waiting thread's newest hold asks, from the read that counted it.
  defp put_ask(%{presence: :waiting, key: key} = thread, asks) when is_map_key(asks, key),
    do: Map.put(thread, :ask, Map.fetch!(asks, key))

  defp put_ask(thread, _asks), do: thread

  defp put_pr(thread, %{worker: %Worker{pr_number: number}, checks: checks})
       when is_integer(number) do
    thread = Map.put(thread, :pr, number)
    if checks, do: Map.put(thread, :checks, checks), else: thread
  end

  defp put_pr(thread, _worker), do: thread

  @doc """
  What a pending hold asks, for a row's second line: the word for its kind
  and one line of what it wants, from the hold's kind, tool and target.
  """
  @spec ask_words(String.t() | atom(), String.t() | nil, String.t() | nil) ::
          %{kind: String.t(), text: String.t()}
  def ask_words(kind, tool, target) do
    case to_string(kind) do
      "tool" -> %{kind: "Tool hold", text: target || tool || "A held call"}
      "draft" -> %{kind: "Draft", text: if(target, do: "to " <> target, else: "to send")}
      "question" -> %{kind: "Asks", text: target || "A question"}
      "decision_ask" -> %{kind: "Decision", text: target || "Needs your decision"}
      "routine_proposal" -> %{kind: "Routine", text: target || "Proposes a routine"}
      _ask -> %{kind: "Asks", text: target || if(tool, do: "to use " <> tool, else: "to go on")}
    end
  end

  @doc ~s(Why a stuck session ended, in a few words: "quota ran out", "login expired".)
  @spec why(atom() | nil) :: String.t() | nil
  def why(:quota), do: "quota ran out"
  def why(:login_expired), do: "login expired"
  def why(:crashed), do: "crashed"
  def why(:hung), do: "hung"
  def why(:host_restarted), do: "host restarted"
  def why(_reason), do: nil

  defp chat_row(agent, chats, leads, counts) do
    newest = chats[agent.id]
    session = if shown?(newest), do: newest

    {repo?, rail_pinned?, project, project_slug, {repository, lead?}} =
      Map.get(leads, agent.id, {false, false, nil, nil, {nil, false}})

    key = {:chat, agent.id}

    :chat
    |> thread(agent, session, Map.get(counts.held, key, 0))
    |> Map.merge(%{
      children: Map.get(counts.children, key, 0),
      created_at: agent.inserted_at,
      project: project,
      project_slug: project_slug,
      of_project: counts.homes[agent.project_id] || counts.homes[{:lead, agent.id}],
      repository: repository,
      lead?: lead?,
      repo_project?: repo?,
      rail_pinned?: rail_pinned?
    })
    |> Map.merge(pin(agent))
    |> Map.merge(active(newest, agent, counts.activity))
    |> with_helpers(Map.get(counts.helpers, key, []))
    |> with_delegated(Map.get(counts.delegated, key, []))
    |> put_guard(Map.get(Map.get(counts, :guards, %{}), key))
  end

  # The newest sessions of the chats and threads that get a row. An old install holds many
  # more settled threads, and their turns are not read for rows nobody sees.
  defp drawn(newest, agents, open, waiting, now) do
    threads = for {_agent, rows} <- open, {%Thread{} = thread, _, _, _} <- rows, do: thread
    records = Map.new(agents ++ threads, &{record_key(&1), &1})

    for session <- newest,
        record = records[key(session)],
        presence =
          session |> of(Map.get(waiting, key(session), 0)) |> unseen(record, session),
        not put_away?(record, presence, now),
        do: session
  end

  # A settled thread, or one snoozed until a time still ahead, leaves the
  # lists while nothing needs the owner there: a read-time rule on the threads
  # this read already holds, so it costs no query.
  defp shown_row(
         agent,
         {%Thread{} = thread, project, slug, {repository, lead?}},
         in_threads,
         counts,
         now
       ) do
    row =
      agent
      |> thread_row(thread, in_threads[thread.id], counts)
      |> Map.merge(%{
        project: project,
        project_slug: slug,
        repository: repository,
        lead?: lead?
      })

    cond do
      Ontic.Threads.tucked?(thread, unseen(row.presence, thread, row.session), now) ->
        nil

      thread.project_id ->
        row

      true ->
        Map.merge(row, %{
          standalone_profile: {thread.harness, thread.profile},
          standalone_domain: thread.domain
        })
    end
  end

  # The chat's own state, before its helpers and workers word the row.
  defp shown_row(agent, row, _in_threads, _counts, now) do
    presence = row.session |> of(row.waiting) |> unseen(agent, row.session)
    if not Ontic.Agents.tucked?(agent, presence, now), do: row
  end

  @doc "Whether `session`, the newest of a thread or chat agent `record`, is stuck and the owner has not settled it since."
  @spec unseen_stuck?(map() | nil, map() | nil) :: boolean()
  def unseen_stuck?(record, session),
    do: record != nil and session |> of() |> unseen(record, session) == :stuck

  # A stuck end the owner settled after it happened is one they have seen, so
  # it no longer holds the row in the lists. A later end does again, and a settle
  # that is not theirs never dates after it (`Ontic.Threads.quiet_settle_at/1`).
  defp unseen(:stuck, %{settled_at: %DateTime{} = settled}, %{ended_at: %DateTime{} = ended}),
    do: if(DateTime.compare(settled, ended) == :gt, do: :off, else: :stuck)

  defp unseen(presence, _record, _session), do: presence

  defp thread_row(agent, %Thread{id: id} = thread, newest, counts) do
    session = if shown?(newest), do: newest
    key = {:thread, id}
    waiting = Map.get(counts.held, key, 0)

    %{
      kind: :chat,
      key: key,
      slug: id,
      name: Ontic.Threads.label(thread, agent.name),
      ref: nil,
      thread_id: id,
      agent: agent,
      of_project: counts.homes[thread.project_id],
      session: session,
      tokens: tokens(session),
      harness: (session && session.harness) || thread.harness,
      waiting: waiting,
      presence: of(session, waiting),
      mark: Icon.mark_for(agent),
      children: Map.get(counts.children, key, 0),
      created_at: thread.inserted_at,
      repo_project?: false,
      rail_pinned?: false,
      blank?:
        is_nil(newest) and is_nil(thread.title) and is_nil(thread.pinned_at) and
          is_nil(thread.worktree_state) and waiting == 0
    }
    |> Map.merge(pin(thread))
    |> Map.merge(active(newest, thread, counts.activity))
    |> with_helpers(Map.get(counts.helpers, key, []))
    |> with_delegated(Map.get(counts.delegated, key, []))
    |> put_guard(Map.get(Map.get(counts, :guards, %{}), key))
  end

  defp pin(%{pinned_at: %DateTime{} = at}), do: %{pinned?: true, pinned_at: at}
  defp pin(_record), do: %{pinned?: false, pinned_at: nil}

  # The plain chat agent has no chat of its own: only its threads show.
  defp canonical(%{slug: "plain"}, _chats, _leads, _counts), do: []
  defp canonical(agent, chats, leads, counts), do: [chat_row(agent, chats, leads, counts)]

  # When a thread's newest session last did something, when its last turn
  # ended, and whether that end is newer than the owner's last visit there.
  # `owner` (the thread, the agent or the worker's session) stands in for
  # a thread with no session yet.
  defp active(nil, owner, _activity),
    do: %{
      last_active_at: owner.inserted_at,
      finished_at: nil,
      no_answer?: false,
      failed?: false,
      unread?: false
    }

  defp active(%Session{} = session, _owner, activity) do
    {last, finished, stop, reply} = Map.get(activity, session.id, {nil, nil, nil, nil})

    %{
      last_active_at: last || session.inserted_at,
      finished_at: finished,
      no_answer?: stop in ["no_text", "hung"],
      failed?: stop in ["turn_error", "context_exhausted"],
      unread?: session.unread_mark_at != nil or after?(reply, session.last_visit_at)
    }
  end

  defp after?(nil, _visit), do: false
  defp after?(_at, nil), do: true
  defp after?(at, visit), do: DateTime.compare(at, visit) == :gt

  # Per session: its newest turn's end or, for a turn still running, its
  # start, its newest turn's end, and why its newest turn ended. One statement for every session, which takes both
  # from the ends of an index, however many turns a session has.
  defp activity([]), do: %{}

  defp activity(ids) do
    ended =
      from t in Turn,
        where: t.session_id == parent_as(:session).id,
        select: max(t.ended_at)

    newest =
      from t in Turn,
        where: t.session_id == parent_as(:session).id,
        order_by: [desc: t.seq],
        limit: 1,
        select: coalesce(t.ended_at, t.started_at)

    stop =
      from t in Turn,
        where: t.session_id == parent_as(:session).id,
        order_by: [desc: t.seq],
        limit: 1,
        select: t.stop_reason

    turns =
      from s in Session,
        as: :session,
        where: s.id in ^ids,
        select:
          {s.id, type(fragment("?", subquery(newest)), :utc_datetime_usec),
           type(fragment("?", subquery(ended)), :utc_datetime_usec),
           type(fragment("?", subquery(stop)), :string)}

    for {id, newest, ended, stop} <- Repo.all(turns), newest != nil, into: %{} do
      {id, {if(after?(ended, newest), do: ended, else: newest), ended, stop}}
    end
  end

  # Adds when the last reply to the owner ended, for a chat something happened in since
  # their visit.
  defp put_replies(turns, newest) do
    moved =
      for %{id: id, last_visit_at: visit} <- newest,
          {last, _finished, _stop} <- [turns[id]],
          after?(last, visit),
          into: %{},
          do: {id, visit}

    replies = replies(moved)

    Map.new(turns, fn {id, {last, finished, stop}} ->
      {id, {last, finished, stop, replies[id]}}
    end)
  end

  # A turn of its own accord goes on with the one before it, and so does one after a restart.
  @goes_on ~w(recovery deploy)

  # When a turn that answered the owner ended, in any session of a thread: the last one, or
  # one after their visit, which says as much for the unread dot. The visits
  # and the answer are by the id of the thread's newest session. They were in a turn when they or their routine sent a message it
  # read, or when they answered its question. What an agent sends asks for no reply to them,
  # also over the owner's route, where the message names its `starter`.
  #
  # The sidebar asks on every page, also for a chat nobody ever opened. So it looks back over
  # the newest turns of a thread alone. A reply further back than that is not unread.
  @look_back 500
  @sessions_back 50

  defp replies(visits) when visits == %{}, do: %{}

  defp replies(visits) do
    sessions =
      from s in Session,
        join: n in Session,
        on:
          n.agent_id == s.agent_id and
            (n.thread_id == s.thread_id or (is_nil(n.thread_id) and is_nil(s.thread_id))),
        where: s.kind == :chat and n.id in ^Map.keys(visits),
        order_by: [desc: s.inserted_at],
        select: {s.id, n.id, s.ended_at}

    # One that ended before the visit holds nothing they have not seen.
    threads =
      for(
        {id, newest, ended} <- Repo.all(sessions),
        ended == nil or after?(ended, visits[newest]),
        do: {id, newest}
      )
      |> Enum.group_by(&elem(&1, 1), &elem(&1, 0))
      |> Map.new(fn {newest, ids} -> {newest, Enum.take(ids, @sessions_back)} end)

    newest = for {newest, ids} <- threads, id <- ids, into: %{}, do: {id, newest}
    counts = newest |> Map.keys() |> in_chunks(&newest_seqs/1) |> Map.new()

    looked =
      for {id, ids} <- threads,
          turns = newest_turns(ids, counts, @look_back),
          turns != [],
          do: {id, turns}

    # One reply after the visit is all it takes, and most stand in the newest session.
    first = looked |> Enum.map(fn {_id, [turns | _older]} -> turns end) |> replies_from()

    found =
      for {id, at} <- first, after?(at, visits[newest[id]]), into: MapSet.new(), do: newest[id]

    older =
      for {id, [_first | older]} <- looked, id not in found, turns <- older, do: turns

    (first ++ replies_from(older))
    |> Enum.group_by(fn {id, _at} -> newest[id] end, fn {_id, at} -> at end)
    |> Map.new(fn {id, ats} -> {id, Enum.max(ats, DateTime)} end)
  end

  defp replies_from(turns) do
    {long, short} = Enum.split_with(turns, fn {_id, from} -> from > 1 end)

    in_chunks(Enum.map(short, &elem(&1, 0)), &replies_in(&1, nil)) ++
      Enum.flat_map(long, fn {id, from} -> replies_in([id], from) end)
  end

  # SQLite refuses a statement with more than 32,766 values.
  defp in_chunks(ids, read), do: ids |> Enum.chunk_every(1_000) |> Enum.flat_map(read)

  defp newest_seqs(ids) do
    newest = from t in Turn, where: t.session_id == parent_as(:session).id, select: max(t.seq)

    Repo.all(
      from s in Session, as: :session, where: s.id in ^ids, select: {s.id, subquery(newest)}
    )
  end

  # The sessions of a thread that hold its newest `left` turns, each with the first turn to read.
  defp newest_turns([id | older], counts, left) when left > 0 do
    case counts[id] do
      nil -> newest_turns(older, counts, left)
      seq -> [{id, max(1, seq - left + 1)} | newest_turns(older, counts, left - seq)]
    end
  end

  defp newest_turns(_ids, _counts, _none_left), do: []

  defp replies_in([], _from), do: []

  # `from` is the first turn to read in a long session, nil to read all of them.
  defp replies_in(ids, from) do
    turns = from t in Turn, where: t.session_id in ^ids
    rows = from r in Row, where: r.session_id in ^ids
    holds = from h in Hold, where: h.session_id in ^ids

    # A message that began the first of them came during the turn before it, or after.
    since =
      from &&
        Repo.one(
          from t in turns,
            where: t.seq < ^from,
            order_by: [desc: t.seq],
            limit: 1,
            select: t.started_at
        )

    if since do
      replies_among(
        from(t in turns, where: t.seq >= ^from),
        from(r in rows, where: r.inserted_at >= ^since),
        from(h in holds, where: h.updated_at >= ^since)
      )
    else
      replies_among(turns, rows, holds)
    end
  end

  defp replies_among(turns, rows, holds) do
    said =
      from r in rows,
        where: not is_nil(r.delivered_at),
        where: is_nil(r.attachments["skipped"]) and is_nil(r.attachments["starter"]),
        where: by_owner?(r.by) or r.via in ["schedules", "hold decision"],
        select: %{session_id: r.session_id, at: r.delivered_at}

    # An answer between two turns comes as a message of its own.
    answered =
      from h in holds,
        join: t in subquery(turns),
        on:
          t.session_id == h.session_id and t.started_at <= h.updated_at and
            t.ended_at >= h.updated_at,
        where: h.status in [:approved, :denied],
        where: h.kind in [:question, :decision_ask],
        select: %{session_id: h.session_id, at: h.updated_at}

    # A session from before the inbox kept its messages.
    kept =
      from r in rows,
        where: by_owner?(r.by),
        where: not is_nil(r.delivered_at),
        select: r.session_id

    asked =
      from t in turns,
        where: by_owner?(t.by),
        where: t.session_id not in subquery(kept),
        select: %{session_id: t.session_id, at: t.started_at}

    acts = said |> union_all(^answered) |> union_all(^asked)

    ended =
      from t in turns,
        group_by: t.session_id,
        select: %{session_id: t.session_id, at: max(t.ended_at)}

    # What a turn still running answers takes no older unread reply away.
    last =
      from a in subquery(acts),
        join: e in subquery(ended),
        on: e.session_id == a.session_id and a.at <= e.at,
        group_by: a.session_id,
        select: %{session_id: a.session_id, at: max(a.at)}

    # Where the first message somebody else sent after that started a turn.
    next =
      from t in turns,
        join: l in subquery(last),
        on: l.session_id == t.session_id,
        where: t.started_at > l.at,
        where: t.by != :agent and (is_nil(t.via) or t.via not in ^@goes_on),
        group_by: t.session_id,
        select: %{session_id: t.session_id, at: min(t.started_at)}

    # Unnamed, so Postgres plans it for these sessions. The one plan it would keep for any
    # sessions took 5.5 s instead of 40 ms with 600 unread threads.
    Repo.all(
      from(t in turns,
        join: l in subquery(last),
        on: l.session_id == t.session_id,
        left_join: n in subquery(next),
        on: n.session_id == t.session_id,
        where: t.ended_at >= l.at and (is_nil(n.at) or t.started_at < n.at),
        group_by: t.session_id,
        select: {t.session_id, type(max(t.ended_at), :utc_datetime_usec)}
      ),
      prepare: :unnamed
    )
  end

  @doc """
  The rows `threads/1` tucks away at `now`: project and standalone threads
  (`Ontic.Threads.tucked?/3`) and chat agents' canonical chats
  (`Ontic.Agents.tucked?/3`), settled or snoozed until a time still ahead,
  the latest change first. Each is a row as `threads/1` builds it, with its
  `settled_at`, its `snoozed_until`, `tuck`, which of the two holds it, and `record`, the
  thread or agent itself, and `of_project`.
  The rail reads them only when the owner opens Snoozed or Older & settled, so no page
  pays for them on mount.
  """
  @spec tucked(DateTime.t()) :: [thread()]
  def tucked(now \\ DateTime.utc_now()) do
    {entries, held} = tucked_entries(now, Session.__schema__(:fields))

    homes = if entries == [], do: %{}, else: homes()

    counts = %{
      held: held,
      children: %{},
      helpers: %{},
      delegated: %{},
      activity: %{},
      homes: homes
    }

    for {record, agent, session} <- entries do
      row =
        case record do
          %Thread{} -> thread_row(agent, record, session, counts)
          _agent -> chat_row(agent, %{agent.id => session}, %{}, counts)
        end

      Map.merge(row, %{
        settled_at: record.settled_at,
        snoozed_until: record.snoozed_until,
        tuck: tuck(record, now),
        record: record
      })
    end
  end

  # Each project's domain and slug, by its id and by the agent that leads it (the oldest one's).
  defp homes do
    Repo.all(
      from p in Project,
        order_by: p.inserted_at,
        select: map(p, [:id, :lead_agent_id, :domain, :slug])
    )
    |> Enum.reduce(%{}, fn project, homes ->
      home = {project.domain, project.slug}
      homes |> Map.put(project.id, home) |> Map.put_new({:lead, project.lead_agent_id}, home)
    end)
  end

  @doc """
  How many rows `tucked/1` holds, by what holds them. It reads only each
  newest session's state and builds no rows, so a folded group can show its
  counts.
  """
  @spec tucked_counts(DateTime.t()) :: %{
          settled_count: non_neg_integer(),
          snoozed_count: non_neg_integer()
        }
  def tucked_counts(now \\ DateTime.utc_now()) do
    {entries, _held} =
      tucked_entries(now, [:id, :kind, :agent_id, :thread_id, :status, :end_reason, :ended_at])

    counts = Enum.frequencies_by(entries, fn {record, _agent, _session} -> tuck(record, now) end)
    %{settled_count: counts[:settled] || 0, snoozed_count: counts[:snoozed] || 0}
  end

  defp tuck(%{snoozed_until: %DateTime{} = until}, now),
    do: if(DateTime.compare(until, now) == :gt, do: :snoozed, else: :settled)

  defp tuck(_record, _now), do: :settled

  # Every tucked thread and canonical chat as {record, agent, newest session},
  # and the pending holds that were read to leave out the ones that wait.
  defp tucked_entries(now, session_fields) do
    threads =
      Repo.all(
        from t in Thread,
          join: a in Agent,
          on: a.id == t.agent_id,
          where: is_nil(t.archived_at) and (not is_nil(t.settled_at) or t.snoozed_until > ^now),
          select: {t, a}
      )

    chats =
      Repo.all(
        from a in Agent,
          where: a.kind == :chat and is_nil(a.archived_at),
          where: not is_nil(a.settled_at) or a.snoozed_until > ^now
      )

    records = threads ++ Enum.map(chats, &{&1, &1})

    if records == [] do
      {[], %{}}
    else
      held = held()
      newest = newest_tucked(threads, chats, session_fields)

      entries =
        for {record, agent} <- records,
            key = record_key(record),
            presence = newest[key] |> of(Map.get(held, key, 0)) |> unseen(record, newest[key]),
            put_away?(record, presence, now),
            do: {record, agent, newest[key]}

      {Enum.sort_by(entries, fn {record, _, _} -> record.updated_at end, {:desc, DateTime}), held}
    end
  end

  defp put_away?(%Thread{} = thread, presence, now),
    do: Ontic.Threads.tucked?(thread, presence, now)

  defp put_away?(agent, presence, now), do: Ontic.Agents.tucked?(agent, presence, now)

  defp record_key(%Thread{id: id}), do: {:thread, id}
  defp record_key(%Agent{id: id}), do: {:chat, id}

  defp newest_tucked(threads, chats, fields) do
    thread_ids = Enum.map(threads, fn {thread, _agent} -> thread.id end)
    agent_ids = Enum.map(chats, & &1.id)
    in_threads = from s in Session, where: s.kind == :chat and s.thread_id in ^thread_ids

    canonical =
      from s in Session,
        where: s.kind == :chat and is_nil(s.thread_id) and s.agent_id in ^agent_ids

    for {ids, query, partition} <- [
          {thread_ids, in_threads, [:thread_id]},
          {agent_ids, canonical, [:agent_id]}
        ],
        ids != [],
        newest = Repo.newest(query, partition),
        session <-
          Repo.all(from s in Session, where: s.id in subquery(newest), select: struct(s, ^fields)),
        into: %{},
        do: {key(session), session}
  end

  @inbox_window_hours 48

  @doc "How many hours a quiet thread stays in the inbox."
  @spec inbox_window_hours() :: pos_integer()
  def inbox_window_hours, do: @inbox_window_hours

  @doc """
  Where a row belongs in an inbox that holds the last
  #{@inbox_window_hours} hours (ontic.web.shell.req.inbox_recency):

    * `:older` - a quiet row (Idle or Off) last active before the window,
      and not pinned, open, held, Idle with an unread reply or with something at
      work below it. An ended thread goes with its reply unread, and keeps its dot
    * `:inbox` - every other row: a pending hold, a running turn and a
      stuck one always stay

  It reads a row of `threads/1` or of `OnticWeb.RailTree`. A row with others
  `under` it is as recent as the most recent of them.
  `rail_pinned?` keeps nothing here: every project starts pinned to the rail,
  so it says where the project is listed and not that its PM is worth a look.
  Options: `:now`, `:hours` and `:open`, the open thread's slug.
  """
  @spec recency(map(), keyword()) :: :inbox | :older
  def recency(row, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    cutoff = DateTime.add(now, -Keyword.get(opts, :hours, @inbox_window_hours), :hour)

    cond do
      holds?(row) ->
        :inbox

      row.presence in [:idle, :off] and not kept?(row, opts[:open]) and
        before?(row[:last_active_at], cutoff) and
          Enum.all?(row[:under] || [], &(recency(&1, opts) == :older)) ->
        :older

      true ->
        :inbox
    end
  end

  defp holds?(row), do: row.presence == :waiting or (row[:count] || row[:waiting] || 0) > 0

  defp kept?(row, open) do
    row.slug == open or row[:pinned?] == true or
      (row[:unread?] == true and row.presence != :off) or
      (row[:helpers] || []) != [] or active?(row)
  end

  # Something works or waits below it: `threads/1` counts its workers, the tree all.
  defp active?(row),
    do: (row[:delegated_count] || 0) > 0 or Enum.any?(row[:active] || %{}, &(elem(&1, 1) > 0))

  defp before?(%DateTime{} = at, cutoff), do: DateTime.compare(at, cutoff) == :lt
  defp before?(_unknown, _cutoff), do: false

  @doc """
  Splits thread rows (or any rows with a slug, a presence and the fields
  `threads/1` adds) into the ones a list shows and the older project
  managers it folds away. Every row shows, in its order, but the off
  project managers of repo projects that are not pinned, by themselves or
  to the rail, and have no live helper, past the #{@recent_pms} most recently active. The
  folded ones come newest first, by slug on a tie, so a list that reveals
  them adds them below what it already shows. `keep`, the slug of the
  open thread, shows wherever it falls, so the current row always lights.
  """
  @spec fold([map()], String.t() | nil) :: {shown :: [map()], older :: [map()]}
  def fold(rows, keep \\ nil) do
    older =
      rows
      |> Enum.filter(&foldable?/1)
      |> Enum.sort(&newer?/2)
      |> Enum.drop(@recent_pms)
      |> Enum.reject(&(&1.slug == keep))

    folded = MapSet.new(older, & &1.slug)
    {Enum.reject(rows, &(&1.slug in folded)), older}
  end

  defp newer?(a, b) do
    case DateTime.compare(a.last_active_at, b.last_active_at) do
      :gt -> true
      :lt -> false
      :eq -> a.slug <= b.slug
    end
  end

  # A live helper or active delegated worker keeps its thread's row in view.
  defp foldable?(row) do
    row[:presence] == :off and row[:repo_project?] == true and row[:rail_pinned?] != true and
      row[:pinned?] != true and
      Enum.empty?(row[:helpers] || []) and Enum.empty?(row[:delegated_workers] || []) and
      not active?(row)
  end

  # Per lead agent: whether one of its projects is tracked from a repo,
  # whether one is pinned to the rail and the oldest one's name, and its
  # open project threads, each with its project's name, oldest first (on
  # the threads (agent_id, archived_at) index). A failed read
  # returns empty maps, so a broken projects or threads table never takes
  # the rail down, and one savepoint around both reads keeps an enclosing
  # transaction usable.
  defp put_guard(thread, nil), do: thread

  defp put_guard(thread, guard),
    do:
      Map.merge(thread, %{
        guard: guard,
        guard_count: guard |> Map.values() |> Enum.filter(&is_integer/1) |> Enum.sum()
      })

  # What will wake a row, as `OnticWeb.Wakes` reads it, or nil when nothing will.
  defp guard(read) do
    {fires, counts} = Map.split(read, [:watch_at, :routine_at])
    counts = Map.new(counts, fn {key, n} -> {key, n || 0} end)
    next = fires |> Map.values() |> Enum.reject(&is_nil/1) |> Enum.min(DateTime, fn -> nil end)
    if Enum.any?(counts, fn {_key, n} -> n > 0 end), do: Map.put(counts, :next_run_at, next)
  end

  # The timers of each target of a type. A paused one has no next run.
  defp watches_of(type) do
    from w in Ontic.Watches.Watch,
      where: w.status in [:active, :paused] and w.target_type == ^type,
      group_by: w.target_id,
      select: %{
        target_id: w.target_id,
        active: filter(count(w.id), w.status == :active),
        paused: filter(count(w.id), w.status == :paused),
        next_run_at: filter(min(w.next_run_at), w.status == :active)
      }
  end

  defp leads([]), do: {%{}, %{}, %{}, %{}, %{}}

  defp leads(agents) do
    ids = Enum.map(agents, & &1.id)

    led =
      from p in Project,
        where: p.lead_agent_id in ^ids,
        windows: [
          lead: [partition_by: p.lead_agent_id],
          oldest: [partition_by: p.lead_agent_id, order_by: p.inserted_at]
        ],
        select: %{
          lead_agent_id: p.lead_agent_id,
          repo?: boolean(over(count(p.repo_key), :lead) > 0),
          pinned?: boolean(over(filter(count(p.id), p.rail_pinned), :lead) > 0),
          name: p.name,
          slug: p.slug,
          domain: p.domain,
          id: p.id,
          repo_key: p.repo_key,
          workdir: p.workdir,
          lead_thread_id: p.lead_thread_id,
          place: over(row_number(), :oldest)
        }

    project_leads = from p in subquery(led), where: p.place == 1

    agent_watches = from w in watches_of(:agent), where: w.target_id in ^ids

    agent_pr_watches =
      from pw in Ontic.PrWatcher.Watch,
        where: pw.status == :active and pw.target_kind == :agent and pw.target_ref in ^ids,
        group_by: pw.target_ref,
        select: %{target_ref: pw.target_ref, cnt: count(pw.id)}

    agent_schedules =
      from sc in Ontic.Schedules.Schedule,
        where:
          is_nil(sc.deleted_at) and sc.enabled == true and is_nil(sc.thread_id) and
            sc.agent_id in ^ids,
        group_by: sc.agent_id,
        select: %{agent_id: sc.agent_id, cnt: count(sc.id), next_run_at: min(sc.next_run_at)}

    projects =
      from pl in subquery(project_leads),
        left_join: aw in subquery(agent_watches),
        on: aw.target_id == type(pl.lead_agent_id, :string),
        left_join: apw in subquery(agent_pr_watches),
        on: apw.target_ref == type(pl.lead_agent_id, :string),
        left_join: asc in subquery(agent_schedules),
        on: asc.agent_id == pl.lead_agent_id,
        select:
          {pl.lead_agent_id,
           {pl.repo?, pl.pinned?, pl.name, pl.slug,
            map(pl, [:id, :domain, :repo_key, :workdir, :lead_thread_id])},
           %{
             active_watches: aw.active,
             paused_watches: aw.paused,
             pr_watches: apw.cnt,
             routines: asc.cnt,
             watch_at: aw.next_run_at,
             routine_at: asc.next_run_at
           }}

    # Pre-aggregate thread move asks and per-thread guards in one pass each so
    # open threads join via hash/index scans rather than correlated subqueries.
    thread_moves =
      from i in Ontic.Pending.Item,
        where:
          i.kind == :thread_move and i.status == :open and
            not is_nil(fragment("?->>'thread_id'", i.refs)),
        group_by: fragment("?->>'thread_id'", i.refs),
        select: %{thread_id: fragment("?->>'thread_id'", i.refs), cnt: count(i.id)}

    thread_watches = watches_of(:thread)

    thread_pr_watches =
      from pw in Ontic.PrWatcher.Watch,
        where: pw.status == :active and pw.target_kind == :thread,
        group_by: pw.target_ref,
        select: %{target_ref: pw.target_ref, cnt: count(pw.id)}

    thread_schedules =
      from sc in Ontic.Schedules.Schedule,
        where: is_nil(sc.deleted_at) and sc.enabled == true and not is_nil(sc.thread_id),
        group_by: sc.thread_id,
        select: %{thread_id: sc.thread_id, cnt: count(sc.id), next_run_at: min(sc.next_run_at)}

    threads =
      from t in Thread,
        left_join: p in Project,
        on: p.id == t.project_id,
        left_join: tm in subquery(thread_moves),
        on: tm.thread_id == type(t.id, :string),
        left_join: tw in subquery(thread_watches),
        on: tw.target_id == type(t.id, :string),
        left_join: tpw in subquery(thread_pr_watches),
        on: tpw.target_ref == type(t.id, :string),
        left_join: tsc in subquery(thread_schedules),
        on: tsc.thread_id == t.id,
        where: t.agent_id in ^ids and is_nil(t.archived_at),
        order_by: [asc: t.inserted_at, asc_nulls_last: t.title],
        select:
          {t, {p.name, p.slug, map(p, [:id, :domain, :repo_key, :workdir, :lead_thread_id])},
           coalesce(tm.cnt, 0),
           %{
             active_watches: tw.active,
             paused_watches: tw.paused,
             pr_watches: tpw.cnt,
             routines: tsc.cnt,
             watch_at: tw.next_run_at,
             routine_at: tsc.next_run_at
           }}

    read = fn ->
      rows = Repo.all(projects)
      open = Repo.all(threads)

      projects =
        for({_agent, {_, _, _, _, project}, _} <- rows, do: project) ++
          for {_thread, {_, _, %{id: _} = project}, _, _} <- open, do: project

      homes =
        for(
          {agent, {_, _, _, slug, p}, _} <- rows,
          id <- [p.id, {:lead, agent}],
          do: {id, p, slug}
        ) ++
          for {_thread, {_, slug, %{id: id} = p}, _, _} <- open, do: {id, p, slug}

      homes = Map.new(homes, fn {id, project, slug} -> {id, {project.domain, slug}} end)

      # Read only for an agent of a project that no agent here leads or has a thread in.
      others =
        for %{project_id: id} when id != nil and not is_map_key(homes, id) <- agents, do: id

      others =
        if others == [],
          do: [],
          else:
            Repo.all(
              from p in Project, where: p.id in ^others, select: {p.id, {p.domain, p.slug}}
            )

      {rows, open, projects |> Enum.uniq_by(& &1.id) |> Repository.all(),
       Map.merge(homes, Map.new(others))}
    end

    case run_guarded(read) do
      {:ok, {rows, open, repositories, homes}} ->
        asks = for {t, _project, n, _g} <- open, n > 0, into: %{}, do: {{:thread, t.id}, n}

        agent_guards =
          for {agent_id, _meta, g} <- rows, g = guard(g), into: %{}, do: {{:chat, agent_id}, g}

        thread_guards =
          for {t, _project, _n, g} <- open, g = guard(g), into: %{}, do: {{:thread, t.id}, g}

        # The one conversation that leads: the project's lead thread while it is open, else
        # the agent's own chat (Ontic.Projects.Lead.chat/2).
        by_thread =
          for {t, {_, _, %{lead_thread_id: id, id: pid}}, _, _} <- open,
              id == t.id,
              into: MapSet.new(),
              do: pid

        lead_meta =
          Map.new(rows, fn {agent_id, {repo?, pinned?, name, slug, project}, _g} ->
            lead = {repositories[project.id], project.id not in by_thread}
            {agent_id, {repo?, pinned?, name, slug, lead}}
          end)

        threads =
          Enum.group_by(open, fn {t, _, _, _} -> t.agent_id end, fn {t, project, _, _} ->
            {name, slug, project} = project

            {t, name, slug,
             {project && repositories[project.id],
              project != nil and project.lead_thread_id == t.id}}
          end)

        {lead_meta, threads, asks, Map.merge(agent_guards, thread_guards), homes}

      {:error, _reason} ->
        {%{}, %{}, %{}, %{}, %{}}
    end
  rescue
    _error in [query_error(), DBConnection.ConnectionError] -> {%{}, %{}, %{}, %{}, %{}}
  end

  # The newest session of each canonical chat (no thread) and of each
  # project thread, in one pass. Its last_visit_at is the newest visit on
  # any chat session of that thread, computed by a window function rather
  # than a correlated subquery per row.
  defp newest_chat_sessions do
    ranked =
      from s in Session,
        where: s.kind == :chat,
        windows: [
          thread: [partition_by: [s.agent_id, s.thread_id]],
          newest: [partition_by: [s.agent_id, s.thread_id], order_by: [desc: s.inserted_at]]
        ],
        select: %{
          id: s.id,
          last_visit_at: over(max(s.last_visit_at), :thread),
          place: over(row_number(), :newest)
        }

    Repo.all(
      from s in Session,
        join: r in subquery(ranked),
        on: r.id == s.id,
        where: r.place == 1,
        select_merge: %{last_visit_at: r.last_visit_at}
    )
  end

  # Only wrap in a savepoint when an enclosing transaction exists (such as
  # the Ecto test sandbox); outside a transaction a bare read avoids two
  # extra BEGIN/COMMIT round trips.
  defp run_guarded(fun) do
    if Repo.parallel_reads?() do
      {:ok, fun.()}
    else
      Repo.transaction(fun)
    end
  end

  # Each worker's newest session, kept when it is live, stuck and not stopped
  # nor over with its merge (`of_worker/3`), its thread has a pending hold, or the owner
  # pinned it and has not dismissed it since it ended. Only
  # candidate refs with a live, stuck, held or pinned session enter the newest-row
  # pass so historical finished workers are never scanned or transferred.
  defp worker_sessions(held) do
    held_refs = for {:worker, ref} <- Map.keys(held), do: ref

    pinned = from w in Worker, where: not is_nil(w.pinned_at), select: w.ticket_ref

    candidate_refs =
      from s in Session,
        where:
          s.kind == :worker and not is_nil(s.ticket_ref) and
            (s.status != :ended or s.end_reason in ^@stuck_ends or s.ticket_ref in ^held_refs or
               s.ticket_ref in subquery(pinned)),
        select: s.ticket_ref

    newest =
      from(s in Session,
        where: s.kind == :worker and s.ticket_ref in subquery(candidate_refs)
      )
      |> Repo.newest([:ticket_ref])

    Repo.all(
      from s in Session,
        where: s.id in subquery(newest),
        left_join: w in Worker,
        on: w.ticket_ref == s.ticket_ref,
        where:
          s.status != :ended or s.ticket_ref in ^held_refs or
            (not is_nil(w.pinned_at) and
               (is_nil(w.stopped_at) or s.ended_at >= w.stopped_at)) or
            (s.end_reason in ^@stuck_ends and is_nil(w.stopped_at) and
               (is_nil(w.stage) or w.stage != :merged or
                  (s.ended_at > w.merged_at and s.ended_at > ^Worker.goes_on_since()))),
        order_by: [asc: s.inserted_at]
    )
  end

  defp shown?(nil), do: false
  defp shown?(%Session{status: :ended, end_reason: reason}), do: reason in @stuck_ends
  defp shown?(%Session{}), do: true

  defp thread(:chat, agent, session, waiting) do
    %{
      kind: :chat,
      key: {:chat, agent.id},
      slug: agent.slug,
      name: agent.name,
      ref: nil,
      thread_id: nil,
      agent: agent,
      session: session,
      tokens: tokens(session),
      harness: session && session.harness,
      waiting: waiting,
      presence: of(session, waiting),
      mark: Icon.mark_for(agent)
    }
  end

  defp thread(%Session{ticket_ref: ref} = session, worker, waiting) do
    %{
      kind: :worker,
      key: {:worker, ref},
      slug: ref,
      name: (worker && worker.title) || ref,
      ref: ref,
      thread_id: nil,
      agent: nil,
      session: session,
      tokens: tokens(session),
      harness: session.harness,
      waiting: waiting,
      presence: of_worker(session, worker, waiting),
      mark: Icon.mark_for(worker || session)
    }
  end

  # The tokens the row's session has used (`Ontic.Tokens.total/1`, as
  # /usage counts them), from the usage the session row already carries,
  # so it costs no query. Nil under 100,000, so a short session's row
  # draws nothing.
  defp tokens(%Session{usage: usage}) do
    case Ontic.Tokens.total(usage) do
      n when n >= @token_floor -> round(n)
      _small -> nil
    end
  end

  defp tokens(nil), do: nil

  # A thread waits on its helpers' answers as on a turn of its own.
  # `own_presence` keeps what it does itself, which its row's ring says.
  defp with_helpers(%{presence: presence} = thread, helpers) do
    thread = Map.merge(thread, %{helpers: helpers, own_presence: presence})

    if presence in [:idle, :off] and Enum.any?(helpers, & &1.answering),
      do: %{thread | presence: :working},
      else: thread
  end

  # A thread with active `notify: true` delegated workers (local or remote)
  # reports active delegation metadata and stays `:working` instead of bare idle.
  # An idle worker finished its turn, so it neither counts nor keeps its
  # starter working.
  defp with_delegated(thread, []), do: thread

  defp with_delegated(thread, workers) do
    active = Enum.filter(workers, &(&1.presence in [:working, :waiting]))
    waiting_count = Enum.count(workers, &(&1.waiting > 0 or &1.presence == :waiting))
    awaiting? = Enum.any?(active, & &1.notify?)

    thread =
      Map.merge(thread, %{
        delegated_workers: workers,
        delegated_count: length(active),
        delegated_waiting_count: waiting_count,
        awaiting_workers?: awaiting?
      })

    if thread.presence in [:idle, :off] and awaiting?,
      do: %{thread | presence: :working},
      else: thread
  end

  defp remote_delegated_workers do
    if Ontic.Fleet.RemoteNotify.maybe_active?() do
      rows =
        Repo.all(
          from r in Ontic.Fleet.RemoteNotify,
            where: r.status == :active,
            order_by: [asc: r.inserted_at]
        )

      if rows == [], do: Ontic.Fleet.RemoteNotify.note_empty()

      Enum.map(rows, fn r ->
        owner_key =
          if is_binary(r.starter_thread_id),
            do: {:thread, r.starter_thread_id},
            else: {:chat, r.starter_agent_id}

        {owner_key,
         %{
           ticket_ref: r.ticket_ref,
           title: "#{r.ticket_ref} (#{r.peer})",
           status: :started,
           stage: nil,
           session: nil,
           session_id: nil,
           pr: nil,
           notify?: true,
           remote_peer: r.peer,
           path: Ontic.Fleet.Remote.thread_path(r.peer, r.ticket_ref)
         }}
      end)
    else
      []
    end
  rescue
    _error in [query_error(), DBConnection.ConnectionError] -> []
  end

  defp decorate_delegated(grouped, held) do
    Map.new(grouped, fn {owner_key, workers} ->
      entries =
        Enum.map(workers, fn w ->
          waiting =
            if is_nil(w.remote_peer), do: Map.get(held, {:worker, w.ticket_ref}, 0), else: 0

          presence =
            cond do
              waiting > 0 -> :waiting
              w.remote_peer != nil -> :working
              w.session != nil -> of(w.session, waiting)
              w.status in [:queued, :starting] -> :working
              true -> :idle
            end

          w
          |> Map.delete(:session)
          |> Map.merge(%{waiting: waiting, presence: presence})
        end)

      {owner_key, entries}
    end)
  end

  @doc """
  The live helpers of every thread that has any, by thread key, oldest
  first: each one's id, label ("Gemini 4 Neon xhigh"), harness, presence,
  whether it still owes its answer (`Ontic.Helpers.answering?/1`), start
  and council seat (`%{id:, topic:, position:}`, nil for a lone helper).
  The live members of one council sit together, in seat order, where its
  first member would sit, so the rail draws them as one council row. A
  helper belongs to the thread of the session that asked for it, a project
  thread's own when that session ran in one, and stays under it until it
  ends.
  """
  @spec helpers() :: %{key() => [helper()]}
  def helpers do
    Repo.all(
      from h in Session,
        join: p in Session,
        on: p.id == coalesce(h.root_session_id, h.parent_session_id),
        where: h.kind == :helper and h.status != :ended,
        order_by: [asc: h.inserted_at],
        select:
          {h,
           %{kind: p.kind, agent_id: p.agent_id, ticket_ref: p.ticket_ref, thread_id: p.thread_id}}
    )
    |> Enum.group_by(
      fn {_helper, parent} -> key(parent) end,
      fn {helper, _parent} ->
        %{
          id: helper.id,
          title: Ontic.Helpers.title(helper),
          label: Ontic.Helpers.label(helper),
          harness: helper.harness,
          runs: Ontic.Harness.Models.with_effort(helper.model, helper.effort),
          presence: of(helper),
          answering: Ontic.Helpers.answering?(helper.id),
          domain: helper.domain,
          started_at: helper.started_at,
          council:
            helper.council_id &&
              %{
                id: helper.council_id,
                topic: helper.council_topic,
                position: helper.council_position
              }
        }
      end
    )
    |> Map.new(fn {key, helpers} -> {key, seated(helpers)} end)
  end

  # A council's members together, in seat order, where its first one sat.
  defp seated(helpers) do
    seats =
      helpers
      |> Enum.filter(& &1.council)
      |> Enum.group_by(& &1.council.id)
      |> Map.new(fn {id, members} -> {id, Enum.sort_by(members, & &1.council.position)} end)

    {seated, _placed} =
      Enum.flat_map_reduce(helpers, MapSet.new(), fn
        %{council: %{id: id}}, placed ->
          if MapSet.member?(placed, id),
            do: {[], placed},
            else: {Map.fetch!(seats, id), MapSet.put(placed, id)}

        helper, placed ->
          {[helper], placed}
      end)

    seated
  end

  @doc """
  The pending holds of the thread `key` (`{:chat, agent_id}`,
  `{:thread, thread_id}` or `{:worker, ticket_ref}`) across all its sessions,
  and a thread's open asks to move into a project: the count its row in
  `threads/1` carries, which the thread's own page reads too.
  """
  @spec waiting(key()) :: non_neg_integer()
  def waiting({:thread, id} = key) when is_binary(id),
    do: Map.get(held(), key, 0) + length(Ontic.Threads.Move.open(id))

  def waiting(key), do: Map.get(held(), key, 0)

  @doc """
  Whether something of the thread `key` is still open, also what the owner snoozed: for
  whatever ends or settles a thread, where `waiting/1` is what the owner sees.
  """
  @spec open?(key()) :: boolean()
  def open?(key), do: waiting(key) > 0 or pending_holds([key], Hold.waiting()) != []

  @doc """
  The pending holds the counts of `threads/1` are made of, each under its
  thread's key, oldest first: the ones of `keys`, or every thread's with
  `:all`. With `Ontic.Holds.Hold.waiting/0` the snoozed ones too.
  """
  @spec pending_holds([key()] | :all, Ecto.Query.dynamic_expr(), [atom()]) ::
          [{key(), Hold.t()}]
  def pending_holds(keys, which \\ Hold.asking(), kinds \\ @hold_kinds) do
    Repo.all(
      from h in Hold,
        left_join: s in Session,
        on: s.id == h.session_id,
        left_join: p in Session,
        on: p.id == coalesce(s.root_session_id, s.parent_session_id) and s.kind == :helper,
        where: ^which,
        where: h.kind in ^kinds,
        order_by: [asc: h.inserted_at],
        select:
          {h,
           %{
             agent_id: h.agent_id,
             kind: s.kind,
             ticket_ref: s.ticket_ref,
             thread_id: s.thread_id
           },
           %{agent_id: p.agent_id, kind: p.kind, ticket_ref: p.ticket_ref, thread_id: p.thread_id}}
    )
    |> Enum.map(fn {hold, own, parent} -> {held_key(own, parent), Hold.current(hold)} end)
    |> Enum.filter(fn {key, _hold} -> keys == :all or key in keys end)
  end

  # A helper's holds wait in its parent's thread.
  defp held_key(own, parent), do: key(if(parent.agent_id, do: parent, else: own))

  @doc """
  The live children of every thread that has any, by thread key: the
  sessions not yet ended that one of the thread's sessions started. A
  session that resumes its parent (`Ontic.Sessions.Session.resumed?/2`:
  the same agent, kind, ticket and project thread) carries on its parent's
  line, so a resumed worker still counts toward the thread that started the
  first session of its line, and a resumed chat counts toward none. A child
  that a project thread's session started counts toward that thread.
  """
  @spec children() :: %{key() => pos_integer()}
  def children do
    live =
      from s in Session,
        where: s.status != :ended and not is_nil(s.parent_session_id),
        select: %{
          id: s.id,
          parent_id: coalesce(s.root_session_id, s.parent_session_id),
          agent_id: s.agent_id,
          kind: s.kind,
          ticket_ref: s.ticket_ref,
          thread_id: s.thread_id
        }

    # Up past a resume to the session it carries on.
    up =
      from u in "lines",
        join: p in Session,
        on: p.id == u.parent_id,
        where:
          u.kind != "helper" and p.agent_id == u.agent_id and p.kind == u.kind and
            fragment("? IS NOT DISTINCT FROM ?", p.ticket_ref, u.ticket_ref) and
            fragment("? IS NOT DISTINCT FROM ?", p.thread_id, u.thread_id) and
            not is_nil(p.parent_session_id),
        select: %{
          id: u.id,
          parent_id: coalesce(p.root_session_id, p.parent_session_id),
          agent_id: u.agent_id,
          kind: u.kind,
          ticket_ref: u.ticket_ref,
          thread_id: u.thread_id
        }

    from(u in "lines",
      join: p in Session,
      on: p.id == u.parent_id,
      where:
        u.kind == "helper" or
          not (p.agent_id == u.agent_id and p.kind == u.kind and
                 fragment("? IS NOT DISTINCT FROM ?", p.ticket_ref, u.ticket_ref) and
                 fragment("? IS NOT DISTINCT FROM ?", p.thread_id, u.thread_id)),
      group_by: [p.agent_id, p.kind, p.ticket_ref, p.thread_id],
      select: {p.agent_id, p.kind, p.ticket_ref, p.thread_id, count(u.id)}
    )
    |> recursive_ctes(true)
    |> with_cte("lines", as: ^union_all(live, ^up))
    |> Repo.all()
    |> Enum.reduce(%{}, fn {agent, kind, ref, thread, n}, acc ->
      owner = %{kind: kind, agent_id: agent, ticket_ref: ref, thread_id: thread}
      Map.update(acc, key(owner), n, &(&1 + n))
    end)
  end

  @doc """
  The key of a session's thread: a worker's by its ticket, a chat in a
  project thread by that thread (`{:thread, id}`), any other by its agent.
  """
  @spec key(map()) :: key()
  def key(%{kind: :worker, ticket_ref: ref}), do: {:worker, ref}
  def key(%{kind: :chat, thread_id: id}) when is_binary(id), do: {:thread, id}
  def key(%{agent_id: agent}), do: {:chat, agent}

  @doc """
  The pending holds of every thread that has any, by thread key, in one
  read: the counts `waiting/1` reads one thread at a time, for a caller
  that words several threads at once.
  """
  @spec held_counts() :: %{key() => pos_integer()}
  def held_counts, do: held()

  # Pending holds of the kinds a thread shows, summed per thread across its
  # sessions: a worker session's by its ticket, a helper's by its parent's
  # thread, a project thread's session's by its thread, any other by its
  # agent.
  defp held, do: elem(held_asks(), 0)

  # The counts, and with them what each thread's newest pending hold asks
  # (`ask_words/3`): one more column on the same statement.
  defp held_asks do
    thread = [
      dynamic([h], h.agent_id),
      dynamic([_h, s], s.kind),
      dynamic([_h, s], s.ticket_ref),
      dynamic([_h, s], s.thread_id),
      dynamic([_h, _s, p], p.agent_id),
      dynamic([_h, _s, p], p.kind),
      dynamic([_h, _s, p], p.ticket_ref),
      dynamic([_h, _s, p], p.thread_id)
    ]

    waiting =
      from h in Hold,
        left_join: s in Session,
        on: s.id == h.session_id,
        left_join: p in Session,
        on: p.id == coalesce(s.root_session_id, s.parent_session_id) and s.kind == :helper,
        where: ^Hold.asking(),
        where: h.kind in ^@hold_kinds,
        windows: [
          thread: [partition_by: ^thread],
          newest: [partition_by: ^thread, order_by: ^[desc: dynamic([h], h.inserted_at)]]
        ],
        select: %{
          id: h.id,
          own_kind: s.kind,
          ticket_ref: s.ticket_ref,
          thread_id: s.thread_id,
          parent_agent_id: p.agent_id,
          parent_kind: p.kind,
          parent_ticket_ref: p.ticket_ref,
          parent_thread_id: p.thread_id,
          count: over(count(h.id), :thread),
          place: over(row_number(), :newest)
        }

    Repo.all(
      from h in Hold,
        join: w in subquery(waiting),
        on: w.id == h.id,
        where: w.place == 1,
        select:
          {%{
             agent_id: h.agent_id,
             kind: w.own_kind,
             ticket_ref: w.ticket_ref,
             thread_id: w.thread_id
           },
           %{
             agent_id: w.parent_agent_id,
             kind: w.parent_kind,
             ticket_ref: w.parent_ticket_ref,
             thread_id: w.parent_thread_id
           }, w.count, h.inserted_at, [type(h.kind, :string), h.tool, h.target]}
    )
    |> Enum.reduce({%{}, %{}}, fn {own, parent, n, at, hold}, {counts, newest} ->
      key = held_key(own, parent)
      stamp = {DateTime.to_unix(at, :microsecond), hold}

      # A thread's own holds and its helpers' come as separate rows, so the
      # newest of them wins here.
      {Map.update(counts, key, n, &(&1 + n)), Map.update(newest, key, stamp, &max(&1, stamp))}
    end)
    |> then(fn {counts, newest} ->
      {counts,
       Map.new(newest, fn {key, {_at, [kind, tool, target]}} ->
         {key, ask_words(kind, tool, target)}
       end)}
    end)
  end

  defp worker_rows([], _held) do
    if Ontic.Workers.pending_starts_hint?() do
      queued =
        Repo.all(
          from w in Worker,
            join: starter in Session,
            on: starter.id == w.started_by_session_id,
            where: not is_nil(w.started_by_session_id) and w.status in [:queued, :starting],
            order_by: [asc: w.inserted_at],
            select:
              {w,
               %{
                 kind: starter.kind,
                 agent_id: starter.agent_id,
                 ticket_ref: starter.ticket_ref,
                 thread_id: starter.thread_id
               }}
        )
        |> Enum.map(fn {w, starter} -> delegated_entry(w, nil, starter) end)

      if queued == [], do: Ontic.Workers.note_no_pending_starts()
      {%{}, queued}
    else
      {%{}, []}
    end
  rescue
    _error in [query_error(), DBConnection.ConnectionError] -> {%{}, []}
  end

  # Quiet rows show no PR. Leave the watch table out when no row needs it.
  defp worker_rows(workers, held) do
    refs = Enum.map(workers, & &1.ticket_ref)
    sessions_by_ref = Map.new(workers, &{&1.ticket_ref, &1})

    worker_watches = watches_of(:worker)

    worker_pr_watches =
      from pw in Ontic.PrWatcher.Watch,
        where: pw.status == :active and pw.target_kind == :worker,
        group_by: pw.target_ref,
        select: %{target_ref: pw.target_ref, cnt: count(pw.id)}

    query =
      from w in Worker,
        left_join: p in Project,
        on: p.id == w.project_id,
        left_join: starter in Session,
        on: starter.id == w.started_by_session_id,
        left_join: ww in subquery(worker_watches),
        on: ww.target_id == w.ticket_ref,
        left_join: wpw in subquery(worker_pr_watches),
        on: wpw.target_ref == w.ticket_ref,
        where:
          w.ticket_ref in ^refs or
            (not is_nil(w.started_by_session_id) and w.status in [:queued, :starting])

    query =
      if Enum.any?(workers, &(&1.status != :idle or Map.has_key?(held, key(&1)))) do
        newest =
          from(watch in Ontic.PrWatcher.Watch,
            where: watch.target_kind == :worker and watch.status == :active
          )
          |> Repo.newest([:target_ref, :pr_number], desc: :inserted_at, asc: :repo_slug)

        watches =
          from watch in Ontic.PrWatcher.Watch,
            where: watch.id in subquery(newest),
            select: map(watch, [:target_ref, :pr_number, :checks_state])

        from [w, p, starter, ww, wpw] in query,
          left_join: watch in subquery(watches),
          on: watch.target_ref == w.ticket_ref and watch.pr_number == w.pr_number,
          order_by: w.ticket_ref,
          select: {
            w,
            {p.name, p.slug, p.domain},
            watch.checks_state,
            starter.id,
            starter.kind,
            starter.agent_id,
            starter.ticket_ref,
            starter.thread_id,
            %{
              active_watches: ww.active,
              paused_watches: ww.paused,
              pr_watches: wpw.cnt,
              watch_at: ww.next_run_at
            }
          }
      else
        from [w, p, starter, ww, wpw] in query,
          select: {
            w,
            {p.name, p.slug, p.domain},
            nil,
            starter.id,
            starter.kind,
            starter.agent_id,
            starter.ticket_ref,
            starter.thread_id,
            %{
              active_watches: ww.active,
              paused_watches: ww.paused,
              pr_watches: wpw.cnt,
              watch_at: ww.next_run_at
            }
          }
      end

    fetched = Repo.all(query)

    rows =
      for {worker, {name, slug, domain}, checks, _, _, _, _, _, guard} <- fetched,
          Map.has_key?(sessions_by_ref, worker.ticket_ref),
          into: %{} do
        {worker.ticket_ref,
         %{
           worker: worker,
           project: name,
           of_project: slug && {domain, slug},
           checks: checks,
           guard: guard(guard)
         }}
      end

    delegated =
      for {w, _, _, sid, skind, said, stref, stid, _guard} <- fetched,
          is_binary(sid),
          ws = sessions_by_ref[w.ticket_ref],
          w.status in [:queued, :starting] or
            (w.status == :started and is_nil(w.stopped_at) and
               (is_nil(ws) or ws.status != :ended)) do
        starter = %{kind: skind, agent_id: said, ticket_ref: stref, thread_id: stid}
        delegated_entry(w, ws, starter)
      end

    {rows, delegated}
  end

  defp delegated_entry(w, ws, starter) do
    {key(starter),
     %{
       ticket_ref: w.ticket_ref,
       title: w.title || w.ticket_ref,
       status: w.status,
       stage: w.stage,
       session: ws,
       session_id: w.session_id,
       pr: w.pr_number,
       notify?: w.notify_starter == true,
       remote_peer: nil,
       path: "/chat/" <> w.ticket_ref
     }}
  end
end
