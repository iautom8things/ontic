Code.require_file("../worktrees/fixtures.exs", __DIR__)

defmodule Ontic.Threads.WorktreeBindingTest do
  # DEV2 (ontic.worktrees): a thread bound to a worktree at creation, the
  # job that makes a new one, and its sessions, which run in the worktree
  # as their cwd, refuse a folder that is gone and never share it.
  use Ontic.RuntimeCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :runtime

  import Ontic.WorktreeFixtures

  alias Ontic.{Repo, Runtime, Threads, Worktrees}
  alias Ontic.Jobs.WorktreeCreate
  alias Ontic.Sessions.Session

  defp rows(thread), do: Repo.all(from s in Session, where: s.thread_id == ^thread.id)

  describe "binding" do
    @tag spec: "ontic.worktrees.thread_binding"
    test "binds at creation to any checkout of the project's repo, and a branch that exists to its own" do
      repo = repo!()
      feat = linked!(repo, "app-feat-x", "ref: refs/heads/feat/x")
      terminal = linked!(repo, "app-term", "ref: refs/heads/term")
      branch!(repo, "taken")
      %{project: project} = project!(repo)

      assert {:error, "That worktree is not in this project's repo" <> _} =
               Threads.create_in_worktree(project, Path.dirname(repo), %{}, by: :owner)

      for {path, branch} <- [{repo, "main"}, {terminal, "term"}],
          pick <- [path, {:new, branch}] do
        assert {:ok, %{worktree: ^path, worktree_branch: ^branch, worktree_state: :ready}} =
                 Threads.create_in_worktree(project, pick, %{}, by: :owner)
      end

      assert {:error, "A branch name starts with" <> _} =
               Threads.create_in_worktree(project, {:new, "-x"}, %{}, by: :owner)

      refute_enqueued(worker: WorktreeCreate)

      assert {:ok, %{worktree_state: :pending}} =
               Threads.create_in_worktree(project, {:new, "taken"}, %{}, by: :owner)

      assert_enqueued(worker: WorktreeCreate, args: %{repo: repo, branch: "taken"})
      assert {:ok, thread} = Threads.create_in_worktree(project, feat, %{}, by: :owner)

      assert %{worktree: ^feat, worktree_branch: "feat/x", worktree_state: :ready} = thread
      assert thread.title == "feat/x"
    end

    @tag spec: "ontic.worktrees.thread_binding"
    test "a thread moved to a project with another repo keeps its worktree and gets it back when it is gone" do
      repo = repo!()
      feat = linked!(repo, "app-feat-x", "ref: refs/heads/feat/x")
      branch!(repo, "feat/x")
      %{project: project, pm: pm} = project!(repo)
      %{project: other, pm: other_pm} = project!(repo!("other"))
      made!(project, feat)
      {:ok, thread} = Threads.create_in_worktree(project, feat, %{}, by: :owner)
      old = start!(pm, thread_id: thread.id)

      assert {:ok, moved} = Threads.attach_project(thread, other)
      assert {moved.project_id, moved.agent_id} == {other.id, other_pm.id}
      assert {moved.worktree, moved.worktree_repo} == {feat, repo}
      assert eventually(fn -> Repo.get!(Session, old).status == :ended end)

      File.rm_rf!(feat)
      log = fake_git!()
      new = start!(other_pm, thread_id: thread.id)
      assert git_calls(log) == ["worktree add #{feat} feat/x"]
      assert %{cwd: ^feat, project_id: project_id} = Repo.get!(Session, new)
      assert project_id == other.id
      :ok = Runtime.end_session(new)

      assert {:ok, out} = Threads.attach_project(moved, nil)
      assert {out.project_id, out.worktree} == {nil, feat}
      assert out.agent_id == Threads.default_agent().id
      assert {:ok, _id} = Runtime.start_session(Threads.default_agent(), thread_id: thread.id)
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
               Threads.create_in_worktree(project, {:new, "feat/new"}, %{}, by: :owner)

      args = %{thread_id: thread.id, repo: repo, branch: "feat/new"}
      assert_enqueued(worker: WorktreeCreate, args: args)

      assert {:error, "A worktree for feat/new is already being set up."} =
               Threads.create_in_worktree(project, {:new, "feat/new"}, %{}, by: :owner)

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
    @tag :capture_log
    test "a worktree that is gone comes back on its branch before the session starts, or the start is refused" do
      repo = repo!()
      feat = linked!(repo, "app-feat-x", "ref: refs/heads/feat/x")
      %{project: project, pm: pm} = project!(repo)
      made!(project, feat)
      {:ok, thread} = Threads.create_in_worktree(project, feat, %{}, by: :owner)
      branch!(repo, "feat/x")
      File.rm_rf!(feat)

      fake_git!(128)
      assert Runtime.start_session(pm, thread_id: thread.id) == {:error, :worktree_gone}
      assert rows(thread) == []
      refute File.exists?(feat)

      # A folder that came back as something else is not the worktree.
      File.mkdir_p!(feat)
      assert Runtime.start_session(pm, thread_id: thread.id) == {:error, :worktree_gone}
      File.rmdir!(feat)

      log = fake_git!()
      id = start!(pm, thread_id: thread.id)
      assert git_calls(log) == ["worktree add #{feat} feat/x"]
      assert Repo.get!(Session, id).cwd == feat
      assert Ontic.Worktrees.registered(repo, "feat/x") == feat
    end

    @tag spec: ["ontic.worktrees.bound_launch", "ontic.worktrees.put_away"]
    test "a worktree wt put away comes back by its path, with what its setup said",
         %{log: harness_log} do
      repo = repo!()
      %{project: project, pm: pm} = project!(repo)
      {:ok, thread} = Threads.create_in_worktree(project, {:new, "feat/x"}, %{}, by: :owner)
      feat = linked!(repo, "app-feat-x", "ref: refs/heads/feat/x")
      {:ok, _} = Threads.worktree_made(thread, {:ok, feat, "mix deps.get failed"})

      # The agent had switched to fix/y when wt moved the folder.
      File.rename!(feat, feat <> ".1")

      log =
        fake_wt!(%{
          "undo" => """
          /bin/mv #{feat}.1 #{feat}
          echo '[{"path":"#{feat}","branch":"fix/y","restored":true}]'
          """
        })

      id = start!(pm, thread_id: thread.id)
      assert git_calls(log) == ["undo #{feat} --json"]
      assert Repo.get!(Session, id).cwd == feat
      :ok = Runtime.send_system(id, "hello", "test")

      assert eventually(fn ->
               Enum.any?(
                 Ontic.FakeHarness.prompts(harness_log),
                 &(&1["text"] =~ "Making your worktree reported a problem: mix deps.get failed")
               )
             end)
    end

    @tag spec: ["ontic.worktrees.bound_launch", "ontic.worktrees.put_away"]
    @tag :capture_log
    test "a detached worktree comes back by its path, and one that is gone for good refuses the start" do
      repo = repo!()
      loose = linked!(repo, "app-loose", String.duplicate("b", 40))
      %{project: project, pm: pm} = project!(repo)
      made!(project, loose)
      {:ok, thread} = Threads.create_in_worktree(project, loose, %{}, by: :owner)
      assert thread.worktree_branch == nil
      File.rename!(loose, loose <> ".1")

      log = fake_git!()
      assert Runtime.start_session(pm, thread_id: thread.id) == {:error, :worktree_gone}
      assert git_calls(log) == []

      log = fake_wt!(%{"undo" => "echo 'wt: nothing put away from there' >&2; exit 1"})
      assert Runtime.start_session(pm, thread_id: thread.id) == {:error, :worktree_gone}
      assert git_calls(log) == ["undo #{loose} --json"]

      fake_wt!(%{
        "undo" => """
        /bin/mv #{loose}.1 #{loose}
        echo '[{"path":"#{loose}","restored":true}]'
        """
      })

      id = start!(pm, thread_id: thread.id)
      assert Repo.get!(Session, id).cwd == loose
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

    @tag spec: "ontic.worktrees.safe_remove"
    test "End session and remove ends the running session before the worktree goes" do
      repo = repo!()
      feat = linked!(repo, "app-feat-x", "ref: refs/heads/feat/x")
      %{project: project, pm: pm} = project!(repo)
      {:ok, thread} = Threads.create_in_worktree(project, feat, %{}, by: :owner)
      id = start!(pm, thread_id: thread.id)

      log = fake_git!()
      assert {:error, "A thread or worker is running" <> _} = Worktrees.remove(feat)
      assert git_calls(log) == []

      assert :ok = Worktrees.remove(feat, end_sessions: true)
      assert Runtime.whereis(id) == nil
      assert %{status: :ended, end_reason: :ended_by_owner} = Repo.get!(Session, id)
      assert git_calls(log) == ["worktree remove #{feat}"]
    end
  end
end
