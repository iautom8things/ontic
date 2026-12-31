Code.require_file("fixtures.exs", __DIR__)

defmodule Ontic.Worktrees.ReliabilityTest do
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :ops

  import ExUnit.CaptureLog
  import Ontic.RuntimeCase, only: [eventually: 1]
  import Ontic.ToolsHelpers, only: [session!: 2]
  import Ontic.WorktreeFixtures

  alias Ontic.PrWatcher.Watch
  alias Ontic.{Repo, Threads, ToolsHelpers, Worktrees}
  alias Ontic.Workers.Worker
  alias Ontic.Jobs.{WorktreeCreate, WorktreeSweep}
  alias Ontic.Repos.Catalog

  defp init_git_repo!(dir) do
    File.mkdir_p!(dir)
    {_, 0} = System.cmd("git", ["init", "-q", "-b", "main"], cd: dir)
    {_, 0} = System.cmd("git", ["config", "user.email", "test@ontic.invalid"], cd: dir)
    {_, 0} = System.cmd("git", ["config", "user.name", "Ontic Test"], cd: dir)
    File.write!(Path.join(dir, "README.md"), "hello\n")
    {_, 0} = System.cmd("git", ["add", "."], cd: dir)
    {_, 0} = System.cmd("git", ["commit", "-q", "-m", "init"], cd: dir)
    dir
  end

  test "WorktreeCreate.reconcile_boot requeues interrupted jobs and fails orphaned pending threads" do
    s = ToolsHelpers.seed!()
    {:ok, t_requeue} = Threads.create(s.triage, %{title: "Interrupted"}, by: :owner)
    {:ok, t_orphan} = Threads.create(s.triage, %{title: "Orphaned"}, by: :owner)

    t_requeue =
      t_requeue
      |> Ecto.Changeset.change(worktree_state: :pending, worktree_branch: "wt-requeue")
      |> Repo.update!()

    t_orphan =
      t_orphan
      |> Ecto.Changeset.change(worktree_state: :pending, worktree_branch: "wt-orphan")
      |> Repo.update!()

    past = DateTime.add(DateTime.utc_now(), -120, :second)

    {:ok, job} =
      Oban.insert(
        WorktreeCreate.new(%{
          "thread_id" => t_requeue.id,
          "repo" => "/tmp/repo",
          "branch" => "wt-requeue"
        })
      )

    Repo.update_all(
      from(j in Oban.Job, where: j.id == ^job.id),
      set: [state: "executing", attempt: 1, attempted_at: past]
    )

    result = WorktreeCreate.reconcile_boot(before: DateTime.utc_now())
    assert job.id in result.requeued
    assert t_orphan.id in result.failed
    refute t_requeue.id in result.failed

    reloaded_job = Repo.get!(Oban.Job, job.id)
    assert reloaded_job.state == "available"
    assert reloaded_job.attempt == 0

    assert Repo.reload!(t_requeue).worktree_state == :pending
    reloaded_orphan = Repo.reload!(t_orphan)
    assert reloaded_orphan.worktree_state == :failed
    assert reloaded_orphan.worktree_error =~ "restarted"
  end

  @tag spec: ["ontic.workers.worktree_made_by_wt_or_git", "ontic.workers.setup_never_blocks"]
  @tag :capture_log
  test "wt makes the worktree when it is there, and a failure after git has it is no error" do
    repo = repo!()
    path = Path.join(Path.dirname(repo), "app-feat-x")

    log =
      fake_wt!(%{
        "new" => """
        case "$2" in
          feat/x) echo '[{"path":"#{path}","branch":"feat/x","created":true,"warm":true}]' ;;
          feat-x) echo '[{"path":"#{path}","branch":"feat/x"}]' ;;
        esac
        """
      })

    assert Worktrees.ensure_detailed(repo, "feat/x", new: true) == {:ok, path, %{}}
    assert git_calls(log) == ["new feat/x --json"]

    # A folder another branch holds is not a new worktree.
    assert {:error, "The folder app-feat-x is taken." <> _} =
             Worktrees.ensure(repo, "feat-x", new: true)

    # Git has this one, so the start goes on.
    half = linked!(repo, "app-half", "ref: refs/heads/main")
    head = Path.join(repo, ".git/worktrees/app-half/HEAD")
    File.rename!(half, half <> ".tmp")
    File.write!(head, "ref: refs/heads/half\n")

    log =
      fake_wt!(%{"new" => "/bin/mv #{half}.tmp #{half}; echo 'wt: stopped' >&2; exit 1"})

    assert {:ok, ^half, %{setup_log: "It failed with “stopped”."}} =
             Worktrees.ensure_detailed(repo, "half")

    assert git_calls(log) == ["new half --json"]
  end

  @tag spec: ["ontic.workers.worktree_made_by_wt_or_git", "ontic.workers.setup_never_blocks"]
  @tag :capture_log
  test "git makes the worktree when wt fails and left none, as another program called wt does" do
    root = Ontic.TestTmp.physical_dir!("other-wt")
    repo = init_git_repo!(Path.join(root, "app"))

    log =
      fake_wt!(%{
        "new" => """
        [ "$2" = half ] && git branch half
        echo "error: unrecognized subcommand 'new'" >&2; exit 2
        """
      })

    path = Path.join(root, "app-feat-x")
    assert Worktrees.ensure_detailed(repo, "feat/x", new: true) == {:ok, path, %{}}
    assert Worktrees.registered(repo, "feat/x") == path
    assert git_calls(log) == ["new feat/x --json"]

    # A wt that stopped halfway can have made the branch.
    assert Worktrees.ensure(repo, "half") == {:ok, Path.join(root, "app-half")}

    File.write!(Path.join(root, "app-full"), "")

    assert {:error, "Ontic could not make the worktree. It failed with “fatal: " <> _} =
             Worktrees.ensure(repo, "full")
  end

  @tag spec: ["ontic.workers.worktree_made_by_wt_or_git", "ontic.workers.setup_never_blocks"]
  @tag :capture_log
  test "without wt, git starts from the remote's default branch, and a failing hook keeps the worktree" do
    root = Ontic.TestTmp.physical_dir!("wt-git")
    origin = init_git_repo!(Path.join(root, "origin"))
    {_, 0} = System.cmd("git", ["clone", "-q", origin, "app"], cd: root)
    repo = Path.join(root, "app")
    {_, 0} = System.cmd("git", ["checkout", "-q", "-b", "mine"], cd: repo)

    # The remote moves on after the clone, and the primary checkout does not.
    File.write!(Path.join(origin, "new.txt"), "new\n")
    {_, 0} = System.cmd("git", ["add", "."], cd: origin)
    {_, 0} = System.cmd("git", ["commit", "-q", "-m", "new"], cd: origin)

    assert {:ok, path, %{}} = Worktrees.ensure_detailed(repo, "feat/x")
    assert path == Path.join(root, "app-feat-x")
    assert File.exists?(Path.join(path, "new.txt"))
    assert {_, 1} = System.cmd("git", ["config", "branch.feat/x.merge"], cd: repo)

    # Someone deleted the folder and git still lists it.
    File.rm_rf!(path)
    assert Worktrees.ensure(repo, "feat/x") == {:ok, path}

    hook = Path.join(repo, ".git/hooks/post-checkout")
    File.mkdir_p!(Path.dirname(hook))
    File.write!(hook, "#!/bin/sh\necho 'the hook said no' >&2\nexit 3\n")
    File.chmod!(hook, 0o755)

    assert {:ok, hooked, %{setup_log: "It failed with “the hook said no”."}} =
             Worktrees.ensure_detailed(repo, "hooked")

    assert File.exists?(Path.join(hooked, "README.md"))
  end

  @tag spec: "ontic.worktrees.put_away"
  test "the daily sweep puts away what wt calls unused, except where a session is live" do
    repo = repo!()
    used = linked!(repo, "app-used", "ref: refs/heads/used")
    unused = linked!(repo, "app-unused", "ref: refs/heads/unused")
    %{pm: pm} = project!(repo)
    session!(pm, %{cwd: used, status: :idle})

    # Without wt it runs nothing.
    log = fake_git!()
    assert :ok = perform_job(WorktreeSweep, %{})
    assert git_calls(log) == []

    log =
      fake_wt!(%{
        "sweep" => """
        [ "$2" = --days ] && { echo null; exit 0; }
        echo '[{"path":"#{used}","state":"idle"},{"path":"#{unused}","state":"idle"}]'
        """,
        "rm" => "echo '[]'"
      })

    # The list is empty until the job asks for it, as after a restart.
    job = self()

    scan =
      Task.async(fn ->
        assert eventually(fn -> {job, nil} in Registry.lookup(Ontic.PubSub, "repos:catalog") end)

        :ok =
          Catalog.put_for_test(%{
            repo_key: "me/app",
            display_name: "app",
            domain: :personal,
            path: repo
          })

        send(job, {:repos_catalog_updated, 1})
      end)

    assert :ok = perform_job(WorktreeSweep, %{})
    Task.await(scan)

    assert git_calls(log) == [
             "sweep --json",
             "rm #{unused} --json",
             "sweep --days 36500 --apply --json"
           ]
  end

  describe "the sweep of finished worktrees" do
    setup do
      Ontic.TestEnv.put(Worktrees.Status, impl: Worktrees.Status)
      repo = "finished" |> Ontic.TestTmp.dir!() |> Path.join("app") |> init_git_repo!()
      git!(repo, ~w(update-ref refs/remotes/origin/main main))

      :ok =
        Catalog.put_for_test(%{
          repo_key: "me/app",
          display_name: "app",
          domain: :personal,
          path: repo
        })

      %{repo: repo}
    end

    defp sweep_finished do
      send(self(), {:repos_catalog_updated, 1})
      perform_job(WorktreeSweep, %{only: "merged"})
    end

    @tag spec: "ontic.worktrees.put_away_finished"
    test "puts away each worktree whose pull request merged, whoever made it", %{repo: repo} do
      # Its pull request may be a worker's, a thread's or an agent's.
      merged = tree!(repo, "merged")
      watch!(merged)
      File.mkdir_p!(Path.join(merged, "_build/test"))
      File.write!(Path.join(repo, ".git/info/exclude"), "_build/\n")

      # A later commit that main has, as after a rebase.
      in_main = tree!(repo, "in-main")
      watch!(in_main, head_sha: String.duplicate("c", 40), details: %{"head_ref" => "in-main"})
      git!(in_main, ~w(reset -q --hard main))

      # Each of these misses one thing, and wt would let all of them go.
      new = Path.join(Path.dirname(repo), "app-new")
      git!(repo, ["worktree", "add", "-q", "-b", "new", new])
      just_merged = tree!(repo, "just-merged")
      watch!(just_merged, state_changed_at: ago(119))
      no_watch = tree!(repo, "no-watch")
      open = tree!(repo, "open")
      watch!(open, status: :active)
      closed = tree!(repo, "closed")
      watch!(closed, status: :closed)
      other_commit = tree!(repo, "other-commit")

      watch!(other_commit,
        head_sha: String.duplicate("c", 40),
        details: %{"head_ref" => "other-commit"}
      )

      more_work = tree!(repo, "more-work")
      watch!(more_work)
      git!(more_work, ~w(commit -q --allow-empty -m more))

      changed = tree!(repo, "changed")
      watch!(changed)
      File.write!(Path.join(changed, "README.md"), "changed\n")

      # Also where git is told not to mention them.
      untracked = tree!(repo, "untracked")
      watch!(untracked)
      git!(repo, ~w(config status.showUntrackedFiles no))
      File.write!(Path.join(untracked, "notes.txt"), "mine\n")

      unreadable = tree!(repo, "unreadable")
      watch!(unreadable)
      File.write!(Path.join(repo, ".git/worktrees/app-unreadable/index"), "broken")

      %{project: project, pm: pm} = project!(repo)
      threads = made!(project, tree!(repo, "threads"))
      watch!(threads)

      idle = tree!(repo, "idle")
      watch!(idle)
      session!(pm, %{cwd: idle, status: :idle})

      kept =
        [new, just_merged, no_watch, open, closed, other_commit, more_work] ++
          [changed, untracked, unreadable, threads, idle]

      # wt does not name one that is locked, in use or used in the last 2 hours.
      unnamed = tree!(repo, "unnamed")
      watch!(unnamed)

      log = fake_wt!(%{"sweep" => names([merged, in_main | kept]), "rm" => "echo '[]'"})
      assert :ok = sweep_finished()

      assert git_calls(log) == [
               "sweep --days 0.0834 --json",
               "rm #{merged} --json",
               "rm #{in_main} --json"
             ]

      refute File.exists?(Path.join(merged, "_build"))
    end

    @tag spec: "ontic.worktrees.put_away_finished"
    test "puts away a stopped worker's after 12 hours, unless its work is only there",
         %{repo: repo} do
      gone = tree!(repo, "gone")
      worker!(repo, gone, stopped_at: ago(12 * 60))
      git!(repo, ~w(update-ref refs/remotes/origin/gone gone))

      young = tree!(repo, "young")
      worker!(repo, young, stopped_at: ago(12 * 60 - 1))
      git!(repo, ~w(update-ref refs/remotes/origin/young young))

      going = tree!(repo, "going")
      worker!(repo, going, stopped_at: nil)
      git!(repo, ~w(update-ref refs/remotes/origin/going going))

      unpushed = tree!(repo, "unpushed")
      worker!(repo, unpushed, stopped_at: ago(48 * 60))

      changed = tree!(repo, "changed")
      worker!(repo, changed, stopped_at: ago(48 * 60))
      git!(repo, ~w(update-ref refs/remotes/origin/changed changed))
      File.write!(Path.join(changed, "notes.txt"), "mine\n")

      log =
        fake_wt!(%{
          "sweep" => names([gone, young, going, unpushed, changed]),
          "rm" => "echo '[]'"
        })

      assert :ok = sweep_finished()
      assert git_calls(log) == ["sweep --days 0.0834 --json", "rm #{gone} --json"]
    end

    @tag spec: "ontic.worktrees.put_away_finished"
    test "leaves a worktree whose session starts after wt looked", %{repo: repo} do
      path = tree!(repo, "late")
      watch!(path)
      %{pm: pm} = project!(repo)
      log = fake_wt!(%{"sweep" => names([path]), "rm" => "echo '[]'"})
      job = Task.async(fn -> receive(do: (:go -> sweep_finished())) end)

      # A start holds the lock until its session is in the record.
      Worktrees.locked(path, fn ->
        send(job.pid, :go)
        assert eventually(fn -> git_calls(log) == ["sweep --days 0.0834 --json"] end)
        session!(pm, %{cwd: path, status: :running})
      end)

      assert :ok = Task.await(job)
      assert git_calls(log) == ["sweep --days 0.0834 --json"]
    end

    @tag spec: "ontic.worktrees.put_away_finished"
    test "runs nothing without wt or a linked worktree, and removes nothing when wt fails",
         %{repo: repo} do
      log = fake_wt!(%{"sweep" => "exit 1"})
      assert :ok = sweep_finished()
      assert git_calls(log) == []

      repo |> tree!("gone") |> watch!()

      assert capture_log(fn -> assert :ok = sweep_finished() end) =~
               "sweep of finished worktrees"

      assert git_calls(log) == ["sweep --days 0.0834 --json"]

      log = fake_git!()
      assert :ok = sweep_finished()
      assert git_calls(log) == []
    end
  end

  # A worktree on its own branch with one commit that is nowhere else.
  defp tree!(repo, name) do
    path = Path.join(Path.dirname(repo), "app-" <> name)
    git!(repo, ["worktree", "add", "-q", "-b", name, path])
    git!(path, ["commit", "-q", "--allow-empty", "-m", name])
    path
  end

  # The watch of a pull request that merged 2 hours ago at the commit `path` is on.
  defp watch!(path, changes \\ []) do
    %Watch{
      repo_slug: "me/app",
      pr_number: System.unique_integer([:positive]),
      domain: :personal,
      target_kind: :thread,
      target_ref: Ecto.UUID.generate(),
      status: :merged,
      head_sha: git!(path, ~w(rev-parse HEAD)),
      state_changed_at: ago(120),
      expires_at: DateTime.utc_now()
    }
    |> struct!(changes)
    |> Repo.insert!()
  end

  defp worker!(repo, path, changes) do
    {:ok, _change} =
      Ontic.Ledger.transact({:system, :test}, "A worker", fn _change ->
        worker = %Worker{
          ticket_ref: "app-#{System.unique_integer([:positive])}",
          title: "A worker",
          board: "/boards/app",
          repo: repo,
          status: :started,
          domain: :personal,
          worktree: path
        }

        {:ok, worker |> struct!(changes) |> Repo.insert!()}
      end)
  end

  defp ago(minutes), do: DateTime.add(DateTime.utc_now(), -minutes, :minute)

  defp names(paths) do
    json = Jason.encode!(for path <- paths, do: %{path: path, state: "idle"})
    "echo '#{json}'"
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir)
    String.trim(out)
  end
end
