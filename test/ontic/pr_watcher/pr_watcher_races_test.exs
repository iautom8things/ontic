Code.require_file("../workers/helpers.exs", __DIR__)

defmodule Ontic.PrWatcherRacesTest do
  # Deterministic concurrency, delivery-reservation, recovery, ownership, Oban
  # contention, and ETS RateLimit regression gate for Ontic.PrWatcher.
  # Every race is synchronized via explicit process barriers and monitors with
  # zero sleeps.
  use Ontic.RuntimeCase, async: true

  @moduletag :workers
  @moduletag :capture_log

  import Ecto.Query
  import Ontic.WorkersHelpers, only: [insert_worker!: 1, worker_session!: 2]

  alias Ontic.{PrWatcher, Repo, Runtime, Threads, Workers}
  alias Ontic.Jobs.{PrWatchPoll, ReliabilitySweep}
  alias Ontic.PrWatcher.{Poller, RateLimit, Watch}
  alias Ontic.Runtime.Inbox

  @slug "octocat/ontic"
  @account "personal-account"

  setup do
    owner = Ontic.Env.async_owner()
    RateLimit.reset_owner!(owner)
    on_exit(fn -> RateLimit.reset_owner!(owner) end)
    :ok
  end

  defp worker!(ref, status \\ :running) do
    attrs =
      if status == :ended,
        do: %{status: :ended, end_reason: :finished, ended_at: DateTime.utc_now()},
        else: %{status: status}

    session = worker_session!(ref, attrs)

    insert_worker!(%{
      ticket_ref: ref,
      repo: Ontic.PrCheckout.checkout!(@slug),
      status: :started,
      session_id: session.id,
      stage: :pr_open,
      pr_number: 2141
    })

    session
  end

  defp opened!(ref, now \\ DateTime.utc_now()) do
    :ok =
      Workers.apply_moves(ref, [{:stage, :pr_open}, {:pr, 2141}, {:pr_repo, @slug}], now)

    Repo.one!(from w in Watch, where: w.target_ref == ^ref and w.status == :active)
  end

  defp pr(checks, opts \\ []) do
    %{
      "state" => Keyword.get(opts, :state, "OPEN"),
      "title" => Keyword.get(opts, :title, "Race test PR"),
      "headRefName" => Keyword.get(opts, :head_ref, "feat/race"),
      "headRefOid" => Keyword.get(opts, :sha, "sha-race-1"),
      "isDraft" => false,
      "mergeable" => Keyword.get(opts, :mergeable, "MERGEABLE"),
      "mergeStateStatus" => Keyword.get(opts, :merge_state, "CLEAN"),
      "reviewDecision" => Keyword.get(opts, :review),
      "commits" => %{"nodes" => [%{"commit" => %{"statusCheckRollup" => %{"state" => checks}}}]}
    }
  end

  defp github!(pr_payload) do
    Req.Test.stub(Ontic.Req, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)

      aliases =
        for {name, _v} <- request["variables"],
            String.ends_with?(name, "n"),
            do: String.trim_trailing(name, "n")

      Req.Test.json(conn, %{"data" => Map.new(aliases, &{&1, %{"pullRequest" => pr_payload}})})
    end)
  end

  defp set_hooks(hooks), do: Ontic.TestEnv.put(Poller, hooks: hooks)

  defp barrier_hook(test_pid, tag) do
    fn arg ->
      send(test_pid, {tag, self(), arg})

      receive do
        {:continue, ^tag} -> :ok
      after
        5_000 -> raise "barrier #{inspect(tag)} timed out"
      end
    end
  end

  @tag spec: "ontic.workers.pr_watch"
  test "stop after snapshot retrieval and reservation prevents dispatch completely" do
    session = worker!("bw-stop-before-dispatch")
    watch = opened!("bw-stop-before-dispatch")
    now = DateTime.utc_now()
    test_pid = self()

    github!(pr("FAILURE"))
    set_hooks(%{after_reserve: barrier_hook(test_pid, :reserved)})

    task = Task.async(fn -> Poller.run(@account, now) end)

    assert_receive {:reserved, poller_pid, _reserved_watch}, 5_000
    assert Repo.reload!(watch).pending_delivery != nil

    # Stop the watch AFTER snapshot fetch & reservation, BEFORE before_dispatch!
    assert {:ok, _stopped} = PrWatcher.stop(watch.id, now)
    send(poller_pid, {:continue, :reserved})

    assert %{checked: 1, woke: 0} = Task.await(task, 5_000)
    assert Repo.reload!(watch).status == :stopped
    assert Repo.reload!(watch).pending_delivery == nil
    assert Inbox.waiting(session.id) == []
  end

  @tag spec: "ontic.workers.pr_watch"
  test "simultaneous identical polls deliver only once and stale older snapshots are rejected" do
    session = worker!("bw-simul")
    watch = opened!("bw-simul")
    t1 = DateTime.utc_now()
    t2 = DateTime.add(t1, 30, :second)
    test_pid = self()

    # Case 1: Two simultaneous polls with identical snapshot: Poll 2 arrives while Poll 1 holds reservation.
    github!(pr("FAILURE", sha: "sha-s1"))

    set_hooks(%{
      after_reserve: fn _w ->
        # Trigger Poll 2 concurrently while Poll 1 holds pending_delivery!
        send(test_pid, {:poll1_reserved, self()})

        receive do
          :release_poll1 -> :ok
        after
          5_000 -> raise "poll1 barrier timed out"
        end
      end
    })

    task1 = Task.async(fn -> Poller.run(@account, t1) end)
    assert_receive {:poll1_reserved, poll1_pid}, 5_000

    # Poll 2 runs while Poll 1's reservation is live -> defers without double-sending.
    set_hooks(%{})
    assert %{checked: 1, woke: 0} = Poller.run(@account, t1)
    assert Inbox.waiting(session.id) == []

    send(poll1_pid, :release_poll1)
    assert %{checked: 1, woke: 1} = Task.await(task1, 5_000)
    assert length(Inbox.waiting(session.id)) == 1
    assert %{events: 1, head_sha: "sha-s1", last_succeeded_at: ^t1} = Repo.reload!(watch)

    # Case 2: Newer snapshot at t2 commits first, then a stale slower poll from t1 < t2 arrives.
    github!(pr("SUCCESS", sha: "sha-s2"))
    assert %{checked: 1, woke: 1} = Poller.run(@account, t2)

    assert %{events: 2, head_sha: "sha-s2", checks_state: :success, last_succeeded_at: ^t2} =
             Repo.reload!(watch)

    # Stale snapshot fetched at t1 (< t2) is rejected without overwriting t2 or waking!
    github!(pr("FAILURE", sha: "sha-stale"))
    assert %{checked: 1, woke: 0} = Poller.run(@account, t1)

    assert %{events: 2, head_sha: "sha-s2", checks_state: :success, last_succeeded_at: ^t2} =
             Repo.reload!(watch)

    assert length(Inbox.waiting(session.id)) == 2
  end

  @tag spec: "ontic.workers.pr_watch"
  test "delivery timeout crossing a session replacement recovers accepted delivery without duplicating to new session",
       %{seeded: s} do
    put_env(Runtime, watch_timeout: 25)
    {:ok, thread} = Threads.create(s.triage, %{title: "PR Timeout"}, by: :owner)

    id1 = start!(s.pm, kind: :chat, thread_id: thread.id)
    await_event(id1, {:session_started, _})
    pid1 = Runtime.whereis(id1)
    assert is_pid(pid1)

    now = DateTime.utc_now()

    watch =
      Repo.insert!(%Watch{
        repo_slug: "northwind/cedar",
        pr_number: 641,
        domain: :work,
        target_kind: :thread,
        target_ref: thread.id,
        status: :active,
        wake_on: Watch.default_wake_on(),
        expires_at: DateTime.add(now, 3600)
      })

    Ontic.TestEnv.put(:github_accounts, %{work: "work-account", personal: @account})
    github!(pr("FAILURE", sha: "sha-to-1"))

    # Suspend S1 so send_peer times out AFTER before_dispatch saves recipient.
    :ok = :sys.suspend(pid1)

    try do
      assert %{checked: 1, woke: 0} = Poller.run("work-account", now)

      reloaded = Repo.reload!(watch)
      assert reloaded.events == 0
      assert reloaded.last_event_key == nil
      assert reloaded.last_succeeded_at == now
      assert reloaded.details["title"] == "Race test PR"
      assert %{"message_id" => mid, "recipient" => %{"id" => ^id1}} = reloaded.pending_delivery
      assert mid == "pr-watch-#{watch.id}-1"

      # While S1 is STILL suspended, watch_barrier times out -> second poll defers cleanly.
      assert %{checked: 1, woke: 0} = Poller.run("work-account", DateTime.add(now, 60))
      assert Repo.reload!(watch).events == 0
      assert Inbox.message_ids(id1) == []
    after
      if Runtime.whereis(id1) == pid1, do: :sys.resume(pid1)
    end

    put_env(Runtime, watch_timeout: 5_000)

    # S1 resumes, receives the late peer message, and delivers it.
    expected_mid = "pr-watch-#{watch.id}-1"
    assert eventually(fn -> expected_mid in Inbox.message_ids(id1) end)

    # Mark inbox row delivered & end S1, then start replacement session S2 on the same thread!
    Repo.update_all(
      from(r in Ontic.Runtime.Inbox.Row,
        where: r.session_id == ^id1 and r.message_id == ^expected_mid
      ),
      set: [delivered_at: now]
    )

    ref = Process.monitor(pid1)
    :ok = Runtime.end_session(id1, :idle)
    assert_receive {:DOWN, ^ref, :process, ^pid1, _}, 5_000

    id2 = start!(s.pm, kind: :chat, thread_id: thread.id)
    await_event(id2, {:session_started, _})

    # Next poll sees S1 already accepted pr-watch-<id>-1 across session replacement -> finalizes, ZERO duplicate to S2!
    assert %{checked: 1, woke: 0} = Poller.run("work-account", DateTime.add(now, 120))
    assert %{events: 1, pending_delivery: nil, checks_state: :failure} = Repo.reload!(watch)
    assert Inbox.message_ids(id2) == []
  end

  @tag spec: "ontic.workers.pr_watch"
  test "crash after terminal merge persistence is durably recovered by reconcile_boot and ReliabilitySweep" do
    worker!("bw-crash-merge", :ended)
    watch = opened!("bw-crash-merge")
    now = DateTime.utc_now()

    github!(pr("SUCCESS", state: "MERGED"))
    set_hooks(%{before_merge_reconcile: fn _w -> :simulate_crash end})

    assert %{checked: 1, woke: 0} = Poller.run(@account, now)

    reloaded = Repo.reload!(watch)
    assert reloaded.status == :merged
    assert reloaded.merge_reconcile_pending == true
    assert Workers.get("bw-crash-merge").stage == :pr_open

    # Boot reconciliation finishes the track update and clears the flag idempotently.
    boot = PrWatcher.reconcile_boot(before: now, now: now)
    assert watch.id in boot.merged
    assert Workers.get("bw-crash-merge").stage == :merged
    assert Repo.reload!(watch).merge_reconcile_pending == false

    # ReliabilitySweep also recovers any pending merge reconciliation!
    worker!("bw-sweep-merge", :ended)
    watch2 = opened!("bw-sweep-merge")
    assert %{checked: 1, woke: 0} = Poller.run(@account, DateTime.add(now, 60))
    assert Repo.reload!(watch2).merge_reconcile_pending == true
    assert Workers.get("bw-sweep-merge").stage == :pr_open

    set_hooks(%{})
    report = ReliabilitySweep.run(DateTime.add(now, 65))
    assert watch2.id in report.pr_merged
    assert Workers.get("bw-sweep-merge").stage == :merged
    assert Repo.reload!(watch2).merge_reconcile_pending == false
  end

  @tag spec: "ontic.workers.pr_watch"
  test "renewal racing expiry keeps the watch active under row lock" do
    worker!("bw-renew-race")
    watch = opened!("bw-renew-race")
    now = DateTime.utc_now()
    test_pid = self()

    # Expire watch so Poller's initial active/1 read sees expires_at <= now.
    watch
    |> Ecto.Changeset.change(expires_at: DateTime.add(now, -5))
    |> Repo.update!()

    github!(pr("SUCCESS"))
    set_hooks(%{before_keep: barrier_hook(test_pid, :before_keep)})

    task = Task.async(fn -> Poller.run(@account, now) end)
    assert_receive {:before_keep, poller_pid, _stale_watch}, 5_000

    # Concurrent renewal extends expires_at before Poller acquires FOR UPDATE!
    assert {:ok, renewed} = PrWatcher.watch_worker("bw-renew-race", @slug, 2141, now)
    assert DateTime.compare(renewed.expires_at, now) == :gt
    send(poller_pid, {:continue, :before_keep})

    assert %{checked: 1, woke: 1} = Task.await(task, 5_000)
    assert Repo.reload!(watch).status == :active
    assert Repo.reload!(watch).checks_state == :success
  end

  @tag spec: "ontic.workers.pr_watch"
  test "Oban contention: future job winning insertion is advanced to now and failed scheduling is reported honestly" do
    worker!("bw-oban-race")
    watch = opened!("bw-oban-race")
    now = DateTime.utc_now()
    future = DateTime.add(now, 55, :second)

    # Clear existing waiting jobs so insert path runs, and simulate an external future job winning Oban insert!
    Repo.delete_all(from j in Oban.Job, where: j.worker == ^inspect(PrWatchPoll))
    base_pr_env = Ontic.Env.get(PrWatcher, [])

    Ontic.TestEnv.put(
      PrWatcher,
      Keyword.put(base_pr_env, :insert_poll_job, fn acct, _at ->
        {:ok, job} = Oban.insert(PrWatchPoll.new(%{"account" => acct}, scheduled_at: future))
        {:ok, %{job | conflict?: true}}
      end)
    )

    assert :ok = PrWatcher.check_now_watch(watch.id, now)

    job =
      Repo.one!(
        from j in Oban.Job,
          where:
            j.worker == ^inspect(PrWatchPoll) and
              fragment("?->>'account' = ?", j.args, ^@account)
      )

    assert DateTime.compare(job.scheduled_at, now) == :eq

    # When insertion truly fails with nil-id contention and no waiting job exists, check_now returns error and check_now_all counts 0!
    Repo.delete_all(from j in Oban.Job, where: j.worker == ^inspect(PrWatchPoll))

    Ontic.TestEnv.put(
      PrWatcher,
      Keyword.put(base_pr_env, :insert_poll_job, fn _acct, _at ->
        {:ok, %Oban.Job{id: nil, conflict?: true}}
      end)
    )

    assert {:error, :conflict_locked} = PrWatcher.check_now_watch(watch.id, now)
    assert PrWatcher.check_now_all(:all, now) == 0

    # PrWatchPoll.run updates next_check_at ONLY on active rows, using the actual waiting job time.
    Ontic.TestEnv.put(PrWatcher, base_pr_env)
    {:ok, _} = PrWatcher.schedule(@account, DateTime.add(now, 10, :second))
    github!(pr("SUCCESS"))
    assert %{checked: 1, woke: 1} = PrWatchPoll.run(@account, now)

    assert DateTime.compare(Repo.reload!(watch).next_check_at, DateTime.add(now, 10, :second)) ==
             :eq
  end

  @tag spec: "ontic.workers.pr_watch"
  test "merged! locks and revalidates worker pr_number so a switched worker PR is never overwritten" do
    worker!("bw-pr-switch")
    now = DateTime.utc_now()

    # Worker switches from PR #2141 to PR #2222.
    :ok = Workers.apply_moves("bw-pr-switch", [{:pr, 2222}], now)
    assert Workers.get("bw-pr-switch").pr_number == 2222

    # Merge event for old PR #2141 must NOT mark the worker merged or overwrite PR #2222!
    old_watch = %Watch{
      repo_slug: @slug,
      pr_number: 2141,
      target_kind: :worker,
      target_ref: "bw-pr-switch"
    }

    assert :ok = PrWatcher.merged!(old_watch, now)
    assert %{stage: :pr_open, pr_number: 2222} = Workers.get("bw-pr-switch")

    # Merge event for current PR #2222 marks the worker merged.
    assert :ok = PrWatcher.merged!(%{old_watch | pr_number: 2222}, now)
    assert %{stage: :merged, pr_number: 2222} = Workers.get("bw-pr-switch")
  end
end
