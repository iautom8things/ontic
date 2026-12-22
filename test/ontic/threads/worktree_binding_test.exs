Code.require_file("../worktrees/fixtures.exs", __DIR__)

defmodule Ontic.Threads.WorktreeBindingTest do
  # DEV2 (ontic.worktrees): a thread bound to a worktree at creation, the
  # job that makes a new one, and its sessions, which run in the worktree
  # as their cwd, refuse a folder that is gone and never share it.
  use Ontic.RuntimeCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :runtime

  import Ontic.WorktreeFixtures

  alias Ontic.{Repo, Runtime, Threads}
  alias Ontic.Jobs.WorktreeCreate
  alias Ontic.Sessions.Session

  defp rows(thread), do: Repo.all(from s in Session, where: s.thread_id == ^thread.id)

  describe "binding" do
    @tag spec: "ontic.worktrees.thread_binding"
    @tag spec: "ontic.worktrees.ontic_made"
    test "binds at creation to an Ontic-made worktree of the project's repo, refusing main and external worktrees" do
      repo = repo!()
      feat = linked!(repo, "app-feat-x", "ref: refs/heads/feat/x")
      terminal = linked!(repo, "app-term", "ref: refs/heads/term")
      branch!(repo, "taken")
      %{project: project} = project!(repo)

      assert {:error, "That worktree is not in this project's repo" <> _} =
               Threads.create_in_worktree(project, Path.dirname(repo), %{}, by: :owner)

      for path <- [repo, terminal] do
        assert {:error, "Ontic opens threads only in worktrees it made" <> _} =
                 Threads.create_in_worktree(project, path, %{}, by: :owner)
      end

      assert {:error, "A branch name starts with" <> _} =
               Threads.create_in_worktree(project, {:new, "-x", false}, %{}, by: :owner)

      assert {:error, "A branch named taken already exists" <> _} =
               Threads.create_in_worktree(project, {:new, "taken", false}, %{}, by: :owner)

      refute_enqueued(worker: WorktreeCreate)

      made!(project, feat)
      assert {:ok, thread} = Threads.create_in_worktree(project, feat, %{}, by: :owner)

      assert %{worktree: ^feat, worktree_branch: "feat/x", worktree_state: :ready} = thread
      assert thread.title == "feat/x"
      assert Threads.attach_project(thread, nil) == {:error, :worktree_bound}
    end
  end

  describe "async create" do
    @tag spec: "ontic.worktrees.async_create"
    test "a new worktree is made by the job, which marks the thread ready and broadcasts" do
      fake_git!()
      repo = repo!()
      %{project: project, pm: pm} = project!(repo)
      Phoenix.PubSub.subscribe(Ontic.PubSub, Threads.worktree_topic(project.id))

      assert {:ok, %{worktree: nil, worktree_state: :pending} = thread} =
               Threads.create_in_worktree(project, {:new, "feat/new", false}, %{}, by: :owner)

      args = %{thread_id: thread.id, repo: repo, branch: "feat/new", stack: false}
      assert_enqueued(worker: WorktreeCreate, args: args)

      assert {:error, "A worktree for feat/new is already being set up."} =
               Threads.create_in_worktree(project, {:new, "feat/new", false}, %{}, by: :owner)

      # It never starts while the worktree is being made.
      assert Runtime.start_session(pm, thread_id: thread.id) == {:error, :worktree_pending}

      assert :ok = perform_job(WorktreeCreate, args)
      path = Path.join(Path.dirname(repo), "app-feat-new")
      thread_id = thread.id
      assert_receive {:thread_worktree, ^thread_id, :ready}
      assert %{worktree: ^path, worktree_state: :ready} = Threads.get(thread.id)
    end
  end

  describe "launch" do
    @tag spec: "ontic.worktrees.bound_launch"
    @tag spec: "ontic.worktrees.scenario.bound_thread_gone"
    test "a worktree that is gone refuses the start and is never made again" do
      repo = repo!()
      feat = linked!(repo, "app-feat-x", "ref: refs/heads/feat/x")
      %{project: project, pm: pm} = project!(repo)
      made!(project, feat)
      {:ok, thread} = Threads.create_in_worktree(project, feat, %{}, by: :owner)
      File.rm_rf!(feat)

      assert Runtime.start_session(pm, thread_id: thread.id) == {:error, :worktree_gone}
      assert rows(thread) == []
      refute File.exists?(feat)

      # A folder that came back as something else is not the worktree either.
      File.mkdir_p!(feat)
      assert Runtime.start_session(pm, thread_id: thread.id) == {:error, :worktree_gone}
    end

    @tag spec: "ontic.worktrees.one_live_session"
    test "a second thread in a worktree waits until the first one's session ends" do
      repo = repo!()
      feat = linked!(repo, "app-feat-x", "ref: refs/heads/feat/x")
      %{project: project, pm: pm} = project!(repo)
      made!(project, feat)
      {:ok, first} = Threads.create_in_worktree(project, feat, %{}, by: :owner)
      {:ok, second} = Threads.create_in_worktree(project, feat, %{}, by: :owner)

      id = start!(pm, thread_id: first.id)

      assert Runtime.start_session(pm, thread_id: second.id) == {:error, :worktree_busy}
      assert rows(second) == []
      assert {:ok, ^id} = Runtime.start_session(pm, thread_id: first.id)
    end
  end
end
