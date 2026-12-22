defmodule Ontic.PendingBatchTest do
  # Atomic single-change_id batch settle, safe batch triage (strictly
  # non-irreversible items only), Undo restoration, and live_operations/1.
  use Ontic.DataCase, async: true

  @moduletag :attention

  alias Ontic.{Agents, Attention, Holds, Ledger, Ontology, Pending, Projects, Repo}
  alias Ontic.Attention.{Ack, QuotaAck, Row}
  alias Ontic.Flows.Run, as: FlowRun
  alias Ontic.Ontology.Fact
  alias Ontic.Pending.Item
  alias Ontic.PrWatcher.Watch, as: PrWatch
  alias Ontic.Sessions.Session
  alias Ontic.Watches.Watch
  alias Ontic.Workers.Worker

  setup do
    u = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(:owner, %{
        name: "Batch #{u}",
        slug: "batch-#{u}",
        domain: :work
      })

    pm_ver = Agents.current_version(Agents.get("triage-pm"))

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "batch-pm-#{u}",
        name: "Batch #{u} PM",
        kind: :chat,
        project_id: project.id,
        harness: pm_ver.harness,
        model: pm_ver.model,
        profile: pm_ver.profile,
        permission: pm_ver.permission,
        tools: pm_ver.tools
      })

    {:ok, project: project, agent: agent, u: u}
  end

  defp item!(kind, summary, refs, opts) do
    {:ok, {_change, item}} =
      Ledger.transact({:system, :test}, "Test #{kind}", fn _change ->
        {:ok,
         Repo.insert!(%Item{
           kind: kind,
           summary: summary,
           refs: refs,
           project_id: Keyword.get(opts, :project_id),
           agent_id: Keyword.get(opts, :agent_id),
           inserted_at: Keyword.get(opts, :at, DateTime.utc_now())
         })}
      end)

    item
  end

  defp unreviewed_fact!(project, value) do
    {:ok, node} =
      Ontology.create_node(:owner, %{
        kind: :person,
        name: "Fact #{value} #{System.unique_integer([:positive])}",
        project_id: project.id
      })

    {:ok, %{fact: fact}} =
      Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: "note",
        value: value,
        project_id: project.id
      })

    {:ok, {_change, fact}} =
      Ledger.transact(:owner, "Mark unreviewed for batch test", fn _ ->
        {:ok, fact |> Ecto.Changeset.change(review: :unreviewed) |> Repo.update!()}
      end)

    fact
  end

  defp session!(agent, attrs) do
    ver = Agents.current_version(agent)

    Repo.insert!(
      struct!(
        Session,
        Map.merge(
          %{
            agent_id: agent.id,
            agent_version_id: ver.id,
            kind: :chat,
            harness: ver.harness,
            model: ver.model,
            profile: ver.profile,
            domain: :work,
            project_id: agent.project_id,
            status: :idle,
            started_at: DateTime.utc_now()
          },
          attrs
        )
      )
    )
  end

  describe "Pending.settle_batch/3" do
    @tag spec: "ontic.attention.safe_batch_triage"
    test "settles safe items atomically under one change_id and Undo restores the whole batch", %{
      project: project
    } do
      r1 = item!(:report, "Report one", %{}, project_id: project.id)
      r2 = item!(:digest, "Digest two", %{}, project_id: project.id)
      n1 = item!(:unguarded_session, "Notice three", %{}, project_id: project.id)

      assert {:ok, %{change_id: change_id, count: 3, items: settled}} =
               Pending.settle_batch([r1.id, r2.id, n1.id], :clear_stale)

      assert is_binary(change_id)
      assert Enum.sort(Enum.map(settled, & &1.id)) == Enum.sort([r1.id, r2.id, n1.id])

      for id <- [r1.id, r2.id, n1.id] do
        row = Pending.get(id)
        assert row.status == :settled
        assert row.settled_change_id == change_id
        assert row.receipt == "Cleared stale item."
      end

      assert :ok = Attention.undo(change_id)

      for id <- [r1.id, r2.id, n1.id] do
        row = Pending.get(id)
        assert row.status == :open
        assert is_nil(row.settled_change_id)
        assert is_nil(row.receipt)
      end
    end

    @tag spec: "ontic.attention.safe_batch_triage"
    test "refuses any unsafe item kind atomically without settling safe siblings", %{
      project: project
    } do
      safe = item!(:report, "Safe report", %{}, project_id: project.id)

      for unsafe_kind <- [
            :hold,
            :conflict,
            :proposal,
            :agent_changed,
            :handover_step,
            :grade_run,
            :thread_move
          ] do
        unsafe = item!(unsafe_kind, "Unsafe #{unsafe_kind}", %{}, project_id: project.id)

        assert {:error, :unsafe_item} =
                 Pending.settle_batch([safe.id, unsafe.id], "Attempted batch")

        # Even if a caller tries to pass an unsafe kind in allowed_kinds, it is refused.
        assert {:error, :unsafe_item} =
                 Pending.settle_batch([unsafe.id], "Forced", allowed_kinds: [unsafe_kind])

        assert Pending.get(safe.id).status == :open
        assert Pending.get(unsafe.id).status == :open
      end
    end

    test "refuses non-owner actors, empty lists, and already-settled batches", %{project: project} do
      r1 = item!(:report, "Owner only report", %{}, project_id: project.id)

      assert {:error, :owner_only} =
               Pending.settle_batch([r1.id], "nope", actor: {:system, :test})

      assert Pending.get(r1.id).status == :open

      assert {:error, :empty} = Pending.settle_batch([], "empty")
      assert {:error, :empty} = Pending.settle_batch(["not-a-uuid"], "bad")

      assert {:ok, _} = Pending.settle(:owner, r1.id, "already done")
      assert {:error, :nothing_to_settle} = Pending.settle_batch([r1.id], "again")
    end
  end

  describe "Attention.batch_thumbs_up/1 and batch_ack/1 and batch_clear_stale/2" do
    @tag spec: "ontic.attention.safe_batch_triage"
    test "batch_thumbs_up confirms report facts and settles reports + digests under one Undo change_id",
         %{project: project} do
      f1 = unreviewed_fact!(project, "ships monday")
      f2 = unreviewed_fact!(project, "zero regressions")

      r1 = item!(:report, "Report A", %{"fact_ids" => [f1.id]}, project_id: project.id)
      r2 = item!(:report, "Report B", %{"fact_ids" => [f2.id]}, project_id: project.id)
      d1 = item!(:digest, "Digest C", %{}, project_id: project.id)

      assert {:ok, %{change_id: change_id, count: 3, confirmed: 2}} =
               Attention.batch_thumbs_up([r1.id, r2.id, d1.id])

      assert Repo.get!(Fact, f1.id).review == :confirmed
      assert Repo.get!(Fact, f2.id).review == :confirmed

      for id <- [r1.id, r2.id, d1.id] do
        assert Pending.get(id).status == :settled
        assert Pending.get(id).settled_change_id == change_id
      end

      assert :ok = Attention.undo(change_id)

      assert Repo.get!(Fact, f1.id).review == :unreviewed
      assert Repo.get!(Fact, f2.id).review == :unreviewed

      for id <- [r1.id, r2.id, d1.id] do
        assert Pending.get(id).status == :open
        assert is_nil(Pending.get(id).settled_change_id)
      end
    end

    @tag spec: "ontic.attention.safe_batch_triage"
    test "batch_thumbs_up and batch_ack strictly refuse irreversible and decision rows", %{
      project: project,
      agent: agent
    } do
      session = session!(agent, %{status: :waiting})
      safe_report = item!(:report, "Safe report", %{}, project_id: project.id)
      safe_note = item!(:unguarded_session, "Safe notice", %{}, project_id: project.id)

      {:ok, hold} =
        Holds.open_ask(
          %{agent_id: session.agent_id, session_id: session.id, project_id: session.project_id},
          %{
            tool: "Bash",
            command: "git push",
            input: %{"command" => "git push"},
            tool_use_id: "tu-batch-1",
            cwd: "/tmp"
          },
          "req-batch-1",
          ["allow_once", "deny"],
          nil
        )

      forbidden_rows = [
        %Row{id: "d-1", group: :sign_off, kind: :draft, source: :ontic, title: "Draft"},
        %Row{id: "t-1", group: :sign_off, kind: :tool_hold, source: :ontic, title: "Tool hold"},
        %Row{
          id: "a-1",
          group: :allow,
          kind: :ask,
          source: :ontic,
          title: "Ask",
          data: %{hold: hold}
        },
        %Row{id: "c-1", group: :sign_off, kind: :card, source: :mcpd, title: "mcpd card"},
        %Row{
          id: "x-1",
          group: :allow,
          kind: :cross_domain,
          source: :ontic,
          title: "Cross domain"
        },
        %Row{
          id: "f-1",
          group: :decide,
          kind: :field_change,
          source: :ontic,
          title: "Field change"
        },
        %Row{
          id: "p-1",
          group: :thumbs_up,
          kind: :report,
          source: :peer,
          title: "Remote report",
          data: %{instance: "annex"}
        }
      ]

      report_row = %Row{
        id: "item-#{safe_report.id}",
        group: :thumbs_up,
        kind: :report,
        source: :ontic,
        title: safe_report.summary,
        data: %{item: safe_report}
      }

      note_row = %Row{
        id: "item-#{safe_note.id}",
        group: :decide,
        kind: :note,
        source: :ontic,
        title: safe_note.summary,
        data: %{item: safe_note}
      }

      for bad <- forbidden_rows do
        assert {:error, :unsafe_item} = Attention.batch_thumbs_up([report_row, bad])
        assert {:error, :unsafe_item} = Attention.batch_ack([note_row, bad])
      end

      # Also verify batch_candidates filters out all forbidden rows
      candidates = Attention.batch_candidates([report_row, note_row | forbidden_rows])
      assert Enum.map(candidates.thumbs_up, & &1.id) == [report_row.id]
      assert Enum.map(candidates.ack, & &1.id) == [note_row.id]

      assert Pending.get(safe_report.id).status == :open
      assert Pending.get(safe_note.id).status == :open
      assert Holds.get(hold.ref).status == :pending
    end

    test "batch_ack marks bw, slack, quota, and safe notice rows handled in one change", %{
      project: project,
      agent: agent,
      u: u
    } do
      ended = session!(agent, %{status: :ended, end_reason: :quota, ended_at: DateTime.utc_now()})
      note = item!(:protocol_drift, "Protocol drift notice", %{}, project_id: project.id)

      rows = [
        %Row{
          id: "bw-test-#{u}",
          group: :decide,
          kind: :bw,
          source: :bw,
          title: "Ticket",
          data: %{ticket: %{key: "/tmp/board-#{u}::bw-1", marker: "m1"}}
        },
        %Row{
          id: "slack-test-#{u}",
          group: :slack,
          kind: :slack,
          source: :slack,
          title: "DM",
          data: %{conversation: %{id: "D#{u}", marker: "1765184400.000100"}}
        },
        %Row{
          id: "quota-#{ended.id}",
          group: :retry,
          kind: :quota,
          source: :sessions,
          title: "Quota",
          data: %{session: ended}
        },
        %Row{
          id: "item-#{note.id}",
          group: :decide,
          kind: :note,
          source: :ontic,
          title: note.summary,
          data: %{item: note}
        }
      ]

      assert {:ok, %{change_id: change_id, count: 4, acked: 3, settled: 1, undoable?: false}} =
               Attention.batch_ack(rows)

      assert is_binary(change_id)
      acks = Ack.by_key()
      assert Ack.settles?(acks, :bw, "/tmp/board-#{u}::bw-1", "m1")
      assert Ack.settles?(acks, :slack, "D#{u}", "1765184400.000100")
      assert Repo.get_by(QuotaAck, key: QuotaAck.turn_key(ended.id))
      assert Pending.get(note.id).status == :settled
    end

    test "batch_ack on safe notice items alone is undoable under one change_id", %{
      project: project
    } do
      n1 = item!(:unguarded_session, "Notice A", %{}, project_id: project.id)
      n2 = item!(:message_loop, "Notice B", %{}, project_id: project.id)

      rows =
        for item <- [n1, n2] do
          %Row{
            id: "item-#{item.id}",
            group: :decide,
            kind: :note,
            source: :ontic,
            title: item.summary,
            data: %{item: item}
          }
        end

      assert {:ok, %{change_id: change_id, count: 2, undoable?: true}} = Attention.batch_ack(rows)
      assert Pending.get(n1.id).status == :settled
      assert Pending.get(n2.id).status == :settled

      assert :ok = Attention.undo(change_id)
      assert Pending.get(n1.id).status == :open
      assert Pending.get(n2.id).status == :open
    end

    test "batch_clear_stale clears >3d safe items without confirming facts and refuses fresh or unsafe items",
         %{project: project} do
      now = DateTime.utc_now()
      old = DateTime.add(now, -5, :day)
      fresh = DateTime.add(now, -1, :day)

      fact = unreviewed_fact!(project, "stays unreviewed on stale clear")

      old_report =
        item!(:report, "Stale report", %{"fact_ids" => [fact.id]},
          project_id: project.id,
          at: old
        )

      old_note = item!(:unguarded_session, "Stale note", %{}, project_id: project.id, at: old)
      fresh_report = item!(:report, "Fresh report", %{}, project_id: project.id, at: fresh)
      old_conflict = item!(:conflict, "Stale conflict", %{}, project_id: project.id, at: old)

      to_row = fn item, kind ->
        %Row{
          id: "item-#{item.id}",
          group: :decide,
          kind: kind,
          source: :ontic,
          title: item.summary,
          at: item.inserted_at,
          data: %{item: item}
        }
      end

      old_report_row = to_row.(old_report, :report)
      old_note_row = to_row.(old_note, :note)
      fresh_row = to_row.(fresh_report, :report)
      conflict_row = to_row.(old_conflict, :conflict)

      assert {:error, :unsafe_item} =
               Attention.batch_clear_stale([old_report_row, fresh_row], now: now)

      assert {:error, :unsafe_item} =
               Attention.batch_clear_stale([old_report_row, conflict_row], now: now)

      assert {:ok, %{change_id: change_id, count: 2}} =
               Attention.batch_clear_stale([old_report_row, old_note_row], now: now)

      assert Pending.get(old_report.id).status == :settled
      assert Pending.get(old_note.id).status == :settled
      # Clearing stale items never silently confirms unreviewed facts.
      assert Repo.get!(Fact, fact.id).review == :unreviewed

      assert :ok = Attention.undo(change_id)
      assert Pending.get(old_report.id).status == :open
      assert Pending.get(old_note.id).status == :open
    end
  end

  describe "Attention.live_operations/1" do
    @tag spec: "ontic.attention.live_operations_strip"
    test "aggregates working PMs, active flows, local+remote workers, watched PRs, active watches, and 4-machine fleet",
         %{project: project, agent: agent, u: u} do
      now = DateTime.utc_now()
      soonest = DateTime.add(now, 180, :second)
      later = DateTime.add(now, 900, :second)

      # 1 working PM chat session + 1 idle chat session
      _working_pm = session!(agent, %{status: :running, domain: :work})
      _idle_pm = session!(agent, %{status: :idle, domain: :work})

      # 2 active flows (queued + running) + 1 completed flow (must not count)
      for {status, title} <- [
            {:running, "Flow running #{u}"},
            {:queued, "Flow queued #{u}"},
            {:completed, "Flow done #{u}"}
          ] do
        Repo.insert!(%FlowRun{
          project_id: project.id,
          domain: :work,
          title: title,
          mode: :parallel,
          status: status
        })
      end

      # 1 local active worker
      worker_ref = "bw-live-#{u}"

      {:ok, _} =
        Ledger.transact(:owner, "Insert worker for live_ops test", fn _ ->
          {:ok,
           Repo.insert!(%Worker{
             ticket_ref: worker_ref,
             title: "Live worker #{u}",
             repo: "org/ops-#{u}",
             project_id: project.id,
             status: :starting,
             domain: :work,
             mode: :ticket
           })}
        end)

      # 2 local PR watches (1 passing, 1 failing) + 1 closed (must not count)
      Repo.insert!(%PrWatch{
        repo_slug: "org/app-#{u}",
        pr_number: 101,
        domain: :work,
        target_kind: :agent,
        target_ref: agent.id,
        status: :active,
        checks_state: :success,
        expires_at: later
      })

      Repo.insert!(%PrWatch{
        repo_slug: "org/app-#{u}",
        pr_number: 102,
        domain: :work,
        target_kind: :agent,
        target_ref: agent.id,
        status: :active,
        checks_state: :failure,
        expires_at: later
      })

      Repo.insert!(%PrWatch{
        repo_slug: "org/app-#{u}",
        pr_number: 103,
        domain: :work,
        target_kind: :agent,
        target_ref: agent.id,
        status: :closed,
        expires_at: later
      })

      # 2 active watches with distinct next_run_at
      Repo.insert!(%Watch{
        domain: :work,
        kind: :interval,
        status: :active,
        target_type: :agent,
        target_id: agent.id,
        project_id: project.id,
        interval_seconds: 300,
        next_run_at: later,
        expires_at: DateTime.add(now, 3600),
        label: "Later watch #{u}"
      })

      Repo.insert!(%Watch{
        domain: :work,
        kind: :interval,
        status: :active,
        target_type: :agent,
        target_id: agent.id,
        project_id: project.id,
        interval_seconds: 180,
        next_run_at: soonest,
        expires_at: DateTime.add(now, 3600),
        label: "Soonest watch #{u}"
      })

      # 3 peer hosts for a 4-machine fleet (local + annex + sparebox + minibox)
      peers = [
        %{
          name: "annex",
          enabled: true,
          status: :online,
          allowed_domains: [:work],
          last_seen_at: now,
          snapshot: %{
            "agents" => [%{"slug" => "annex-pm", "name" => "Annex PM", "presence" => "working"}],
            "workers" => [
              %{"ref" => "rm-1", "title" => "Remote worker 1", "state" => "running"},
              %{"ref" => "rm-2", "title" => "Remote worker 2", "state" => "queued"}
            ],
            "flows" => [%{"id" => "fl-1", "status" => "running", "domain" => "work"}],
            "pr_watches" => [
              %{
                "id" => "pr-rem-1",
                "repo_slug" => "org/remote",
                "pr_number" => 7,
                "status" => "active",
                "checks_state" => "failure",
                "required_failed" => 1
              }
            ]
          }
        },
        %{
          name: "sparebox",
          enabled: true,
          status: :degraded,
          allowed_domains: [:work, :personal],
          last_seen_at: now,
          snapshot: %{}
        },
        %{
          name: "minibox",
          enabled: true,
          status: :offline,
          allowed_domains: [:personal],
          last_seen_at: DateTime.add(now, -600, :second),
          snapshot: %{}
        }
      ]

      ops = Attention.live_operations(now: now, peers: peers)

      refute ops.quiet?
      assert ops.working_pms.local >= 1
      assert ops.working_pms.remote == 1
      assert ops.working_pms.count == ops.working_pms.local + 1

      assert ops.active_flows.running >= 1
      assert ops.active_flows.queued >= 1
      assert ops.active_flows.remote == 1
      assert ops.active_flows.count == ops.active_flows.local + 1

      assert ops.running_workers.local >= 1
      assert ops.running_workers.remote == 2
      assert ops.running_workers.count == ops.running_workers.local + 2

      assert ops.watched_prs.local >= 2
      assert ops.watched_prs.remote == 1
      assert ops.watched_prs.failing >= 2

      assert ops.active_watches.count >= 2
      assert ops.active_watches.next_wake_at == soonest

      assert length(ops.hosts) == 4
      [local | peer_hosts] = ops.hosts
      assert local.local?
      assert local.status == :online
      assert local.path == "/instances?tab=machines"

      by_name = Map.new(peer_hosts, &{&1.name, &1})
      assert by_name["annex"].status == :online
      assert by_name["annex"].workers == 2
      assert by_name["annex"].flows == 1
      assert by_name["annex"].path == "/instances?tab=machines&item=annex"

      assert by_name["sparebox"].status == :degraded
      assert by_name["sparebox"].workers == 0
      assert by_name["sparebox"].path == "/instances?tab=machines&item=sparebox"

      assert by_name["minibox"].status == :offline
      assert by_name["minibox"].workers == 0
      assert by_name["minibox"].path == "/instances?tab=machines&item=minibox"

      # Personal focus filters out work-only operations
      personal = Attention.live_operations(now: now, peers: peers, focus: :personal)
      assert personal.working_pms.remote == 0
      assert personal.running_workers.remote == 0
    end
  end
end
