Code.require_file("helpers.exs", __DIR__)
Code.require_file("../worktrees/fixtures.exs", __DIR__)

defmodule Ontic.Workers.SetupTest do
  # What a worker hears of its worktree when the setup went wrong
  # (ontic.workers.setup_never_blocks) and when it comes back, with a fake wt.
  # async: false -- drives the global Workers.Server and Bw.Store singletons
  use Ontic.RuntimeCase, async: false

  @moduletag :workers

  import Ontic.WorkersHelpers
  import Ontic.WorktreeFixtures, only: [fake_git!: 0, fake_git!: 1, fake_wt!: 1, git_calls: 1]

  alias Ontic.{FakeHarness, Repo, Runtime, Workers}
  alias Ontic.Sessions.Session

  @tag spec: "ontic.workers.setup_never_blocks"
  @tag spec: "ontic.workers.scenario.problem_reaches_worker"
  @tag spec: "ontic.workers.reliability_and_read"
  test "a worktree whose setup named a problem starts the worker, and the worker and its starter hear it",
       %{seeded: s, log: harness_log} do
    ticket = {"bw-c1", "Retry the poller", "lib/birch/poller.ex retries a 502 twice."}
    t = boards!(%{"triage" => [project: "triage", tickets: [ticket]]})
    path = Path.join(t.root, "triage-bw-c1")
    File.mkdir_p!(path)

    log =
      fake_wt!(%{
        "new" =>
          ~s(echo '[{"path":"#{path}","branch":"bw-c1","created":true,"problem":"mix deps.get failed: no route to host"}]')
      })

    %{bearer: bearer} = caller!(s.pm)
    answer = start_worker!(bearer, "bw-c1")

    assert git_calls(log) == ["new bw-c1 --json"]
    assert answer["worktree"] == path
    said = "Setting it up reported a problem: mix deps.get failed: no route to host."
    assert answer["message"] =~ said
    assert Workers.live_session("bw-c1").cwd == path

    assert [%{setup_log: "mix deps.get failed: no route to host"}] =
             Workers.status("bw-c1", DateTime.utc_now())

    assert eventually(fn ->
             Enum.any?(FakeHarness.prompts(harness_log), fn p ->
               p["session"] == answer["session_id"] and p["text"] =~ said and
                 p["text"] =~ "retries a 502 twice"
             end)
           end)
  end

  @tag spec: ["ontic.workers.over_by_owner", "ontic.worktrees.bound_launch"]
  @tag :capture_log
  test "a worker whose worktree is gone for good goes on in an empty folder at its path", %{
    seeded: s
  } do
    boards!(%{"triage" => [project: "triage", tickets: ["bw-c4"]]})
    %{bearer: bearer} = caller!(s.pm)
    %{"session_id" => id, "worktree" => path} = start_worker!(bearer, "bw-c4")
    follow_idle!(id)
    :ok = Runtime.close(id)
    await_status(id, :ended)
    File.rm_rf!(path)
    fake_git!(128)

    assert {:ok, next} = Runtime.resume_for_message(Repo.get!(Session, id))
    assert %{cwd: ^path, parent_session_id: ^id} = Repo.get!(Session, next)
    assert File.ls!(path) == []

    # The next resume tries again, and this time the worktree comes back.
    follow!(next)
    :ok = Runtime.end_session(next, :idle)
    await_status(next, :ended)
    fake_git!()
    assert {:ok, _last} = Runtime.resume_for_message(Repo.get!(Session, id))
    assert File.exists?(Path.join(path, ".git"))
  end

  @tag spec: "ontic.workers.pushed_work"
  @tag spec: "ontic.worktrees.start_branch"
  test "a worker begins at the named branch and hears how old it is, and its work is named", %{
    seeded: s,
    log: harness_log
  } do
    t = boards!(%{"triage" => [project: "triage", tickets: ["bw-c3"]]})
    path = Path.join(t.root, "triage-bw-c3")
    File.mkdir_p!(path)
    # The branch is here from before, so only wt is asked.
    refs = Path.join(t.boards["triage"], ".git/refs/heads/feat")
    File.mkdir_p!(refs)
    File.write!(Path.join(refs, "y"), String.duplicate("a", 40) <> "\n")

    log = fake_wt!(%{"new" => ~s(echo '[{"path":"#{path}","branch":"bw-c3","created":true}]')})
    sha = String.duplicate("b", 40)
    work = %{branch: "bw-c3", commit: sha, pushed: false, behind: 4, files: ["lib/a.ex"]}
    put_env(Ontic.Worktrees.Status, impl: Ontic.Worktrees.Status.Stub, works: %{path => work})

    %{bearer: bearer, session: pm} = caller!(s.pm)
    workers_supervisor!()
    answer = start_worker!(bearer, "bw-c3", %{"from" => "feat/y"})
    assert git_calls(log) == ["new bw-c3 --from feat/y --json"]
    assert worker!("bw-c3").from_branch == "feat/y"

    assert eventually(fn ->
             Enum.any?(FakeHarness.prompts(harness_log), fn p ->
               p["session"] == answer["session_id"] and
                 p["text"] =~ "asked for the branch feat/y as its base" and
                 p["text"] =~ "This branch is 4 commits behind origin."
             end)
           end)

    assert [%{branch: "bw-c3", commit: ^sha, pushed: false, uncommitted: ["lib/a.ex"]}] =
             Workers.status("bw-c3")

    said =
      "Its work is on branch bw-c3 at commit bbbbbbbbbb, not pushed, with 1 file not committed."

    assert eventually(fn ->
             Enum.any?(Ontic.Runtime.Inbox.waiting(pm.id), &(&1.text =~ said))
           end)

    assert {:tool_error, "A branch name starts with" <> _} =
             call!(bearer, "workers.start", %{"ticket_ref" => "bw-c3", "from" => "a..b"})
  end

  @tag spec: "ontic.workers.worktree_made_by_wt_or_git"
  test "a worker started again gets the worktree wt put away, and hears which branch it is on",
       %{seeded: s, log: harness_log} do
    t = boards!(%{"triage" => [project: "triage", tickets: ["bw-c2"]]})
    %{bearer: bearer} = caller!(s.pm)
    %{"worktree" => path} = start_worker!(bearer, "bw-c2")
    assert {:ok, _} = call!(bearer, "workers.stop", %{"ticket_ref" => "bw-c2"})
    File.rename!(path, path <> ".1")
    head = Path.join(t.boards["triage"], ".git/worktrees/#{Path.basename(path)}/HEAD")

    log =
      fake_wt!(%{
        "undo" => """
        /bin/mv #{path}.1 #{path}
        echo 'ref: refs/heads/fix/other' > #{head}
        echo '[{"path":"#{path}","branch":"fix/other","restored":true}]'
        """
      })

    again = start_worker!(bearer, "bw-c2")
    assert again["worktree"] == path
    assert git_calls(log) == ["undo #{path} --json"]

    assert eventually(fn ->
             Enum.any?(FakeHarness.prompts(harness_log), fn p ->
               p["session"] == again["session_id"] and
                 p["text"] =~ "Your worktree is #{path}, on branch fix/other."
             end)
           end)
  end
end
