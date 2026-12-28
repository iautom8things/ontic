Code.require_file("../worktrees/fixtures.exs", __DIR__)

defmodule Ontic.Threads.PlaceTest do
  # Moving a started thread to another project or folder with its
  # conversation (ontic.runtime.session.req.thread_place).
  use Ontic.RuntimeCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :runtime

  import Ontic.WorktreeFixtures

  alias Ontic.{FakeHarness, Projects, Repo, Runtime, Threads}
  alias Ontic.Jobs.WorktreeCreate
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Place

  defp thread!(attrs \\ %{}) do
    attrs = Map.merge(%{harness: :claude, profile: "personal", model: "opus"}, attrs)
    {:ok, thread} = Threads.create_standalone(attrs, by: :owner)
    thread
  end

  defp talk!(thread) do
    id = start!(thread.agent_id, thread_id: thread.id)
    await_event(id, {:session_started, _})
    say!(id, "m-#{System.unique_integer([:positive])}", "hello")
    await_status(id, :idle)
    Repo.get!(Session, id)
  end

  defp folder!(name), do: Ontic.TestTmp.dir!(name)

  @tag spec: "ontic.runtime.session.req.thread_place"
  test "an idle thread goes on in another folder with the whole conversation", %{log: log} do
    thread = thread!()
    old = talk!(thread)
    path = folder!("elsewhere")
    assert Place.comes(thread) == :all

    assert {:ok, moved} = Place.go(thread, nil, {:path, path})
    assert {moved.folder, moved.worktree, moved.carry_from_id} == {path, nil, old.id}
    assert %{status: :ended, end_reason: :harness_switched} = Repo.reload!(old)
    assert Place.moved?(moved, old)
    assert File.dir?(old.cwd)

    new = talk!(moved)
    assert {new.cwd, new.parent_session_id} == {path, old.id}
    assert %{"resume" => resume, "cwd" => ^path} = List.last(FakeHarness.starts(log))
    assert resume == old.harness_session_id

    assert %{"text" => text} = List.last(FakeHarness.prompts(log))
    assert text =~ "You now work in #{path}. Files you know from #{old.cwd} are still there"

    refute Place.moved?(Threads.get(thread.id), new)
    assert [%{came: :all, project: nil}] = Threads.moves([old, new])
  end

  @tag spec: "ontic.runtime.session.req.thread_place"
  test "a move during a turn waits for its end, takes the queued message along and can be taken back" do
    thread = thread!()
    id = start!(thread.agent_id, thread_id: thread.id)
    await_event(id, {:session_started, _})
    say!(id, "m-1", "!hang")
    await_status(id, :running)
    was = Repo.get!(Session, id)
    path = folder!("later")

    assert {:ok, moved} = Place.go(thread, nil, {:path, path})
    assert %{status: :running, switching?: true} = Runtime.info(id)

    assert {:ok, back} = Place.go(moved, nil, {:path, was.cwd})
    assert %{status: :running, switching?: false} = Runtime.info(id)

    assert {:ok, _} = Place.go(back, nil, {:path, path})
    say!(id, "m-2", "go on")
    :ok = Runtime.stop_turn(id)
    await_status(id, :ended)

    assert eventually(fn ->
             match?(%Session{cwd: ^path, parent_session_id: ^id}, Place.last(thread)) and
               Place.last(thread).id != id
           end)
  end

  @tag spec: "ontic.runtime.session.req.thread_place"
  test "Grok takes a summary along, which the menu can say before", %{log: log} do
    thread = thread!()
    old = talk!(thread)
    old |> Ecto.Changeset.change(harness: :grok) |> Repo.update!()
    assert Place.comes(%{thread | harness: :grok}) == :summary
    assert Place.comes(%{thread | harness: :codex}) == :summary
    assert Place.comes(thread!()) == :none
    assert length(FakeHarness.starts(log)) == 1
  end

  @tag spec: "ontic.runtime.session.req.thread_place"
  test "a thread that leaves a personal project keeps its conversation on a work login" do
    {:ok, shared} = Projects.create(:owner, %{name: "Shared", domain: :personal})
    {:ok, thread} = Threads.attach_project(thread!(%{profile: "work"}), shared)
    old = talk!(thread)

    assert {:ok, moved} = Place.go(thread, nil, :keep)
    new = talk!(moved)

    assert {new.project_id, new.cwd, new.parent_session_id} == {nil, old.cwd, old.id}
  end

  @tag spec: "ontic.runtime.session.req.thread_place"
  test "a new worktree is made first, and the thread goes on where it was until then" do
    fake_git!()
    repo = repo!()
    %{project: project} = project!(repo)
    thread = thread!()
    old = talk!(thread)

    assert {:ok, %{worktree_state: :pending} = moved} = Place.go(thread, project, :new)
    refute Place.moved?(moved, old)
    say!(old.id, "m-still", "still here")
    await_status(old.id, :idle)

    assert_enqueued(worker: WorktreeCreate, args: %{thread_id: thread.id})
    assert %{success: 1} = Oban.drain_queue(queue: :default)
    await_status(old.id, :ended)

    ready = Threads.get(thread.id)
    assert %{worktree_state: :ready, project_id: id} = ready
    assert id == project.id
    new = talk!(ready)
    assert {new.cwd, new.parent_session_id} == {ready.worktree, old.id}
  end

  @tag spec: "ontic.runtime.session.req.thread_place"
  test "a worktree that cannot be made leaves the thread where it was" do
    fake_git!(1)
    repo = repo!()
    %{project: project} = project!(repo)
    thread = thread!()
    old = talk!(thread)

    assert {:ok, _} = Place.go(thread, project, :new)
    Oban.drain_queue(queue: :default)

    back = Threads.get(thread.id)
    assert {back.project_id, back.worktree_state, back.agent_id} == {nil, nil, thread.agent_id}
    assert is_binary(back.worktree_error)
    assert Place.path(back) == old.cwd
    assert Repo.reload!(old).status == :idle
  end

  @tag spec: "ontic.runtime.session.req.thread_place"
  test "refuses only a folder that is not there or that another session works in" do
    repo = repo!()
    %{project: project, pm: pm} = project!(repo)
    thread = thread!()
    talk!(thread)

    assert {:error, "There is no folder at /nowhere/x" <> _} =
             Place.go(thread, nil, {:path, "/nowhere/x"})

    assert {:error, "This project has no git repo" <> _} = Place.go(thread, nil, :new)

    {:ok, other} = Threads.create_in_worktree(project, repo, %{}, by: :owner)
    id = start!(pm, thread_id: other.id)

    assert {:error, "Another session works in app" <> _} =
             Place.go(thread, project, {:path, repo})

    :ok = Runtime.end_session(id)

    assert {:ok, moved} = Place.go(thread, project, {:path, repo})
    assert %{worktree: ^repo, worktree_branch: "main", worktree_repo: ^repo} = moved

    # Its own folder again, and nothing of the checkout is touched.
    assert {:ok, %{worktree: nil, folder: own}} = Place.go(moved, nil, :own)
    assert Place.own?(own) and File.dir?(own) and File.dir?(repo)
  end

  @tag spec: "ontic.runtime.session.req.thread_place"
  test "a thread that leads its project leads the next one, unless that has a lead" do
    {:ok, from} = Projects.create(:owner, %{name: "From here", domain: :personal})
    {:ok, free} = Projects.create(:owner, %{name: "Free one", domain: :personal})
    %{project: led} = project!(repo!())
    {:ok, thread} = Threads.attach_project(thread!(), from)
    {:ok, _} = Projects.update(:owner, from, %{lead_thread_id: thread.id})

    assert Place.lead_there(thread, led) == :has_lead
    assert Place.lead_there(thread, free) == :leads
    assert {:ok, _} = Place.go(thread, free, :keep)
    assert Projects.get(free.id, as: :owner).lead_thread_id == thread.id
  end

  @tag spec: "ontic.runtime.session.req.thread_place"
  test "a project's folder counts whatever its repo's mark, a plain one too" do
    repo = repo!()
    %{project: project} = project!(repo, domain: :work)
    assert [%{path: ^repo, branch: "main"}] = Place.folders(project)

    path = folder!("no-git")
    {:ok, plain} = Projects.create(:owner, %{name: "Notes", domain: :personal, workdir: path})
    assert [%{path: ^path, branch: nil}] = Place.folders(plain)
    assert Place.repo(plain) == nil and Place.folders(nil) == []
  end

  @tag spec: "ontic.runtime.session.req.thread_place"
  test "counts the files that stay behind" do
    repo = folder!("real")
    git = &({_, 0} = System.cmd("git", &1, cd: repo, stderr_to_stdout: true))
    git.(~w(init -q))
    assert Place.left_behind(repo) == 0
    File.mkdir_p!(Path.join(repo, "new"))
    File.write!(Path.join(repo, "new/a.txt"), "a")
    File.write!(Path.join(repo, "new/b.txt"), "b")
    assert Place.left_behind(repo) == 2

    own = Ontic.Paths.thread_workdir("chief", Ecto.UUID.generate())
    File.mkdir_p!(Path.join(own, ".claude"))
    File.write!(Path.join(own, ".claude/settings.json"), "{}")
    File.write!(Path.join(own, "notes.md"), "n")
    assert Place.left_behind(own) == 1

    # Codex keeps an empty .git in a plain folder while it runs there.
    plain = folder!("plain")
    File.mkdir_p!(Path.join(plain, ".git"))
    assert Place.left_behind(plain) == 0
    assert Place.unpushed(plain) == nil and Place.unpushed(nil) == nil
  end

  @tag spec: "ontic.web.threads.req.place_button"
  test "counts the commits that no branch on origin has" do
    repo = folder!("pushed")
    who = ["-c", "user.name=Ontic", "-c", "user.email=ontic@example.invalid"]
    git = &({_, 0} = System.cmd("git", who ++ &1, cd: repo, stderr_to_stdout: true))
    commit = fn -> git.(~w(commit -q --allow-empty -m x)) end
    git.(~w(init -q -b main))
    commit.()
    # With no origin nothing can be pushed, so nothing is said of it.
    assert Place.unpushed(repo) == nil

    git.(~w(update-ref refs/remotes/origin/main HEAD))
    assert Place.unpushed(repo) == nil
    git.(~w(switch -q -c feat/upload))
    commit.()
    commit.()
    assert Place.unpushed(repo) == {"feat/upload", 2}
    git.(~w(switch -q --detach))
    assert Place.unpushed(repo) == {nil, 2}
    git.(~w(update-ref refs/remotes/origin/feat/upload HEAD))
    assert Place.unpushed(repo) == nil
  end
end
