defmodule OnticWeb.UITrustTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.{Agents, FakeHarness, Projects, Repo}
  alias Ontic.Attention.Row
  alias Ontic.Holds.Hold
  alias Ontic.PrWatcher.Watch, as: PrWatch
  alias Ontic.Watches.Watch
  alias OnticWeb.ObjectComponents
  alias OnticWeb.Components.ThreadTrustComponents

  setup :register_and_log_in_owner

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    Ontic.ToolsHelpers.seed!()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    %{project_and_agent: project_and_agent!()}
  end

  defp project_and_agent! do
    u = System.unique_integer([:positive])
    pm = Agents.current_version(Agents.get("triage-pm"))

    {:ok, project} =
      Projects.create(:owner, %{name: "Trust #{u}", slug: "trust-#{u}", domain: :work})

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "trust-#{u}",
        name: "Trust #{u} PM",
        kind: :chat,
        project_id: project.id,
        harness: pm.harness,
        model: pm.model,
        profile: pm.profile,
        permission: pm.permission,
        tools: pm.tools
      })

    {:ok, project} = Projects.update(:owner, project, %{lead_agent_id: agent.id})
    {project, agent}
  end

  defp watch!(agent_id, project_id, attrs) do
    now = DateTime.utc_now()

    Repo.insert!(
      struct!(
        Watch,
        Map.merge(
          %{
            domain: :work,
            kind: :interval,
            target_type: :agent,
            target_id: agent_id,
            project_id: project_id,
            interval_seconds: 300,
            max_runs: 6,
            expires_at: DateTime.add(now, 7200),
            next_run_at: DateTime.add(now, 300),
            label: "Check deploy health"
          },
          attrs
        )
      )
    )
  end

  test "armed watch shows Guarded cue in thread header and Ledger tab without opening Session info",
       %{conn: conn, project_and_agent: {project, agent}} do
    w = watch!(agent.id, project.id, %{label: "Watch CI flake"})

    {:ok, view, _html} = live(conn, "/chat/" <> agent.slug)

    assert has_element?(view, "#thread-guard", "Wakes")
    assert has_element?(view, "#thread-guard", "1 timer")
    assert has_element?(view, "#thread-guard-countdown[data-until]")
    refute has_element?(view, "#thread-ledger-bar")

    view |> element("#thread-guard") |> render_click()
    render_async(view)

    assert has_element?(view, "#thread-inspector[data-state=open]")
    assert has_element?(view, "#inspector-tabs-ledger[aria-checked=true]")
    assert has_element?(view, "#ledger-watch-#{w.id}", "Watch CI flake")
    assert has_element?(view, "#ledger-watch-stop-#{w.id}", "Stop timer")
  end

  test "schedules page filters, renders >4 watches on page 1, and shows errored PR watches with Diagnose",
       %{conn: conn, project_and_agent: {project, agent}} do
    for n <- 1..6 do
      watch!(agent.id, project.id, %{label: "Sweep #{n}"})
    end

    now = DateTime.utc_now()

    pr =
      Repo.insert!(%PrWatch{
        repo_slug: "org/app",
        pr_number: 42,
        domain: :work,
        target_kind: :agent,
        target_ref: agent.id,
        status: :errored,
        error: "GitHub SSO authorization required",
        last_checked_at: now,
        expires_at: DateTime.add(now, 3600)
      })

    {:ok, page, _} = live(conn, "/chat/" <> agent.slug)
    render_async(page)
    assert has_element?(page, "#ledger-attention[aria-label*='1 failed']")
    page |> element("#ledger-attention") |> render_click()
    render_async(page)
    assert has_element?(page, "#ledger-pr-watches", "org/app")

    # Beside the text the tab Logs says it and leads there.
    page |> element("#inspector-close") |> render_click()
    render_hook(page, "workbench_room", %{"room" => "one"})
    assert has_element?(page, "#panel-tabs-logs[title*='1 failed'] [data-failed]", "1 failed")
    page |> element("#panel-tabs-logs") |> render_click()
    render_async(page)
    assert has_element?(page, "#ledger-pr-watches", "org/app")

    {:ok, view, _html} = live(conn, "/schedules")
    render_async(view)

    assert has_element?(view, "#schedules-filters")
    assert has_element?(view, "#agent-watches", "Sweep 6")
    assert has_element?(view, "#pr-watch-#{pr.id}")
    assert has_element?(view, "#pr-watch-failure-#{pr.id}", "GitHub SSO authorization required")
    assert has_element?(view, "#pr-watch-failure-#{pr.id}-diagnose", "Ask Operator")
    assert has_element?(view, "#pr-watch-open-#{pr.id}", "Open thread")
  end

  test "Home says in one calm line that agents will wake", %{
    conn: conn,
    project_and_agent: {project, agent}
  } do
    watch!(agent.id, project.id, %{label: "Home guard check"})

    {:ok, view, _html} = live(conn, "/")

    assert has_element?(view, "#home-guard", "Wakes agents")
    assert has_element?(view, "#home-guard-countdown[data-until]")
  end

  test "ObjectComponents.home_object renders all 8 new attention kinds cleanly" do
    now = DateTime.utc_now()
    who = %{name: "Cedar PM", mark: :unknown}

    rows = [
      %Row{
        id: "dec-1",
        source: :ontic,
        group: :allow,
        kind: :decision_ask,
        title: "Choose retry policy",
        who: who,
        at: now,
        data: %{
          hold: %Hold{id: Ecto.UUID.generate(), ref: "h-1"},
          topic: "Choose retry policy",
          question: "Should failed webhooks retry with exponential backoff?",
          options: [%{"label" => "Exponential", "summary" => "Cap at 1h"}, %{"label" => "Fixed"}],
          recommendation: "Exponential",
          path: "/chat/cedar-pm"
        }
      },
      %Row{
        id: "rp-1",
        source: :ontic,
        group: :allow,
        kind: :routine_proposal,
        action: :approve,
        title: "Daily Jira sweep",
        who: who,
        at: now,
        data: %{
          hold: %Hold{id: Ecto.UUID.generate(), ref: "h-2"},
          name: "Daily Jira sweep",
          cadence: "Every weekday at 09:00",
          prompt: "Check new P1 Jira tickets.",
          agent_name: "Cedar PM",
          path: "/chat/cedar-pm"
        }
      },
      %Row{
        id: "pmp-1",
        source: :ontic,
        group: :allow,
        kind: :pm_proposal,
        action: :approve,
        title: "Start app-123?",
        who: who,
        at: now,
        data: %{
          proposal: %{id: "p1", ticket: "app-123", title: "Fix timeout", outcome: "Green CI"},
          project: %{id: Ecto.UUID.generate()},
          path: "/chat/cedar-pm"
        }
      },
      %Row{
        id: "fc-1",
        source: :ontic,
        group: :allow,
        kind: :failed_commitment,
        action: :retry,
        title: "app-456 failed",
        who: who,
        at: now,
        data: %{
          commitment: %{id: "c1", failure: "No worker started"},
          error: "No worker started",
          path: "/chat/cedar-pm"
        }
      },
      %Row{
        id: "pw-1",
        source: :ontic,
        group: :allow,
        kind: :paused_watch,
        title: "Paused watch",
        who: who,
        at: now,
        data: %{
          watch: %Watch{
            id: "w1",
            kind: :interval,
            status: :paused,
            interval_seconds: 300,
            runs_count: 2,
            max_runs: 10,
            backoff: :none,
            quiet_streak: 3,
            next_run_at: now
          },
          path: "/chat/cedar-pm"
        }
      },
      %Row{
        id: "fr-1",
        source: :ontic,
        group: :allow,
        kind: :failed_routine,
        action: :retry,
        title: "Morning brief",
        who: who,
        at: now,
        data: %{
          schedule: %{id: "s1", name: "Morning brief"},
          run: %{id: "r1", error: "Session crashed", started_at: now},
          error: "Session crashed",
          path: "/schedules"
        }
      },
      %Row{
        id: "ep-1",
        source: :ontic,
        group: :allow,
        kind: :errored_pr_watch,
        title: "org/app #42",
        who: who,
        at: now,
        data: %{
          pr_watch: %PrWatch{id: "pw1", repo_slug: "org/app", pr_number: 42, error: "Bad token"},
          error: "Bad token",
          path: "/chat/cedar-pm"
        }
      },
      %Row{
        id: "ss-1",
        source: :ontic,
        group: :allow,
        kind: :stuck_session,
        action: :retry,
        title: "Cedar PM stopped",
        who: who,
        at: now,
        data: %{
          session: %{id: "ses1", updated_at: now},
          error: "Process exited unexpectedly",
          path: "/chat/cedar-pm"
        }
      }
    ]

    for row <- rows do
      html =
        render_component(&ObjectComponents.home_object/1, %{
          row: row,
          fold: true,
          down: false,
          now: now
        })

      assert html =~ "object-#{row.id}"
    end
  end

  test "clicking Activity and #thread-guard with pending holds opens Inspector cleanly and approves/dismisses in place",
       %{conn: conn, project_and_agent: {project, agent}} do
    session = Ontic.ToolsHelpers.session!(agent, project_id: project.id, domain: :work)

    # Add a guard watch so #thread-guard is rendered alongside Activity.
    _watch = watch!(agent.id, project.id, %{label: "Check hold guard"})

    {:ok, {_change, {cross_hold, tool_hold, local_draft}}} =
      Ontic.Ledger.transact({:system, :test}, "Insert regression holds", fn _ ->
        import Ecto.Query

        Repo.advisory_lock!("holds")
        base_n = Repo.one(from h in Hold, select: coalesce(max(h.n), 0))

        cross =
          Repo.insert!(%Hold{
            n: base_n + 1,
            ref: Hold.ref(base_n + 1),
            kind: :cross_domain,
            status: :pending,
            agent_id: agent.id,
            session_id: session.id,
            project_id: project.id,
            target: "Triage PM",
            tool: "messages.send",
            payload: %{
              "sender" => agent.name,
              "target" => "Triage PM",
              "sender_domain" => "work",
              "target_domain" => "personal",
              "text" => "Cross-project handoff check"
            }
          })

        tool =
          Repo.insert!(%Hold{
            n: base_n + 2,
            ref: Hold.ref(base_n + 2),
            kind: :tool,
            class: :remote_delete,
            status: :pending,
            agent_id: agent.id,
            session_id: session.id,
            project_id: project.id,
            target: "gh release delete v0.1",
            tool: "Bash",
            digest: "tool-digest-#{base_n + 2}",
            payload: %{"command" => "gh release delete v0.1", "cwd" => "/tmp/work"}
          })

        # Local non-mcpd draft waits with status: :withdrawn, result: nil (Hold.waiting/0).
        draft =
          Repo.insert!(%Hold{
            n: base_n + 3,
            ref: Hold.ref(base_n + 3),
            kind: :draft,
            backend: "local",
            status: :withdrawn,
            result: nil,
            agent_id: agent.id,
            session_id: session.id,
            project_id: project.id,
            target: "team@example.com",
            tool: "gmail.send",
            payload: %{"kind" => "email", "body" => "Local draft body"}
          })

        {:ok, {cross, tool, draft}}
      end)

    {:ok, view, _html} = live(conn, "/chat/" <> agent.slug)

    # What waits in the thread itself is counted once, by the workbench.
    assert view |> element("#workbench-toggle") |> render() =~ "Workbench, 3 waiting"
    refute has_element?(view, "#ledger-attention")
    assert has_element?(view, "#thread-guard")

    render_click(view, "inspect_tab", %{"tab" => "ledger"})
    render_async(view)
    assert has_element?(view, "#inspector-ledger")

    assert has_element?(
             view,
             "#ledger-hold-#{cross_hold.id}",
             "#{agent.name} wants to message Triage PM"
           )

    assert has_element?(view, "#ledger-hold-#{cross_hold.id}", cross_hold.ref)
    assert has_element?(view, "#ledger-hold-#{tool_hold.id}", "Hold: a remote delete")
    assert has_element?(view, "#ledger-hold-#{tool_hold.id}", tool_hold.ref)
    assert has_element?(view, "#ledger-hold-#{local_draft.id}", "Email draft to team@example.com")
    assert has_element?(view, "#ledger-hold-#{local_draft.id}", local_draft.ref)
    assert has_element?(view, "#ledger-hold-home-#{local_draft.id}")

    # Close and reopen via Activity as well -> opens cleanly without crashing.
    render_click(view, "close_inspector", %{})
    refute has_element?(view, "#inspector-ledger")
    render_click(view, "toggle_inspector")
    view |> element("#inspector-tabs-ledger") |> render_click()
    render_async(view)
    assert has_element?(view, "#inspector-ledger")

    # Approve :tool hold directly in Inspector.
    view |> element("#ledger-hold-approve-#{tool_hold.id}") |> render_click()
    assert Repo.get!(Hold, tool_hold.id).status == :approved
    refute has_element?(view, "#ledger-hold-#{tool_hold.id}")

    # Dismiss :cross_domain hold directly in Inspector.
    view |> element("#ledger-hold-deny-#{cross_hold.id}") |> render_click()
    assert Repo.get!(Hold, cross_hold.id).status == :denied
    refute has_element?(view, "#ledger-hold-#{cross_hold.id}")

    # Local draft remains pending with Review on Home.
    assert has_element?(view, "#ledger-hold-#{local_draft.id}")
  end

  test "Project Work tab renders active workers, recent workers, and watched PRs without crashing on missing :mark/:harness",
       %{conn: conn, project_and_agent: {project, agent}} do
    u = System.unique_integer([:positive])
    active_ref = "work-active-#{u}"
    recent_ref = "work-recent-#{u}"
    now = DateTime.utc_now()

    active_session =
      Ontic.ToolsHelpers.session!(Agents.get("worker"), %{
        kind: :worker,
        ticket_ref: active_ref,
        project_id: project.id,
        status: :running
      })

    ended_session =
      Ontic.ToolsHelpers.session!(Agents.get("worker"), %{
        kind: :worker,
        ticket_ref: recent_ref,
        project_id: project.id,
        status: :ended,
        end_reason: :finished,
        ended_at: now
      })

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Insert project work tab workers", fn _ ->
        active_w =
          Repo.insert!(%Ontic.Workers.Worker{
            ticket_ref: active_ref,
            title: "Active work-tab worker",
            board: "trust",
            repo: "/tmp/trust",
            domain: :work,
            harness: :codex,
            status: :started,
            stage: :pr_open,
            pr_number: 435,
            project_id: project.id,
            started_by_agent_id: agent.id,
            session_id: active_session.id
          })

        recent_w =
          Repo.insert!(%Ontic.Workers.Worker{
            ticket_ref: recent_ref,
            title: "Recent work-tab worker",
            board: "trust",
            repo: "/tmp/trust",
            domain: :work,
            harness: :claude,
            status: :started,
            stage: :merged,
            merged_at: now,
            project_id: project.id,
            started_by_agent_id: agent.id,
            session_id: ended_session.id
          })

        {:ok, {active_w, recent_w}}
      end)

    Repo.insert!(%PrWatch{
      repo_slug: "octocat/ontic",
      pr_number: 435,
      domain: :work,
      target_kind: :worker,
      target_ref: active_ref,
      status: :active,
      checks_state: :success,
      details: %{
        "title" => "Fix worktree PATH",
        "head_ref" => active_ref,
        "merge_state" => "CLEAN"
      },
      expires_at: DateTime.add(now, 3600)
    })

    {:ok, view, _html} = live(conn, "/projects/#{project.slug}?tab=work")
    render_async(view)

    assert has_element?(view, "#project-work")

    assert has_element?(
             view,
             "#project-active-workers #worker-card-#{active_ref}",
             "Active work-tab worker"
           )

    assert has_element?(
             view,
             "#project-recent-workers #worker-card-#{recent_ref}",
             "Recent work-tab worker"
           )

    assert has_element?(view, "#project-prs", "Fix worktree PATH")

    # worker_entry_card also reads :last from Workers.list/1 maps when :last_action is absent.
    card_html =
      render_component(&ThreadTrustComponents.worker_entry_card/1, %{
        entry: %{
          id: "entry-w-last",
          ticket_ref: active_ref,
          worker_view: %{
            worker: %Ontic.Workers.Worker{
              id: Ecto.UUID.generate(),
              ticket_ref: active_ref,
              title: "Worker without mark key",
              harness: :codex,
              stage: :working
            },
            session: nil,
            state: :running,
            holds: [],
            last: %{text: "Running targeted ExUnit checks"}
          }
        }
      })

    assert card_html =~ "Worker without mark key"
    assert card_html =~ "Running targeted ExUnit checks"
  end

  @tag spec: "ontic.web.threads.req.delegated_holds_queue"
  test "PM thread unblocks delegated worker tool and ask holds inline in #delegations-bar with zero navigation",
       %{conn: conn, project_and_agent: {project, agent}} do
    u = System.unique_integer([:positive])
    ref_a = "quarry-4z1-bfa7cb23-1111-4222-8333-#{u}"
    ref_b = "quarry-9m2-#{u}"
    long_cmd = Enum.map_join(1..25, "\n", &"echo step_#{&1}_long_shell_line_payload")

    worker_agent = Agents.get("worker")

    s_a =
      Ontic.ToolsHelpers.session!(worker_agent, %{
        kind: :worker,
        ticket_ref: ref_a,
        project_id: project.id,
        status: :running
      })

    s_b =
      Ontic.ToolsHelpers.session!(worker_agent, %{
        kind: :worker,
        ticket_ref: ref_b,
        project_id: project.id,
        status: :running
      })

    {:ok, {_change, {tool_hold, ask_hold, deny_hold}}} =
      Ontic.Ledger.transact({:system, :test}, "Insert delegated worker holds", fn _ ->
        import Ecto.Query

        Repo.advisory_lock!("holds")
        base_n = Repo.one(from h in Hold, select: coalesce(max(h.n), 0))

        Repo.insert!(%Ontic.Workers.Worker{
          ticket_ref: ref_a,
          title: "Migrate quarry billing jobs",
          board: "trust",
          repo: "/tmp/trust",
          domain: :work,
          harness: :codex,
          status: :started,
          stage: :working,
          project_id: project.id,
          started_by_agent_id: agent.id,
          session_id: s_a.id,
          session_ids: [s_a.id]
        })

        Repo.insert!(%Ontic.Workers.Worker{
          ticket_ref: ref_b,
          title: "Prune stale preview envs",
          board: "trust",
          repo: "/tmp/trust",
          domain: :work,
          harness: :claude,
          status: :started,
          stage: :checks,
          project_id: project.id,
          started_by_agent_id: agent.id,
          session_id: s_b.id,
          session_ids: [s_b.id]
        })

        h1 =
          Repo.insert!(%Hold{
            n: base_n + 1,
            ref: Hold.ref(base_n + 1),
            kind: :tool,
            class: :outside_agent,
            status: :pending,
            agent_id: worker_agent.id,
            session_id: s_a.id,
            project_id: project.id,
            target: long_cmd,
            tool: "Bash",
            digest: "delegated-tool-#{base_n + 1}",
            payload: %{
              "command" => long_cmd,
              "cwd" => "/Users/example/dev/home/quarry-#{ref_a}"
            }
          })

        h2 =
          Repo.insert!(%Hold{
            n: base_n + 2,
            ref: Hold.ref(base_n + 2),
            kind: :ask,
            status: :pending,
            agent_id: worker_agent.id,
            session_id: s_a.id,
            project_id: project.id,
            target: "workers.start",
            tool: "workers.start",
            digest: "delegated-ask-#{base_n + 2}",
            payload: %{
              "command" => "workers.start quarry-sub",
              "offers" => ["allow_once", "allow_session"],
              "soft_limit" => %{
                "setting" => "max_workers",
                "label" => "workers",
                "running" => 4,
                "needed" => 5,
                "limit" => 4
              }
            }
          })

        h3 =
          Repo.insert!(%Hold{
            n: base_n + 3,
            ref: Hold.ref(base_n + 3),
            kind: :tool,
            class: :remote_delete,
            status: :pending,
            agent_id: worker_agent.id,
            session_id: s_b.id,
            project_id: project.id,
            target: "gh repo delete preview-tmp",
            tool: "Bash",
            digest: "delegated-deny-#{base_n + 3}",
            payload: %{"command" => "gh repo delete preview-tmp", "cwd" => "/tmp/trust"}
          })

        {:ok, {h1, h2, h3}}
      end)

    {:ok, view, _html} = live(conn, "/chat/" <> agent.slug)
    render_async(view)

    assert has_element?(view, "#delegations-bar")
    refute has_element?(view, "#delegations-queue")
    view |> element("#delegations-bar-toggle") |> render_click()
    assert has_element?(view, "#delegations-bar-summary", "3 waiting on you")
    assert has_element?(view, "#delegations-bar-summary", "3")
    assert has_element?(view, "#delegations-queue")

    # Worker attribution, hold refs, bounded command preview, and Full command disclosure.
    assert has_element?(
             view,
             "#delegation-hold-#{tool_hold.id} a[href='/chat/#{ref_a}']",
             "Migrate quarry billing jobs"
           )

    assert has_element?(view, "#delegation-hold-#{tool_hold.id}", tool_hold.ref)
    assert has_element?(view, "#delegation-hold-#{tool_hold.id} details summary", "Full command")
    queue_html = view |> element("#delegations-queue") |> render()
    refute queue_html =~ "line-clamp-2 block"
    refute queue_html =~ "line-clamp-3 block"

    # Correct STYLE.md intents and labels: safe Deny, Allow for session when offered, irreversible Approve / Allow once.
    assert has_element?(view, "#delegation-hold-deny-#{tool_hold.id}", "Deny")

    assert has_element?(
             view,
             "#delegation-hold-approve-#{tool_hold.id}[data-kind=turn][data-intent=irreversible]",
             "Approve"
           )

    assert has_element?(
             view,
             "#delegation-hold-session-#{ask_hold.id}",
             "Allow for session"
           )

    assert has_element?(
             view,
             "#delegation-hold-approve-#{ask_hold.id}[data-kind=turn][data-intent=irreversible]",
             "Allow once"
           )

    # Collapse and re-expand the inline unblock queue.
    view |> element("#delegations-bar-toggle") |> render_click()
    refute has_element?(view, "#delegations-queue")
    assert has_element?(view, "#delegations-bar-toggle", "Review")
    view |> element("#delegations-bar-toggle") |> render_click()
    assert has_element?(view, "#delegations-queue")
    assert has_element?(view, "#delegations-bar-toggle", "Hide")

    # 1-click Approve on tool hold right from the PM thread.
    view |> element("#delegation-hold-approve-#{tool_hold.id}") |> render_click()
    assert Repo.get!(Hold, tool_hold.id).status == :approved
    refute has_element?(view, "#delegation-hold-#{tool_hold.id}")
    assert has_element?(view, "#delegations-bar-summary", "2")

    # 1-click Allow for session on ask hold right from the PM thread.
    view |> element("#delegation-hold-session-#{ask_hold.id}") |> render_click()
    updated_ask = Repo.get!(Hold, ask_hold.id)
    assert updated_ask.status == :approved
    assert updated_ask.payload["scope"] == "session"
    refute has_element?(view, "#delegation-hold-#{ask_hold.id}")
    assert has_element?(view, "#delegations-bar-summary", "1")

    # 1-click Deny on second worker's hold clears the queue completely.
    view |> element("#delegation-hold-deny-#{deny_hold.id}") |> render_click()
    assert Repo.get!(Hold, deny_hold.id).status == :denied
    refute has_element?(view, "#delegations-queue")
    refute has_element?(view, "#delegations-bar")
  end

  @tag spec: "ontic.web.threads.req.pm_workspace"
  @tag spec: "ontic.attention.decision_undo"
  test "inline decision_ask takes a choice, can be taken back, and settles to its receipt", %{
    conn: conn,
    project_and_agent: {project, agent}
  } do
    {:ok, sid} = Ontic.Runtime.start_session(agent, kind: :chat)

    {:ok, hold} =
      Ontic.Holds.open_decision_ask(
        %{agent_id: agent.id, session_id: sid, project_id: project.id, turn: 1},
        %{
          project: project,
          topic: "Release window",
          question: "Should we hold tonight's release until the worker finishes?",
          impact: "Delays the deploy by one hour.",
          recommendation: "Wait for worker",
          options: [
            %{"label" => "Wait for worker", "summary" => "Ship once CI passes"},
            %{"label" => "Ship now", "summary" => "Deploy current main"}
          ]
        }
      )

    {:ok, view, _html} = live(conn, "/chat/" <> agent.slug)

    assert eventually(
             fn -> has_element?(view, "#decision-ask-#{hold.ref}[data-status=pending]") end,
             5_000
           )

    marker = "#decision-ask-#{hold.ref}"
    assert has_element?(view, marker, "Your call")
    card = open_item(view, marker)
    card_html = view |> element(card) |> render()
    refute card_html =~ "tried to run it"
    refute card_html =~ ~r/>\s*Approve\s*</
    assert card_html =~ "Release window"
    assert card_html =~ "Should we hold tonight&#39;s release"
    assert card_html =~ "Delays the deploy by one hour."
    assert card_html =~ "Recommended choice"
    assert card_html =~ "Ship once CI passes"

    assert has_element?(view, card <> "-opt-0", "Wait for worker")
    assert has_element?(view, card <> "-opt-1", "Ship now")
    assert has_element?(view, card <> "-dismiss", "Dismiss")

    # The option the agent recommends stands out.
    assert has_element?(view, card <> "-opt-0[data-intent=secondary]")
    assert has_element?(view, card <> "-opt-1[data-intent=tertiary]")

    # Another open page follows without a reload.
    {:ok, other, _html} = live(conn, "/chat/" <> agent.slug)
    open_item(other, marker)
    answered = card <> "-answered"

    changed = fn page ->
      send(page.pid, {:ledger_changed, %{change_id: Ecto.UUID.generate(), tables: ["holds"]}})
    end

    view |> element(card <> "-opt-1") |> render_click()
    assert has_element?(view, marker <> "[data-status=answered]")
    assert has_element?(view, marker, "Answered")
    assert has_element?(view, marker, "You chose Ship now.")
    assert has_element?(view, answered, "You chose Ship now.")
    refute has_element?(view, card <> "-dismiss")
    refute has_element?(view, card <> "-lamp")
    changed.(other)
    assert eventually(fn -> has_element?(other, answered, "You chose Ship now.") end, 5_000)

    other |> element(answered <> "-undo", "Undo") |> render_click()

    for page <- [view, other] do
      changed.(page)
      assert eventually(fn -> has_element?(page, card <> "-opt-0") end, 5_000)
      refute has_element?(page, answered)
    end

    view |> element(card <> "-opt-0") |> render_click()
    assert Repo.get!(Hold, hold.id).status == :pending
    later = DateTime.add(DateTime.utc_now(), 7)
    assert {:ok, _sent} = Ontic.Holds.send_answer(hold.id, later)
    changed.(view)

    assert eventually(
             fn -> has_element?(view, marker <> "[data-status=approved]") end,
             5_000
           )

    refute has_element?(view, answered)

    # The other page still draws Undo, but it is too late.
    changed.(other)
    render_hook(other, "shell_undo_decision", %{"id" => hold.id})
    assert has_element?(other, "#toast-error-text", "The answer went out already.")

    assert has_element?(view, card <> "-receipt", "Decided: Wait for worker")
    refute has_element?(view, card <> "-opt-0")

    # Answering an already decided hold reports calmly instead of crashing.
    render_hook(view, "answer_decision_ask", %{"id" => hold.id, "choice" => "Ship now"})
    assert has_element?(view, "#toast-error-text", "Already decided elsewhere")
  end

  @tag spec: "ontic.web.threads.req.inspector_context_and_continuity"
  test "stale-version banner uses rotate_session, context_headroom offers Fresh session (keep memory), and #thread-col never uses min-h-full",
       %{conn: conn, project_and_agent: {project, agent}} do
    v1 = Agents.current_version(agent)
    {:ok, _} = Agents.update(:owner, agent, %{instructions: "v2 instructions"}, agent.version)

    # Stale banner button MUST dispatch rotate_session (never destructive end_session).
    banner_html =
      render_component(&ThreadTrustComponents.thread_health_banners/1, %{
        live: true,
        running_version: v1.n,
        saved_version: v1.n + 1
      })

    assert banner_html =~ ~s(id="thread-version-restart")
    assert banner_html =~ ~s(phx-click="rotate_session")
    refute banner_html =~ ~s(phx-click="end_session")

    # Context headroom renders Fresh session (keep memory) alongside Compact now.
    headroom_html =
      render_component(&ThreadTrustComponents.context_headroom/1, %{
        live: true,
        session: %{
          model: "claude-sonnet",
          usage: %{"context_tokens" => 164_000, "context_window" => 200_000}
        }
      })

    assert headroom_html =~ ~s(id="headroom-rotate-session")
    assert headroom_html =~ "Fresh session (keep memory)"
    assert headroom_html =~ "rotate_session"

    # WebKit blank-thread guard: #thread-col inside #thread-cols MUST NEVER carry min-h-full.
    {:ok, view, _html} = live(conn, "/chat/" <> agent.slug)

    [col_class] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#thread-cols #thread-col")
      |> LazyHTML.attribute("class")

    refute col_class =~ "min-h-full"
    _ = project
  end

  @tag spec: "ontic.web.threads.req.inspector_context_and_continuity"
  test "Inspector Usage deduplicates matching limit/window labels and Ledger watch timing separates period and countdown" do
    now = DateTime.utc_now()

    usage_html =
      render_component(&OnticWeb.Inspector.usage/1, %{
        profiles: [
          %{
            harness: :codex,
            profile: "work",
            domain: :work,
            error: nil,
            windows: [
              %{
                limit: "credits",
                window: "credits",
                used: nil,
                elapsed: nil,
                ends_at: nil,
                state: :error
              }
            ],
            extra: []
          }
        ],
        selected: nil,
        reveal: 0,
        pin: nil,
        now: now
      })

    assert usage_html =~ "credits · Unavailable"
    refute usage_html =~ "credits · credits"

    watch = %Ontic.Watches.Watch{
      id: "w-space-1",
      label: "Check heartbeat",
      kind: :interval,
      status: :active,
      held: nil,
      interval_seconds: 60,
      backoff: :none,
      runs_count: 1,
      max_runs: 10,
      quiet_streak: 0,
      next_run_at: DateTime.add(now, 30, :second),
      stop_condition: nil
    }

    ledger_html =
      render_component(&ThreadTrustComponents.inspector_ledger/1, %{
        ledger: %{proposals: [], holds: [], hold_workers: %{}, commitments: [], decisions: []},
        guard: %{watches: [watch], pr_watches_list: [], routines_list: [], total: 1},
        thread: nil,
        now: now
      })

    ledger_text =
      ledger_html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#ledger-watch-w-space-1")
      |> LazyHTML.text()

    refute ledger_text =~ ".("
  end
end
