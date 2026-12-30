defmodule OnticWeb.ThreadV4PerfAndContinuityTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest

  alias Ontic.{Agents, Projects, Repo, Threads}
  alias Ontic.Harness.History.Claude
  alias Ontic.Ops.HostLoad
  alias Ontic.Sessions.Session
  alias OnticWeb.Components.ThreadContextComponents
  alias OnticWeb.HookSource
  alias OnticWeb.Rail
  alias OnticWeb.ThreadLive.{Entries, Thread}

  setup :register_and_log_in_owner

  test "Thread.resume_sessions walks both parent_session_id and handoff_from_id chains" do
    slug = "cont-#{System.unique_integer([:positive])}"
    {:ok, project} = Projects.create(:owner, %{name: "Cont #{slug}", slug: slug, domain: :work})
    pm = Agents.get("triage-pm")
    {:ok, project} = Projects.update(:owner, project, %{lead_agent_id: pm.id})
    v1 = Agents.current_version(pm)
    {:ok, thread} = Threads.create(project, %{title: "Multi-session chain"}, by: :owner)
    now = DateTime.utc_now()

    s1 =
      Repo.insert!(%Session{
        kind: :chat,
        agent_id: pm.id,
        agent_version_id: v1.id,
        project_id: project.id,
        thread_id: thread.id,
        domain: :work,
        harness: v1.harness,
        model: v1.model,
        profile: v1.profile,
        status: :ended,
        end_reason: :idle,
        started_at: DateTime.add(now, -900, :second),
        ended_at: DateTime.add(now, -600, :second)
      })

    s2 =
      Repo.insert!(%Session{
        kind: :chat,
        agent_id: pm.id,
        agent_version_id: v1.id,
        project_id: project.id,
        thread_id: thread.id,
        parent_session_id: s1.id,
        domain: :work,
        harness: v1.harness,
        model: v1.model,
        profile: v1.profile,
        status: :ended,
        end_reason: :handed_off,
        started_at: DateTime.add(now, -500, :second),
        ended_at: DateTime.add(now, -300, :second)
      })

    s3 =
      Repo.insert!(%Session{
        kind: :chat,
        agent_id: pm.id,
        agent_version_id: v1.id,
        project_id: project.id,
        thread_id: thread.id,
        handoff_from_id: s2.id,
        domain: :work,
        harness: v1.harness,
        model: v1.model,
        profile: v1.profile,
        status: :idle,
        started_at: DateTime.add(now, -200, :second)
      })

    chain = Thread.resume_sessions(s3)
    assert Enum.map(chain, & &1.id) == [s3.id, s2.id, s1.id]
    assert Thread.earlier_handoff_sessions(chain, s3) == [s2.id]
  end

  test "ETS hot-window prefetch cache stores, serves, and invalidates per owner" do
    Ontic.TestEnv.put(:thread_prefetch_cache_enabled, true)
    slug = "prefetch-#{System.unique_integer([:positive])}"
    payload = %{live_id: nil, session: %{id: "s-1"}, entries: [%{id: "m-1", type: :you}]}

    assert Thread.get_prefetched(slug) == :miss
    assert :ok = Thread.put_prefetch(slug, payload)
    assert {:ok, ^payload} = Thread.get_prefetched(slug)

    assert :ok = Thread.invalidate_prefetch(slug)
    assert Thread.get_prefetched(slug) == :miss
  end

  test "Thread.window_offset falls back to OffsetIndex prompt count when Postgres turns count is zero" do
    base = Ontic.TestTmp.dir!("offset-fallback")
    cwd = Path.join(base, "repo")
    File.mkdir_p!(cwd)
    claude_id = "ext-offset-#{System.unique_integer([:positive])}"
    transcript = Path.join([base, "projects", Claude.project_dir(cwd), "#{claude_id}.jsonl"])
    File.mkdir_p!(Path.dirname(transcript))

    lines =
      for n <- 1..15 do
        [
          Jason.encode!(%{
            type: "user",
            uuid: "u-#{n}",
            sessionId: claude_id,
            cwd: cwd,
            timestamp: "2026-12-18T11:00:#{String.pad_leading(Integer.to_string(n), 2, "0")}Z",
            message: %{role: "user", content: "Prompt #{n}"}
          }) <> "\n",
          Jason.encode!(%{
            type: "assistant",
            timestamp: "2026-12-18T11:00:#{String.pad_leading(Integer.to_string(n), 2, "0")}Z",
            message: %{
              id: "a-#{n}",
              role: "assistant",
              content: [%{type: "text", text: "Reply #{n}"}]
            }
          }) <> "\n"
        ]
      end

    File.write!(transcript, lines)

    pm = Agents.get("triage-pm")
    v1 = Agents.current_version(pm)

    session =
      Repo.insert!(%Session{
        kind: :chat,
        agent_id: pm.id,
        agent_version_id: v1.id,
        domain: :work,
        harness: :claude,
        model: v1.model,
        profile: v1.profile,
        cwd: cwd,
        harness_session_id: claude_id,
        pointer: %{"home" => base, "id" => claude_id, "cwd" => cwd},
        external_path: transcript,
        status: :idle,
        started_at: DateTime.utc_now()
      })

    page = Thread.window(session, nil, nil)
    assert is_integer(page.cursor) and page.cursor > 0
    # Zero rows in Postgres `turns` table -> falls back to OffsetIndex prompt count before cursor.
    assert Thread.window_offset(session, page) > 0
  end

  test "Entries.ended strips full reply text from stored run summaries" do
    now = DateTime.utc_now()

    {state, _} =
      Entries.step(Entries.new(), %{
        seq: 1,
        at: now,
        event: {:tool_started, %{call_id: "c1", name: "Read", input: %{"file_path" => "/tmp/x"}}}
      })

    {state, _} =
      Entries.step(state, %{
        seq: 2,
        at: now,
        event: {:tool_updated, %{call_id: "c1", status: :completed, summary: "ok"}}
      })

    {state, _} =
      Entries.step(state, %{
        seq: 3,
        at: now,
        event: {:text_delta, %{message_id: "m1", text: "A very long reply body"}}
      })

    {_state, emitted} =
      Entries.step(state, %{
        seq: 4,
        at: now,
        event: {:turn_done, %{}}
      })

    run = Enum.find(emitted, &(&1.type == :run))
    assert run != nil
    assert is_binary(run.reply.id)
    refute Map.has_key?(run.reply, :text)
  end

  test "Rail.clear_open_unread clears unread state immediately on the open thread alone" do
    # Every row comes flat, so one that stands under another reads as any other.
    alpha = %{slug: "alpha", label: "Alpha", unread?: true}
    beta = %{slug: "beta", label: "Beta", unread?: true}

    assert Rail.clear_open_unread(alpha, "alpha").unread? == false
    assert Rail.clear_open_unread(beta, "alpha").unread? == true
  end

  test "Inspector Context formats long file paths with title tooltip instead of jagged mid-word wraps" do
    long_path =
      "/Users/example/dev/home/ontic/lib/ontic_web/components/thread_context_components.ex"

    html =
      render_component(&ThreadContextComponents.inspector_context/1,
        snapshot: %{
          checkpoint: %{
            summary: "Updated #{long_path} cleanly.",
            open_loops: [long_path],
            watch_findings: [],
            inserted_at: DateTime.utc_now()
          },
          facts: %{all: [], kept_count: 0},
          commitments: [],
          pr_watches: [],
          watches: [],
          workers: []
        },
        autonomy: %{},
        thread: nil,
        session: nil,
        live: false,
        mcp: nil,
        refreshing: false,
        now: DateTime.utc_now()
      )

    assert html =~ ~s(title="#{long_path}")
    refute html =~ "wrap-anywhere"
  end

  @tag spec: "ontic.web.threads.req.quiet_answers"
  test "a change that no part of the page shows sends the browser nothing", %{conn: conn} do
    for path <- [~p"/", ~p"/chat/triage-pm"] do
      {:ok, view, _html} = live(conn, path)
      render_async(view)
      assert OnticWeb.QuietView.answers(view) == []

      if path != ~p"/",
        do: assert(OnticWeb.QuietView.answers(view, &OnticWeb.QuietView.new_snapshot/1) == [])
    end
  end

  @tag spec: "ontic.web.shell.req.quiet_sidebar"
  test "a new reading of the machine's load sends the sidebar's gauge alone", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    render_async(view)
    load = &HostLoad.snapshot({&1, 1.0, 1.0}, 8)
    Rail.reload(view.pid, load.(1.0))

    parts = OnticWeb.QuietView.answers(view, &Rail.reload(&1, load.(6.0)))
    sent = inspect(parts, limit: :infinity, printable_limit: :infinity)
    assert sent =~ "0.75 times core count"

    # The component each part is of: the gauge's or its sheet's, so none holds a row or a place.
    {components, _ids, _next} = :sys.get_state(view.pid).components
    drawn = for %{c: part} <- parts, {cid, _diff} <- part, do: elem(components[cid], 0)
    assert Enum.uniq(drawn) == [OnticWeb.MachineGauge]
  end

  test "PM thread -> Home preserves data-top=\"true\" and ThreadScroll never auto-snaps Home to bottom or arms earlierIO on restore",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    refute has_element?(view, "#thread-body[data-top=\"true\"]")

    # Home always opens at its top, also with nothing waiting and a long list of agents.
    render_patch(view, ~p"/")
    assert has_element?(view, "#thread-body[data-top=\"true\"]")

    scroll = HookSource.read!("lib/ontic_web/live/thread_live.ex", ".ThreadScroll")

    # updated() handles a new thread or place + nextTop BEFORE nextLoading guard.
    assert scroll =~ "if (nextTop) {\n                this.mode = \"free\""
    assert scroll =~ "this.landTop()"

    # changed(), queueFollow(), and toEnd() never auto-snap #main when data-top="true".
    assert scroll =~ ~s[return this.mode === "end" && this.el.dataset.top !== "true"]
    assert scroll =~ "if (!this.follows()) return"
    assert scroll =~ ~s[if (!force && this.el.dataset.top === "true") return]

    # restoreOrLand() never sets userScrolledUp = true programmatically.
    [restore_body] =
      Regex.run(~r/restoreOrLand\([^)]*\) \{(.*?)\n          \},/s, scroll,
        capture: :all_but_first
      )

    refute restore_body =~ "userScrolledUp = true"
  end

  # test/browser/phone/wave14_home_place.js drives this in a browser.
  @tag spec: "ontic.web.threads.req.home_place"
  test "the scroll hook measures their place before a patch empties the waiting list",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "#thread-body[phx-hook$=ThreadScroll] > #home")
    assert has_element?(view, "#home #waiting-index[phx-update=stream]")

    assert File.read!("assets/js/app.js") =~
             ~s[if (container) window.dispatchEvent(new CustomEvent("ontic:patch", {detail: container}))]

    scroll = HookSource.read!("lib/ontic_web/live/thread_live.ex", ".ThreadScroll")
    assert scroll =~ ~s([window, "ontic:patch", patch, true])

    [before_update] =
      Regex.run(~r/beforeUpdate\(\) \{(.*?)\n          \},/s, scroll, capture: :all_but_first)

    assert before_update =~ "this.saveScroll(this.preUpdate)"
    refute before_update =~ ~r/visibleAnchor|measure|scrollTop/

    assert scroll =~ "if (nextThread !== this.thread || nextPlace !== this.place) {"
  end

  test "local thread switch on prefetch miss serves fast local window cleanly without blank Loading messages void",
       %{conn: conn} do
    Ontic.TestEnv.put(:thread_prefetch_cache_enabled, true)

    slug = "fast-switch-#{System.unique_integer([:positive])}"
    {:ok, project} = Projects.create(:owner, %{name: "Fast #{slug}", slug: slug, domain: :work})
    pm = Agents.get("triage-pm")
    {:ok, project} = Projects.update(:owner, project, %{lead_agent_id: pm.id})
    {:ok, t1} = Threads.create(project, %{title: "Thread One"}, by: :owner)
    {:ok, t2} = Threads.create(project, %{title: "Thread Two"}, by: :owner)

    {:ok, view, _html} = live(conn, ~p"/chat/#{t1.id}")
    render_async(view)

    # Ensure t2 is a prefetch miss before switching.
    Thread.invalidate_prefetch(t2.id)
    assert Thread.get_prefetched(t2.id) == :miss

    # Patching t1 -> t2 finishes the bounded fast local read in one atomic patch (no #loading-history).
    html = render_patch(view, ~p"/chat/#{t2.id}")
    refute html =~ ~s(id="loading-history")
    assert :sys.get_state(view.pid).socket.assigns.loading_history == nil
    assert has_element?(view, "#thread-body[data-thread=\"#{t2.id}\"]")
  end

  test "ThreadLive Find takes Search.fast_search by passing session: session on Claude JSONL transcripts",
       %{conn: conn} do
    base = Ontic.TestTmp.dir!("find-fast-path")
    cwd = Path.join(base, "repo")
    File.mkdir_p!(cwd)
    claude_id = "find-fast-#{System.unique_integer([:positive])}"
    transcript = Path.join([base, "projects", Claude.project_dir(cwd), "#{claude_id}.jsonl"])
    File.mkdir_p!(Path.dirname(transcript))

    File.write!(transcript, [
      Jason.encode!(%{
        type: "user",
        uuid: "u-1",
        sessionId: claude_id,
        cwd: cwd,
        timestamp: "2026-12-18T11:00:01Z",
        message: %{role: "user", content: "Check the fastfindneedle token"}
      }) <> "\n",
      Jason.encode!(%{
        type: "assistant",
        timestamp: "2026-12-18T11:00:02Z",
        message: %{
          id: "a-1",
          role: "assistant",
          content: [%{type: "text", text: "Found fastfindneedle in the logs."}]
        }
      }) <> "\n"
    ])

    slug = "find-fast-proj-#{System.unique_integer([:positive])}"
    {:ok, project} = Projects.create(:owner, %{name: "Find #{slug}", slug: slug, domain: :work})
    pm = Agents.get("triage-pm")
    {:ok, project} = Projects.update(:owner, project, %{lead_agent_id: pm.id})
    v1 = Agents.current_version(pm)
    {:ok, thread} = Threads.create(project, %{title: "Fast Find Thread"}, by: :owner)

    Repo.insert!(%Session{
      kind: :chat,
      agent_id: pm.id,
      agent_version_id: v1.id,
      project_id: project.id,
      thread_id: thread.id,
      domain: :work,
      harness: :claude,
      model: v1.model,
      profile: v1.profile,
      cwd: cwd,
      harness_session_id: claude_id,
      pointer: %{"home" => base, "id" => claude_id, "cwd" => cwd},
      external_path: transcript,
      status: :ended,
      end_reason: :idle,
      started_at: DateTime.utc_now(),
      ended_at: DateTime.utc_now()
    })

    {:ok, view, _html} = live(conn, ~p"/chat/#{thread.id}")
    render_async(view)

    view |> element("#thread-find-toggle") |> render_click()

    view
    |> element("#thread-find-form")
    |> render_change(%{"find" => %{"q" => "fastfindneedle"}})

    render_async(view)
    assert has_element?(view, "#thread-find-count", "1 of 2")
  end
end
