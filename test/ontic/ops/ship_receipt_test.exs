defmodule Ontic.Ops.ShipReceiptTest do
  use Ontic.RuntimeCase, async: true

  @moduletag :ops

  alias Ontic.{Agents, Context, Repo}
  alias Ontic.Ops.ShipReceipt
  alias Ontic.Runtime.{Inbox, Records}
  alias Ontic.Sessions.{Session, Turn}

  @now ~U[2026-12-12 09:00:00.000000Z]

  setup do
    dir = Ontic.TestTmp.dir!("ship-receipt")
    state_dir = Path.join(dir, "state")
    ship_dir = Path.join(state_dir, "ship")
    File.mkdir_p!(Path.join(ship_dir, "attempts"))
    # A machine's key left in the shared config folder would link it for every other test.
    own = [state: state_dir, config: Path.join(dir, "config")]
    put_env(Ontic.Paths, Keyword.merge(Ontic.Env.fetch!(Ontic.Paths), own))
    {:ok, ship_dir: ship_dir, state_dir: state_dir}
  end

  defp write_attempt!(ship_dir, deploy_id, attrs) do
    dir = Path.join([ship_dir, "attempts", deploy_id])
    File.mkdir_p!(dir)

    payload =
      Map.merge(
        %{
          "version" => 1,
          "deploy_id" => deploy_id,
          "mode" => "ship",
          "phase" => "finished",
          "instance_id" => Ontic.Instances.Config.get(:id),
          "source_boot_id" => "boot-prev",
          "caller_session" => nil,
          "caller_turn_seq" => 1,
          "release" => "8b41d2f",
          "target_sha" => "8b41d2f000000000000000000000000000000000",
          "target_short_sha" => "8b41d2f",
          "prev_release" => "3c9e1a7",
          "prev_sha" => "3c9e1a7",
          "old_pid" => 41_213,
          "job_pid" => 41_500,
          "running_sha" => "8b41d2f",
          "verified_pid" => 41_877,
          "code" => 0,
          "outcome" => "verified",
          "rolled_back_to" => nil,
          "rollback_attempted_to" => nil,
          "protocol_canary" => "ok",
          "tailnet_smoke" => "passed",
          "promotion" => "pending",
          "message" => "verified 8b41d2f",
          "started_at" => "2026-12-12T08:55:00Z",
          "deadline_at" => "2026-12-12T09:05:00Z",
          "finished_at" => "2026-12-12T08:58:00Z"
        },
        attrs
      )

    path = Path.join(dir, "state.json")
    File.write!(path, Jason.encode!(payload))
    File.chmod!(path, 0o600)
    path
  end

  @tag spec: "ontic.deploy.req.detached_ship_job"
  test "hold replies follow local attempt state across the switch", %{ship_dir: dir} do
    put_env(Ontic.Instances.Config, id: Ecto.UUID.generate())
    id = Ecto.UUID.generate()

    for {phase, check, expected} <- [
          {"accepted", "clear", "will stop before switching"},
          {"accepted", nil, "status is unclear"},
          {"accepted", "bypassed", "--override-hold"},
          {"migrating", "clear", "Deploy on hold"},
          {"migrating", "checking", "final check is underway"},
          {"restarting", nil, "already switching"},
          {"verifying", nil, "Verification is running"},
          {"finished", nil, "already passed verification"}
        ] do
      write_attempt!(dir, id, %{"phase" => phase, "deploy_hold_check" => check})
      assert ShipReceipt.deploy_hold_receipt() =~ expected
    end

    write_attempt!(dir, id, %{"code" => 1, "outcome" => "failed", "deploy_hold_check" => "held"})
    assert ShipReceipt.deploy_hold_receipt() =~ "Deploy held before the switch"
    assert {:ok, held} = ShipReceipt.load_attempt(id)
    assert ShipReceipt.thread_line(held).text =~ "stopped on hold"

    write_attempt!(dir, id, %{"deploy_hold_check" => "bypassed"})
    assert {:ok, bypassed} = ShipReceipt.load_attempt(id)
    assert ShipReceipt.message(bypassed) =~ "--override-hold"
    assert ShipReceipt.thread_line(bypassed).text =~ "--override-hold"
    assert Enum.join(ShipReceipt.handoff_lines(bypassed)) =~ "--override-hold"
    assert ShipReceipt.deploy_hold_receipt() =~ "next deploy is on hold"

    write_attempt!(dir, id, %{"instance_id" => Ecto.UUID.generate()})
    refute ShipReceipt.deploy_hold_receipt() =~ "passed verification"
  end

  defp chat_session!(agent, attrs \\ %{}) do
    version = Agents.current_version(agent)

    row =
      Records.create!(
        Map.merge(
          %{
            agent_id: agent.id,
            agent_version_id: version.id,
            kind: :chat,
            harness: :claude,
            model: version.model,
            profile: version.profile,
            domain: :work,
            project_id: agent.project_id,
            started_at: ~U[2026-12-12 08:50:00.000000Z]
          },
          attrs
        )
      )

    Repo.update_all(from(s in Session, where: s.id == ^row.id),
      set: [
        status: :running,
        harness_session_id: "h-ship-1",
        pointer: %{"harness" => "claude", "id" => "h-ship-1"}
      ]
    )

    Repo.insert!(%Turn{
      session_id: row.id,
      seq: 1,
      by: :owner,
      started_at: ~U[2026-12-12 08:54:00.000000Z]
    })

    Repo.reload!(row)
  end

  @tag spec: "ontic.runtime.session.req.wake_follows"
  test "a detached notification follows a thread that moved to another machine",
       %{ship_dir: dir, seeded: s, log: log} do
    {:ok, thread} = Ontic.Threads.create_standalone(%{agent: s.pm, title: "Ship"}, by: :owner)

    old =
      Ontic.ToolsHelpers.session!(s.pm, thread_id: thread.id, status: :ended, end_reason: :idle)

    away = %{"state" => "moving", "instance" => "annex", "slug" => "there", "move" => "there"}
    thread = thread |> Ecto.Changeset.change(away: away) |> Repo.update!()
    File.mkdir_p!(Path.dirname(Ontic.Fleet.Peer.key_path("annex")))
    File.write!(Ontic.Fleet.Peer.key_path("annex"), "key")

    id = Ecto.UUID.generate()
    marker = Path.join(dir, "notify-#{id}")
    File.touch!(marker)

    write_attempt!(dir, id, %{
      "caller_session" => old.id,
      "instance_id" => id,
      "code" => 1,
      "outcome" => "failed",
      "message" => "1 failure"
    })

    ShipReceipt.deliver_notifications(ship_dir: dir, instance_id: id)
    assert File.exists?(marker)
    thread |> Ecto.Changeset.change(away: %{away | "state" => "gone"}) |> Repo.update!()
    ShipReceipt.deliver_notifications(ship_dir: dir, instance_id: id)
    refute File.exists?(marker)

    assert [%{target_ref: "there", via: "deploy", body: body}] = Repo.all(Ontic.Fleet.Outbox)
    assert body =~ "1 failure"
    assert Ontic.FakeHarness.starts(log) == []
  end

  @tag spec: "ontic.deploy.req.ship_receipt"
  test "detached notifications wake live callers once, deliver across pilot switches after drain, and drop archived threads",
       %{ship_dir: dir, state_dir: state_dir, seeded: s, log: log} do
    {:ok, sid} = Ontic.Runtime.start_session(s.pm)
    id = Ecto.UUID.generate()
    instance = Ecto.UUID.generate()
    opts = [ship_dir: dir, instance_id: instance]
    marker = Path.join(dir, "notify-#{id}")
    File.touch!(marker)
    attrs = %{"caller_session" => sid, "instance_id" => instance}
    write_attempt!(dir, id, Map.put(attrs, "phase", "accepted"))
    ShipReceipt.deliver_notifications(opts)
    assert File.exists?(marker)

    write_attempt!(
      dir,
      id,
      Map.merge(attrs, %{"code" => 1, "outcome" => "failed", "message" => "128 tests, 1 failure"})
    )

    ShipReceipt.deliver_notifications(Keyword.put(opts, :instance_id, Ecto.UUID.generate()))
    assert File.exists?(marker)
    ShipReceipt.deliver_notifications(opts)
    refute File.exists?(marker)
    File.touch!(marker)
    ShipReceipt.deliver_notifications(opts)

    assert eventually(fn ->
             Enum.any?(Ontic.FakeHarness.prompts(log), fn %{"text" => body} ->
               body =~ "[Ontic: deploy]" and body =~ "128 tests, 1 failure" and
                 body =~ ShipReceipt.log_path(id, opts)
             end)
           end)

    assert Inbox.message_ids(sid) |> Enum.count(&(&1 == "ship-" <> id)) == 1

    {:ok, thread} = Ontic.Threads.create(s.triage, %{title: "Pilot switch during build"})

    original_pm =
      chat_session!(s.pm, %{
        thread_id: thread.id,
        cwd: Ontic.Paths.thread_workdir("triage", thread.id)
      })

    Records.end_open_turn!(original_pm, "end_turn", @now)
    Records.end_row!(original_pm, :harness_switched, @now)
    Repo.update!(Ecto.Changeset.change(thread, agent_id: s.chief.id))

    switched_id = Ecto.UUID.generate()
    switched_marker = Path.join(dir, "notify-#{switched_id}")
    File.touch!(switched_marker)

    write_attempt!(dir, switched_id, %{
      "caller_session" => original_pm.id,
      "instance_id" => instance,
      "code" => 1,
      "outcome" => "failed",
      "message" => "switched pilot receipt"
    })

    drain = Path.join(state_dir, "update-drain-#{System.pid()}")
    File.touch!(drain)
    on_exit(fn -> File.rm(drain) end)

    ShipReceipt.deliver_notifications(opts)
    assert File.exists?(switched_marker)
    refute Ontic.Runtime.lookup({:thread, thread.id})

    File.rm!(drain)
    ShipReceipt.deliver_notifications(opts)
    refute File.exists?(switched_marker)
    assert new_sid = Ontic.Runtime.lookup({:thread, thread.id})
    assert Repo.get!(Session, new_sid).agent_id == s.chief.id

    assert eventually(fn ->
             Enum.any?(Ontic.FakeHarness.prompts(log), fn %{"text" => body} ->
               body =~ "[Ontic: deploy]" and body =~ "switched pilot receipt"
             end)
           end)

    {:ok, archived_thread} = Ontic.Threads.create(s.triage, %{title: "Archived target"})
    archived_pm = chat_session!(s.pm, %{thread_id: archived_thread.id})
    Records.end_open_turn!(archived_pm, "end_turn", @now)
    Records.end_row!(archived_pm, :idle, @now)
    Repo.update!(Ecto.Changeset.change(archived_thread, archived_at: @now))

    archived_id = Ecto.UUID.generate()
    archived_marker = Path.join(dir, "notify-#{archived_id}")
    File.touch!(archived_marker)

    write_attempt!(dir, archived_id, %{
      "caller_session" => archived_pm.id,
      "instance_id" => instance
    })

    ShipReceipt.deliver_notifications(opts)
    refute File.exists?(archived_marker)
  end

  @tag spec: "ontic.deploy.req.ship_receipt"
  test "load_attempt validates UUID, schema version, size cap, mode/phase/outcome and derives log path",
       %{ship_dir: ship_dir} do
    id = Ecto.UUID.generate()
    write_attempt!(ship_dir, id, %{})

    assert {:ok, attempt} = ShipReceipt.load_attempt(id, ship_dir: ship_dir)
    assert attempt.deploy_id == id
    assert attempt.outcome == "verified"
    assert attempt.verified_pid == 41_877

    assert ShipReceipt.log_path(id, ship_dir: ship_dir) ==
             Path.join([ship_dir, "attempts", id, "job.log"])

    assert ShipReceipt.log_path("../escape", ship_dir: ship_dir) == nil

    # Corrupt JSON
    bad_id = Ecto.UUID.generate()
    bad_dir = Path.join([ship_dir, "attempts", bad_id])
    File.mkdir_p!(bad_dir)
    File.write!(Path.join(bad_dir, "state.json"), "{not-json")
    assert {:error, :invalid_json} = ShipReceipt.load_attempt(bad_id, ship_dir: ship_dir)

    # Oversized file (> 64 KiB)
    big_id = Ecto.UUID.generate()
    big_dir = Path.join([ship_dir, "attempts", big_id])
    File.mkdir_p!(big_dir)
    File.write!(Path.join(big_dir, "state.json"), String.duplicate("a", 70_000))
    assert {:error, :too_large} = ShipReceipt.load_attempt(big_id, ship_dir: ship_dir)

    # Deploy ID mismatch inside JSON
    mismatch_id = Ecto.UUID.generate()
    write_attempt!(ship_dir, mismatch_id, %{"deploy_id" => Ecto.UUID.generate()})

    assert {:error, :invalid_record} =
             ShipReceipt.load_attempt(mismatch_id, ship_dir: ship_dir)

    # Symlink to outside file is refused
    sym_id = Ecto.UUID.generate()
    sym_dir = Path.join([ship_dir, "attempts", sym_id])
    File.mkdir_p!(sym_dir)

    File.ln_s!(
      Path.join([ship_dir, "attempts", id, "state.json"]),
      Path.join(sym_dir, "state.json")
    )

    assert {:error, :not_regular} = ShipReceipt.load_attempt(sym_id, ship_dir: ship_dir)

    # Symlinked attempt directory is refused
    sym_dir_id = Ecto.UUID.generate()

    File.ln_s!(
      Path.join([ship_dir, "attempts", id]),
      Path.join([ship_dir, "attempts", sym_dir_id])
    )

    assert {:error, :not_a_directory} = ShipReceipt.load_attempt(sym_dir_id, ship_dir: ship_dir)
  end

  @tag spec: "ontic.deploy.req.ship_receipt"
  @tag spec: "ontic.runtime.session.req.recovery"
  test "match_session ignores migration_failed and foreign instances, classifies pending/expired/terminal, and rejects short running_sha",
       %{ship_dir: ship_dir, seeded: s} do
    row = chat_session!(s.pm)
    local_id = Ecto.UUID.generate()
    other_id = Ecto.UUID.generate()

    write_attempt!(ship_dir, Ecto.UUID.generate(), %{
      "caller_session" => row.id,
      "caller_turn_seq" => 1,
      "instance_id" => other_id,
      "phase" => "verifying",
      "outcome" => nil,
      "code" => nil
    })

    write_attempt!(ship_dir, Ecto.UUID.generate(), %{
      "caller_session" => row.id,
      "caller_turn_seq" => 1,
      "instance_id" => local_id,
      "phase" => "finished",
      "outcome" => "migration_failed",
      "code" => 2,
      "started_at" => "2026-12-12T08:58:00Z",
      "finished_at" => "2026-12-12T08:58:00Z"
    })

    assert ShipReceipt.match_session(row, ship_dir: ship_dir, instance_id: local_id, now: @now) ==
             :none

    assert ShipReceipt.latest_for_session(row.id, ship_dir: ship_dir, instance_id: local_id) ==
             nil

    # Active non-terminal attempt in the same UTC second beats an earlier terminal attempt
    write_attempt!(ship_dir, Ecto.UUID.generate(), %{
      "caller_session" => row.id,
      "caller_turn_seq" => 1,
      "instance_id" => local_id,
      "phase" => "finished",
      "outcome" => "rolled_back",
      "code" => 3,
      "started_at" => "2026-12-12T08:58:00Z",
      "finished_at" => "2026-12-12T08:58:00Z"
    })

    pending_id = Ecto.UUID.generate()

    write_attempt!(ship_dir, pending_id, %{
      "caller_session" => row.id,
      "caller_turn_seq" => 1,
      "instance_id" => local_id,
      "phase" => "verifying",
      "outcome" => nil,
      "code" => nil,
      "started_at" => "2026-12-12T08:58:00Z",
      "deadline_at" => "2026-12-12T09:10:00Z",
      "finished_at" => nil
    })

    assert {:pending, %{deploy_id: ^pending_id}} =
             ShipReceipt.match_session(row, ship_dir: ship_dir, instance_id: local_id, now: @now)

    later = ~U[2026-12-12 09:20:00.000000Z]

    assert {:expired, %{deploy_id: ^pending_id}} =
             ShipReceipt.match_session(row, ship_dir: ship_dir, instance_id: local_id, now: later)

    write_attempt!(ship_dir, pending_id, %{
      "caller_session" => row.id,
      "caller_turn_seq" => 1,
      "instance_id" => local_id,
      "phase" => "finished",
      "outcome" => "verified",
      "code" => 0,
      "started_at" => "2026-12-12T08:59:00Z",
      "finished_at" => "2026-12-12T08:59:00Z"
    })

    assert {:terminal, %{deploy_id: ^pending_id, outcome: "verified"}} =
             ShipReceipt.match_session(row, ship_dir: ship_dir, instance_id: local_id, now: @now)

    for bad_running <- [nil, "8"] do
      bad_row = chat_session!(s.pm)
      bad_id = Ecto.UUID.generate()

      write_attempt!(ship_dir, bad_id, %{
        "caller_session" => bad_row.id,
        "caller_turn_seq" => 1,
        "phase" => "finished",
        "outcome" => "verified",
        "code" => 0,
        "running_sha" => bad_running
      })

      {:ok, attempt} = ShipReceipt.load_attempt(bad_id, ship_dir: ship_dir)

      assert :host_restarted =
               ShipReceipt.resolve(
                 bad_row,
                 attempt,
                 fn _ -> flunk("must not resume indeterminate in place") end,
                 ship_dir: ship_dir,
                 now: @now,
                 serving_sha: "8b41d2f",
                 resumable?: fn _ -> true end
               )

      assert File.regular?(Path.join(ship_dir, "notify-#{bad_id}"))
      assert {:ok, reloaded} = ShipReceipt.load_attempt(bad_id, ship_dir: ship_dir)
      assert reloaded.outcome == "indeterminate"
      assert [%{text: text}] = Inbox.waiting(bad_row.id)
      assert text =~ "unresolved outcome"
      refute text =~ "--promote-only"
    end
  end

  @tag spec: "ontic.deploy.req.ship_receipt"
  test "resolve writes one deterministic [Ontic: deploy] inbox row and resumes verified or rolled_back, ending failed",
       %{ship_dir: ship_dir, seeded: s} do
    # 1. Verified (code 0) -> resumes with deterministic message_id and promotion hint
    row1 = chat_session!(s.pm)
    id1 = Ecto.UUID.generate()

    write_attempt!(ship_dir, id1, %{
      "caller_session" => row1.id,
      "caller_turn_seq" => 1,
      "message" => "Private detail",
      "reruns" =>
        for(
          i <- 1..5,
          do: %{
            "module" => "SampleTest",
            "name" => "test generated #{i}",
            "at" => "test/space here/sample_test.exs:1",
            "seed" => 123,
            "passed" => true
          }
        ),
      "phase" => "finished",
      "outcome" => "verified",
      "code" => 0
    })

    {:ok, attempt1} = ShipReceipt.load_attempt(id1, ship_dir: ship_dir)
    test_pid = self()

    launcher = fn resumed_row ->
      send(test_pid, {:launched, resumed_row.id})
      {:ok, resumed_row.id}
    end

    assert :resumed =
             ShipReceipt.resolve(row1, attempt1, launcher,
               ship_dir: ship_dir,
               now: @now,
               serving_sha: "8b41d2f",
               resumable?: fn _ -> true end
             )

    assert_receive {:launched, launched_id}
    assert launched_id == row1.id

    waiting = Inbox.waiting(row1.id)
    assert [%{message_id: msg_id, by: :system, via: "deploy", text: text}] = waiting
    assert msg_id == "ship-" <> id1
    assert text =~ "[Ontic: deploy]"
    assert text =~ "Deployment #{String.slice(id1, 0, 8)} verified."

    for line <- [
          text,
          ShipReceipt.thread_line(attempt1).text,
          Enum.join(ShipReceipt.handoff_lines(attempt1), " ")
        ] do
      assert line =~ "5 passed on rerun"

      for i <- 1..5,
          do: assert(line =~ "SampleTest test generated #{i} [test/space here/sample_test.exs:1]")
    end

    refute text =~ "Private detail"
    assert text =~ "bin/ontic-ship --promote-only #{id1}"

    # Re-running resolve with the same deploy_id deduplicates the inbox row
    assert :resumed =
             ShipReceipt.resolve(row1, attempt1, launcher,
               ship_dir: ship_dir,
               now: @now,
               serving_sha: "8b41d2f",
               resumable?: fn _ -> true end
             )

    assert_receive {:launched, ^launched_id}
    assert length(Inbox.waiting(row1.id)) == 1

    # 2. Serving SHA mismatch downgrades verified to indeterminate, persists reconciled.json,
    #    ends old row :host_restarted, and enqueues notify-<id> so a fresh replacement wakes with handoff
    row2 = chat_session!(s.chief, %{profile: "personal", domain: :personal, project_id: nil})
    id2 = Ecto.UUID.generate()

    write_attempt!(ship_dir, id2, %{
      "caller_session" => row2.id,
      "caller_turn_seq" => 1,
      "phase" => "finished",
      "outcome" => "verified",
      "code" => 0,
      "running_sha" => "8b41d2f"
    })

    {:ok, attempt2} = ShipReceipt.load_attempt(id2, ship_dir: ship_dir)

    assert :host_restarted =
             ShipReceipt.resolve(
               row2,
               attempt2,
               launcher,
               ship_dir: ship_dir,
               now: @now,
               serving_sha: "9999999",
               resumable?: fn _ -> true end
             )

    refute_receive {:launched, _}
    assert %{status: :ended, end_reason: :host_restarted} = Repo.get!(Session, row2.id)
    assert File.regular?(Path.join(ship_dir, "notify-#{id2}"))
    assert [%{text: mismatch_text}] = Inbox.waiting(row2.id)
    assert mismatch_text =~ "unresolved outcome"
    assert mismatch_text =~ "9999999"

    # Reconciled outcome is persisted to reconciled.json so later readers agree and never recommend promote-only
    rec_file = Path.join([ship_dir, "attempts", id2, "reconciled.json"])
    assert File.regular?(rec_file)
    assert Bitwise.band(File.stat!(rec_file).mode, 0o777) == 0o600
    assert {:ok, reloaded2} = ShipReceipt.load_attempt(id2, ship_dir: ship_dir)
    assert reloaded2.outcome == "indeterminate"
    refute ShipReceipt.message(reloaded2, ship_dir: ship_dir) =~ "--promote-only"
    assert ShipReceipt.thread_line(reloaded2).text =~ "without a verified receipt"

    handoff2 = Context.handoff(Repo.reload!(row2), domain: :work)
    assert handoff2.deploy_receipt.outcome == "indeterminate"
    refute Enum.join(ShipReceipt.handoff_lines(handoff2.deploy_receipt), "\n") =~ "--promote-only"

    # 3. Failed rollback (code 4) -> resumes a resumable session with rollback_attempted_to
    row3 = chat_session!(s.pm)
    id3 = Ecto.UUID.generate()

    write_attempt!(ship_dir, id3, %{
      "caller_session" => row3.id,
      "caller_turn_seq" => 1,
      "phase" => "finished",
      "outcome" => "failed",
      "code" => 4,
      "rolled_back_to" => nil,
      "rollback_attempted_to" => "3c9e1a7",
      "message" => "rollback verification timed out"
    })

    {:ok, attempt3} = ShipReceipt.load_attempt(id3, ship_dir: ship_dir)

    assert :resumed =
             ShipReceipt.resolve(row3, attempt3, launcher,
               ship_dir: ship_dir,
               now: @now,
               serving_sha: nil,
               resumable?: fn _ -> true end
             )

    assert_receive {:launched, launched_id3}
    assert launched_id3 == row3.id
    assert [%{text: fail_text}] = Inbox.waiting(row3.id)
    assert fail_text =~ "Rollback to 3c9e1a7 was attempted and did not verify."
  end

  @tag spec: "ontic.runtime.session.req.handoff"
  @tag spec: "ontic.deploy.req.ship_receipt"
  @tag spec: "ontic.runtime.session.req.recovery"
  test "Context.handoff includes the deploy receipt and new sessions carry forward undelivered deploy inbox receipts without duplicating handoff",
       %{ship_dir: ship_dir, seeded: s, log: log} do
    row = chat_session!(s.pm)
    id = Ecto.UUID.generate()

    write_attempt!(ship_dir, id, %{
      "caller_session" => row.id,
      "caller_turn_seq" => 1,
      "phase" => "finished",
      "outcome" => "rolled_back",
      "code" => 3,
      "rolled_back_to" => "3c9e1a7",
      "message" => "healthz returned 503"
    })

    Records.end_open_turn!(row, "host_restarted", @now)
    Records.end_row!(row, :host_restarted, @now)
    ended = Repo.reload!(row)

    handoff = Context.handoff(ended, domain: :work)
    assert handoff.deploy_receipt.deploy_id == id
    assert handoff.deploy_receipt.outcome == "rolled_back"

    {block, built_handoff} = Context.build(s.pm, s.triage, @now, domain: :work, previous: ended)
    assert built_handoff.deploy_receipt.deploy_id == id
    assert block =~ "## Handoff"
    assert block =~ "Deploy #{String.slice(id, 0, 8)}"
    assert block =~ "rolled back to 3c9e1a7"
    assert block =~ Path.join([ship_dir, "attempts", id, "job.log"])

    {:ok, thread} = Ontic.Threads.create(s.triage, %{title: "Carry forward receipt"})

    prev =
      chat_session!(s.pm, %{
        thread_id: thread.id,
        cwd: Ontic.Paths.thread_workdir("triage", thread.id)
      })

    deploy_id = Ecto.UUID.generate()

    write_attempt!(ship_dir, deploy_id, %{
      "caller_session" => prev.id,
      "caller_turn_seq" => 1,
      "phase" => "finished",
      "outcome" => "failed",
      "code" => 4,
      "rolled_back_to" => nil,
      "rollback_attempted_to" => "3c9e1a7",
      "message" => "rollback failed"
    })

    {:ok, attempt} = ShipReceipt.load_attempt(deploy_id, ship_dir: ship_dir)

    assert :host_restarted =
             ShipReceipt.resolve(prev, attempt, fn _ -> {:error, :resume_failed} end,
               ship_dir: ship_dir,
               now: @now,
               serving_sha: nil,
               resumable?: fn _ -> false end,
               start_fresh_on_fallback: false
             )

    assert [%{via: "deploy"}] = Inbox.waiting(prev.id)

    # An aborted carry keeps the source inbox row intact for retry
    failed =
      chat_session!(s.pm, %{
        thread_id: thread.id,
        cwd: Ontic.Paths.thread_workdir("triage", thread.id)
      })

    {sources, staged} = ShipReceipt.stage_deploy_inbox_carry(failed)
    assert length(sources) == 1
    assert length(staged) == 1
    assert :ok = ShipReceipt.abort_deploy_inbox_carry(staged)
    Records.end_row!(failed, :error, DateTime.utc_now())
    assert [%{via: "deploy"}] = Inbox.waiting(prev.id)

    # Next start_session carries the undelivered receipt into a new row
    {:ok, next_id} = Ontic.Runtime.start_session(s.pm, thread_id: thread.id)
    assert next_id not in [prev.id, failed.id]
    assert Inbox.waiting(prev.id) == []

    assert eventually(fn ->
             Enum.any?(
               Ontic.FakeHarness.prompts(log),
               &(&1["text"] =~ "Rollback to 3c9e1a7 was attempted")
             )
           end)

    # skip_deploy_id skips only the deploy already in handoff while carrying older pending receipts
    {:ok, skip_thread} = Ontic.Threads.create(s.triage, %{title: "Skip handoff deploy_id"})

    skip_prev =
      chat_session!(s.pm, %{
        thread_id: skip_thread.id,
        cwd: Ontic.Paths.thread_workdir("triage", skip_thread.id)
      })

    Records.end_row!(skip_prev, :host_restarted, DateTime.utc_now())
    handoff_id = Ecto.UUID.generate()
    older_id = Ecto.UUID.generate()

    for {mid, body} <- [
          {older_id, "Older deploy receipt body"},
          {handoff_id, "Handoff deploy receipt body"}
        ] do
      {:ok, _} =
        Inbox.put(skip_prev.id, %{
          message_id: "ship-" <> mid,
          by: :system,
          from: %{via: "deploy", deploy_id: mid},
          text: body
        })
    end

    skip_next =
      chat_session!(s.pm, %{
        thread_id: skip_thread.id,
        cwd: Ontic.Paths.thread_workdir("triage", skip_thread.id)
      })

    {skip_sources, skip_staged} =
      ShipReceipt.stage_deploy_inbox_carry(skip_next, skip_deploy_id: handoff_id)

    assert length(skip_sources) == 2
    assert length(skip_staged) == 1
    assert [%{message_id: mid, text: text}] = Inbox.waiting(skip_next.id)
    assert mid == "ship-" <> older_id
    assert text =~ "Older deploy receipt body"
    assert :ok = ShipReceipt.confirm_deploy_inbox_carry(skip_sources)
    assert Inbox.waiting(skip_prev.id) == []
  end

  @tag spec: "ontic.deploy.req.ship_receipt"
  test "controller_managed watch still checks job_alive? and resolves dead controller without waiting for 10m deadline",
       %{ship_dir: ship_dir, seeded: s} do
    {:ok, thread} = Ontic.Threads.create(s.triage, %{title: "Dead controller watch"})
    row = chat_session!(s.pm, %{thread_id: thread.id})
    key = {:thread, thread.id}
    server = start_supervised!({ShipReceipt, name: nil})

    deploy_id = Ecto.UUID.generate()

    write_attempt!(ship_dir, deploy_id, %{
      "caller_session" => row.id,
      "caller_turn_seq" => 1,
      "phase" => "verifying",
      "outcome" => nil,
      "code" => nil,
      "controller_managed" => true,
      "started_at" => "2026-12-12T08:55:00Z",
      "deadline_at" => "2026-12-12T09:15:00Z",
      "finished_at" => nil
    })

    {:ok, attempt} = ShipReceipt.load_attempt(deploy_id, ship_dir: ship_dir)
    assert attempt.controller_managed == true

    test_pid = self()

    :ok =
      ShipReceipt.hold_and_watch(
        row,
        attempt,
        fn _resumed ->
          flunk("indeterminate dead controller must not resume old session in place")
        end,
        server: server,
        ship_dir: ship_dir,
        now: @now,
        poll_ms: 15,
        controller_missing_job_polls: 3,
        job_alive?: fn _ -> false end,
        resumable?: fn _ -> true end,
        fresh_launcher: fn ended_row ->
          send(test_pid, {:launched_fresh_dead_controller, ended_row.id})
          {:ok, ended_row.id}
        end,
        on_resolved: fn sid, outcome ->
          send(test_pid, {:dead_controller_resolved, sid, outcome})
        end
      )

    assert ShipReceipt.held?(key)
    assert_receive {:dead_controller_resolved, resolved_id, :resumed}, 2_000
    assert resolved_id == row.id
    assert_receive {:launched_fresh_dead_controller, ^resolved_id}, 2_000
    refute ShipReceipt.held?(key)

    assert %{status: :ended, end_reason: :host_restarted} = Repo.get!(Session, row.id)
    assert {:ok, reconciled} = ShipReceipt.load_attempt(deploy_id, ship_dir: ship_dir)
    assert reconciled.outcome == "indeterminate"
    assert [%{text: text}] = Inbox.waiting(row.id)
    assert text =~ "Detached deploy job exited without recording a terminal result."
  end
end
