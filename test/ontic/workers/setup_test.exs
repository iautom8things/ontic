Code.require_file("helpers.exs", __DIR__)
Code.require_file("../worktrees/fixtures.exs", __DIR__)

defmodule Ontic.Workers.SetupTest do
  # What a worker hears of its worktree when the setup went wrong
  # (ontic.workers.setup_never_blocks) and when it comes back, with a fake wt.
  # async: false -- drives the global Workers.Server and Bw.Store singletons
  use Ontic.RuntimeCase, async: false

  @moduletag :workers

  import Ontic.WorkersHelpers
  import Ontic.WorktreeFixtures, only: [fake_wt!: 1, git_calls: 1]

  alias Ontic.{FakeHarness, Workers}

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
