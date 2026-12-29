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

  describe "the sweep of merged worktrees" do
    setup do
      Ontic.TestEnv.put(Worktrees.Status, impl: Worktrees.Status)
      %{repo: "merged" |> Ontic.TestTmp.dir!() |> Path.join("app") |> init_git_repo!()}
    end

    @tag spec: "ontic.worktrees.put_away_merged"
    test "puts away only a worktree that holds nothing but what merged", %{repo: repo} do
      gone = finished!(repo, "gone")

      # Each of these misses one thing, and wt would let all of them go.
      kept = [
        finished!(repo, "just-merged", merged_ago: 119),
        finished!(repo, "never-merged", merged_ago: nil),
        finished!(repo, "no-pr", pr: nil),
        finished!(repo, "no-watch", watch: nil),
        finished!(repo, "open-pr", watch: %{status: :active}),
        finished!(repo, "closed-pr", watch: %{status: :closed}),
        finished!(repo, "other-pr", watch: %{pr_number: 8}),
        finished!(repo, "thread-pr", watch: %{target_kind: :thread}),
        finished!(repo, "unknown-commit", watch: %{head_sha: nil}),
        finished!(repo, "other-commit", watch: %{head_sha: String.duplicate("c", 40)})
      ]

      more_work = finished!(repo, "more-work")
      git!(more_work, ~w(commit -q --allow-empty -m more))

      changed = finished!(repo, "changed")
      File.write!(Path.join(changed, "README.md"), "changed\n")

      # Also where git is told not to mention them.
      untracked = finished!(repo, "untracked")
      git!(repo, ~w(config status.showUntrackedFiles no))
      File.write!(Path.join(untracked, "notes.txt"), "mine\n")

      unreadable = finished!(repo, "unreadable")
      File.write!(Path.join(repo, ".git/worktrees/app-unreadable/index"), "broken")

      %{project: project, pm: pm} = project!(repo)
      threads = made!(project, finished!(repo, "threads"))

      idle = finished!(repo, "idle")
      session!(pm, %{cwd: idle, status: :idle})

      kept = kept ++ [more_work, changed, untracked, unreadable, threads, idle]
      unlisted = finished!(repo, "unlisted")
      log = fake_wt!(%{"sweep" => names([gone | kept]), "rm" => "echo '[]'"})

      assert :ok = perform_job(WorktreeSweep, %{only: "merged"})
      assert git_calls(log) == ["sweep --days 0.0834 --json", "rm #{gone} --json"]
      assert File.dir?(unlisted)
    end

    @tag spec: "ontic.worktrees.put_away_merged"
    test "leaves a worktree whose session starts after wt looked", %{repo: repo} do
      path = finished!(repo, "late")
      %{pm: pm} = project!(repo)
      log = fake_wt!(%{"sweep" => names([path]), "rm" => "echo '[]'"})

      job =
        Task.async(fn -> receive(do: (:go -> perform_job(WorktreeSweep, %{only: "merged"}))) end)

      # A start holds the lock until its session is in the record.
      Worktrees.locked(path, fn ->
        send(job.pid, :go)
        assert eventually(fn -> git_calls(log) == ["sweep --days 0.0834 --json"] end)
        session!(pm, %{cwd: path, status: :running})
      end)

      assert :ok = Task.await(job)
      assert git_calls(log) == ["sweep --days 0.0834 --json"]
    end

    @tag spec: "ontic.worktrees.put_away_merged"
    test "runs nothing without wt or with nothing merged, and removes nothing when wt fails",
         %{repo: repo} do
      log = fake_wt!(%{"sweep" => "exit 1"})
      assert :ok = perform_job(WorktreeSweep, %{only: "merged"})
      assert git_calls(log) == []

      finished!(repo, "gone")

      assert capture_log(fn -> assert :ok = perform_job(WorktreeSweep, %{only: "merged"}) end) =~
               "sweep of merged worktrees"

      assert git_calls(log) == ["sweep --days 0.0834 --json"]

      log = fake_git!()
      assert :ok = perform_job(WorktreeSweep, %{only: "merged"})
      assert git_calls(log) == []
    end
  end

  # A worktree of a worker whose pull request 7 merged 2 hours ago at the commit it is on.
  # `opts` changes one of these: `:merged_ago` in minutes, `:pr`, or fields of the `:watch`.
  defp finished!(repo, name, opts \\ []) do
    path = Path.join(Path.dirname(repo), "app-" <> name)
    git!(repo, ["worktree", "add", "-q", "-b", name, path])
    git!(path, ["commit", "-q", "--allow-empty", "-m", name])

    ref = "#{name}-#{System.unique_integer([:positive])}"
    now = DateTime.utc_now()
    ago = Keyword.get(opts, :merged_ago, 120)

    {:ok, _change} =
      Ontic.Ledger.transact({:system, :test}, "A finished worker", fn _change ->
        {:ok,
         Repo.insert!(%Worker{
           ticket_ref: ref,
           title: name,
           board: "/boards/app",
           repo: repo,
           status: :started,
           domain: :personal,
           worktree: path,
           pr_number: Keyword.get(opts, :pr, 7),
           merged_at: ago && DateTime.add(now, -ago, :minute)
         })}
      end)

    if watch = Keyword.get(opts, :watch, %{}) do
      %Watch{
        repo_slug: "me/app",
        pr_number: 7,
        domain: :personal,
        target_kind: :worker,
        target_ref: ref,
        status: :merged,
        head_sha: git!(path, ~w(rev-parse HEAD)),
        expires_at: now
      }
      |> struct!(watch)
      |> Repo.insert!()
    end

    path
  end

  defp names(paths) do
    json = Jason.encode!(for path <- paths, do: %{path: path, state: "idle"})
    "echo '#{json}'"
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir)
    String.trim(out)
  end
end
