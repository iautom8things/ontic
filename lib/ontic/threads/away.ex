defmodule Ontic.Threads.Away do
  @moduledoc """
  Moving a thread to another machine with its conversation
  (ontic.runtime.session.req.thread_away), both ends of it.

  A move has an id, which becomes the id of the thread on the other machine, so a step that
  runs twice makes one thread. `Ontic.Jobs.ThreadAway` runs the steps on the machine the
  owner looks from, which reaches both:

    1. `leave/2` marks the thread. It goes on as before until its turn is over.
    2. `pack/2` ends its session and answers what the other machine needs.
    3. `arrive/5` makes the thread there, with the harness's own conversation file.
    4. `gone/3` links the old thread to it, or `failed/3` says why it stays.

  Nothing is deleted. The old thread keeps its history, its files and its watches. The owner
  can go on in it. Its subscriptions to events go along (`Ontic.Events.Along`). A message of an agent, a timer or a notice for it goes on to the new one
  (`Ontic.Threads.Onward`). `settle/2` ends a move whose job was lost on the way.

  Claude and Codex each resumed a conversation from its file alone, under an id their store
  had never seen. A Codex file can hold parts only its own account reads, and such a one
  gives the handoff on another account. Antigravity and Grok take a summary.
  """
  import Ecto.Query, only: [from: 2]
  import Ontic.Repo.Dialect, only: [json_text: 2]

  alias Ontic.{Agents, Harness, Logins, Paths, Projects, Repo, Runtime, Swarms, Threads, Watches}
  alias Ontic.Backfill.Tail
  alias Ontic.Context.{Checkpoint, Handoff}
  alias Ontic.Events.Along
  alias Ontic.Fleet.Copies.Archive
  alias Ontic.Fleet.{MachineNames, Remote}
  alias Ontic.Harness.ACP.AgyStore
  alias Ontic.Harness.History
  alias Ontic.Projects.{Lead, Project}
  alias Ontic.Repo.Dialect
  alias Ontic.Runtime.{Inbox, Profiles}
  alias Ontic.Sessions.Session
  alias Ontic.Threads.{Lifecycle, Place, Starter, Thread}

  @files ~w(claude codex)a
  # The database of Antigravity comes only from the copies of a retired machine, where nothing
  # writes to it any more (`Ontic.Fleet.Copies.Archive`).
  @arrives [:antigravity | @files]
  @harnesses ~w(claude codex antigravity grok)
  @cancelled {:error, "This move was taken back."}
  # Longer than one attempt of `Ontic.Jobs.ThreadAway` and the wait for the next.
  @attempt_s 20 * 60
  # A machine that fetches a thread asks every few seconds. That is written down at most so often,
  # and after this long without a word the thread stays.
  @heard_s 15
  @silent_s 60
  @arriving_s 24 * 60 * 60

  ## The machine the thread leaves

  @doc """
  Marks `thread` as moving to `to`: the move's id, the machine's name and the name of the
  project there, or nil. `adds` says what that machine gets first: the `"project"`, or the
  `"repo"` and then the project. With `fetched?` a job on that machine moves it, and has to be
  heard here (`heard/2`, `silent?/1`).
  """
  @spec leave(Thread.t(), %{move: String.t(), instance: String.t(), project: String.t() | nil}) ::
          {:ok, Thread.t()} | {:error, String.t()}
  def leave(%Thread{} = thread, %{move: move, instance: instance, project: project} = to) do
    cond do
      moving?(thread) ->
        {:error, "This thread is moving to #{thread.away["instance"]} already."}

      machine = Archive.machine(thread) ->
        {:error, "This thread is kept from #{machine} and can only be read. Continue it first."}

      match?(%{"state" => "gone", "instance" => ^instance}, thread.away) ->
        {:error, "It runs on #{instance} now."}

      thread.worktree_state == :pending ->
        {:error, "Its worktree is still being made. Try again when it is ready."}

      true ->
        put(thread, %{
          "move" => move,
          "state" => "waiting",
          "instance" => instance,
          "project" => project,
          "adds" => to[:adds],
          "heard" => if(to[:fetched?], do: DateTime.utc_now())
        })
    end
  end

  @doc "Whether `thread` waits to leave or is on its way."
  @spec moving?(Thread.t()) :: boolean()
  def moving?(%Thread{away: %{"state" => state}}), do: state in ~w(waiting moving)
  def moving?(_thread), do: false

  @doc """
  Whether a move is on its way and no attempt has touched it for longer than one can take:
  its job ended without reaching this machine, or was stopped.
  """
  @spec stuck?(map()) :: boolean()
  def stuck?(%{"state" => "moving"} = away) do
    case time(away["at"]) do
      nil -> true
      at -> DateTime.diff(DateTime.utc_now(), at) > @attempt_s
    end
  end

  def stuck?(_away), do: false

  @doc "Keeps that the job of move `move`, on the machine that fetches `thread`, was heard now."
  @spec heard(Thread.t(), String.t()) :: :ok
  def heard(%Thread{away: %{"move" => move, "state" => "waiting", "heard" => at}} = thread, move) do
    if age_s(at) > @heard_s do
      away = %{thread.away | "heard" => DateTime.utc_now()}
      unchanged(thread, &(&1 |> Ecto.Changeset.change(away: away) |> Repo.update()))
    end

    :ok
  end

  def heard(_thread, _move), do: :ok

  @doc "Whether a move still waits and the machine that fetches the thread was not heard for a minute."
  @spec silent?(map()) :: boolean()
  def silent?(%{"state" => "waiting", "heard" => at}) when is_binary(at),
    do: age_s(at) > @silent_s

  def silent?(_away), do: false

  defp age_s(at) do
    case time(at) do
      nil -> @attempt_s
      at -> DateTime.diff(DateTime.utc_now(), at)
    end
  end

  @doc "Ends the move of `thread` with `words`, unless it went on since `thread` was read."
  @spec give_up(Thread.t(), String.t()) :: boolean()
  def give_up(%Thread{away: %{"move" => move}} = thread, words),
    do: unchanged(thread, &failed(&1, move, words))

  @doc """
  Takes a move back that still waits or is stuck, or puts away the line of one that failed.
  A stuck one keeps its id, so if it arrives after all, `gone/3` still links it.
  """
  @spec stay(Thread.t()) :: {:ok, Thread.t()} | {:error, String.t()}
  def stay(%Thread{away: %{"state" => "moving", "instance" => instance} = away} = thread) do
    if stuck?(away),
      do: put(thread, %{away | "state" => "back"}),
      else: {:error, "It is on its way to #{instance} already."}
  end

  def stay(%Thread{away: %{"state" => state}} = thread) when state in ~w(waiting failed),
    do: put(thread, nil)

  def stay(thread), do: {:ok, thread}

  @doc """
  What the other machine needs to go on with `thread`, as JSON, or `%{"busy" => true}` while
  a turn runs or a message waits. The session ends here, and starts again with the next
  message if the move fails.
  """
  @spec pack(Thread.t(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def pack(%Thread{away: %{"move" => move, "state" => state}} = thread, move)
      when state in ~w(waiting moving) do
    # What that machine had to get first is there now.
    {:ok, thread} =
      if thread.away["adds"], do: put(thread, %{thread.away | "adds" => nil}), else: {:ok, thread}

    if busy?(thread) do
      {:ok, %{"busy" => true}}
    else
      {:ok, thread} =
        put(thread, Map.merge(thread.away, %{"state" => "moving", "at" => DateTime.utc_now()}))

      if id = live(thread), do: Runtime.switch_after_turn(id)
      {:ok, packed(thread, Place.last(thread))}
    end
  end

  def pack(_thread, _move), do: @cancelled

  defp live(thread), do: Runtime.lookup({:thread, thread.id})

  defp busy?(thread) do
    with id when is_binary(id) <- live(thread),
         %{status: status} <- Runtime.info(id) do
      status != :idle or Enum.any?(Inbox.waiting(id), &(&1.by == :owner))
    else
      _not_live -> false
    end
  end

  defp packed(thread, session) do
    file = conversation(session)

    %{
      "title" => thread.title,
      "description" => thread.description,
      "harness" => to_string(thread.harness),
      "account" => Logins.key({thread.harness, thread.profile}),
      "model" => thread.model,
      "effort" => thread.effort && to_string(thread.effort),
      "service_tier" => thread.service_tier,
      "access_program" => thread.access_program,
      "permission" => to_string(thread.permission),
      "domain" => to_string(Threads.domain(thread)),
      "leads" => leads(thread) != nil,
      "started_by" => to_string(thread.started_by),
      "starter_name" => if(from_seen?(thread), do: thread.starter_name),
      "opener" => if(from_seen?(thread), do: Starter.opened_from(thread)),
      "owner_last_wrote_at" => thread.owner_last_wrote_at,
      "events" => Along.pack(thread, thread.away["instance"]),
      "swarms" => for(s <- Swarms.led_by(thread.id), do: led(s)),
      "session" =>
        session &&
          %{
            "harness" => to_string(session.harness),
            "account" => Logins.key({session.harness, session.profile}),
            "model" => session.model,
            "id" => session.harness_session_id,
            "cwd" => session.cwd,
            "started_at" => session.started_at,
            "file" => with({:ok, path} <- file, do: Path.basename(path), else: (_ -> nil)),
            "summary" => if(file == :none, do: summary(session))
          }
    }
  end

  # Each machine has its own names for the others, and one id.
  defp led(%{id: id, home: home}) do
    home_id = MachineNames.id(home || Ontic.Instances.name())
    %{"id" => id, "home" => home, "home_id" => home_id}
  end

  # What a thread of the other domain is called stays here, and that it is there at all.
  defp from_seen?(%{parent_thread_id: id} = thread) do
    parent = id && Threads.get(id)
    parent == nil or Threads.domain(parent) == Threads.domain(thread)
  end

  @doc "The file `session`'s harness keeps its conversation in, or `:none`."
  @spec conversation(Session.t() | nil) :: {:ok, Path.t()} | :none
  def conversation(%Session{harness: harness, harness_session_id: id} = session)
      when harness in @files and is_binary(id) do
    case history(harness).locate(session) do
      {:ok, path} -> {:ok, path}
      _gone -> :none
    end
  end

  def conversation(_session), do: :none

  defp history(:claude), do: History.Claude
  defp history(:codex), do: History.Codex

  defp summary(session) do
    case Handoff.carry(session, session.domain, false) do
      [_ | _] = lines -> Enum.join(lines, "\n")
      _none -> nil
    end
  end

  @doc "Links `thread` to the one it went on as, which leads its project from there."
  @spec gone(Thread.t(), String.t(), String.t()) :: {:ok, Thread.t()} | {:error, String.t()}
  def gone(%Thread{away: %{"move" => move}} = thread, move, slug) do
    if project = leads(thread), do: Projects.update(:owner, project, %{lead_thread_id: nil})

    Repo.transact(fn ->
      Swarms.went_on(thread.id, thread.away["instance"], slug)

      with {:ok, thread} <-
             put(thread, Map.merge(thread.away, %{"state" => "gone", "slug" => slug})) do
        Along.left!(thread, thread.away["instance"])
        {:ok, thread}
      end
    end)
  end

  def gone(_thread, _move, _slug), do: @cancelled

  @doc "Keeps `thread` where it is and says why it did not move."
  @spec failed(Thread.t(), String.t(), String.t()) :: {:ok, Thread.t()} | {:error, String.t()}
  def failed(%Thread{away: %{"move" => move, "state" => state}} = thread, move, words)
      when state in ~w(waiting moving),
      do: put(thread, Map.merge(thread.away, %{"state" => "failed", "words" => words}))

  def failed(_thread, _move, _words), do: @cancelled

  @doc """
  Asks the other machine about each move that is on its way, so the two copies never both
  run: one that arrived is linked, and one that did not and that no attempt carries any more
  leaves the thread here. A machine that does not answer changes nothing. One the owner took
  back is asked about for a day. Answers how many it settled.
  """
  @spec settle(DateTime.t(), (String.t(), String.t() -> {:ok, map()} | {:error, term()})) ::
          non_neg_integer()
  def settle(now \\ DateTime.utc_now(), ask \\ &arrived/2) do
    from(t in Thread, where: json_text(t.away, "state") in ["moving", "back"])
    |> Repo.all()
    |> Enum.filter(&asks?(&1.away, now))
    |> Enum.count(&settled?(&1, ask))
  end

  defp asks?(%{"state" => "moving"}, _now), do: true

  defp asks?(%{"at" => at}, now) do
    at = time(at)
    at != nil and DateTime.diff(now, at) < @arriving_s
  end

  defp asks?(_away, _now), do: false

  defp settled?(%Thread{away: %{"move" => move, "instance" => instance} = away} = thread, ask) do
    case ask.(instance, move) do
      {:ok, _there} ->
        unchanged(thread, &gone(&1, move, move))

      {:error, :not_found} ->
        stuck?(away) and
          unchanged(thread, &failed(&1, move, "The move to #{instance} stopped on its way."))

      {:error, _no_answer} ->
        false
    end
  end

  # The move's own job can come back while the other machine is asked.
  defp unchanged(%Thread{id: id, away: away}, change) do
    result =
      Repo.transact(fn ->
        case Lifecycle.lock_target(from t in Thread, where: t.id == ^id) do
          %Thread{away: ^away} = thread -> change.(thread)
          _changed -> {:error, :changed}
        end
      end)

    match?({:ok, _thread}, result)
  end

  defp arrived(instance, move), do: Remote.get_thread(instance, move, limit: 1)

  defp put(thread, away) do
    with {:ok, thread} <- thread |> Ecto.Changeset.change(away: away) |> Repo.update() do
      Threads.changed(thread.id)
      {:ok, thread}
    end
  end

  # The project the thread leads, or nil.
  defp leads(%Thread{id: id, project_id: project_id}) when is_binary(project_id) do
    case Projects.get(project_id, as: :owner) do
      %Project{lead_thread_id: ^id} = project -> project
      _other -> nil
    end
  end

  defp leads(_thread), do: nil

  @doc "What of `thread`'s conversation reaches another machine, in words."
  @spec comes(Thread.t()) :: :all | :same_login | :summary | :none
  def comes(%Thread{} = thread) do
    case {Place.comes(thread), Place.last(thread)} do
      {:none, _session} -> :none
      {:all, %Session{harness: :claude}} -> :all
      {:all, %Session{harness: :codex}} -> :same_login
      _other -> :summary
    end
  end

  @doc "How many of `thread`'s watches stay with it here."
  @spec watches(Thread.t()) :: non_neg_integer()
  def watches(%Thread{id: id}), do: length(Watches.list(target: {:thread, id}))

  ## The machine it goes on on

  @doc """
  Where the conversation of move `id` waits for its thread. Beside the state, so the last
  rename never crosses a disk.
  """
  @spec arriving(String.t()) :: Path.t()
  def arriving(id), do: Path.join(arriving_dir(), id)

  defp arriving_dir, do: Path.join(Paths.state_dir(), "arriving")

  @doc "Deletes the conversations of moves that ended before their thread was made."
  @spec sweep_arriving() :: :ok
  def sweep_arriving do
    old = System.os_time(:second) - @arriving_s

    for path <- Path.wildcard(arriving("*")),
        {:ok, %{mtime: mtime}} <- [File.stat(path, time: :posix)],
        mtime < old,
        do: File.rm(path)

    :ok
  end

  @doc """
  Makes the thread of move `move` here from what `pack/2` answered on `from`, in `project` or
  in none. `file` holds the conversation, or is nil. A move that arrived already answers the
  thread it made.
  """
  @spec arrive(String.t(), map(), Project.t() | nil, Path.t() | nil, String.t()) ::
          {:ok, Thread.t()} | {:error, String.t()}
  def arrive(move, pack, project, file, from) do
    with {:ok, id} <- Ontic.UUID.cast_text(move),
         nil <- Threads.get(id),
         {:ok, thread} <- make(id, pack, project, file, from) do
      Threads.changed(thread.id)
      {:ok, thread}
    else
      %Thread{} = thread -> {:ok, thread}
      :error -> {:error, "This move has no id."}
      {:error, {:refused, words}} -> {:error, words}
      {:error, words} when is_binary(words) -> {:error, words}
      {:error, _reason} -> {:error, "#{Ontic.Instances.name()} could not make the thread."}
    end
  end

  defp make(id, pack, project, file, from) do
    Repo.transact(fn ->
      with {:ok, thread} <- create(id, pack, project, from),
           folder = Place.own_path(project, thread),
           {:ok, carried} <- carry(thread, pack["session"], file, from, swarms(pack, from)) do
        File.mkdir_p!(folder)
        came_from_elsewhere(thread)
        Along.arrive!(thread, pack["events"])
        if pack["leads"] == true and project != nil, do: lead(thread, project)

        thread
        |> Ecto.Changeset.change(folder: folder, carry_from_id: carried)
        |> Repo.update()
      end
    end)
  end

  # Its title and its words come from a project that nothing here tells, so a link with one
  # domain counts it as of a closed one (`Ontic.Projects.Shared`): the list of what a thread was
  # in before gets an id that is no project.
  defp came_from_elsewhere(%Thread{id: id}) do
    row = %{thing_id: Dialect.stored_id(id), project_id: Dialect.stored_id(id)}
    Repo.insert_all("former_projects", [row], on_conflict: :nothing)
  end

  # The model may be one this machine does not offer. Then the thread takes the default here.
  defp create(id, pack, project, from) do
    base = %{title: pack["title"], description: pack["description"], harness: harness(pack)}

    picks =
      for key <- ~w(model effort service_tier access_program permission)a,
          value = pack[to_string(key)],
          into: %{},
          do: {key, value}

    bind = pack |> starter(from) |> Map.put(:id, id)

    # What was said in it on `from` stays personal here, whatever its login is marked.
    bind =
      if project == nil and pack["domain"] == "personal",
        do: Map.put(bind, :domain, :personal),
        else: bind

    opts = [by: :owner, account: pack["account"], bind: bind]

    with {:error, _reason} <- create_in(project, Map.merge(base, picks), opts),
         do: create_in(project, Map.merge(base, Map.take(picks, [:permission])), opts)
  end

  # The conversation it was started from stays on `from`. An older Ontic sends none of it,
  # and then the thread is the owner's.
  defp starter(pack, from) do
    by =
      case pack["started_by"] do
        "agent" -> Starter.agent(pack["starter_name"], pack["opener"], from)
        "routine" -> %{started_by: :routine}
        _owner -> %{}
      end

    Map.put(by, :owner_last_wrote_at, time(pack["owner_last_wrote_at"]))
  end

  defp create_in(nil, attrs, opts), do: Threads.create_standalone(attrs, opts)
  defp create_in(project, attrs, opts), do: Threads.create(project, attrs, opts)

  defp harness(%{"harness" => name}) when name in @harnesses, do: String.to_existing_atom(name)
  defp harness(_pack), do: nil

  defp lead(thread, project) do
    if Lead.chat(project) == nil,
      do: Projects.update(:owner, project, %{lead_thread_id: thread.id})
  end

  # The ended session the conversation came from, so the next one here resumes it or takes
  # its handoff as after a move on one machine (`Ontic.Threads.Place`).
  defp carry(_thread, nil, _file, _from, _swarms), do: {:ok, nil}

  defp carry(thread, was, file, from, swarms) do
    harness = harness(was) || thread.harness
    now = DateTime.utc_now()
    version = thread.agent_id |> Agents.get() |> Agents.current_version()

    with {:ok, {native, pointer}} <- keep(harness, thread, was, file) do
      session =
        Repo.insert!(%Session{
          id: Ecto.UUID.generate(version: 7),
          agent_id: thread.agent_id,
          agent_version_id: version.id,
          kind: :chat,
          harness: harness,
          model: was["model"],
          profile: thread.profile,
          domain: Threads.domain(thread),
          thread_id: thread.id,
          cwd: was["cwd"],
          harness_session_id: native,
          pointer: pointer |> Map.put("from", from) |> Map.merge(swarms),
          status: :ended,
          end_reason: :harness_switched,
          started_at: time(was["started_at"]) || now,
          ended_at: now
        })

      if is_binary(was["summary"]),
        do: {:ok, _} = Checkpoint.record(session, trigger: :ended, summary: was["summary"])

      {:ok, session.id}
    end
  end

  # The running swarms it leads, each with the machine of its board. An older Ontic says
  # nothing of them, which is kept apart from a thread that leads none.
  defp swarms(%{"swarms" => swarms}, from) do
    named =
      for %{"id" => id} = swarm <- List.wrap(swarms), {:ok, id} <- [Ecto.UUID.cast(id)] do
        home = if is_binary(swarm["home"]), do: swarm["home"], else: from
        %{"id" => id, "home" => home, "home_id" => swarm["home_id"]}
      end

    %{"swarms" => named}
  end

  defp swarms(_older, _from), do: %{}

  # Where the conversation's file goes, and the id the harness resumes it by. Without one
  # Ontic reads the file for the handoff.
  defp keep(_harness, _thread, _was, nil), do: {:ok, {nil, %{}}}

  defp keep(harness, thread, %{"id" => id, "file" => name} = was, file)
       when harness in @arrives and is_binary(id) and is_binary(name) do
    with true <- plain?(harness, id, name) || {:error, "The conversation has no plain name."},
         {:ok, "/" <> _ = home} <- home(harness, thread.profile) do
      pointer = %{"harness" => to_string(harness), "id" => id, "home" => home}

      with true <- resumes?(harness, thread, was, file),
           {:ok, path} <- store(harness, pointer, was["cwd"], name, file) do
        {:ok, {id, Map.put(pointer, "store", path)}}
      else
        _apart ->
          {:ok, {nil, %{"harness" => to_string(harness), "external_path" => aside(thread, file)}}}
      end
    else
      {:error, words} when is_binary(words) -> {:error, words}
      _no_home -> {:ok, {nil, %{"external_path" => aside(thread, file)}}}
    end
  end

  # Ontic reads the file for the handoff.
  defp keep(harness, thread, _was, file),
    do: {:ok, {nil, %{"harness" => to_string(harness), "external_path" => aside(thread, file)}}}

  # Antigravity has one home for all its logins.
  defp home(:antigravity, _profile), do: {:ok, Harness.Antigravity.home()}

  defp home(harness, profile),
    do: with({:ok, %{home: home}} <- Profiles.fetch(harness, profile), do: {:ok, home})

  # The names come from another machine, and make paths here.
  defp plain?(:claude, id, name),
    do: id =~ ~r/\A[A-Za-z0-9][A-Za-z0-9-]*\z/ and name == id <> ".jsonl"

  defp plain?(:codex, id, name),
    do:
      id =~ ~r/\A[A-Za-z0-9][A-Za-z0-9_-]*\z/ and
        name =~ ~r/\Arollout-[A-Za-z0-9_-]+\.jsonl\z/ and String.ends_with?(name, "-#{id}.jsonl")

  defp plain?(:antigravity, id, name),
    do: id =~ ~r/\A[A-Za-z0-9][A-Za-z0-9-]*\z/ and name == id <> ".db"

  # Codex seals its reasoning in some conversations, and only their own account reads those.
  defp resumes?(harness, thread, was, file) do
    harness == thread.harness and
      (harness in [:claude, :antigravity] or same_account?(thread, was) or not sealed?(file))
  end

  defp same_account?(thread, %{"account" => account}) when is_binary(account),
    do: account == Logins.key({thread.harness, thread.profile})

  defp same_account?(_thread, _was), do: false

  defp sealed?(file),
    do: file |> File.stream!() |> Enum.any?(&String.contains?(&1, ~s("encrypted_content":")))

  # A database does not only grow, so one that is here stays as it is.
  defp store(:antigravity, %{"home" => home, "id" => id}, _cwd, _name, file) do
    here = AgyStore.path(home, id)
    if File.exists?(here), do: :apart, else: put_file(file, here)
  end

  # A conversation that was here before comes back longer. One that went on here since is
  # another one, and stays as it is.
  defp store(harness, pointer, cwd, name, file) do
    case history(harness).locate(pointer) do
      {:ok, here} ->
        cond do
          starts_with?(here, file) -> {:ok, here}
          starts_with?(file, here) -> put_file(file, here)
          true -> :apart
        end

      _none ->
        put_file(file, Path.join([pointer["home"] | folders(harness, cwd, name)] ++ [name]))
    end
  end

  defp folders(:claude, cwd, _name), do: ["projects", History.Claude.project_dir(cwd || "/")]

  defp folders(:codex, _cwd, "rollout-" <> rest) do
    case Date.from_iso8601(String.slice(rest, 0, 10)) do
      {:ok, _date} -> ["sessions" | rest |> String.slice(0, 10) |> String.split("-")]
      _none -> ["sessions" | Date.utc_today() |> Date.to_iso8601() |> String.split("-")]
    end
  end

  defp starts_with?(whole, part) do
    size = File.stat!(part).size

    File.stat!(whole).size >= size and Tail.check_prefix(whole, size, sha(part)) == :ok
  end

  defp sha(path) do
    path
    |> File.stream!(65_536)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  defp put_file(from, to) do
    File.mkdir_p!(Path.dirname(to))
    part = to <> ".arriving"
    File.cp!(from, part)
    File.chmod!(part, 0o600)
    File.rename!(part, to)
    {:ok, to}
  end

  defp aside(thread, file) do
    ending = if Path.extname(file) == ".db", do: ".db", else: ".jsonl"
    {:ok, path} = put_file(file, Path.join([Paths.state_dir(), "arrived", thread.id <> ending]))
    path
  end

  defp time(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, %{microsecond: {us, _}} = at, _offset} -> %{at | microsecond: {us, 6}}
      _bad -> nil
    end
  end

  defp time(_none), do: nil

  @doc "The machine the conversation of `session` came from, or nil."
  @spec from(Session.t() | nil) :: String.t() | nil
  def from(%Session{pointer: %{"from" => from}}) when is_binary(from), do: from
  def from(_session), do: nil

  @doc "The machine the conversation of `thread` came from with its last move, or nil."
  @spec carried_from(Thread.t()) :: String.t() | nil
  def carried_from(%Thread{carry_from_id: id}) when is_binary(id),
    do: from(Repo.one(from s in Session, where: s.id == ^id))

  def carried_from(_thread), do: nil

  @doc """
  Whether `thread` came here in a move that named the swarm `id` with its board on `home`, by the
  id of that machine. Its name counts only while one of the two ids is not known.
  A move from an older Ontic names no swarms, and then it has to have come from `home`.
  """
  @spec brought_swarm?(Thread.t(), String.t(), String.t()) :: boolean()
  def brought_swarm?(%Thread{id: thread_id}, id, home) do
    home_id = MachineNames.id(home)

    Repo.all(from s in Session, where: s.thread_id == ^thread_id, select: s.pointer)
    |> Enum.any?(fn
      %{"swarms" => swarms} -> Enum.any?(swarms, &(&1["id"] == id and on?(&1, home, home_id)))
      pointer -> is_map(pointer) and pointer["from"] == home
    end)
  end

  defp on?(%{"home_id" => "" <> _ = there}, _home, "" <> _ = home_id), do: there == home_id
  defp on?(%{"home" => there}, home, _home_id), do: there == home

  @doc "Whether `harness` resumes a conversation from its file on another machine."
  @spec file?(Harness.harness()) :: boolean()
  def file?(harness), do: harness in @files
end
