Code.require_file("helpers.exs", __DIR__)

defmodule Ontic.Workers.TrackTest do
  # The track from the worker's own events through Ontic.Workers.Server
  # (ontic.workers.track_from_own_events, no_github_poller,
  # merged_reads_merged, own_cleanup_reported, records_hold_no_text).
  # async: false -- drives the global Workers.Server singleton
  use Ontic.RuntimeCase, async: false

  @moduletag :workers

  import Ontic.WorkersHelpers

  alias Ontic.{Pending, PrWatcher, Repo, Runtime, Workers}
  alias Ontic.Holds.Hold
  alias Ontic.Sessions.Session
  alias Ontic.Workers.{Server, Track}

  setup %{seeded: s} do
    t = boards!(%{"triage" => [project: "triage", tickets: ~w(bw-9k1 bw-7q2 bw-3m8)]})
    %{bearer: bearer} = caller!(s.pm)
    workers_supervisor!()
    {:ok, t: t, bearer: bearer}
  end

  defp launched!(bearer, ref) do
    answer = start_worker!(bearer, ref)
    id = follow_idle!(answer["session_id"])
    {answer, id}
  end

  # One turn of the fake harness, driven by its directives.
  defp turn!(id, text) do
    :ok = Runtime.send_system(id, text, "test")
    await_event(id, {:turn_started, _})
    await_status(id, :idle)
    _ = :sys.get_state(Ontic.Workers.Server)
    :ok
  end

  # A fixture of raw harness events the fake replays in one turn.
  defp replay!(t, name, events) do
    path = Path.join(t.root, name <> ".jsonl")
    File.write!(path, Enum.map_join(events, "\n", &Jason.encode!/1))
    "!replay " <> path
  end

  defp bash(id, command),
    do: %{event: "tool_started", call_id: id, name: "Bash", summary: command}

  defp done(id, status, summary \\ ""),
    do: %{event: "tool_updated", call_id: id, status: status, summary: summary}

  defp stage(ref), do: worker!(ref).stage

  @tag spec: "ontic.workers.track_from_own_events"
  @tag spec: "ontic.workers.records_hold_no_text"
  @tag spec: "ontic.workers.scenario.track_walk"
  @tag spec: "ontic.workers.scenario.no_text_in_records"
  test "the track walks Started to Merged on the worker's own events and keeps no text", %{
    bearer: bearer
  } do
    {answer, id} = launched!(bearer, "bw-9k1")
    assert answer["stage"] == "started"
    assert eventually(fn -> stage("bw-9k1") == :working end)

    turn!(id, "!tool Bash mix precommit")
    assert stage("bw-9k1") == :checks
    assert Server.last_actions()["bw-9k1"] == {"running", "mix precommit"}

    turn!(
      id,
      "!tool_done ok\n!tool Bash gh pr create --fill\n!tool_done https://github.com/o/r/pull/2141"
    )

    assert stage("bw-9k1") == :pr_open

    turn!(id, "!tool Bash mix precommit")
    assert stage("bw-9k1") == :pr_open

    turn!(id, "!tool_done ok\n!tool Bash gh pr merge 2141 --squash\n!tool_done merged")
    worker = worker!("bw-9k1")
    assert {worker.stage, worker.pr_number} == {:merged, 2141}
    assert worker.merged_at

    {:ok, _} =
      call!(bearer, "workers.message", %{
        "ticket_ref" => "bw-9k1",
        "text" => "Rebase on main first."
      })

    await_status(id, :idle)

    values =
      worker!("bw-9k1") |> Map.from_struct() |> Map.drop([:__meta__]) |> inspect(limit: :infinity)

    for text <- ["mix precommit", "gh pr create", "Rebase on main first."],
        do: refute(values =~ text)
  end

  @tag spec: "ontic.workers.track_from_own_events"
  @tag spec: "ontic.workers.scenario.failed_and_auto_merge"
  @tag spec: "ontic.workers.scenario.other_session_events"
  test "a failed call, auto merge, and another session's merge leave the worker at PR open", %{
    t: t,
    seeded: s,
    bearer: bearer
  } do
    {_answer, id} = launched!(bearer, "bw-7q2")
    turn!(id, "!tool Bash mix test")
    assert stage("bw-7q2") == :checks

    turn!(
      id,
      replay!(t, "failed", [bash("r1", "gh pr create --fill"), done("r1", "failed", "no commits")])
    )

    assert stage("bw-7q2") == :checks

    turn!(
      id,
      replay!(t, "create", [
        bash("r2", "gh pr create --fill"),
        done("r2", "completed", "https://github.com/o/r/pull/2150")
      ])
    )

    assert {stage("bw-7q2"), worker!("bw-7q2").pr_number} == {:pr_open, 2150}

    turn!(
      id,
      replay!(t, "auto", [bash("r3", "gh pr merge 2150 --auto --squash"), done("r3", "completed")])
    )

    assert stage("bw-7q2") == :pr_open

    pm = start!(s.pm)

    say!(
      pm,
      "m-1",
      replay!(t, "merge", [bash("m1", "gh pr merge 2150 --squash"), done("m1", "completed")])
    )

    await_status(pm, :idle)
    _ = :sys.get_state(Ontic.Workers.Server)
    assert stage("bw-7q2") == :pr_open
  end

  @tag spec: "ontic.workers.over_by_owner"
  @tag spec: "ontic.workers.track_from_own_events"
  test "merging somebody else's PR changes nothing on the worker", %{t: t, bearer: bearer} do
    {_answer, id} = launched!(bearer, "bw-7q2")

    merge = fn name, command ->
      turn!(id, replay!(t, name, [bash(name, command), done(name, "completed")]))
      Map.take(worker!("bw-7q2"), [:stage, :pr_number, :merged_at])
    end

    before = %{stage: :working, pr_number: nil, merged_at: nil}
    assert merge.("none", "gh pr merge 12 --squash") == before

    turn!(
      id,
      replay!(t, "create", [
        bash("c1", "gh pr create --fill"),
        done("c1", "completed", "https://github.com/o/r/pull/2150")
      ])
    )

    before = %{before | stage: :pr_open, pr_number: 2150}
    assert merge.("other", "gh pr merge 12 --squash") == before
    assert merge.("flags", "gh pr merge --squash --body 'for 2150' 12") == before
    assert merge.("repo", "gh pr merge 2150 -R someone/else") == before
    # It can stand on somebody else's branch, so the PR watch tells this one.
    assert merge.("unnamed", "gh pr merge --squash") == before
    assert %{stage: :merged, pr_number: 2150} = merge.("own", "gh pr merge --squash 2150")
  end

  @tag spec: "ontic.workers.over_by_owner"
  @tag spec: "ontic.workers.track_from_own_events"
  test "the next PR after a merge starts at PR open, and a new start on the ticket starts clean",
       %{
         t: t,
         bearer: bearer
       } do
    {_answer, id} = launched!(bearer, "bw-7q2")

    create = fn name, n ->
      url = "https://github.com/o/r/pull/#{n}"
      turn!(id, replay!(t, name, [bash(name, "gh pr create"), done(name, "completed", url)]))
      Map.take(worker!("bw-7q2"), [:stage, :pr_number, :merged_at])
    end

    merge = fn name, n ->
      turn!(id, replay!(t, name, [bash(name, "gh pr merge #{n}"), done(name, "completed")]))
      worker!("bw-7q2")
    end

    create.("first", 2150)
    assert %{stage: :merged, merged_at: %DateTime{}} = merge.("m1", 2150)
    assert create.("second", 2151) == %{stage: :pr_open, pr_number: 2151, merged_at: nil}
    assert %{stage: :merged, merged_at: %DateTime{}} = merge.("m2", 2151)

    :ok = Runtime.close(id)
    await_status(id, :ended)
    follow_idle!(start_worker!(bearer, "bw-7q2")["session_id"])
    assert %{pr_number: nil, merged_at: nil, stage: stage} = worker!("bw-7q2")
    assert stage in [:started, :working]
  end

  @tag spec: "ontic.workers.track_from_own_events"
  test "a merge names the PR its command names" do
    worker = %{ticket_ref: "bw-3m8", worktree: "/w/triage-bw-3m8"}

    for {args, moves} <- [
          {"", []},
          {"--squash --delete-branch 2>&1", []},
          {"-t 'Ship 12 things' --squash # 7", []},
          {"#12 -s", [{:merged_pr, nil, 12}]},
          {"--squash -R O/r 12", [{:merged_pr, "o/r", 12}]},
          {"https://github.com/O/r/pull/12 -s", [{:merged_pr, "o/r", 12}]},
          {"someones-branch -s", []},
          {"$PR --squash", []},
          {"12 --auto", []}
        ] do
      started =
        {:tool_started, %{call_id: "m", name: "Bash", summary: "gh pr merge " <> args}}

      {calls, []} = Track.step(%{}, started, worker)
      done = {:tool_updated, %{call_id: "m", status: :completed}}
      assert {args, Track.step(calls, done, worker)} == {args, {%{}, moves}}
    end
  end

  @tag spec: "ontic.workers.track_from_own_events"
  test "a command that goes on over several lines opens the worker's PR" do
    worker = %{ticket_ref: "bw-3m8", worktree: "/w/triage-bw-3m8"}
    command = "git push && \\\ngh pr create \\\n  --fill"
    started = {:tool_started, %{call_id: "c", name: "Bash", summary: command}}
    {calls, []} = Track.step(%{}, started, worker)

    url = "https://github.com/o/r/pull/12"
    done = {:tool_updated, %{call_id: "c", status: :completed, summary: url}}

    assert {%{}, [{:stage, :pr_open}, {:pr, 12}, {:pr_repo, "o/r"}]} =
             Track.step(calls, done, worker)
  end

  @tag spec: "ontic.workers.track_from_own_events"
  test "a gh pr create late in a long command opens the worker's PR", %{t: t, bearer: bearer} do
    {_answer, id} = launched!(bearer, "bw-7q2")
    url = "https://github.com/o/r/pull/"
    long = "git commit -m '#{String.duplicate("why ", 80)}' && gh pr create --fill"
    heredoc = "cat > b.md <<'E'\n#{String.duplicate("why ", 80)}\nE\ngh pr create -F b.md"

    # The address in the summary, or in the raw output alone.
    for {command, n, summary} <- [{long, 21, url <> "21"}, {heredoc, 22, "ok"}] do
      started =
        "c#{n}"
        |> bash(String.slice(command, 0, 199) <> "…")
        |> Map.put(:input, %{command: command})

      ended = Map.put(done("c#{n}", "completed", summary), :output, url <> "#{n}")
      turn!(id, replay!(t, "late-#{n}", [started, ended]))
      assert {stage("bw-7q2"), worker!("bw-7q2").pr_number} == {:pr_open, n}
    end
  end

  @tag spec: "ontic.workers.no_github_poller"
  @tag spec: "ontic.workers.scenario.time_passes_no_poll"
  test "with no PR watch, time passes and nothing asks GitHub", %{t: t, bearer: bearer} do
    # No account reads the repo's domain, so the PR gets no watch.
    put_env(:github_accounts, %{})
    {_answer, id} = launched!(bearer, "bw-9k1")

    turn!(
      id,
      replay!(t, "create", [
        bash("c1", "gh pr create --fill"),
        done("c1", "completed", "https://github.com/o/r/pull/2141")
      ])
    )

    later = DateTime.add(DateTime.utc_now(), 2, :hour)
    send(Ontic.Workers.Server, :tick)
    :ok = Workers.promote()
    assert [%{stage: :pr_open}] = Workers.status("bw-9k1", later)
    assert PrWatcher.for_workers(["bw-9k1"]) == %{}
    assert PrWatcher.resume(later) == []

    assert calls(t.log, "gh") == []
    assert stage("bw-9k1") == :pr_open
    {:ok, modules} = :application.get_key(:ontic, :modules)
    jobs = for m <- modules, String.starts_with?(inspect(m), "Ontic.Jobs."), do: inspect(m)

    # WorkerNotify delivers event-driven completion notices; no job polls workers or GitHub.
    jobs = Enum.reject(jobs, &(&1 == "Ontic.Jobs.WorkerNotify"))

    refute Enum.any?(jobs, &(&1 =~ ~r/Worker|GitHub|PullRequest/)),
           "a job polls for workers: #{inspect(jobs)}"

    # Only the token source runs gh, and the sign-in that the owner starts on a page. Scribe
    # reads PR evidence on demand, and the open Updates page what a new build changed.
    for path <- Path.wildcard("lib/**/*.ex") do
      source = File.read!(path)

      unless path in ["lib/ontic/pr_watcher/token/gh.ex", "lib/ontic/sign_ins.ex"] do
        refute source =~ ~r/(?:System\.cmd|run(?:_leaf|_group)?|find_executable)\(\s*"gh"/, path
      end

      allowed =
        case path do
          "lib/ontic/bw/bridge/github_issues.ex" ->
            [["api.github.com/repos/:owner/:repo/issues"]]

          "lib/ontic/pr_watcher/github.ex" ->
            [["api.github.com/graphql"]]

          "lib/ontic/scribe/reader.ex" ->
            [[~S(api.github.com/repos/#{repo}/pulls/#{suffix})]]

          "lib/ontic/updates/nightlies.ex" ->
            [[~S(api.github.com/repos/#{@repo}/#{path})]]

          _ ->
            []
        end

      assert Regex.scan(~r/api\.github\.com[^"]*/, source) == allowed, path
    end
  end

  @tag spec: "ontic.workers.merged_reads_merged"
  @tag spec: "ontic.workers.own_cleanup_reported"
  @tag spec: "ontic.workers.scenario.merged_words"
  @tag spec: "ontic.workers.scenario.own_cleanup_after_merge"
  test "a merged worker reads merged, and its own cleanup is recorded with no hold", %{
    t: t,
    bearer: bearer
  } do
    {_answer, id} = launched!(bearer, "bw-3m8")
    worktree = Path.join(t.root, "triage-bw-3m8")

    turn!(
      id,
      replay!(t, "merge", [
        bash("c1", "gh pr create --fill"),
        done("c1", "completed", "https://github.com/o/r/pull/2141"),
        bash("m1", "gh pr merge 2141 --squash"),
        done("m1", "completed")
      ])
    )

    holds = count(Hold)
    items = count(Pending.Item)

    turn!(
      id,
      replay!(t, "cleanup", [
        bash("w1", "git worktree remove " <> worktree),
        done("w1", "completed"),
        bash("b1", "git branch -D bw-3m8"),
        done("b1", "completed")
      ])
    )

    :ok = Runtime.close(id)
    await_status(id, :ended)
    assert Repo.get!(Session, id).end_reason == :finished

    assert [answer] = Workers.status("bw-3m8", DateTime.utc_now())
    assert %{stage: :merged, pr: 2141, state: "ended"} = answer
    assert %{worktree_removed_at: %DateTime{}, branch_deleted_at: %DateTime{}} = answer.cleanup
    refute Jason.encode!(answer) =~ ~r/Done|Finished/
    assert {count(Hold), count(Pending.Item)} == {holds, items}
  end

  @tag spec: "ontic.workers.own_cleanup_reported"
  test "a worker that puts its own worktree away is recorded, and one that puts away another is not" do
    worker = %{ticket_ref: "bw-3m8", worktree: "/w/triage-bw-3m8"}

    for {path, moves} <- [{worker.worktree, [:worktree_removed]}, {"/w/triage-bw-9k1", []}] do
      started = {:tool_started, %{call_id: "w1", name: "Bash", summary: "wt rm " <> path}}
      {calls, []} = Ontic.Workers.Track.step(%{}, started, worker)
      done = {:tool_updated, %{call_id: "w1", status: :completed}}
      assert {_, ^moves} = Ontic.Workers.Track.step(calls, done, worker)
    end
  end

  @tag spec: "ontic.workers.own_cleanup_reported"
  @tag spec: "ontic.workers.scenario.ontic_never_removes"
  test "Ontic removes no worktree and deletes no branch on a stop or a session's end", %{
    t: t,
    bearer: bearer
  } do
    put_env(Ontic.Runtime.Session, idle_ms: 600)
    a = follow!(start_worker!(bearer, "bw-7q2")["session_id"])
    b = follow!(start_worker!(bearer, "bw-9k1")["session_id"])

    assert {:ok, _} = call!(bearer, "workers.stop", %{"ticket_ref" => "bw-7q2"})
    await_status(a, :ended)
    await_status(b, :ended, 10_000)
    assert Repo.get!(Session, b).end_reason == :idle

    assert Enum.map(calls(t.log, "git"), &String.slice(&1.args, 0, 12)) == [
             "worktree add",
             "worktree add"
           ]

    assert File.dir?(Path.join(t.root, "triage-bw-7q2"))
    assert File.dir?(Path.join(t.root, "triage-bw-9k1"))
  end
end
