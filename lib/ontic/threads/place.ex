defmodule Ontic.Threads.Place do
  @moduledoc """
  Where a thread runs, its project and its folder, and moving it to another
  one with its conversation (ontic.runtime.session.req.thread_place).

  `go/3` saves the new place and names the thread's newest session in
  `carry_from_id`. A turn that runs ends first. The next session starts in
  the new folder and resumes that session's whole conversation where the
  harness can (`comes/1`), else it starts with the handoff. A new worktree
  is made first, and until it is ready the thread goes on where it was.

  A git checkout is the thread's `worktree`. Any other folder, its own one
  under Ontic's state folder too, is its `folder`. No file moves and no
  folder is removed: `left_behind/1` counts what stays.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Harness, Paths, Projects, Repo, Runtime, Threads, Worktrees}
  alias Ontic.Git.Inert
  alias Ontic.Projects.{Lead, Project}
  alias Ontic.Sessions.Session
  alias Ontic.Threads.{Move, Thread}
  alias Ontic.Worktrees.Inventory

  # Each was tried: it resumes a session by id in another folder with the
  # whole conversation. Grok was not, so it takes the handoff.
  @whole ~w(claude codex antigravity)a
  @goes_on ~w(idle crashed hung host_restarted quota login_expired harness_switched)a
  @making {:error, "Its worktree is still being made. Try again when it is ready."}
  @status_timeout to_timeout(second: 5)

  # What a move changes, and what a failed one puts back.
  @back ~w(project_id agent_id carry_from_id folder worktree worktree_branch worktree_state
           worktree_error worktree_repo away)a

  @type folder :: :keep | :own | :new | {:path, Path.t()}

  @doc "The newest chat session of `thread`, live or ended, or nil."
  @spec last(Thread.t()) :: Session.t() | nil
  def last(%Thread{id: id}) do
    Repo.one(
      from s in Session,
        where: s.thread_id == ^id and s.kind == :chat,
        order_by: [desc: s.inserted_at],
        limit: 1
    )
  end

  @doc "The folder `thread` works in, or nil while its worktree is not made."
  @spec path(Thread.t()) :: Path.t() | nil
  def path(%Thread{worktree: "/" <> _ = path}), do: path
  def path(%Thread{worktree_state: state}) when state != nil, do: nil
  def path(%Thread{folder: "/" <> _ = path}), do: path

  def path(%Thread{} = thread) do
    case last(thread) do
      %Session{cwd: "/" <> _ = cwd} -> cwd
      _ -> own_path(thread.project_id && Projects.get(thread.project_id, as: :owner), thread)
    end
  end

  @doc "How `path` reads in a menu: its branch, or its last part, or the thread's own folder."
  @spec name(Path.t() | nil) :: String.t()
  def name(nil), do: "New worktree"
  def name(path), do: if(own?(path), do: "Its own folder", else: Path.basename(path))

  @doc "How `path` reads in a sentence."
  @spec words(Path.t()) :: String.t()
  def words(path),
    do: if(own?(path), do: "its own folder", else: "folder #{Path.basename(path)}")

  @doc "Whether `path` is a folder Ontic made for one thread."
  @spec own?(Path.t()) :: boolean()
  def own?(path), do: String.starts_with?(path, Path.join(Paths.state_dir(), "threads") <> "/")

  @doc """
  The folders of `project`: the checkouts of its repo, or else its working
  folder when that is no checkout, or [].
  """
  @spec folders(Project.t() | nil) :: [
          %{path: Path.t(), name: String.t(), branch: String.t() | nil}
        ]
  def folders(nil), do: []

  def folders(%Project{workdir: workdir} = project) do
    case repo(project) do
      nil ->
        if is_binary(workdir) and File.dir?(workdir),
          do: [%{path: Path.expand(workdir), name: Path.basename(workdir), branch: nil}],
          else: []

      repo ->
        Inventory.list(repo)
    end
  end

  @doc """
  The checkout `project`'s worktrees belong to, or nil. The owner picks the folder,
  so its working folder counts whatever the repo's mark is.
  """
  @spec repo(Project.t()) :: Path.t() | nil
  def repo(%Project{workdir: workdir} = project) do
    with nil <- Inventory.repo(project),
         true <- is_binary(workdir),
         true <- git?(workdir) do
      Path.expand(workdir)
    else
      "/" <> _ = repo -> repo
      _ -> nil
    end
  end

  @doc """
  How many files stay in `path` when its thread moves away: the uncommitted
  ones of a git checkout, or every file of the thread's own folder. `:unknown`
  when git does not answer.
  """
  @spec left_behind(Path.t() | nil) :: non_neg_integer() | :unknown
  def left_behind(nil), do: 0

  def left_behind(path) do
    cond do
      not File.dir?(path) -> 0
      own?(path) -> files(path)
      git?(path) -> uncommitted(path)
      true -> 0
    end
  end

  @doc """
  The branch in `path` and how many of its commits no branch on origin has, so another
  machine cannot get them. Nil when there are none, without an origin that was fetched, or
  when git does not answer. It asks no remote.
  """
  @spec unpushed(Path.t() | nil) :: {String.t() | nil, pos_integer()} | nil
  def unpushed(path) do
    with true <- is_binary(path) and git?(path),
         {:ok, [_ | _]} <- lines(path, ~w(for-each-ref --count=1 refs/remotes/origin)),
         {:ok, [count]} <- lines(path, ~w(rev-list --count HEAD --not --remotes=origin)),
         {n, ""} when n > 0 <- Integer.parse(count),
         {:ok, branch} <- lines(path, ~w(branch --show-current)) do
      {List.first(branch), n}
    else
      _none -> nil
    end
  end

  defp lines(path, args) do
    opts = [env: Inert.env()]
    label = "git " <> hd(args)

    with {:ok, out} <-
           Worktrees.run(label, "git", Inert.flags() ++ args, path, @status_timeout, opts),
         do: {:ok, String.split(out, "\n", trim: true)}
  end

  # Codex keeps an empty .git in a plain folder while it runs there.
  defp git?(path) do
    case Worktrees.common_dir(path) do
      {:ok, common} -> File.exists?(Path.join(common, "HEAD"))
      :error -> false
    end
  end

  defp uncommitted(path) do
    args = ~w(status --porcelain=v1 --untracked-files=all --ignore-submodules=all)

    opts = [max_bytes: 4_000_000, env: Inert.env()]

    with {:ok, flags} <- Inert.flags(path),
         {:ok, out} <-
           Worktrees.run("git status", "git", flags ++ args, path, @status_timeout, opts) do
      out |> String.split("\n", trim: true) |> length()
    else
      {:error, _failure} -> :unknown
    end
  end

  # Ontic and the harnesses keep their own files under dot names.
  defp files(dir) do
    case File.ls(dir) do
      {:ok, names} ->
        for name <- names, not String.starts_with?(name, "."), reduce: 0 do
          count ->
            path = Path.join(dir, name)

            case File.lstat(path) do
              {:ok, %{type: :directory}} -> count + files(path)
              {:ok, _} -> count + 1
              _ -> count
            end
        end

      _ ->
        0
    end
  end

  @doc """
  What of the conversation a move takes along: `:all`, `:summary`, or
  `:none` for a thread with none, or one whose last session was ended for good.
  """
  @spec comes(Thread.t()) :: :all | :summary | :none
  def comes(%Thread{} = thread) do
    case last(thread) do
      nil ->
        :none

      %Session{status: :ended, end_reason: reason} when reason not in @goes_on ->
        :none

      session ->
        if whole?(session) and same_login?(thread, session), do: :all, else: :summary
    end
  end

  defp same_login?(%{harness: harness} = thread, session) do
    session.harness == harness and
      Runtime.Profiles.same_login?(harness, thread.profile, session.profile)
  end

  @doc "Whether the harness of `session` resumes it whole in another folder."
  @spec whole?(Session.t()) :: boolean()
  def whole?(%Session{harness: harness, harness_session_id: id, pointer: pointer}),
    do: harness in @whole and is_binary(id) and Harness.module(harness).resumable?(pointer)

  @doc """
  Whether `session` is the one `thread` was moved away from: its next
  session starts elsewhere. False while the new worktree is being made.
  """
  @spec moved?(Thread.t() | nil, Session.t() | nil) :: boolean()
  def moved?(%Thread{carry_from_id: id} = thread, %Session{id: id} = session)
      when is_binary(id) do
    thread.worktree_state in [nil, :ready] and
      (Ontic.Threads.Away.from(session) != nil or path(thread) != session.cwd or
         thread.project_id != session.project_id or thread.agent_id != session.agent_id)
  end

  def moved?(_thread, _session), do: false

  @doc """
  Moves `thread` to `project` (or nil) and `folder`: `:keep` the one it has,
  `:own`, a `:new` worktree of the project's repo, or a path on this machine.
  Refuses in words only what cannot run: a folder that is not there, one another
  live session works in, a new worktree of a project with no repo.
  """
  @spec go(Thread.t(), Project.t() | nil, folder()) :: {:ok, Thread.t()} | {:error, String.t()}
  def go(%Thread{away: %{"state" => state} = away}, _project, _folder)
      when state in ~w(waiting moving),
      do: {:error, "This thread is moving to #{away["instance"]}."}

  def go(%Thread{away: %{"state" => "kept", "instance" => machine}}, _project, _folder),
    do: {:error, "This thread is kept from #{machine} and can only be read. Continue it first."}

  def go(%Thread{} = thread, project, folder) do
    with {:ok, place} <- place(thread, project, folder),
         :ok <- free(thread, place),
         %{id: agent_id} <- Threads.agent_in(Agents.get(thread.agent_id), project) do
      last = last(thread)

      changes = [
        project_id: project && project.id,
        agent_id: agent_id,
        carry_from_id: last && last.id,
        folder: nil,
        worktree: nil,
        worktree_branch: nil,
        worktree_state: nil,
        worktree_error: nil,
        worktree_repo: nil,
        away: nil
      ]

      with {:ok, moved} <- save(thread, changes, place) do
        lead(thread, project)
        settle(moved)
        Threads.changed(moved.id)
        if moved.project_id != thread.project_id, do: Threads.moved(moved)
        {:ok, moved}
      end
    else
      :no_agent -> {:error, "No agent can take this thread there."}
      {:error, _} = error -> error
    end
  end

  defp place(thread, project, :keep) do
    case path(thread) do
      nil -> @making
      path -> place(thread, project, {:path, path})
    end
  end

  defp place(thread, project, :own) do
    now = path(thread)
    {:ok, {:folder, if(now && own?(now), do: now, else: own_path(project, thread))}}
  end

  defp place(%Thread{worktree_state: :pending}, _project, :new), do: @making

  defp place(thread, project, :new) do
    case project && repo(project) do
      nil -> {:error, "This project has no git repo, so it has no worktrees."}
      repo -> {:ok, {:new, repo, branch(thread, repo)}}
    end
  end

  defp place(_thread, _project, {:path, path}) do
    path = Path.expand(path)

    cond do
      own?(path) -> {:ok, {:folder, path}}
      not File.dir?(path) -> {:error, "There is no folder at #{path} on this machine."}
      entry = checkout(path) -> {:ok, {:checkout, entry, main(path)}}
      true -> {:ok, {:folder, path}}
    end
  end

  defp checkout(path), do: Enum.find(Inventory.list(path), &(&1.path == path))

  # The checkout a worktree comes back from when its own folder is gone.
  defp main(path) do
    case Inventory.list(path) do
      [%{primary?: true, path: main} | _] -> main
      _ -> path
    end
  end

  # A thread that moved away and comes back for a new worktree gets a branch
  # no checkout has yet.
  defp branch(thread, repo) do
    taken = MapSet.new(Inventory.list(repo), & &1.branch)

    [Move.branch(thread)]
    |> Stream.concat(Stream.map(Stream.iterate(2, &(&1 + 1)), &"#{Move.branch(thread)}-#{&1}"))
    |> Enum.find(&(&1 not in taken))
  end

  defp free(thread, {:checkout, %{path: path}, _repo}) do
    if Worktrees.live_in?(path, {:thread, thread.id}),
      do: {:error, "Another session works in #{Path.basename(path)}. End it, then try again."},
      else: :ok
  end

  defp free(_thread, _place), do: :ok

  defp save(thread, changes, {:new, repo, branch}) do
    back = Map.take(thread, @back)

    Repo.transact(fn ->
      with {:ok, thread} <- update(thread, Keyword.put(changes, :worktree_repo, repo)),
           do: Threads.bind_worktree(thread, repo, branch, %{back: back})
    end)
    |> saved()
  end

  defp save(thread, changes, {:checkout, entry, repo}) do
    place = [
      worktree: entry.path,
      worktree_branch: entry.branch,
      worktree_state: :ready,
      worktree_repo: repo
    ]

    thread |> update(Keyword.merge(changes, place)) |> saved()
  end

  defp save(thread, changes, {:folder, path}) do
    if own?(path), do: File.mkdir_p!(path)
    thread |> update(Keyword.put(changes, :folder, path)) |> saved()
  end

  @doc """
  Puts a thread back where it was after its new worktree could not be made.
  `back` is what the move changed, as its job kept it, and `text` why, which
  the page shows.
  """
  @spec back(Thread.t(), map(), String.t()) :: {:ok, Thread.t()}
  def back(%Thread{} = thread, back, text) do
    state = back["worktree_state"] && String.to_existing_atom(back["worktree_state"])

    changes =
      for key <- @back, do: {key, back[to_string(key)]}

    changes = Keyword.merge(changes, worktree_state: state, worktree_error: text)
    {:ok, thread} = update(thread, changes)
    settle(thread)
    Threads.changed(thread.id)
    {:ok, thread}
  end

  defp update(thread, changes), do: thread |> Ecto.Changeset.change(changes) |> Repo.update()

  defp saved({:ok, _} = ok), do: ok
  defp saved({:error, text} = error) when is_binary(text), do: error
  defp saved({:error, _}), do: {:error, "The move did not save. Try again."}

  @doc "The folder Ontic makes for `thread` in `project`, or in none."
  @spec own_path(Project.t() | nil, Thread.t()) :: Path.t()
  def own_path(project, thread),
    do: Paths.thread_workdir(if(project, do: Project.folder(project), else: "chief"), thread.id)

  @doc """
  Whether `thread` leads its project and would lead `project` after a move
  there: `:leads`, `:has_lead` when another conversation leads that one, or
  nil when the thread leads nothing or stays in its project.
  """
  @spec lead_there(Thread.t(), Project.t() | nil) :: :leads | :has_lead | nil
  def lead_there(%Thread{project_id: from}, project)
      when from == nil or project == nil or from == project.id,
      do: nil

  def lead_there(%Thread{id: id, project_id: from}, project) do
    case Projects.get(from, as: :owner) do
      %Project{lead_thread_id: ^id} -> if(Lead.chat(project), do: :has_lead, else: :leads)
      _ -> nil
    end
  end

  @doc "Whether `thread` leads its project."
  @spec leads?(Thread.t()) :: boolean()
  def leads?(%Thread{project_id: nil}), do: false

  def leads?(%Thread{id: id, project_id: project_id}),
    do: match?(%Project{lead_thread_id: ^id}, Projects.get(project_id, as: :owner))

  defp lead(thread, project) do
    if lead_there(thread, project) == :leads,
      do: Projects.update(:owner, project, %{lead_thread_id: thread.id})
  end

  @doc """
  Ends the live session of a thread that was moved once its turn is over, so the
  next one starts in the new place. One moved back to where the session
  runs goes on.
  """
  @spec settle(Thread.t()) :: :ok
  def settle(%Thread{} = thread) do
    with sid when is_binary(sid) <- Runtime.lookup({:thread, thread.id}),
         %Session{} = session <- Repo.get(Session, sid) do
      cond do
        moved?(thread, session) -> Runtime.switch_after_turn(sid)
        same_picks?(thread, session) -> Runtime.keep_harness(sid)
        true -> :ok
      end
    end

    :ok
  end

  # A model picked during the turn still waits for its end.
  defp same_picks?(thread, session) do
    picks = [:harness, :profile, :model, :effort, :service_tier, :access_program]
    Map.take(thread, picks) == Map.take(session, picks)
  end
end
