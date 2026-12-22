Code.require_file("helpers.exs", __DIR__)

defmodule Ontic.Workers.SetupTest do
  # Which setup a worker's worktree gets, and what a failed one leaves
  # (ontic.workers.stack_only_when_needed, ontic.workers.failed_setup_cleans_up),
  # with the fake make, whose stack setup can fail the way a Docker
  # bootstrap with no image does.
  # async: false -- drives the global Workers.Server and Bw.Store singletons
  use Ontic.RuntimeCase, async: false

  @moduletag :workers

  import ExUnit.CaptureLog, only: [with_log: 1]
  import Ontic.WorkersHelpers

  alias Ontic.{FakeHarness, Repo, ToolsHelpers, Workers, Worktrees}
  alias Ontic.Sessions.Session
  alias Ontic.Workers.Worker

  @review """
  Advances: birch.reviews
  Ready-for: implement
  Contract-override: review-only, a report and one bw comment.

  Problem:
  The poller PR needs a second reader.
  """

  @no_code """
  Advances: birch.reviews

  Deliverable:
  A report in the vault. No code.

  Verification:
  - The report names each finding with its file and line.
  """

  @code """
  Advances: birch.poller

  Deliverable:
  - lib/birch/poller.ex retries a 502 twice, and the review findings stay fixed.

  Verification:
  - test/birch/poller_test.exs passes.
  """

  setup %{seeded: s} do
    t =
      boards!(%{
        "triage" => [
          project: "triage",
          make: true,
          tickets: [
            {"bw-r1", "Review the poller PR", @review},
            {"bw-n1", "Report on the poller", @no_code},
            {"bw-c1", "Retry the poller", @code}
          ]
        ]
      })

    %{bearer: bearer} = caller!(s.pm)
    {:ok, t: t, bearer: bearer, triage: t.boards["triage"]}
  end

  defp make_args(t), do: Enum.map(calls(t.log, "make"), & &1.args)

  defp rows(ref) do
    {Repo.exists?(from x in Session, where: x.ticket_ref == ^ref),
     Repo.exists?(from w in Worker, where: w.ticket_ref == ^ref)}
  end

  @tag spec: "ontic.workers.stack_only_when_needed"
  @tag spec: "ontic.workers.scenario.review_only_skips_stack"
  test "a review-only ticket gets its worktree with STACK=0, so a broken stack never stops it", %{
    t: t,
    bearer: bearer,
    triage: triage
  } do
    fake_env!([{"FAKE_MAKE_STACK_EXIT", "2"}])

    review = start_worker!(bearer, "bw-r1")
    report = start_worker!(bearer, "bw-n1")

    assert [%{cwd: ^triage}, %{cwd: ^triage}] = calls(t.log, "make")

    assert make_args(t) == [
             "worktree-new BRANCH=bw-r1 STACK=0",
             "worktree-new BRANCH=bw-n1 STACK=0"
           ]

    for {answer, ref} <- [{review, "bw-r1"}, {report, "bw-n1"}] do
      assert answer["stack"] == false

      assert answer["message"] =~
               "It runs without the repo's stack, since the ticket is review-only."

      assert Workers.live_session(ref).cwd == Path.join(t.root, "triage-" <> ref)
      assert worker!(ref).stack == false

      assert [%{setup: "worktree only, no stack"}] =
               Workers.status(ref, DateTime.utc_now())
    end
  end

  @tag spec: "ontic.workers.stack_only_when_needed"
  @tag spec: "ontic.workers.scenario.code_ticket_keeps_stack"
  test "a code ticket keeps the stack, and stack true gives a review-only ticket the stack too",
       %{
         t: t,
         bearer: bearer
       } do
    code = start_worker!(bearer, "bw-c1")
    start_worker!(bearer, "bw-r1", %{"stack" => true})

    assert make_args(t) == ["worktree-new BRANCH=bw-c1", "worktree-new BRANCH=bw-r1"]
    refute Map.has_key?(code, "stack")
    refute code["message"] =~ "stack"
    assert worker!("bw-c1").stack and worker!("bw-r1").stack

    # A body that names a review in passing, or none at all, keeps the stack.
    assert Workers.stack?(@code)
    assert Workers.stack?(nil)
    refute Workers.stack?(@review)
    refute Workers.stack?(@no_code)
  end

  @tag spec: "ontic.workers.stack_only_when_needed"
  @tag spec: "ontic.workers.scenario.stack_false_skips_stack"
  test "stack false skips the stack on a code ticket, and a queued worker keeps it", %{
    t: t,
    bearer: bearer,
    log: harness_log
  } do
    cap!(0)

    assert %{"status" => "queued", "stack" => false} =
             start_worker!(bearer, "bw-c1", %{"stack" => false})

    assert make_args(t) == []
    assert worker!("bw-c1").stack == false

    cap!(4)
    :ok = Workers.promote()

    assert make_args(t) == ["worktree-new BRANCH=bw-c1 STACK=0"]
    path = Path.join(t.root, "triage-bw-c1")
    assert Workers.live_session("bw-c1").cwd == path

    assert eventually(fn ->
             Enum.any?(
               FakeHarness.prompts(harness_log),
               &(&1["text"] =~ "run make worktree-bootstrap in #{path}")
             )
           end)
  end

  @tag spec: "ontic.workers.failed_setup_cleans_up"
  @tag spec: "ontic.workers.scenario.failed_setup_cleans_up"
  test "a failed setup removes the worktree it made, says why in words, and a second start works",
       %{t: t, bearer: bearer, triage: triage} do
    fake_env!([{"FAKE_MAKE_STACK_EXIT", "2"}])
    path = Path.join(t.root, "triage-bw-c1")

    {result, log} =
      with_log(fn -> call!(bearer, "workers.start", %{"ticket_ref" => "bw-c1"}) end)

    # The fake printed git's "Preparing worktree" on stderr first, then the
    # Docker error on stdout; the error quotes the Docker line.
    assert {:tool_error, message} = result

    assert message ==
             "Setting up the worktree with the repo's stack failed, so Ontic removed the " <>
               "worktree and its branch. The setup's last line was " <>
               "“Error response from daemon: No such image: triage-bw-c1-web:latest”."

    assert log =~ "worktree setup for bw-c1 in "
    assert log =~ "failed: make worktree-new ended with exit status 2"

    assert make_args(t) == ["worktree-new BRANCH=bw-c1", "worktree-cleanup DIR=#{path} FORCE=1"]
    assert Worktrees.registered(triage, "bw-c1") == nil
    refute File.exists?(path)

    # The reserved :starting worker transitions cleanly to :failed with setup_log, and writes no Session row.
    assert rows("bw-c1") == {false, true}
    failed = worker!("bw-c1")
    assert failed.status == :failed
    assert failed.error == message
    assert failed.setup_log =~ "No such image"
    assert failed.setup_log =~ "Hint: Required Docker image is missing or stale."

    # The stack works again.
    ToolsHelpers.put_env(Ontic.Worktrees, env: t.env)
    clear!(t.log)

    assert %{"worktree" => ^path} = start_worker!(bearer, "bw-c1")
    assert make_args(t) == ["worktree-new BRANCH=bw-c1"]
    assert Workers.live_session("bw-c1").cwd == path
  end

  @tag spec: "ontic.workers.reliability_and_read"
  @tag :capture_log
  test "degraded Docker fallback persists setup_degraded/setup_log, enriches kickoff with ticket description, and omits bootstrap hint",
       %{seeded: s, log: harness_log} do
    t =
      boards!(%{
        "cedar" => [
          project: "triage",
          make: :legacy_docker,
          tickets: [{"bw-dk1", "Fix Docker preflight", @code}]
        ]
      })

    ToolsHelpers.put_env(
      Ontic.Worktrees,
      Keyword.merge(Ontic.Env.get(Ontic.Worktrees, []),
        docker_check: fn -> false end,
        auto_start_docker: false
      )
    )

    %{bearer: bearer} = caller!(s.pm)
    answer = start_worker!(bearer, "bw-dk1")
    assert answer["setup_degraded"] == "docker_unavailable"
    assert answer["message"] =~ "Docker"
    assert make_args(t) == []

    worker = worker!("bw-dk1")
    assert :setup_degraded in Worker.__schema__(:fields)
    assert :setup_log in Worker.__schema__(:fields)
    assert Worker.lane(worker.ticket_ref) == "bw-dk1"
    assert worker.setup_degraded == "docker_unavailable"
    assert worker.setup_log =~ "Docker"

    assert eventually(fn ->
             Enum.any?(FakeHarness.prompts(harness_log), fn p ->
               p["session"] == answer["session_id"] and
                 p["text"] =~ "Fix Docker preflight" and
                 p["text"] =~ "lib/birch/poller.ex retries a 502 twice" and
                 p["text"] =~ "Docker was not running" and
                 p["text"] =~ "Do not run make worktree-bootstrap"
             end)
           end)
  end
end
