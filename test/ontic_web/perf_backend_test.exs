defmodule OnticWeb.PerfBackendTest do
  use Ontic.DataCase, async: true

  @moduletag :web_pages

  alias Ontic.{Agents, Ledger, Ontology, Projects, Repo, Schedules, Spaces, Threads, ToolsHelpers}
  alias Ontic.Agents.Presence
  alias Ontic.Attention.Row
  alias Ontic.Ontology.Timeline
  alias Ontic.Pending.Item
  alias Ontic.PrWatcher.Watch, as: PrWatch
  alias Ontic.Schedules.{Run, Schedule}
  alias Ontic.Watches.Watch
  alias Ontic.Workers.Worker
  alias OnticWeb.{DomainFocus, PrWatchView, ThreadGuard}

  defp count_repo_queries(fun) do
    handler_id = "perf-backend-qcount-#{System.unique_integer([:positive])}"
    counter = :counters.new(1, [])
    caller = self()

    :telemetry.attach(
      handler_id,
      [:ontic, :repo, :query],
      fn _event, _measurements, _metadata, {pid, ref} ->
        if self() == pid or pid in Process.get(:"$callers", []) do
          :counters.add(ref, 1, 1)
        end
      end,
      {caller, counter}
    )

    try do
      result = fun.()
      {result, :counters.get(counter, 1)}
    after
      :telemetry.detach(handler_id)
    end
  end

  defp fresh_project!(domain) do
    u = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(:owner, %{name: "Perf #{u}", slug: "perf-#{u}", domain: domain})

    {:ok, pm} = Ontic.Projects.Lead.ensure(:owner, project)
    {Repo.reload!(project), pm}
  end

  @indexes if Application.compile_env(:ontic, :db, :postgres) == :sqlite,
             do: "SELECT name FROM sqlite_schema WHERE type = 'index'",
             else: "SELECT indexname FROM pg_indexes WHERE schemaname = 'public'"

  test "all 20 performance indexes exist" do
    expected = ~w(
      schedules_active_thread_idx
      watches_live_target_idx
      watches_live_order_idx
      threads_open_agent_order_idx
      facts_standing_recent_idx
      facts_subject_standing_recent_idx
      nodes_active_kind_domain_name_idx
      sources_gone_non_turn_idx
      change_rows_project_table_at_idx
      change_rows_table_row_at_idx
      pending_items_open_kind_idx
      workers_unstopped_project_idx
      workers_unstopped_starter_idx
      pr_watches_active_target_idx
      pr_watches_live_recent_idx
      pr_watches_errored_idx
      flow_runs_active_idx
      flow_runs_parent_thread_recent_idx
      pm_commitments_failed_idx
      holds_pending_agent_idx
    )

    %{rows: rows} = Repo.query!(@indexes)
    found = rows |> List.flatten() |> MapSet.new()

    for name <- expected do
      assert MapSet.member?(found, name), "missing index #{name}"
    end
  end

  test "DomainFocus.waiting_by/1 collapses DB reads to 1 single-pass query and preserves space counts" do
    on_exit(fn -> Spaces.forget_for_test() end)

    {work_proj, work_pm} = fresh_project!(:work)
    {pers_proj, pers_pm} = fresh_project!(:personal)
    {:ok, space} = Spaces.create(:personal, "Garden #{System.unique_integer([:positive])}")
    {:ok, _} = Spaces.move_project(pers_proj.id, space.id)

    work_sess = ToolsHelpers.session!(work_pm, %{project_id: work_proj.id, domain: :work})
    pers_sess = ToolsHelpers.session!(pers_pm, %{project_id: pers_proj.id, domain: :personal})

    work_row = %Row{
      id: "work-item",
      group: :decide,
      kind: :report,
      source: :ontic,
      title: "Work report",
      data: %{
        item: %{
          project_id: work_proj.id,
          agent_id: work_pm.id,
          refs: %{"session_id" => work_sess.id}
        }
      }
    }

    pers_row = %Row{
      id: "pers-hold",
      group: :allow,
      kind: :ask,
      source: :ontic,
      title: "Personal ask",
      data: %{
        hold: %{
          kind: :ask,
          project_id: pers_proj.id,
          agent_id: pers_pm.id,
          session_id: pers_sess.id
        }
      }
    }

    global_row = %Row{
      id: "slack-dm",
      group: :slack,
      kind: :slack,
      source: :slack,
      title: "DM",
      data: %{conversation: %{id: "D1"}}
    }

    # Empty list and rows with no DB references pay zero queries.
    assert {%{}, 0} = count_repo_queries(fn -> DomainFocus.waiting_by([]) end)

    {global_counts, q_global} = count_repo_queries(fn -> DomainFocus.waiting_by([global_row]) end)
    assert q_global == 0
    assert global_counts[:all] == 1
    assert global_counts[:everywhere] == 1

    # Mixed project/session/agent/global rows run in a SINGLE SQL query.
    {counts, q_count} =
      count_repo_queries(fn -> DomainFocus.waiting_by([work_row, pers_row, global_row]) end)

    assert q_count == 1
    assert counts[:all] == 3
    assert counts[:work] == 2
    assert counts[:personal] == 2
    assert counts[{:space, space.slug}] == 2
    assert counts[:everywhere] == 1

    # Reusing a prebuilt lookup pays zero SQL queries.
    lookup = DomainFocus.lookup(sessions: [work_sess.id, pers_sess.id])

    {reused, q_reused} =
      count_repo_queries(fn ->
        DomainFocus.waiting_by([work_row, pers_row, global_row], lookup: lookup)
      end)

    assert q_reused == 0
    assert reused == counts
  end

  # Postgres keeps one plan for any values once a statement has run a few times on a
  # connection, and that plan can be a hundred times slower than the first ones were.
  if Application.compile_env(:ontic, :db, :postgres) == :postgres do
    import Ecto.Query, only: [from: 2]
    alias Ontic.Sessions.Turn

    @tag timeout: 180_000
    test "Presence.threads/1 stays fast with hundreds of unread threads, however often it is read" do
      {project, _pm} = fresh_project!(:work)
      many_unread_threads!(project, 900, 60)
      for table <- ~w(threads sessions turns), do: Repo.query!("ANALYZE #{table}")

      read = fn -> Agents.list() |> Presence.threads() |> length() end
      for _first <- 1..5, do: assert(read.() >= 900)

      # The bad plan slows every later read, a busy machine only some.
      {ms, query} = Enum.min(for _later <- 1..3, do: slowest_repo_query(read))
      assert ms < 1_000, "#{ms} ms: #{String.slice(query, 0, 300)}"
    end

    defp many_unread_threads!(project, threads, turns) do
      {:ok, thread} = Threads.create(project, %{title: "Crate"}, by: :owner)
      attrs = %{thread_id: thread.id, project_id: project.id, status: :ended, end_reason: :idle}
      session = thread.agent_id |> Agents.get() |> ToolsHelpers.session!(attrs)
      turn = Repo.one!(from t in Turn, where: t.session_id == ^session.id)
      now = DateTime.utc_now()

      ids = for _ <- 1..threads, do: {Ecto.UUID.generate(), Ecto.UUID.generate()}
      insert_copies!(thread, for({id, _session} <- ids, do: %{id: id}))
      insert_copies!(session, for({id, session} <- ids, do: %{id: session, thread_id: id}))

      # Work that is not in the list. With it Postgres expects few turns for any one session.
      others = for _ <- 1..(threads * 6), do: Ecto.UUID.generate()
      other = %{session | kind: :worker, thread_id: nil}
      insert_copies!(other, for(id <- others, do: %{id: id}))

      talks = for({_id, session} <- ids, do: {session, turns}) ++ for(id <- others, do: {id, 10})

      insert_copies!(
        turn,
        for {session, turns} <- talks, n <- 1..turns do
          at = DateTime.add(now, n - turns, :minute)
          %{id: Ecto.UUID.generate(), session_id: session, seq: n, started_at: at, ended_at: at}
        end
      )
    end

    defp insert_copies!(%schema{} = record, changes) do
      row = Map.take(record, schema.__schema__(:fields))

      for chunk <- Enum.chunk_every(changes, 500),
          do: Repo.insert_all(schema, Enum.map(chunk, &Map.merge(row, &1)))
    end

    defp slowest_repo_query(fun) do
      handler_id = "perf-backend-slowest-#{System.unique_integer([:positive])}"
      caller = self()

      :telemetry.attach(
        handler_id,
        [:ontic, :repo, :query],
        fn _event, %{query_time: time}, %{query: query}, pid ->
          if self() == pid or pid in Process.get(:"$callers", []) do
            send(pid, {handler_id, System.convert_time_unit(time, :native, :millisecond), query})
          end
        end,
        caller
      )

      fun.()
      :telemetry.detach(handler_id)
      Enum.max(times(handler_id))
    end

    defp times(id) do
      receive do
        {^id, ms, query} -> [{ms, query} | times(id)]
      after
        0 -> []
      end
    end
  end

  test "Presence.threads/1 aggregates agent, thread, and worker guard counts and thread move asks accurately" do
    {project, pm} = fresh_project!(:work)
    {:ok, thread} = Threads.create(project, %{title: "Guard check"}, by: :owner)
    now = DateTime.utc_now()

    Repo.insert!(%Watch{
      project_id: project.id,
      domain: :work,
      kind: :interval,
      status: :active,
      target_type: :agent,
      target_id: pm.id,
      created_by_agent_id: pm.id,
      label: "PM watch",
      interval_seconds: 300,
      next_run_at: DateTime.add(now, 300)
    })

    Repo.insert!(%PrWatch{
      repo_slug: "org/repo",
      pr_number: System.unique_integer([:positive]),
      domain: :work,
      target_kind: :thread,
      target_ref: thread.id,
      status: :active,
      expires_at: DateTime.add(now, 3600)
    })

    Repo.insert!(%Schedule{
      name: "Thread sweep #{System.unique_integer([:positive])}",
      prompt: "Check status",
      agent_id: pm.id,
      project_id: project.id,
      thread_id: thread.id,
      domain: :work,
      cron: "0 9 * * *",
      enabled: true
    })

    {:ok, _} =
      Ledger.transact({:system, :test}, "Move ask", fn _ ->
        {:ok,
         Repo.insert!(%Item{
           kind: :thread_move,
           status: :open,
           summary: "Move thread",
           project_id: project.id,
           agent_id: pm.id,
           refs: %{"thread_id" => thread.id}
         })}
      end)

    rows = Presence.threads(Agents.list())
    pm_row = Enum.find(rows, &(&1.key == {:chat, pm.id}))
    thread_row = Enum.find(rows, &(&1.key == {:thread, thread.id}))

    assert pm_row.guard_count == 1
    assert %{active_watches: 1, paused_watches: 0, next_run_at: %DateTime{}} = pm_row.guard
    assert thread_row.guard_count == 2
    assert %{pr_watches: 1, routines: 1, next_run_at: nil} = thread_row.guard
    assert thread_row.waiting == 1
  end

  test "Ontology batched missing_origins_for/2, attach_source_gone/2, and SQL GROUP BY counts work in 1 pass" do
    {work_proj, _pm} = fresh_project!(:work)
    {pers_proj, _pm2} = fresh_project!(:personal)

    {:ok, person_a} =
      Ontology.create_node(:owner, %{
        project_id: work_proj.id,
        kind: :person,
        name: "Ada #{System.unique_integer([:positive])}"
      })

    {:ok, person_b} =
      Ontology.create_node(:owner, %{
        project_id: work_proj.id,
        kind: :person,
        name: "Grace #{System.unique_integer([:positive])}"
      })

    {:ok, decision} =
      Ontology.create_node(:owner, %{
        project_id: work_proj.id,
        kind: :decision,
        name: "Use CTE #{System.unique_integer([:positive])}"
      })

    src_gone = %{
      kind: :manual,
      locator: %{"doc" => "gone-#{System.unique_integer([:positive])}"},
      project_id: work_proj.id,
      title: "Gone doc"
    }

    src_live = %{
      kind: :manual,
      locator: %{"doc" => "live-#{System.unique_integer([:positive])}"},
      project_id: work_proj.id,
      title: "Live doc"
    }

    src_pers = %{
      kind: :manual,
      locator: %{"doc" => "pers-#{System.unique_integer([:positive])}"},
      project_id: pers_proj.id,
      title: "Personal doc"
    }

    {:ok, %{fact: f_gone}} =
      Ontology.assert(:owner, %{
        project_id: work_proj.id,
        subject_id: person_a.id,
        predicate: "note",
        value: "Only gone source",
        sources: [src_gone]
      })

    {:ok, %{fact: f_mixed}} =
      Ontology.assert(:owner, %{
        project_id: work_proj.id,
        subject_id: person_a.id,
        predicate: "relates_to",
        object_id: person_b.id,
        sources: [src_gone, src_live]
      })

    {:ok, %{fact: f_pers_gone}} =
      Ontology.assert(:owner, %{
        project_id: work_proj.id,
        subject_id: decision.id,
        predicate: "note",
        value: "Personal origin only",
        sources: [src_pers]
      })

    # Mark src_gone and src_pers gone_at in Postgres.
    {:ok, %{sources: [%{source: s_gone}]}} = Ontology.explain(f_gone.ref, as: :owner)
    {:ok, %{sources: [%{source: s_pers}]}} = Ontology.explain(f_pers_gone.ref, as: :owner)

    now = DateTime.utc_now()
    later = DateTime.add(now, 2 * 86_400, :second)
    {:ok, _} = Ontology.source_gone(s_gone.id, :not_found, :owner, at: now, domain: :work)
    {:ok, _} = Ontology.source_gone(s_gone.id, :not_found, :owner, at: later, domain: :work)
    {:ok, _} = Ontology.source_gone(s_pers.id, :not_found, :owner, at: now, domain: :personal)
    {:ok, _} = Ontology.source_gone(s_pers.id, :not_found, :owner, at: later, domain: :personal)

    # Single batched SQL query for missing_origins_for/2.
    {gone_all, q_all} =
      count_repo_queries(fn ->
        Ontology.missing_origins_for([f_gone.id, f_mixed.id, f_pers_gone.id], true)
      end)

    assert q_all == 1
    assert MapSet.member?(gone_all, f_gone.id)
    refute MapSet.member?(gone_all, f_mixed.id)
    assert MapSet.member?(gone_all, f_pers_gone.id)

    # Work-only visibility excludes personal-only gone source.
    gone_work = Ontology.missing_origins_for([f_gone.id, f_mixed.id, f_pers_gone.id], false)
    assert MapSet.member?(gone_work, f_gone.id)
    refute MapSet.member?(gone_work, f_pers_gone.id)

    attached = Ontology.attach_source_gone([f_gone, f_mixed], true)
    assert Enum.map(attached, & &1.source_gone) == [true, false]

    # SQL GROUP BY count helpers for People & Decisions tabs.
    {node_counts, q_nodes} =
      count_repo_queries(fn ->
        Ontology.standing_fact_counts_for_nodes([person_a.id, person_b.id])
      end)

    assert q_nodes == 1
    assert node_counts[person_a.id] == 2
    assert node_counts[person_b.id] == 1

    {dec_counts, q_dec} =
      count_repo_queries(fn -> Ontology.decision_counts(project_id: work_proj.id) end)

    assert q_dec == 1
    assert dec_counts.total == 1
    assert dec_counts.by_project[work_proj.id] == 1

    {ppl_counts, q_ppl} =
      count_repo_queries(fn -> Ontology.people_counts(project_id: work_proj.id) end)

    assert q_ppl == 1
    assert ppl_counts.total == 2

    tabs = Ontology.memory_tab_counts(project_id: work_proj.id)
    assert tabs.facts == 3
    assert tabs.decisions == 1
    assert tabs.people == 2

    # /memory counts by domain too, "" for All.
    assert Ontology.memory_tab_counts(domain: "", project_id: work_proj.id) == tabs
    assert Ontology.people_counts(domain: "", project_id: work_proj.id).total == 2
    assert Ontology.memory_tab_counts(domain: :work, project_id: work_proj.id) == tabs
    assert Ontology.people_counts(domain: :work, project_id: work_proj.id).total == 2

    assert Ontology.memory_tab_counts(domain: :personal, project_id: work_proj.id) ==
             %{facts: 0, decisions: 0, people: 0}
  end

  test "Ontology.Timeline.page/2 uses single CTE query, detects first decisions, and pages cleanly" do
    {project, _pm} = fresh_project!(:work)

    {:ok, dec} =
      Ontology.create_node(:owner, %{
        project_id: project.id,
        kind: :decision,
        name: "Ship v4 #{System.unique_integer([:positive])}"
      })

    {:ok, %{fact: f1}} =
      Ontology.assert(:owner, %{
        project_id: project.id,
        subject_id: dec.id,
        predicate: "note",
        value: "Initial decision"
      })

    {:ok, %{fact: f2}} =
      Ontology.assert(:owner, %{
        project_id: project.id,
        subject_id: dec.id,
        predicate: "note",
        value: "Follow-up note"
      })

    {page1, q_count} =
      count_repo_queries(fn -> Timeline.page(project, limit: 1, last_visit_at: nil) end)

    # Single CTE writes query + actors lookup (at most 2 queries with explicit last_visit_at).
    assert q_count <= 2
    assert page1.before != nil
    refs1 = for %{fact: f} <- page1.entries, do: f.ref
    assert refs1 == [f2.ref]

    page2 = Timeline.page(project, limit: 1, before: page1.before, last_visit_at: nil)
    assert page2.before == nil

    assert [%{kind: :decision, fact: %{ref: ref}}] =
             Enum.reject(page2.entries, &(&1.kind == :month))

    assert ref == f1.ref
  end

  test "PrWatchView.load_board/4 supports include_details: false, pagination, and lazy load_detail/1" do
    {project, pm} = fresh_project!(:work)
    now = DateTime.utc_now()
    repo = "acme/perf-#{System.unique_integer([:positive])}"
    {:ok, project} = Projects.update(:owner, project, %{repo_key: repo})

    w1 =
      Repo.insert!(%PrWatch{
        repo_slug: repo,
        pr_number: 101,
        domain: :work,
        target_kind: :agent,
        target_ref: pm.id,
        status: :active,
        checks_state: :failure,
        mergeable: :mergeable,
        last_succeeded_at: now,
        state_changed_at: now,
        expires_at: DateTime.add(now, 3600),
        details: %{
          "title" => "Fix flaky checkout",
          "is_draft" => false,
          "merge_state" => "unstable",
          "required_failed" => 1,
          "required_passed" => 4,
          "checks_total" => 5,
          "checks" => [
            %{
              "name" => "ci/unit",
              "state" => "failure",
              "advisory" => false,
              "url" => "https://github.com/acme/perf/runs/1"
            }
          ]
        }
      })

    _w2 =
      Repo.insert!(%PrWatch{
        repo_slug: repo,
        pr_number: 102,
        domain: :work,
        target_kind: :agent,
        target_ref: pm.id,
        status: :active,
        checks_state: :success,
        mergeable: :mergeable,
        last_succeeded_at: now,
        state_changed_at: DateTime.add(now, -60, :second),
        expires_at: DateTime.add(now, 3600),
        details: %{
          "title" => "Ready PR",
          "is_draft" => false,
          "merge_state" => "clean",
          "required_failed" => 0,
          "required_pending" => 0,
          "required_passed" => 3,
          "unresolved_threads" => 0
        }
      })

    _ended =
      Repo.insert!(%PrWatch{
        repo_slug: repo,
        pr_number: 103,
        domain: :work,
        target_kind: :agent,
        target_ref: pm.id,
        status: :merged,
        state_changed_at: now,
        expires_at: DateTime.add(now, 3600),
        details: %{"title" => "Merged PR"}
      })

    filters = Map.put(PrWatchView.default_filters(), "project", project.slug)

    # Lightweight summary mode strips checks array in SQL while keeping bands/titles/counts intact.
    page1 =
      PrWatchView.load_board(:all, filters, now,
        include_details: false,
        include_ended: false,
        limit: 1
      )

    assert page1.details_loaded? == false
    assert page1.ended == []
    assert page1.has_more? == true
    assert page1.next_cursor != nil
    assert [group1] = page1.bands.attention
    assert group1.title == "Fix flaky checkout"
    assert group1.checks.failed_count == 1
    assert group1.checks.items == []
    assert group1.details_loaded? == false

    # Cursor pagination fetches the next PR cleanly.
    page2 =
      PrWatchView.load_board(:all, filters, now,
        include_details: false,
        include_ended: false,
        limit: 1,
        cursor: page1.next_cursor
      )

    assert page2.has_more? == false
    assert [group2] = page2.bands.ready
    assert group2.title == "Ready PR"

    # Lazy detail loader fetches full checks JSONB for the drawer.
    assert {:ok, detail} = PrWatchView.load_detail(w1.id)
    assert detail.group.details_loaded? == true
    assert [%{name: "ci/unit", state: "failure"}] = detail.checks.failed
    assert {:error, :not_found} = PrWatchView.load_detail("not-a-uuid")
    assert {:error, :not_found} = PrWatchView.load_detail(Ecto.UUID.generate())
  end

  test "ThreadGuard guard_counts/1, header_summary/1, SQL delegated_workers, and bounded project_work/3" do
    {project, pm} = fresh_project!(:work)
    now = DateTime.utc_now()
    worker_agent = Agents.get("worker")
    pm_session = ToolsHelpers.session!(pm, %{project_id: project.id, status: :idle})

    # Active watch + PR watch + failed routine
    Repo.insert!(%Watch{
      project_id: project.id,
      domain: :work,
      kind: :interval,
      status: :active,
      target_type: :agent,
      target_id: pm.id,
      created_by_agent_id: pm.id,
      label: "Monitor builds",
      interval_seconds: 300,
      next_run_at: DateTime.add(now, 300)
    })

    Repo.insert!(%PrWatch{
      repo_slug: "org/guard-#{System.unique_integer([:positive])}",
      pr_number: 7,
      domain: :work,
      target_kind: :agent,
      target_ref: pm.id,
      status: :active,
      expires_at: DateTime.add(now, 3600)
    })

    {:ok, sched} =
      Schedules.create(%{
        "name" => "Guard routine #{System.unique_integer([:positive])}",
        "prompt" => "Check queue",
        "agent_id" => pm.id,
        "project_id" => project.id,
        "cron" => "0 9 * * *"
      })

    Repo.insert!(%Run{
      schedule_id: sched.id,
      scheduled_for: now,
      trigger: :scheduled,
      status: :failed,
      message_id: "tg-fail-#{System.unique_integer([:positive])}",
      started_at: now,
      finished_at: now,
      error: "boom"
    })

    # One live delegated worker + two stopped historical workers (with large setup_log).
    ws =
      ToolsHelpers.session!(worker_agent, %{
        kind: :worker,
        ticket_ref: "tg-live-#{System.unique_integer([:positive])}",
        project_id: project.id,
        parent_session_id: pm_session.id,
        status: :running
      })

    {:ok, _} =
      Ledger.transact({:system, :test}, "Seed workers", fn _ ->
        Repo.insert!(%Worker{
          ticket_ref: ws.ticket_ref,
          title: "Live worker",
          board: "/tmp/b",
          repo: "/tmp/b",
          project_id: project.id,
          status: :started,
          # Its own change merged, and it goes on (ontic.workers.over_by_owner).
          stage: :merged,
          merged_at: now,
          session_id: ws.id,
          started_by_agent_id: pm.id,
          started_by_session_id: pm_session.id,
          setup_log: String.duplicate("x", 4000)
        })

        for i <- 1..3 do
          Repo.insert!(%Worker{
            ticket_ref: "tg-old-#{i}-#{System.unique_integer([:positive])}",
            title: "Old worker #{i}",
            board: "/tmp/b",
            repo: "/tmp/b",
            project_id: project.id,
            status: :started,
            stage: :merged,
            stopped_at: DateTime.add(now, -i * 60, :second),
            started_by_agent_id: pm.id,
            setup_log: String.duplicate("y", 4000)
          })
        end

        {:ok, :seeded}
      end)

    thread = %{kind: :chat, key: {:chat, pm.id}, agent: pm, project: project, record: nil}

    # Lightweight guard_counts/1 runs in 1 SQL query and matches full guard_summary/1.
    {counts, q_counts} = count_repo_queries(fn -> ThreadGuard.guard_counts(thread) end)
    assert q_counts == 1
    assert counts.counts_only? == true
    assert counts.active_watches == 1
    assert counts.pr_watches == 1
    assert counts.routines == 1
    assert counts.failed_routines == 1
    assert counts.delegated_workers == 1
    assert counts.total == 3
    assert counts.watches == []

    full = ThreadGuard.guard_summary(thread)
    assert counts.active_watches == full.active_watches
    assert counts.pr_watches == full.pr_watches
    assert counts.routines == full.routines
    assert counts.failed_routines == full.failed_routines
    assert counts.total == full.total

    # header_summary/1 runs in <= 2 SQL queries.
    {hdr, q_hdr} = count_repo_queries(fn -> ThreadGuard.header_summary(thread) end)
    assert q_hdr <= 2
    assert hdr.has_guards? == true
    assert hdr.delegated_workers == 1

    # delegated_workers/1 filters in SQL, returns only active worker, and omits setup_log.
    [live_view] = ThreadGuard.delegated_workers(thread)
    assert live_view.worker.ticket_ref == ws.ticket_ref
    assert live_view.worker.setup_log == nil

    # project_work/3 respects limit & strips setup_log / PR check details when asked.
    work =
      ThreadGuard.project_work(project, pm,
        limit: 2,
        recent_workers_limit: 2,
        include_details: false
      )

    assert length(work.active_workers) == 1
    assert hd(work.active_workers).worker.setup_log == nil
    assert length(work.recent_workers) == 2
    assert Enum.all?(work.recent_workers, &is_nil(&1.worker.setup_log))
    refute Enum.any?(work.recent_workers, &(&1.worker.ticket_ref == ws.ticket_ref))
    assert Enum.all?(work.pr_groups, &(&1.details_loaded? == false))
  end

  test "PrWatchView.load_eligible_targets caps and projects targets while preserving selected_target" do
    {project, pm} = fresh_project!(:work)
    u = System.unique_integer([:positive])

    threads =
      for i <- 1..35 do
        {:ok, t} = Threads.create(project, %{title: "Watch Target Thread #{u}-#{i}"}, by: :owner)
        t
      end

    oldest_thread = hd(threads)

    {:ok, _} =
      Ledger.transact({:system, :test}, "Insert 25 active workers for target cap test", fn _ ->
        for i <- 1..25 do
          Repo.insert!(%Worker{
            ticket_ref: "wt-cap-#{u}-#{i}",
            title: "Worker #{i}",
            board: "perf",
            repo: "/tmp/perf",
            domain: :work,
            status: :queued,
            project_id: project.id,
            started_by_agent_id: pm.id
          })
        end

        {:ok, :inserted}
      end)

    targets =
      PrWatchView.load_eligible_targets(:work, :all, nil,
        selected_target: "thread:#{oldest_thread.id}"
      )

    by_kind = Enum.group_by(targets, & &1.target_kind)
    assert length(Map.get(by_kind, :agent, [])) <= 25
    assert length(Map.get(by_kind, :thread, [])) <= 30
    assert length(Map.get(by_kind, :worker, [])) <= 20
    assert Enum.any?(targets, &(&1.value == "thread:#{oldest_thread.id}"))

    # Projected target maps carry only minimal UI fields (no unused :search or :domain).
    for opt <- targets do
      assert Map.keys(opt) |> Enum.sort() == [:kind_label, :label, :mark, :target_kind, :value]
    end
  end

  test "Ontology batched needs_review_for/1, attach_needs_review/1, with_needs_review/1, and ProjectLive.Facts.stats/1 avoid correlated scans" do
    {project, _pm} = fresh_project!(:work)
    u = System.unique_integer([:positive])

    {:ok, subj} =
      Ontology.create_node(:owner, %{kind: "note", name: "Subj #{u}", project_id: project.id})

    {:ok, dec} =
      Ontology.create_node(:owner, %{kind: "decision", name: "Dec #{u}", project_id: project.id})

    {:ok, %{fact: premise}} =
      Ontology.assert(:owner, %{
        subject_id: subj.id,
        predicate: "note",
        value: "Initial premise #{u}",
        project_id: project.id
      })

    {:ok, %{fact: derived}} =
      Ontology.assert(:owner, %{
        subject_id: dec.id,
        predicate: "note",
        value: "Derived plan #{u}",
        project_id: project.id,
        derived_from: [premise.ref]
      })

    {:ok, %{fact: standalone}} =
      Ontology.assert(:owner, %{
        subject_id: subj.id,
        predicate: "note",
        value: "Standalone #{u}",
        project_id: project.id
      })

    # Retiring premise marks derived as needs_review: true, standalone stays false.
    {:ok, _} = Ontology.retract(:owner, premise.id, "Premise changed")

    flagged = Ontology.needs_review_for([derived.id, standalone.id])
    assert MapSet.member?(flagged, derived.id)
    refute MapSet.member?(flagged, standalone.id)

    [attached_derived, attached_standalone] = Ontology.attach_needs_review([derived, standalone])
    assert attached_derived.needs_review == true
    assert attached_standalone.needs_review == false

    stats = OnticWeb.ProjectLive.Facts.stats(project)
    assert stats["total"] >= 2
    assert stats["unreviewed"] >= 1
  end
end
