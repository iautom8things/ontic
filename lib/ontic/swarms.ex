defmodule Ontic.Swarms do
  @moduledoc """
  Swarms (ontic.decision.swarm): the workers of one coordinator, each with an
  @handle, and a board they share.

  A swarm has no process and no steps. It stands on `Ontic.Workers`, which starts and
  stops its members, and on `Ontic.Watches.Deliver`, which wakes them.

  Every write takes who asks as `t:Ontic.Workers.caller/0`, so the owner is
  `Ontic.Workers.owner/0`. An agent leaves the swarm out (nil) for the running one it
  is in. Handles go without their @. A refusal is a sentence that an agent can read.
  """
  import Ecto.Query

  alias Ontic.{Messages, Repo, Secrets, Watches, Workers}
  alias Ontic.Domains.Crossing
  alias Ontic.Sessions.Session
  alias Ontic.Swarms.{Board, Linked, Member, Mention, Post, Roster, Shows, Swarm, There, Wakes}
  alias Ontic.Watches.Deliver
  alias Ontic.Workers.Worker
  alias Ontic.Worktrees.{Diff, Inventory}

  @page 50
  @line 200
  @max_text 8_000
  @max_goal 2_000
  @read_ms to_timeout(second: 10)

  @typedoc """
  A member to start. `ticket_ref` names a bw ticket, or `task` holds a brief, which
  runs in `repo` or in the repo of the `project`. `role` is `:author` by default.
  `machine` names a linked machine, by default it runs here.
  """
  @type new_member :: %{
          required(:handle) => String.t(),
          optional(:ticket_ref) => String.t(),
          optional(:task) => String.t(),
          optional(:repo) => String.t(),
          optional(:project) => String.t(),
          optional(:machine) => String.t(),
          optional(:role) => :author | :reviewer,
          optional(:harness) => String.t(),
          optional(:model) => String.t(),
          optional(:profile) => String.t()
        }

  @typedoc "A member as a page or a tool shows it. `ref` is its worker, `thread_id` the coordinator's thread."
  @type member :: %{
          handle: String.t(),
          role: Member.role(),
          ref: String.t() | nil,
          machine: String.t() | nil,
          thread_id: String.t() | nil,
          agent_id: String.t() | nil,
          title: String.t() | nil,
          harness: atom() | nil
        }

  @typedoc "A post as a page or a tool shows it. `from` is a handle, `:owner` or `:ontic`."
  @type post :: %{
          n: pos_integer(),
          from: String.t() | :owner | :ontic,
          to: [String.t()],
          text: String.t(),
          shows: [Shows.t()],
          at: DateTime.t()
        }

  ## Read

  @doc """
  The handles of workers, by `{machine, ref}` as asked, with nil for this machine. A
  worker that was in several swarms answers with the newest. No workers, no query. Refs
  alone name workers here and answer by ref.
  """
  @spec handles([{String.t() | nil, String.t()}]) :: %{
          {String.t() | nil, String.t()} => String.t()
        }
  @spec handles([String.t()]) :: %{String.t() => String.t()}
  def handles([]), do: %{}

  def handles([{_machine, _ref} | _] = workers) do
    refs = workers |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    from(m in Member,
      where: m.target_type == :worker and m.target_id in ^refs and m.role != :coordinator,
      order_by: [asc: m.inserted_at],
      select: {{m.peer, m.target_id}, m.handle}
    )
    |> Repo.all()
    |> Map.new()
    |> Map.take(workers)
  end

  def handles(refs) do
    for {{nil, ref}, handle} <- handles(Enum.map(refs, &{nil, &1})), into: %{}, do: {ref, handle}
  end

  @doc "The swarm that `target` coordinates: the running one, else the newest, else nil."
  @spec of_coordinator(Watches.target()) :: Swarm.t() | nil
  def of_coordinator({type, id}) do
    Repo.one(
      from s in Swarm,
        join: m in Member,
        on: m.swarm_id == s.id and m.role == :coordinator,
        where: m.target_type == ^type and m.target_id == ^id,
        order_by: [
          asc: fragment("CASE WHEN ? THEN 0 ELSE 1 END", s.status == :running),
          desc: s.inserted_at
        ],
        limit: 1
    )
  end

  @doc "Whether `target` coordinates the swarm `id`, or did."
  @spec coordinates?(Watches.target(), String.t()) :: boolean()
  def coordinates?({type, target}, id) do
    Repo.exists?(
      from m in Member,
        where: m.swarm_id == ^id and m.role == :coordinator,
        where: m.target_type == ^type and m.target_id == ^target
    )
  end

  @doc "The swarm `id`, or nil."
  @spec get(String.t()) :: Swarm.t() | nil
  def get(id), do: Repo.get(Swarm, id)

  @doc "The members of the swarm `id`, the coordinator first, then in the order they came."
  @spec members(String.t()) :: [member()]
  def members(id) do
    rows =
      Repo.all(
        from m in Member,
          left_join: w in Worker,
          on: m.target_type == :worker and is_nil(m.peer) and w.ticket_ref == m.target_id,
          where: m.swarm_id == ^id,
          order_by: [asc: m.inserted_at],
          select: {m, w.title, w.harness}
      )

    for {%Member{target_type: type, target_id: target} = m, title, harness} <- rows do
      {title, harness} = if m.peer, do: There.shown(m), else: {title, harness}

      %{
        handle: m.handle,
        role: m.role,
        ref: if(type == :worker, do: target),
        machine: m.peer,
        thread_id: if(type == :thread, do: target),
        agent_id: if(type == :agent, do: target),
        title: title,
        harness: harness
      }
    end
  end

  @doc """
  Posts of the swarm `id`, oldest first: the last `:limit` ones (#{@page} by default),
  `:before` a number or `:after` one.
  """
  @spec posts(String.t(), keyword()) :: [post()]
  def posts(id, opts \\ []) do
    rows =
      from(p in Post,
        left_join: m in Member,
        on: m.id == p.member_id,
        where: p.swarm_id == ^id,
        order_by: [desc: p.n],
        limit: ^Keyword.get(opts, :limit, @page),
        select: {p, m.handle}
      )
      |> bounded(opts[:before], opts[:after])
      |> Repo.all()
      |> Enum.reverse()

    named = named(for {post, _handle} <- rows, do: post.id)

    for {post, handle} <- rows do
      %{
        n: post.n,
        from: if(post.by == :member, do: handle, else: post.by),
        to: Map.get(named, post.id, []),
        text: post.text,
        shows: Shows.load(post),
        at: post.inserted_at
      }
    end
  end

  defp bounded(query, nil, nil), do: query
  defp bounded(query, before, nil), do: from(p in query, where: p.n < ^before)
  defp bounded(query, nil, last), do: from(p in query, where: p.n > ^last)

  defp bounded(query, before, last),
    do: from(p in query, where: p.n > ^last and p.n < ^before)

  defp named([]), do: %{}

  defp named(post_ids) do
    from(t in Mention,
      join: m in Member,
      on: m.id == t.member_id,
      where: t.post_id in ^post_ids and t.named,
      order_by: [asc: m.inserted_at],
      select: {t.post_id, m.handle}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  @doc """
  What each member's branch changed so far, read from its worktree. A file that two
  members changed stands in both. A member whose linked machine gives no answer stands there
  with `unread`, the name of that machine. One whose read broke stands there with `failed`: `:crash`,
  `:slow` or the words of the refusal, and `error` for Diagnose. It never ends its caller.
  """
  @spec changes(String.t()) :: [
          %{handle: String.t(), branch: String.t(), files: [Diff.entry()]}
          | %{handle: String.t(), unread: String.t()}
          | %{handle: String.t(), failed: :crash | :slow | String.t(), error: String.t()}
        ]
  def changes(id) do
    members = rows(id)
    limit = Keyword.get(Ontic.Env.get(__MODULE__, []), :read_ms, @read_ms)

    # Each reads a worktree, or asks a linked machine. A linked task would take a page down.
    Ontic.Repos.Tasks
    |> Task.Supervisor.async_stream_nolink(members, &read/1,
      max_concurrency: 4,
      timeout: limit,
      on_timeout: :kill_task
    )
    |> Enum.zip(members)
    |> Enum.flat_map(fn
      {{:ok, {:ok, nil}}, _member} -> []
      {{:ok, {:ok, found}}, _member} -> [found]
      {{:ok, {:error, why}}, member} -> [failed(member, why, why)]
      {{:exit, :timeout}, member} -> [failed(member, :slow, "No answer after #{limit} ms.")]
      {{:exit, why}, member} -> [failed(member, :crash, Exception.format_exit(why))]
    end)
  end

  defp failed(member, why, error), do: %{handle: member.handle, failed: why, error: error}

  @doc false
  def change(member), do: with({:error, _why} <- read(member), do: nil, else: ({:ok, it} -> it))

  defp read(%Member{role: :author, peer: peer, target_id: ref} = member)
       when is_binary(peer) and is_binary(ref),
       do: {:ok, There.change(member)}

  defp read(%Member{role: :author, peer: nil, target_id: ref} = member) when is_binary(ref) do
    with %Worker{worktree: path} = worker when is_binary(path) <- Workers.get(ref) do
      case Diff.files(path, :branch) do
        {:ok, %{files: [_ | _] = files}} ->
          {:ok, %{handle: member.handle, branch: branch(worker), files: files}}

        {:ok, _nothing} ->
          {:ok, nil}

        # A worktree that was put away left nothing to read.
        {:error, why} ->
          if File.dir?(path), do: {:error, why}, else: {:ok, nil}
      end
    else
      _none -> {:ok, nil}
    end
  end

  defp read(%Member{}), do: {:ok, nil}

  @doc """
  The lines that the author `handle` changed in `path` against its branch's base, as the
  branch is now, answered as `Ontic.Worktrees.Diff.hunks/4` does.
  """
  @spec change_lines(String.t(), String.t(), String.t()) ::
          {:ok, %{lines: [Diff.line()], cut: non_neg_integer(), limit: pos_integer()}}
          | {:error, Diff.hold() | String.t()}
  def change_lines(id, handle, path) do
    case Repo.get_by(Member, swarm_id: id, handle: handle) do
      %Member{role: :author, peer: peer} = member when is_binary(peer) ->
        There.lines(member, path)

      %Member{role: :author} = member ->
        lines_of(member, path)

      _none ->
        gone(handle)
    end
  end

  @doc false
  def lines_of(%Member{role: :author, target_id: ref, handle: handle}, path)
      when is_binary(ref) do
    with %Worker{worktree: root} when is_binary(root) <- Workers.get(ref),
         {:ok, listing} <- Diff.files(root, :branch) do
      Diff.hunks(root, listing, path)
    else
      {:error, _why} = error -> error
      _none -> gone(handle)
    end
  end

  def lines_of(%Member{handle: handle}, _path), do: gone(handle)

  defp gone(handle), do: {:error, "The branch of @#{handle} is not here any more."}

  defp branch(%Worker{worktree: path} = worker) do
    case Enum.find(Inventory.list(worker.repo), &(&1.path == path)) do
      %{branch: branch} when is_binary(branch) -> branch
      _detached -> worker.ticket_ref
    end
  end

  @doc "Subscribes to `{:swarm_changed, id}`, sent after a post, a member or a status was saved."
  @spec subscribe(String.t()) :: :ok | {:error, term()}
  def subscribe(id), do: Phoenix.PubSub.subscribe(Ontic.PubSub, topic(id))

  defp topic(id), do: "swarm:" <> id

  @doc false
  def changed(id) do
    Repo.after_commit(fn ->
      Phoenix.PubSub.broadcast(Ontic.PubSub, topic(id), {:swarm_changed, id})
    end)
  end

  @doc "Whether `worker` was started as a member of a swarm."
  @spec member?(Worker.t()) :: boolean()
  defdelegate member?(worker), to: Roster

  @doc "What the first message of `worker` says of its swarm, or nil for one that is in none."
  @spec intro(Worker.t()) :: String.t() | nil
  defdelegate intro(worker), to: Roster

  ## Work

  @doc """
  Starts a swarm that the caller coordinates, with its first members. A caller has
  one running swarm at a time. All members are checked before anything is written.
  `:project` and `:repo` serve for a member with a task that names neither.
  """
  @spec start(Workers.caller(), %{
          required(:goal) => String.t(),
          optional(:project) => String.t(),
          optional(:repo) => String.t(),
          optional(:members) => [new_member()]
        }) :: {:ok, %{swarm: String.t(), members: [map()]}} | {:error, String.t()}
  def start(caller, attrs) do
    members = with_place(attrs[:members] || [], attrs)

    with {:ok, session, target} <- conversation(caller),
         {:ok, goal, _note} <- text(attrs[:goal], @max_goal, "goal"),
         domain = domain(session, caller.project),
         :ok <- crosses(session, domain),
         :ok <- Roster.check(caller, domain, members),
         {:ok, swarm} <- create(target, goal, domain, caller.project),
         {:ok, answers} <- Roster.add(caller, swarm, members) do
      {:ok, %{swarm: swarm.id, members: answers}}
    end
  end

  defp with_place(members, attrs) do
    place = for key <- [:project, :repo], value = attrs[key], into: %{}, do: {key, value}

    Enum.map(members, fn member ->
      if member[:project] || member[:repo] || member[:ticket_ref],
        do: member,
        else: Map.merge(member, place)
    end)
  end

  defp create({type, id} = target, goal, domain, project) do
    Repo.transact(fn ->
      Repo.advisory_lock!("swarm_start:#{type}:#{id}")

      case of_coordinator(target) do
        %Swarm{status: :running} = swarm ->
          {:error,
           "You run a swarm already (#{swarm.id}): #{line(swarm.goal)} Add members to it, or finish it first."}

        _none_or_over ->
          swarm =
            Repo.insert!(%Swarm{goal: goal, domain: domain, project_id: project && project.id})

          Repo.insert!(%Member{
            swarm_id: swarm.id,
            handle: "coordinator",
            role: :coordinator,
            target_type: type,
            target_id: id
          })

          {:ok, swarm}
      end
    end)
  end

  @doc """
  Adds members to a running swarm and starts their workers. Only its coordinator may.
  Each answer has the `handle`, its worker's `ref`, `session_id` and `status`, or an
  `error`. The session is nil while the worker waits for a place.
  """
  @spec add(Workers.caller(), String.t() | nil, [new_member()]) ::
          {:ok, %{swarm: String.t(), members: [map()]}} | {:error, String.t()}
  def add(caller, swarm_id, members) do
    with {:ok, swarm, member} <- find(caller, swarm_id),
         :ok <- leads(member, "adds members") do
      if swarm.home,
        do: Linked.add(caller, swarm, member, members),
        else: added(caller, swarm, members)
    end
  end

  @doc false
  def added(caller, swarm, members) do
    with :ok <- Roster.check(caller, swarm.domain, members),
         {:ok, answers} <- Roster.add(caller, swarm, members),
         do: {:ok, %{swarm: swarm.id, members: answers}}
  end

  @doc """
  Writes a post and wakes the members in `handles`, or the coordinator when it names
  nobody. A post of the coordinator that names nobody wakes nobody. The post, its
  mentions and the jobs that wake are one transaction.

  `woke` has the handles that are being woken, and `note` says why another one is not.

  `:shows` names up to 4 pictures and changed files of the author's own: a picture by
  the id that the tool which showed it answered, a file by its path in `changes/1`.
  `:id` is the post's own id, so one that is sent again after a lost answer is written once.
  """
  @spec post(Workers.caller(), String.t() | nil, String.t(), [String.t()], keyword()) ::
          {:ok, %{post: pos_integer() | nil, woke: [String.t()], note: String.t() | nil}}
          | {:error, String.t()}
  def post(caller, swarm_id, text, handles \\ [], opts \\ []) do
    handles = handles |> Enum.map(&String.trim_leading(&1, "@")) |> Enum.uniq()

    with {:ok, swarm, member} <- find(caller, swarm_id),
         {:ok, text, removed} <- text(text, @max_text, "post"),
         {:ok, shows} <- Shows.find(member, opts[:shows] || []),
         depth = if(caller.session_id, do: Board.depth(caller.session_id), else: 0),
         {:ok, answer} <- to_board(swarm, member, text, handles, shows, depth, opts[:id]) do
      {:ok, Map.update!(answer, :note, &join(removed, &1))}
    end
  end

  defp to_board(%Swarm{home: nil} = swarm, member, text, handles, shows, depth, id),
    do: Board.write(swarm.id, member, text, handles, depth, shows, id)

  defp to_board(swarm, member, text, handles, shows, depth, _id),
    do: Linked.post(swarm, member, text, handles, shows, depth)

  # A post of a member on a linked machine, checked for secrets there.
  @doc false
  def write(swarm, member, text, handles, depth, shows, id) do
    if String.length(text) in 1..@max_text,
      do: Board.write(swarm.id, member, text, handles, depth, shows, id),
      else: {:error, "A post has 1 to #{@max_text} characters."}
  end

  @doc """
  The board for an agent: the swarm, its members with their state, and one line for
  each post after `:after`, by default after the last one the caller read. With
  `:post` it is the whole text of that post. At most #{@page} posts come at once, and
  `more` says how many follow.
  """
  @spec read(Workers.caller(), String.t() | nil, keyword()) :: {:ok, map()} | {:error, String.t()}
  def read(caller, swarm_id, opts \\ []) do
    with {:ok, swarm, member} <- find(caller, swarm_id) do
      if swarm.home, do: Linked.read(swarm, member, opts), else: show(swarm, member, opts)
    end
  end

  @doc false
  def show(swarm, member, opts) do
    if n = opts[:post], do: whole(swarm, n), else: {:ok, board(swarm, member, opts[:after])}
  end

  defp whole(swarm, n) do
    case posts(swarm.id, after: n - 1, before: n + 1) do
      [post] -> {:ok, post}
      [] -> {:error, "The board has no post ##{n}."}
    end
  end

  defp board(swarm, reader, last) do
    last = last || (match?(%Member{}, reader) && reader.read_to) || 0
    fresh = from p in Post, where: p.swarm_id == ^swarm.id and p.n > ^last
    count = Repo.aggregate(fresh, :count)
    posts = posts(swarm.id, after: last, before: last + @page + 1)
    read!(reader, posts)

    %{
      swarm: swarm.id,
      goal: swarm.goal,
      status: swarm.status,
      summary: swarm.summary,
      members: states(swarm.id),
      posts: Enum.map(posts, &brief/1),
      more: count - length(posts)
    }
  end

  defp read!(%Member{id: id}, [_ | _] = posts) do
    n = List.last(posts).n

    from(m in Member, where: m.id == ^id and m.read_to < ^n)
    |> Repo.update_all(set: [read_to: n])
  end

  defp read!(_owner, _none), do: :ok

  defp states(swarm_id) do
    for member <- rows(swarm_id) do
      %{
        handle: member.handle,
        role: member.role,
        ref: if(member.target_type == :worker, do: member.target_id),
        machine: member.peer,
        state: in_words(Wakes.activity(member))
      }
    end
  end

  # copy: agent
  defp in_words(:waiting), do: "waits for the owner"
  defp in_words(state), do: state

  defp brief(post) do
    shows = for item <- post.shows, do: %{kind: item.kind, name: Shows.name(item)}
    %{post | text: line(post.text), shows: shows}
  end

  # One line of at most #{@line} letters. The whole text is there by its number.
  defp line(text) do
    line = text |> String.split() |> Enum.join(" ")
    if String.length(line) > @line, do: String.slice(line, 0, @line - 1) <> "…", else: line
  end

  @doc """
  Finishes a swarm with a summary. Nobody is woken after it. Members end their turn,
  and their worktrees and branches stay. One that still waits for a place never
  starts. `open` names who still works or had mail that is not delivered any more.
  Only the coordinator and the owner may.
  """
  @spec finish(Workers.caller(), String.t() | nil, String.t()) ::
          {:ok, %{status: Swarm.status(), open: [String.t()]}} | {:error, String.t()}
  def finish(caller, swarm_id, summary) do
    with {:ok, swarm, member} <- find(caller, swarm_id),
         :ok <- leads(member, "finishes the swarm"),
         {:ok, summary, _note} <- text(summary, @max_text, "summary") do
      if swarm.home,
        do: Linked.close(swarm, member, :finished, summary),
        else: over(swarm, :finished, summary, caller)
    end
  end

  @doc """
  Stops a swarm and then its members. Their worktrees and branches stay. One that is
  finished or stopped keeps its summary, and who still runs is stopped. Only the coordinator and the owner may.
  """
  @spec stop(Workers.caller(), String.t() | nil) ::
          {:ok, %{status: Swarm.status(), members: [String.t()]}} | {:error, String.t()}
  def stop(caller, swarm_id) do
    with {:ok, swarm, member} <- find(caller, swarm_id || led(caller)),
         :ok <- leads(member, "stops the swarm") do
      if swarm.home,
        do: Linked.close(swarm, member, :stopped, nil),
        else: over(swarm, :stopped, nil, caller)
    end
  end

  # A coordinator that names none means the one it leads, or led last.
  defp led(caller) do
    with {:ok, _session, target} <- conversation(caller),
         %Swarm{id: id} <- of_coordinator(target),
         do: id,
         else: (_none -> nil)
  end

  # Ends a swarm whose board is here.
  @doc false
  def over(swarm, :finished, summary, caller) do
    with {:ok, unread} <- close(swarm.id, :finished, summary) do
      open =
        for m <- workers(swarm.id),
            Wakes.activity(m) in [:working, :starting, :waiting],
            do: m.handle

      let_go(%{swarm | status: :finished}, caller)
      {:ok, %{status: :finished, open: Enum.uniq(open ++ unread)}}
    end
  end

  def over(swarm, :stopped, _summary, caller) do
    with {:ok, _unread} <- close(swarm.id, :stopped, nil) do
      there =
        for %{peer: peer, handle: handle} when is_binary(peer) <- workers(swarm.id), do: handle

      {:ok, %{status: :stopped, members: let_go(%{swarm | status: :stopped}, caller) ++ there}}
    end
  end

  @doc """
  Deletes the board of a swarm that is over: its posts and its list of members, here and on
  the machines of its members. The members' threads, worktrees and branches stay. Only the
  owner may, and no tool offers it.
  """
  @spec delete(Workers.caller(), String.t()) :: :ok | {:error, String.t()}
  def delete(%{actor: :owner} = owner, id) do
    with {:ok, swarm, :owner} <- find(owner, id),
         {:ok, :deleted} <- locked(swarm.id, &delete!/1),
         do: :ok
  end

  def delete(_agent, _id), do: {:error, "Only the owner deletes a board."}

  defp delete!(%Swarm{status: :running}),
    do: {:error, "This swarm still runs. Its board can go once it is finished or stopped."}

  defp delete!(swarm) do
    :ok = Linked.deleted!(swarm)
    Repo.delete!(swarm)
    changed(swarm.id)
    {:ok, :deleted}
  end

  @doc "The running swarms that the thread `id` here coordinates."
  @spec led_by(String.t()) :: [Swarm.t()]
  def led_by(id) do
    for {%Swarm{status: :running} = swarm, %Member{role: :coordinator}} <- joined({:thread, id}),
        do: swarm
  end

  @doc """
  The thread `id` went on on `machine` as the thread `there` (`Ontic.Threads.Away`). The
  running swarm it coordinates follows it, and the board stays where it is.
  """
  @spec went_on(String.t(), String.t(), String.t()) :: :ok
  def went_on(id, machine, there) do
    for {%Swarm{status: :running} = swarm, %Member{role: :coordinator} = member} <-
          joined({:thread, id}),
        do: Linked.follow!(swarm, member, machine, there)

    :ok
  end

  # What the end of a swarm means for its workers here: after a stop none runs on, after a
  # finish none that still queues begins.
  @doc false
  def let_go(%Swarm{id: id, status: status}, caller) do
    for %{peer: nil, target_id: ref} = m when is_binary(ref) <- workers(id),
        goes?(status, m),
        match?({:ok, _}, Workers.stop(caller, ref, quiet: true)),
        do: m.handle
  end

  defp goes?(:stopped, member), do: Wakes.activity(member) != :stopped

  defp goes?(:finished, member),
    do: match?(%Worker{status: :queued}, Workers.get(member.target_id))

  # New wakes stop first. What still waits is taken back in the same step.
  defp close(swarm_id, status, summary) do
    locked(swarm_id, fn swarm ->
      if swarm.status == :running or status == :stopped do
        waiting =
          from t in Mention,
            join: m in Member,
            on: m.id == t.member_id,
            where: m.swarm_id == ^swarm_id and t.state == :waiting

        handles = Repo.all(from [_t, m] in waiting, distinct: true, select: m.handle)
        ids = Repo.all(from [t, _m] in waiting, select: t.id)

        Repo.update_all(from(t in Mention, where: t.id in ^ids),
          set: [state: :skipped, reason: "the swarm was #{status}"]
        )

        swarm
        |> Ecto.Changeset.change(
          status: status,
          summary: summary || swarm.summary,
          ended_at: swarm.ended_at || DateTime.utc_now()
        )
        |> Repo.update!()
        |> Linked.finish!()

        changed(swarm_id)
        {:ok, handles}
      else
        {:error, "This swarm is #{swarm.status} already."}
      end
    end)
  end

  defp workers(swarm_id),
    do: for(%{role: role} = m <- rows(swarm_id), role != :coordinator, do: m)

  defp rows(swarm_id) do
    Repo.all(from m in Member, where: m.swarm_id == ^swarm_id, order_by: [asc: m.inserted_at])
  end

  ## Who asks

  # The swarm the caller means and the member it is there, or :owner.
  defp find(%{actor: :owner}, nil), do: {:error, "Name the swarm."}

  defp find(%{actor: :owner}, id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> owners(get(id))
      :error -> no_such()
    end
  end

  defp find(caller, id) do
    with {:ok, _session, target} <- conversation(caller), do: seat(joined(target), id)
  end

  defp owners(nil), do: no_such()
  defp owners(%Swarm{home: nil} = swarm), do: {:ok, swarm, :owner}

  defp owners(%Swarm{home: home}),
    do: {:error, "The board of this swarm is on #{home}. Open it there."}

  defp seat(found, nil) do
    case Enum.filter(found, fn {swarm, _member} -> swarm.status == :running end) do
      [{swarm, member}] ->
        {:ok, swarm, member}

      [] ->
        {:error, "You are in no running swarm. swarm_start with a goal starts one."}

      several ->
        names = Enum.map_join(several, " ", fn {s, _} -> "#{s.id}: #{line(s.goal)}" end)
        {:error, "You are in several swarms, so name one. #{names}"}
    end
  end

  defp seat(found, id) do
    case Enum.find(found, fn {swarm, _member} -> swarm.id == String.downcase(id) end) do
      {swarm, member} -> {:ok, swarm, member}
      nil -> no_such()
    end
  end

  defp no_such, do: {:error, "You are in no such swarm."}

  defp joined({type, id}) do
    Repo.all(
      from m in Member,
        join: s in Swarm,
        on: s.id == m.swarm_id,
        where: m.target_type == ^type and m.target_id == ^id and is_nil(m.peer),
        select: {s, m}
    )
  end

  defp leads(:owner, _does), do: :ok
  defp leads(%Member{role: :coordinator}, _does), do: :ok
  defp leads(_member, does), do: {:error, "Only @coordinator #{does}. Ask on the swarm's board."}

  # The conversation outlives its sessions, so the swarm hangs on that.
  defp conversation(%{session_id: id}) when is_binary(id) do
    session = Repo.get!(Session, id)

    case Watches.target(session) do
      {:ok, target} ->
        {:ok, session, target}

      {:error, _task} ->
        {:error, "A helper is in no swarm. Leave that to the agent that asked you."}
    end
  end

  defp conversation(_caller),
    do: {:error, "A swarm belongs to a conversation on this machine, and you ask from none."}

  # Another login than the project's needs the owner's yes, as for a single worker. Asked here,
  # since a member on a linked machine starts under the swarm's domain.
  defp crosses(session, domain) do
    own =
      if Messages.personal_project(session), do: :personal, else: Messages.session_domain(session)

    Crossing.check(session, domain, "This project is #{domain}", own)
  end

  # Its project's, and the login's only without one.
  defp domain(session, project) do
    cond do
      Messages.personal_project(session) -> :personal
      project -> project.domain
      true -> Messages.session_domain(session)
    end
  end

  @doc "The newest session of a member's conversation or worker, or nil."
  @spec session(Member.t()) :: Session.t() | nil
  def session(%Member{target_id: nil}), do: nil
  def session(%Member{peer: peer}) when is_binary(peer), do: nil
  def session(%Member{target_type: type, target_id: id}), do: Deliver.newest({type, id})

  @doc false
  def session_id(member) do
    case session(member) do
      %Session{id: id} -> id
      nil -> nil
    end
  end

  ## Shared by the parts

  # Everything that writes to one swarm waits in one line, so its posts have an order.
  @doc false
  def locked(swarm_id, fun) do
    Repo.transact(fn ->
      Repo.advisory_lock!("swarm:" <> swarm_id)

      # The owner can have deleted it while this waited.
      case get(swarm_id) do
        %Swarm{} = swarm -> fun.(swarm)
        nil -> no_such()
      end
    end)
  end

  # Checked before the transaction. Without a verdict of the scanner the built-in one decides,
  # so a broken scanner silences nobody.
  defp text(text, max, what) do
    text = String.trim(text || "")

    cond do
      text == "" ->
        {:error, "The #{what} is empty."}

      String.length(text) > max ->
        {:error,
         "The #{what} has #{String.length(text)} characters and #{max} fit. Shorten it, or put the rest in a file and name that."}

      true ->
        screened(text)
    end
  end

  defp screened(text) do
    with {:error, _no_verdict} <- Secrets.screen(text),
         {:error, _none} <- Secrets.Builtin.screen(text, []) do
      {:ok, text, nil}
    else
      :clean -> {:ok, text, nil}
      {:found, found} -> {:ok, Secrets.redact(text, found), "A secret was taken out of the text."}
    end
  end

  defp join(nil, note), do: note
  defp join(removed, nil), do: removed
  defp join(removed, note), do: removed <> " " <> note
end
