defmodule Ontic.Worktrees.ReliabilityTest do
  use Ontic.DataCase, async: true

  @moduletag :ops

  import Ontic.ToolsHelpers, only: [put_env: 2]

  alias Ontic.{Repo, Threads, ToolsHelpers, Worktrees}
  alias Ontic.Jobs.WorktreeCreate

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

  @tag spec: "ontic.workers.failed_setup_cleans_up"
  @tag :capture_log
  test "a Git tracking lock retries up to 3 attempts with the same stack setting and leaves no orphan" do
    put_env(Worktrees, env: [{"LC_ALL", "C"}], lock_retry_ms: 1)
    root = Ontic.TestTmp.physical_dir!("wt-config-lock")
    repo = init_git_repo!(Path.join(root, "repo"))
    File.mkdir_p!(Path.join(repo, "make"))
    File.write!(Path.join(repo, "make/worktree.mk"), "WORKTREE_NEW_STACK ?= 1\n")

    File.write!(Path.join(repo, "Makefile"), """
    worktree-new:
    \t@echo "$(BRANCH) $(STACK)" >> calls
    \t@if [ ! -f attempted ] || [ "$(BRANCH)" = stuck ]; then touch attempted .git/config.lock; fi
    \t@trap 'rm -f .git/config.lock' EXIT; git -c branch.autoSetupMerge=always worktree add "../repo-$(BRANCH)" -b "$(BRANCH)" HEAD
    """)

    assert {:ok, path} = Worktrees.ensure(repo, "brief", stack: true)
    assert Worktrees.registered(repo, "brief") == path
    assert {:error, message} = Worktrees.ensure(repo, "stuck", stack: false)
    assert message =~ "error: unable to write upstream branch configuration"
    refute message =~ "hint:"
    refute Worktrees.branch_exists?(repo, "stuck")
    assert File.read!(Path.join(repo, "calls")) == "brief \nbrief \nstuck 0\nstuck 0\nstuck 0\n"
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

  @tag spec: "ontic.workers.stack_only_when_needed"
  test "legacy make/worktree.mk without WORKTREE_NEW_STACK skips make on stack: false" do
    put_env(Worktrees, env: [{"LC_ALL", "C"}])
    root = Ontic.TestTmp.physical_dir!("wt-legacy-mk")
    repo = init_git_repo!(Path.join(root, "cedar"))
    File.mkdir_p!(Path.join(repo, "make"))
    File.write!(Path.join(repo, "make/worktree.mk"), "# module=docker-compose-elixir v0.41.0\n")

    File.write!(Path.join(repo, "Makefile"), """
    worktree-new:
    \t@echo "SHOULD_NOT_RUN" >&2
    \t@exit 99
    """)

    assert %{module?: true, supports_stack_zero?: false, requires_docker?: true} =
             Worktrees.worktree_mk_caps(repo)

    assert {:ok, path, %{}} = Worktrees.ensure_detailed(repo, "review-1", stack: false)
    assert path == Path.join(root, "cedar-review-1")
    assert Worktrees.registered(repo, "review-1") == path
  end

  @tag spec: "ontic.workers.stack_only_when_needed"
  @tag :capture_log
  test "docker-compose-elixir falls back cleanly when Docker is down and auto-starts when configured" do
    put_env(Worktrees, env: [{"LC_ALL", "C"}])
    root = Ontic.TestTmp.physical_dir!("wt-docker-preflight")
    repo = init_git_repo!(Path.join(root, "cedar"))
    File.mkdir_p!(Path.join(repo, "make"))
    File.write!(Path.join(repo, "make/worktree.mk"), "# module=docker-compose-elixir v0.41.0\n")

    File.write!(Path.join(repo, "Makefile"), """
    worktree-new:
    \t@echo "docker-stack $(BRANCH)" >> calls
    \t@git worktree add -b "$(BRANCH)" "../cedar-$(BRANCH)" HEAD
    \t@printf 'Worktree: %s\\n' "$$(cd "../cedar-$(BRANCH)" && pwd -P)"
    """)

    # 1. Docker down + auto_start_docker: false -> never fails or deletes; returns degraded git worktree.
    assert {:ok, degraded_path, meta} =
             Worktrees.ensure_detailed(repo, "bw-nodocker",
               stack: true,
               docker_check: fn -> false end,
               auto_start_docker: false
             )

    assert degraded_path == Path.join(root, "cedar-bw-nodocker")
    assert Worktrees.registered(repo, "bw-nodocker") == degraded_path
    assert meta.degraded == :docker_unavailable
    assert meta.note =~ "Docker is not running"
    assert meta.setup_log =~ "Docker daemon is not running"
    refute File.exists?(Path.join(repo, "calls"))

    # 2. Docker down + auto_start_docker: true -> starts Docker, polls until ready, then runs full stack.
    started = :atomics.new(1, [])
    checks = :atomics.new(1, [])

    assert {:ok, stack_path, %{}} =
             Worktrees.ensure_detailed(repo, "bw-autostart",
               stack: true,
               auto_start_docker: true,
               docker_poll_ms: 1,
               docker_start_timeout: 500,
               docker_start: fn ->
                 :atomics.put(started, 1, 1)
                 :ok
               end,
               docker_check: fn ->
                 count = :atomics.add_get(checks, 1, 1)
                 :atomics.get(started, 1) == 1 and count >= 3
               end
             )

    assert stack_path == Path.join(root, "cedar-bw-autostart")
    assert File.read!(Path.join(repo, "calls")) =~ "docker-stack bw-autostart"
  end

  @tag spec: "ontic.worktrees.existing_branch"
  @tag :capture_log
  test "existing branch respects stack: true, falls back when Docker is down, and preserves branch on bootstrap failure" do
    put_env(Worktrees, env: [{"LC_ALL", "C"}])
    root = Ontic.TestTmp.physical_dir!("wt-existing-stack")
    repo = init_git_repo!(Path.join(root, "quarry"))
    File.mkdir_p!(Path.join(repo, "make"))
    File.write!(Path.join(repo, "make/worktree.mk"), "WORKTREE_NEW_STACK ?= 1\n")

    File.write!(Path.join(repo, "Makefile"), """
    worktree-bootstrap:
    \t@if [ -f ../fail_boot ]; then echo "Cannot connect to the Docker daemon" >&2; exit 1; fi
    \t@echo "bootstrapped" > .bootstrapped
    """)

    {_, 0} = System.cmd("git", ["add", "."], cd: repo)
    {_, 0} = System.cmd("git", ["commit", "-q", "-m", "add makefile"], cd: repo)
    {_, 0} = System.cmd("git", ["branch", "feat/existing"], cd: repo)
    {_, 0} = System.cmd("git", ["branch", "feat/broken"], cd: repo)

    assert {:ok, path, %{}} = Worktrees.ensure_detailed(repo, "feat/existing", stack: true)
    assert File.read!(Path.join(path, ".bootstrapped")) == "bootstrapped\n"

    # Failed bootstrap on existing branch removes the worktree, captures setup_log + hint, and keeps the branch.
    File.write!(Path.join(root, "fail_boot"), "1")

    assert {:error, message, meta} = Worktrees.ensure_detailed(repo, "feat/broken", stack: true)
    assert message =~ "Checking out the branch and setting up the repo's stack failed"
    assert meta.setup_log =~ "Hint: Docker daemon is not running"
    assert meta.setup_log =~ "Cannot connect to the Docker daemon"
    assert Worktrees.registered(repo, "feat/broken") == nil
    assert Worktrees.branch_exists?(repo, "feat/broken")
  end

  @tag spec: "ontic.workers.failed_setup_cleans_up"
  @tag :capture_log
  test "candidate_dir cleanup removes short-name dirs from make/worktree.mk and retries transient index.lock" do
    put_env(Worktrees, env: [{"LC_ALL", "C"}], lock_retry_ms: 1)
    root = Ontic.TestTmp.physical_dir!("wt-short-and-lock")
    repo = init_git_repo!(Path.join(root, "app"))
    File.mkdir_p!(Path.join(repo, "make"))
    File.write!(Path.join(repo, "make/worktree.mk"), "WORKTREE_NEW_STACK ?= 1\n")

    # 1. make creates short dir ../app-foo for branch feat/foo then fails before registering.
    File.write!(Path.join(repo, "Makefile"), """
    worktree-new:
    \t@if [ "$(BRANCH)" = "feat/foo" ]; then mkdir -p ../app-foo; echo "boom" >&2; exit 2; fi
    \t@if [ ! -f tried ]; then touch tried; echo "fatal: Unable to create '.git/index.lock': File exists." >&2; exit 128; fi
    \t@git worktree add -b "$(BRANCH)" "../app-$(BRANCH)" HEAD
    \t@printf 'Worktree: %s\\n' "$$(cd "../app-$(BRANCH)" && pwd -P)"
    """)

    assert {:error, _msg, meta} = Worktrees.ensure_detailed(repo, "feat/foo", stack: true)
    refute File.exists?(Path.join(root, "app-foo"))
    assert meta.setup_log =~ "boom"

    # 2. Transient index.lock retries and succeeds.
    assert {:ok, path, %{}} = Worktrees.ensure_detailed(repo, "bw-lock", stack: true)
    assert Worktrees.registered(repo, "bw-lock") == path
  end
end
