Code.require_file("fixtures.exs", __DIR__)

defmodule Ontic.Worktrees.InventoryTest do
  # DEV2 (ontic.worktrees): the zero-fork inventory, the domain rule, the
  # status stub, branch names, existing branches and the safe remove. Git
  # is a logging fake on a PATH of the test's own, never the real one.
  use Ontic.DataCase, async: true

  @moduletag :ops

  import Ontic.WorktreeFixtures
  import Ontic.ToolsHelpers, only: [session!: 2]

  alias Ontic.{Repo, Worktrees}
  alias Ontic.PrWatcher.Watch
  alias Ontic.Workers.Worker
  alias Ontic.Worktrees.Inventory

  defp worker!(path, ref, domain) do
    {:ok, {_change, worker}} =
      Ontic.Ledger.transact({:system, :test}, "A worker for the test", fn _change ->
        {:ok,
         Repo.insert!(%Worker{
           ticket_ref: ref,
           title: "Fix #{ref}",
           board: "/boards/app",
           repo: "/repos/app",
           status: :started,
           worktree: path,
           domain: domain
         })}
      end)

    worker
  end

  describe "inventory" do
    @tag spec: "ontic.worktrees.inventory"
    @tag spec: "ontic.worktrees.scenario.terminal_worktree_shows"
    test "lists the primary checkout, then linked worktrees from git's files, with no command" do
      log = fake_git!()
      repo = repo!()
      sha = "0123456789abcdef0123456789abcdef01234567"
      feat = linked!(repo, "app-feat-x", "ref: refs/heads/feat/x", locked: true)
      loose = linked!(repo, "app-loose", sha)
      gone = linked!(repo, "app-gone", "ref: refs/heads/gone")
      File.rm_rf!(gone)

      assert [main, detached, locked] = Inventory.list(repo)
      assert %{path: ^repo, branch: "main", primary?: true, locked?: false} = main
      assert %{path: ^loose, branch: nil, sha: "0123456", primary?: false} = detached
      assert %{path: ^feat, branch: "feat/x", locked?: true, name: "app-feat-x"} = locked

      # A worktree a terminal made shows on the next read, from any checkout.
      new = linked!(repo, "app-new", "ref: refs/heads/new")
      assert new in Enum.map(Inventory.list(feat), & &1.path)

      # One that wt put away is still git's, and is no place to work.
      trash = Path.join(Ontic.Paths.home(), ".cache/wt/trash/app-new.1")
      File.write!(Path.join(repo, ".git/worktrees/app-new/gitdir"), trash <> "/.git\n")
      assert Ontic.Worktrees.put_away?(trash)
      assert Ontic.Worktrees.put_away?(Path.join(Path.dirname(repo), ".wt-trash/app-new.1"))
      refute Ontic.Worktrees.put_away?(new)
      refute "app-new.1" in Enum.map(Inventory.list(repo), & &1.name)

      # A bare repo has no checkout of its own.
      bare = Ontic.TestTmp.dir!("bare")
      File.write!(Path.join(bare, "HEAD"), "ref: refs/heads/main\n")
      assert Inventory.list(bare) == []

      assert git_calls(log) == []
    end

    @tag spec: "ontic.worktrees.inventory"
    @tag spec: "ontic.worktrees.domain_isolation"
    test "joins each worktree with its threads, its domain's workers, their PRs and live sessions" do
      repo = repo!()
      feat = linked!(repo, "app-feat-x", "ref: refs/heads/feat/x")
      %{project: project, pm: pm} = project!(repo)

      worker = worker!(feat, "app-1", :personal)
      _other_domain = worker!(feat, "work-1", :work)
      {:ok, thread} = Ontic.Threads.create_in_worktree(project, feat, %{}, by: :owner)

      pr =
        Repo.insert!(%Watch{
          repo_slug: "me/app",
          pr_number: 7,
          domain: :personal,
          target_kind: :worker,
          target_ref: worker.ticket_ref,
          expires_at: DateTime.add(DateTime.utc_now(), 1, :day)
        })

      session!(pm, %{thread_id: thread.id, cwd: feat, status: :idle})

      assert Inventory.repo(project) == repo

      assert {:ok, %{repo: ^repo, rows: [main, row], pending: []}} =
               Inventory.for_project(project)

      assert %{threads: [], workers: [], prs: [], live?: false} = main
      assert [%{id: thread_id}] = row.threads
      assert thread_id == thread.id
      assert [%{ticket_ref: "app-1"}] = row.workers
      assert [%{id: pr_id}] = row.prs
      assert pr_id == pr.id
      assert row.live?

      # The same folder under a work project is not its repo.
      {:ok, work} =
        Ontic.Projects.create(:owner, %{
          name: "Work app",
          slug: "work-app",
          domain: :work,
          workdir: repo
        })

      assert Inventory.repo(work) == nil
      assert Inventory.for_project(work) == {:error, :no_repo}
    end

    @tag spec: "ontic.worktrees.domain_isolation"
    test "a work project has its repo without a remote among the work folders, and no other's" do
      repo = repo!()
      work_folder!(repo)
      %{project: work} = project!(repo, domain: :work)
      %{project: personal} = project!(repo)

      assert Inventory.repo(work) == repo
      assert Inventory.repo(personal) == repo

      assert {:ok, %{worktree_state: :pending, worktree_branch: "first"}} =
               Ontic.Threads.create_in_worktree(work, {:new, "first"}, %{}, by: :owner)

      config = Path.join(repo, ".git/config")
      local = File.read!(config)

      File.write!(
        config,
        local <> "[remote \"origin\"]\n\turl = git@github.com:octocat/app.git\n"
      )

      assert Inventory.repo(work) == nil

      assert {:error, "This project has no git repo" <> _} =
               Ontic.Threads.create_in_worktree(work, {:new, "second"}, %{}, by: :owner)

      File.write!(config, local)
      assert Inventory.repo(work) == repo
      Ontic.TestEnv.put(Ontic.Bw, boards: [{repo, :personal}], impl: Ontic.Bw.Forbidden)
      assert Inventory.repo(work) == nil
    end
  end

  describe "branch names and existing branches" do
    @tag spec: "ontic.worktrees.branch_names"
    @tag spec: "ontic.worktrees.existing_branch"
    test "validates branch names before any command runs and checks out existing branches without -b" do
      log = fake_git!()
      repo = repo!()

      for good <- ~w(feat/x app-q02.2350 a 9_fix release/v1.2) do
        assert Worktrees.valid_branch?(good), good
      end

      for bad <- [
            "-b",
            "--force",
            "$(shell rm -rf ~)",
            "a b",
            "feat/../x",
            "x@{1}",
            "x.lock",
            "feat/",
            "feat//x",
            "x.",
            String.duplicate("a", 101),
            nil
          ] do
        refute Worktrees.valid_branch?(bad), inspect(bad)
      end

      assert {:error, text} = Worktrees.ensure(repo, "$(shell touch /tmp/pwned)")
      assert text =~ "starts with a letter or digit"
      assert git_calls(log) == []
      assert Worktrees.folder(repo, "feat/x/y") == "app-feat-x-y"

      branch!(repo, "feat/old")

      File.write!(
        Path.join([repo, ".git", "packed-refs"]),
        "#{String.duplicate("c", 40)} refs/heads/packed\n"
      )

      root = Path.dirname(repo)

      assert Worktrees.branch_exists?(repo, "feat/old")
      assert Worktrees.branch_exists?(repo, "packed")
      refute Worktrees.branch_exists?(repo, "feat/new")

      path = Path.join(root, "app-feat-old")
      assert {:ok, ^path} = Worktrees.ensure(repo, "feat/old", new: true)

      # A branch only the remote has.
      remote = Path.join(repo, ".git/refs/remotes/origin/theirs")
      File.mkdir_p!(Path.dirname(remote))
      File.write!(remote, String.duplicate("d", 40) <> "\n")
      theirs = Path.join(root, "app-theirs")
      assert {:ok, ^theirs} = Worktrees.ensure(repo, "theirs", new: true)

      assert git_calls(log) == [
               "worktree add #{path} feat/old",
               "worktree add #{theirs} theirs"
             ]
    end
  end

  describe "remove" do
    @tag spec: "ontic.worktrees.safe_remove"
    test "refuses the primary checkout and live sessions, removes clean worktrees, and passes git's words" do
      log = fake_git!()
      repo = repo!()
      feat = linked!(repo, "app-feat-x", "ref: refs/heads/feat/x")
      %{pm: pm} = project!(repo)

      assert {:error, "This is the repo's main checkout" <> _} = Worktrees.remove(repo)

      session!(pm, %{cwd: feat, status: :idle})

      assert {:error, "A thread or worker is running in this worktree" <> _} =
               Worktrees.remove(feat)

      assert git_calls(log) == []

      clean = linked!(repo, "app-clean", "ref: refs/heads/clean")
      worker = worker!(clean, "app-2", :personal)
      assert :ok = Worktrees.remove(clean)
      assert :ok = Worktrees.remove(clean, force: true)

      assert git_calls(log) == [
               "worktree remove #{clean}",
               "worktree remove --force #{clean}"
             ]

      assert %{worktree_removed_at: %DateTime{}} = Repo.reload!(worker)

      dirty = linked!(repo, "app-dirty", "ref: refs/heads/dirty")
      fake_git!(128)
      assert {:error, "Git kept the worktree." <> _} = Worktrees.remove(dirty)
    end
  end
end
