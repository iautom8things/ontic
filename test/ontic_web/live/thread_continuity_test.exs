defmodule OnticWeb.ThreadContinuityTest do
  @moduledoc """
  Tests for the live Inspector `Context` tab, ephemeral session rotation
  preserving world memory/watches/PR watches, continuity handoff divider,
  inline Watch PR sheet in Inspector Ledger and Project Work, and 24-hour
  clock formatting in Rail and Thread menus.
  """
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.inspector_context_and_continuity"

  import Ecto.Query, only: [from: 2]
  import Ontic.RuntimeCase, only: [eventually: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{Agents, FakeHarness, Ledger, Ontology, Projects, Repo, Runtime, Threads, Watches}
  alias Ontic.Context.Checkpoint
  alias Ontic.Projects.Project
  alias Ontic.PrWatcher.Watch, as: PrWatch
  alias Ontic.Sessions.Session
  alias Ontic.Watches.{Deliver, Watch}
  alias Ontic.Workers.Promise
  alias OnticWeb.Components.ThreadContextComponents

  setup :register_and_log_in_owner

  setup do
    owner = self()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    Ontic.TestEnv.put(:github_accounts, %{work: "work-gh", personal: "personal-gh"})
    :ok
  end

  defp fresh_project_and_pm!(opts \\ []) do
    u = System.unique_integer([:positive])
    domain = Keyword.get(opts, :domain, :work)
    repo_slug = Keyword.get(opts, :repo_slug, "northwind/continuity-#{u}")
    autonomy = Keyword.get(opts, :autonomy, %{})

    {:ok, project} =
      Projects.create(:owner, %{name: "Cont #{u}", slug: "cont-#{u}", domain: domain})

    pm_ver = Agents.current_version(Agents.get("triage-pm"))
    profile = if domain == :personal, do: "personal", else: pm_ver.profile

    {:ok, %{agent: pm}} =
      Agents.create(:owner, %{
        slug: "cont-pm-#{u}",
        name: "Cont PM #{u}",
        kind: :chat,
        project_id: project.id,
        harness: pm_ver.harness,
        model: pm_ver.model,
        profile: profile,
        permission: :ask
      })

    {:ok, _} =
      Ledger.transact({:system, :test}, "Bind repo and lead", fn _ ->
        {:ok,
         Repo.update_all(
           from(p in Project, where: p.id == ^project.id),
           set: [repo_key: repo_slug, lead_agent_id: pm.id]
         )}
      end)

    project = Repo.get!(Project, project.id)

    project =
      if autonomy != %{} do
        {:ok, updated} = Projects.update_autonomy(:owner, project, autonomy)
        updated
      else
        project
      end

    %{project: project, pm: pm, repo_slug: repo_slug}
  end

  defp create_fact!(project, subject_name, predicate, value_text) do
    {:ok, node} =
      Ontology.create_node({:system, :test}, %{
        kind: :note,
        name: subject_name,
        project_id: project.id
      })

    {:ok, %{fact: fact}} =
      Ontology.assert({:system, :test}, %{
        subject_id: node.id,
        predicate: predicate,
        value: value_text,
        project_id: project.id
      })

    fact
  end

  test "Context waits for the snapshot before reporting what carries across sessions" do
    render_context = fn snapshot ->
      render_component(&ThreadContextComponents.inspector_context/1,
        snapshot: snapshot,
        now: DateTime.utc_now(),
        live: true,
        session: %{id: "current"},
        thread: %{version: %{harness: :claude}},
        autonomy_pill: %{run_free?: false, label: "Ask"},
        guard: %{active_watches: 1, next_run_at: nil}
      )
    end

    loading = render_context.(nil)
    refute loading =~ "Carries across sessions"
    refute loading =~ "inspector-context-empty"
    assert loading =~ "context-guard"
    assert loading =~ "context-autonomy-pill"
    assert loading =~ "context-autonomy-ask"
    assert loading =~ "context-mcp-servers-refresh"

    empty = %{
      checkpoint: nil,
      facts: %{all: [], kept_count: 0},
      commitments: [],
      pr_watches: [],
      watches: [],
      workers: []
    }

    loaded = render_context.(empty)
    assert loaded =~ "Carries across sessions"
    assert loaded =~ "Nothing is saved to carry across sessions yet."

    facts =
      for {id, review, changed} <- [
            {"new", :unreviewed, false},
            {"edited", :unreviewed, true},
            {"known", :confirmed, false}
          ] do
        %{
          id: id,
          ref: id,
          subject: "Trail",
          predicate: "name",
          object: "Cedar",
          review: review,
          agent_changed: changed
        }
      end

    populated = render_context.(%{empty | facts: %{all: facts, kept_count: length(facts)}})
    refute populated =~ "inspector-context-empty"
    doc = LazyHTML.from_fragment(populated)

    for {id, kind, label} <- [
          {"new", "quiet", "Unreviewed"},
          {"edited", "turn", "Changed"},
          {"known", "done", "Confirmed"}
        ] do
      selector = "#context-fact-#{id} [data-variant=text][data-lamp=#{kind}]"
      assert LazyHTML.text(LazyHTML.query(doc, selector)) =~ label
    end
  end

  test "Inspector Context tab stays inside Inspector, shows autonomy, checkpoint, commitments, PRs, watches, and inline fact Confirm/Retract",
       %{conn: conn} do
    %{project: project, pm: pm, repo_slug: repo_slug} =
      fresh_project_and_pm!(
        autonomy: %{"slack_reply" => true, "jira_comment" => true, "cross_domain" => true}
      )

    {:ok, thread} = Threads.create(project, %{title: "Continuity thread"}, by: :owner)

    fact_to_confirm = create_fact!(project, "Deploy freeze", "note", "Active until Friday")
    fact_to_retract = create_fact!(project, "Legacy queue", "note", "Still used")

    due_at = DateTime.add(DateTime.utc_now(), 3600, :second)

    promise =
      Repo.insert!(%Promise{
        agent_id: pm.id,
        project_id: project.id,
        thread_id: thread.id,
        domain: :work,
        summary: "Verify Oban queue drain after deploy",
        next_action: "Check /instances",
        status: :open,
        due_at: due_at
      })

    pr_watch =
      Repo.insert!(%PrWatch{
        repo_slug: repo_slug,
        pr_number: 412,
        domain: :work,
        target_kind: :thread,
        target_ref: thread.id,
        status: :active,
        checks_state: :failure,
        review_state: :review_required,
        mergeable: :mergeable,
        details: %{"title" => "Stabilize continuity tab"},
        wake_on: PrWatch.default_wake_on(),
        expires_at: DateTime.add(DateTime.utc_now(), 86_400, :second)
      })

    watch =
      Repo.insert!(%Watch{
        label: "Watch CI health",
        kind: :interval,
        target_type: :thread,
        target_id: thread.id,
        project_id: project.id,
        domain: :work,
        status: :active,
        interval_seconds: 300,
        next_run_at: DateTime.add(DateTime.utc_now(), 180, :second),
        expires_at: DateTime.add(DateTime.utc_now(), 86_400, :second)
      })

    {:ok, _checkpoint} =
      Checkpoint.record(%{
        thread_id: thread.id,
        agent_id: pm.id,
        project_id: project.id,
        domain: :work,
        trigger: :rotate,
        summary: "Investigated context rotation and verified watches stay alive.",
        open_loops: ["Confirm deploy freeze fact"],
        watch_findings: ["PR #{repo_slug}#412 failing checks"]
      })

    {:ok, view, _html} = live(conn, ~p"/chat/#{thread.id}")

    # Open Inspector via Activity, then click Context tab -> MUST render inside #thread-inspector,
    # NOT close Inspector to open #session-info!
    view |> element("#inspector-toggle") |> render_click()
    assert has_element?(view, "#thread-inspector[data-state=open]")

    view |> element("#inspector-tabs-context") |> render_click()
    render_async(view)
    assert has_element?(view, "#thread-inspector #inspector-context")
    assert has_element?(view, "#inspector-tabs-context[aria-checked=true]")
    refute has_element?(view, "#session-info")

    # Effective Autonomy strip shows cleared direct grants + settings link.
    assert has_element?(view, "#context-autonomy-grants", "Slack replies")
    assert has_element?(view, "#context-autonomy-grants", "Jira comments")
    assert has_element?(view, "#context-autonomy-grants", "Cross-domain")

    assert has_element?(
             view,
             "#context-autonomy-settings[href='/projects/#{project.slug}']",
             "Project settings"
           )

    # Carries across sessions sections render live Snapshot data.
    assert has_element?(
             view,
             "#context-checkpoint",
             "Investigated context rotation and verified watches stay alive."
           )

    assert has_element?(view, "#context-checkpoint", "Confirm deploy freeze fact")
    assert has_element?(view, "#context-fact-#{fact_to_confirm.id}", "Deploy freeze")
    assert has_element?(view, "#context-fact-#{fact_to_retract.id}", "Legacy queue")
    assert has_element?(view, "#context-commitment-#{promise.id}", "Verify Oban queue drain")
    assert has_element?(view, "#context-pr-#{pr_watch.id}", "Stabilize continuity tab")
    assert has_element?(view, "#context-watch-#{watch.id}", "Watch CI health")

    # Inline Confirm updates DB and refreshes Context tab cleanly.
    view |> element("#context-fact-confirm-#{fact_to_confirm.id}") |> render_click()
    assert Repo.get!(Ontology.Fact, fact_to_confirm.id).review == :confirmed
    refute has_element?(view, "#context-fact-confirm-#{fact_to_confirm.id}")

    # Inline Retract removes fact from carried list cleanly.
    view |> element("#context-fact-retract-#{fact_to_retract.id}") |> render_click()
    retracted = Repo.get!(Ontology.Fact, fact_to_retract.id)
    assert retracted.end_reason == :retracted
    assert retracted.retired_at != nil
    refute has_element?(view, "#context-fact-#{fact_to_retract.id}")
  end

  test "rotate_session from stale-version banner and Inspector Context preserves active watches and PR watches",
       %{conn: conn} do
    %{project: project, pm: pm, repo_slug: repo_slug} = fresh_project_and_pm!()
    v1 = Agents.current_version(pm)

    # Create a dormant non-ended session row on v1 and save v2 on the agent so the stale banner shows.
    session =
      Repo.insert!(%Session{
        kind: :chat,
        agent_id: pm.id,
        agent_version_id: v1.id,
        project_id: project.id,
        domain: :work,
        harness: v1.harness,
        model: v1.model,
        profile: v1.profile,
        status: :idle,
        started_at: DateTime.utc_now()
      })

    {:ok, _} =
      Agents.update(:owner, pm, %{instructions: "Updated v2 instructions"}, pm.version)

    watch =
      Repo.insert!(%Watch{
        label: "Keep alive across rotation",
        kind: :interval,
        target_type: :agent,
        target_id: pm.id,
        project_id: project.id,
        domain: :work,
        status: :active,
        interval_seconds: 300,
        next_run_at: DateTime.add(DateTime.utc_now(), 120, :second),
        expires_at: DateTime.add(DateTime.utc_now(), 86_400, :second)
      })

    pr_watch =
      Repo.insert!(%PrWatch{
        repo_slug: repo_slug,
        pr_number: 515,
        domain: :work,
        target_kind: :agent,
        target_ref: pm.id,
        status: :active,
        checks_state: :pending,
        wake_on: PrWatch.default_wake_on(),
        expires_at: DateTime.add(DateTime.utc_now(), 86_400, :second)
      })

    {:ok, view, _html} = live(conn, ~p"/chat/#{pm.slug}")

    # Open Inspector Context tab -> Fresh session (keep memory) is present and triggers rotate_session!
    view |> element("#inspector-toggle") |> render_click()
    view |> element("#inspector-tabs-context") |> render_click()
    render_async(view)

    assert has_element?(
             view,
             "#context-rotate-session[aria-label='Fresh session (keep memory)']",
             "Fresh session"
           )

    view |> element("#context-rotate-session") |> render_click()

    assert render(view) =~ "Fresh session ready; memory and watches preserved."

    # Session rotated to :handed_off, checkpoint persisted, AND watches + PR watches STAYED :active!
    ended = Repo.get!(Session, session.id)
    assert ended.status == :ended
    assert ended.end_reason == :handed_off
    assert Checkpoint.latest_for_session(session.id) != nil
    assert Repo.get!(Watch, watch.id).status == :active
    assert Repo.get!(PrWatch, pr_watch.id).status == :active
  end

  test "continuity_divider shows carried counts on handed-off sessions and View memory opens Inspector Context",
       %{conn: conn} do
    %{project: project, pm: pm} = fresh_project_and_pm!()
    v1 = Agents.current_version(pm)
    {:ok, thread} = Threads.create(project, %{title: "Handed off thread"}, by: :owner)

    prev =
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
        end_reason: :handed_off,
        started_at: DateTime.add(DateTime.utc_now(), -600, :second),
        ended_at: DateTime.add(DateTime.utc_now(), -300, :second)
      })

    {:ok, _cp} =
      Checkpoint.record(prev,
        trigger: :rotate,
        summary: "Carried over from previous session.",
        carried_stats: %{facts: 5, commitments: 2, watches: 1, pr_watches: 2}
      )

    _curr =
      Repo.insert!(%Session{
        kind: :chat,
        agent_id: pm.id,
        agent_version_id: v1.id,
        project_id: project.id,
        thread_id: thread.id,
        handoff_from_id: prev.id,
        domain: :work,
        harness: v1.harness,
        model: v1.model,
        profile: v1.profile,
        status: :idle,
        started_at: DateTime.add(DateTime.utc_now(), -200, :second)
      })

    {:ok, view, _html} = live(conn, ~p"/chat/#{thread.id}")
    render_async(view)

    assert has_element?(
             view,
             "[id^=continuity-divider] [id^=continuity-summary]",
             "Carried 5 facts · 2 commitments · 3 watches"
           )

    assert has_element?(view, "[id^=continuity-view-memory]", "View memory")

    # Tapping View memory opens Inspector Context tab directly.
    view |> element("[id^=continuity-view-memory]") |> render_click()
    assert has_element?(view, "#thread-inspector #inspector-context")
    assert has_element?(view, "#inspector-tabs-context[aria-checked=true]")

    # Session info clearly separates safe rotation vs destructive end-and-stop-watches,
    # omits the duplicate Restart session button, and offers Back to Context.
    view |> element("#thread-info") |> render_click()
    assert has_element?(view, "#session-info #session-info-back", "Back to Context")

    assert has_element?(
             view,
             "#session-info #session-rotate[aria-label='Fresh session (keep memory)']",
             "Fresh session"
           )

    refute has_element?(view, "#session-info #restart-session")

    view |> element("#session-info-back") |> render_click()
    assert has_element?(view, "#thread-inspector #inspector-context")
    refute has_element?(view, "#session-info")

    # Verify thread_components tuck_menu says its times through Stamp.
    refute render(view) =~ "Tomorrow at 9 AM"
    refute render(view) =~ "Next Monday at 9 AM"
  end

  @tag spec: [
         "ontic.web.threads.req.inspector_context_and_continuity",
         "ontic.web.shell.req.prs_federation"
       ]
  test "inline WatchPrSheet works in place from Thread Inspector Ledger and Project Work without navigating away",
       %{conn: conn} do
    %{project: project, pm: pm, repo_slug: repo_slug} = fresh_project_and_pm!()
    {:ok, thread} = Threads.create(project, %{title: "PR watch inline thread"}, by: :owner)

    # 1. Thread Inspector Ledger opens WatchPrSheet in place.
    {:ok, view, _html} = live(conn, ~p"/chat/#{thread.id}")
    view |> element("#inspector-toggle") |> render_click()
    view |> element("#inspector-tabs-ledger") |> render_click()
    render_async(view)
    assert has_element?(view, "#inspector-ledger #ledger-pr-watch-new", "Watch PR")

    view |> element("#ledger-pr-watch-new") |> render_click()
    assert has_element?(view, "#watch-pr-sheet.desk\\:fixed.text-left")
    refute has_element?(view, "#watch-pr-sheet.desk\\:absolute")

    view
    |> form("#watch-pr-form", %{
      "watch" => %{
        "mode" => "repo",
        "repo" => repo_slug,
        "number" => "777",
        "target" => "thread:#{thread.id}",
        "wake_on_present" => "1"
      }
    })
    |> render_submit()

    assert Repo.get_by(PrWatch,
             repo_slug: repo_slug,
             pr_number: 777,
             target_kind: :thread,
             target_ref: thread.id
           ) != nil

    # 2. Project Work tab opens WatchPrSheet in place with ZERO changes to project_live.ex!
    {:ok, proj_view, _html} = live(conn, ~p"/projects/#{project.slug}?tab=work")
    render_async(proj_view)
    assert has_element?(proj_view, "#project-prs #project-work-watch-pr", "Watch PR")

    proj_view |> element("#project-work-watch-pr") |> render_click()
    assert has_element?(proj_view, "#watch-pr-sheet.desk\\:fixed.text-left")
    refute has_element?(proj_view, "#watch-pr-sheet.desk\\:absolute")

    proj_view
    |> form("#watch-pr-form", %{
      "watch" => %{
        "mode" => "repo",
        "repo" => repo_slug,
        "number" => "778",
        "target" => "agent:#{pm.id}",
        "wake_on_present" => "1"
      }
    })
    |> render_submit()

    assert Repo.get_by(PrWatch,
             repo_slug: repo_slug,
             pr_number: 778,
             target_kind: :agent,
             target_ref: pm.id
           ) != nil

    # Direct WatchPrSheet state machine + ThreadContextComponents grid-cols-1 min-w-0 guard.
    assert %{mode: "repo", params: %{"target" => "thread:" <> _, "repo" => ^repo_slug}} =
             OnticWeb.Components.WatchPrSheet.init_sheet(
               focus: :work,
               default_target: "thread:#{thread.id}",
               default_repo: repo_slug
             )

    ctx_html =
      render_component(&ThreadContextComponents.inspector_context/1, %{
        snapshot: Ontic.Context.Snapshot.build(agent: pm, project: project, thread_id: thread.id),
        autonomy: Ontic.Autonomy.effective(project, Agents.current_version(pm)),
        project: project,
        agent: pm,
        live: true,
        mcp: nil,
        now: DateTime.utc_now()
      })

    assert ctx_html =~ "grid-cols-1"
    assert ctx_html =~ "min-w-0"
    assert ctx_html =~ ~s(id="context-rotate-session")
  end

  test "Rail context menu reads on the clock they picked", %{conn: conn} do
    %{project: project} = fresh_project_and_pm!()
    {:ok, thread} = Threads.create(project, %{title: "Snooze 24h check"}, by: :owner)

    for {clock, nine} <- [{nil, "9:00\u00A0AM"}, {"24", "09:00"}] do
      conn = put_connect_params(conn, %{"clock" => clock})
      {:ok, view, _html} = live(conn, ~p"/projects")

      view
      |> with_target("#rail")
      |> render_hook("ctx_open", %{"row" => "thread-row-" <> thread.id, "x" => 100, "y" => 100})

      assert has_element?(view, "#rail-ctx-tomorrow", "Tomorrow at #{nine}")
      assert has_element?(view, "#rail-ctx-monday", "Next Monday at #{nine}")
    end
  end

  test "Inspector Ledger keeps Watch PR trigger when commitments exist with 0 PR watches, headroom sheet anchors cleanly, and continuity divider places at the handoff seam",
       %{conn: conn} do
    %{project: project, pm: pm} = fresh_project_and_pm!()
    {:ok, thread} = Threads.create(project, %{title: "Ledger watch trigger thread"}, by: :owner)

    Repo.insert!(%Promise{
      agent_id: pm.id,
      project_id: project.id,
      thread_id: thread.id,
      domain: :work,
      summary: "Track release readiness",
      status: :open
    })

    {:ok, view, _html} = live(conn, ~p"/chat/#{thread.id}")
    view |> element("#inspector-toggle") |> render_click()
    view |> element("#inspector-tabs-ledger") |> render_click()

    render_async(view)

    # Non-empty Ledger (1 commitment, 0 PR watches) MUST still expose Watch PR!
    assert has_element?(
             view,
             "#inspector-ledger #ledger-prs-section #ledger-pr-watch-new",
             "Watch PR"
           )

    # Headroom sheet anchors to #context-headroom-anchor without narrow relative wrapper and takes a phone row.
    headroom_html =
      render_component(&OnticWeb.Components.ThreadTrustComponents.context_headroom/1, %{
        session: %{usage: %{"context_tokens" => 154_000, "context_window" => 200_000}},
        live: true
      })

    assert headroom_html =~ ~s(id="context-headroom-anchor")
    assert headroom_html =~ ~s(data-anchor="#context-headroom-anchor")
    assert headroom_html =~ "max-desk:order-1"
    assert headroom_html =~ "max-desk:basis-full"
    refute headroom_html =~ ~r/id="composer-context-headroom"[^>]*\brelative\b/

    # Continuity divider places at the exact handoff seam between prior and new session entries.
    t0 = ~U[2026-12-18 01:58:00Z]
    t_handoff = ~U[2026-12-18 02:00:00Z]
    t1 = ~U[2026-12-18 02:01:00Z]
    rotated = %{id: "sess-2", handoff_from_id: "sess-1", started_at: t_handoff}

    placed =
      OnticWeb.ThreadLive.Entries.place_continuity(
        [%{id: "old-1", at: t0}, %{id: "new-1", at: t1}],
        rotated,
        %{facts: 2}
      )

    assert Enum.map(placed, & &1.id) == ["old-1", "continuity-sess-2", "new-1"]

    # When new session has no entries yet, divider sits at the bottom after prior entries.
    bottom =
      OnticWeb.ThreadLive.Entries.place_continuity(
        [%{id: "old-1", at: t0}],
        rotated,
        %{facts: 2}
      )

    assert Enum.map(bottom, & &1.id) == ["old-1", "continuity-sess-2"]

    # When there are no entries at all, divider falls back to the top.
    assert [%{id: "continuity-sess-2", type: :continuity}] =
             OnticWeb.ThreadLive.Entries.place_continuity([], rotated, %{facts: 2})
  end

  test "open ThreadLive viewing a handed-off session auto-attaches live on post-rotation watch wake and refreshes Inspector Context",
       %{conn: conn} do
    _fake = FakeHarness.setup()
    %{project: project, pm: pm} = fresh_project_and_pm!()

    initial_next = DateTime.add(DateTime.utc_now(), 60, :second)

    watch =
      Repo.insert!(%Watch{
        label: "Continuity seam probe",
        kind: :interval,
        target_type: :agent,
        target_id: pm.id,
        project_id: project.id,
        domain: :work,
        status: :active,
        interval_seconds: 60,
        runs_count: 2,
        next_run_at: initial_next,
        expires_at: DateTime.add(DateTime.utc_now(), 86_400, :second)
      })

    {:ok, s1_id} = Runtime.start_session(pm, kind: :chat)

    {:ok, view, _html} = live(conn, ~p"/chat/#{pm.slug}")
    render_async(view, 5_000)

    assert eventually(
             fn -> :sys.get_state(view.pid).socket.assigns.session_id == s1_id end,
             5_000
           )

    :ok =
      Runtime.send_message(
        s1_id,
        "before-handoff-1",
        "Initial turn before rotation\n!reply Before handoff reply"
      )

    assert eventually(fn -> render(view) =~ "Before handoff reply" end, 5_000)

    # Open Inspector Context tab while S1 is live.
    view |> element("#inspector-toggle") |> render_click()
    view |> element("#inspector-tabs-context") |> render_click()
    render_async(view)
    assert has_element?(view, "#context-watch-#{watch.id}", "2 runs")

    assert has_element?(
             view,
             "#context-rotate-session[aria-label='Fresh session (keep memory)']",
             "Fresh session"
           )

    # Rotate the live session -> S1 ends with :handed_off, banner renders, header goes Off.
    view |> element("#context-rotate-session") |> render_click()

    assert eventually(
             fn ->
               assigns = :sys.get_state(view.pid).socket.assigns
               html = render(view)

               assigns.session_id == nil and
                 assigns.presence == :off and
                 html =~ "You handed this thread off"
             end,
             5_000
           )

    refute has_element?(view, "#context-rotate-session")

    # Without any user send or reload, the surviving watch wakes a brand-new live session.
    # Its turn waits for an answer until the page is on it: the fake harness keeps no
    # transcript, so a page that comes after the turn finds no reply to load.
    assert :ok ==
             Deliver.watch(
               watch,
               "[Ontic: Watch] Continuity seam probe wake\n!approval Bash\n!reply Watch wake live reply",
               "watch-#{watch.id}-3"
             )

    next_wake = DateTime.add(DateTime.utc_now(), 120, :second)

    Repo.update_all(
      from(w in Watch, where: w.id == ^watch.id),
      set: [runs_count: 3, last_run_at: DateTime.utc_now(), next_run_at: next_wake]
    )

    Watches.broadcast({:agent, pm.id})

    s2_id = Runtime.lookup({:chat, pm.id})
    assert is_binary(s2_id) and s2_id != s1_id
    assert Repo.get!(Session, s2_id).handoff_from_id == s1_id

    assert eventually(
             fn -> :sys.get_state(view.pid).socket.assigns.session_id == s2_id end,
             5_000
           )

    assert eventually(fn -> Runtime.answer_waiting(s2_id, "req-1", :allow) == :ok end, 5_000)

    # The already-open ThreadLive auto-attaches live with zero user send or reload:
    # 1. session_id updates to S2 and header presence leaves :off
    # 2. "You handed this thread off" banner disappears automatically
    # 3. continuity divider appears at the exact handoff seam between S1 and S2 turns
    # 4. Inspector Context refreshes live (3 runs + Fresh session button back)
    missing = fn ->
      assigns = :sys.get_state(view.pid).socket.assigns
      html = render(view)

      seen = [
        session: assigns.session_id == s2_id,
        presence: assigns.presence != :off,
        no_banner: not (html =~ "You handed this thread off"),
        divider: html =~ "continuity-divider",
        reply: html =~ "Watch wake live reply",
        runs: has_element?(view, "#context-watch-#{watch.id}", "3 runs"),
        fresh:
          has_element?(
            view,
            "#context-rotate-session[aria-label='Fresh session (keep memory)']",
            "Fresh session"
          )
      ]

      for {what, false} <- seen, do: what
    end

    # A failure names what never came.
    eventually(fn -> missing.() == [] end, 5_000)
    assert missing.() == []

    html = render(view)
    {before_pos, _} = :binary.match(html, "Before handoff reply")
    {divider_pos, _} = :binary.match(html, ~s(id="continuity-divider-))
    {reply_pos, _} = :binary.match(html, "Watch wake live reply")
    assert before_pos < divider_pos
    assert divider_pos < reply_pos
  end

  test "open project ThreadLive viewing a handed-off session auto-attaches live on any background session start via presence announcement",
       %{conn: conn} do
    _fake = FakeHarness.setup()
    %{project: project, pm: pm} = fresh_project_and_pm!()
    _fact = create_fact!(project, "Release gate", "note", "Hold until green")
    {:ok, thread} = Threads.create(project, %{title: "Auto reattach project thread"}, by: :owner)

    {:ok, s1_id} = Runtime.start_session(pm, kind: :chat, thread_id: thread.id)

    {:ok, view, _html} = live(conn, ~p"/chat/#{thread.id}")
    render_async(view, 5_000)

    assert eventually(
             fn -> :sys.get_state(view.pid).socket.assigns.session_id == s1_id end,
             5_000
           )

    :ok =
      Runtime.send_message(
        s1_id,
        "before-project-handoff-1",
        "Prior project turn\n!reply Prior project reply"
      )

    assert eventually(fn -> render(view) =~ "Prior project reply" end, 5_000)

    {:ok, _} =
      Runtime.rotate_session(s1_id,
        trigger: :rotate,
        summary: "Carried project context across fresh session."
      )

    assert eventually(
             fn ->
               assigns = :sys.get_state(view.pid).socket.assigns

               assigns.session_id == nil and
                 assigns.presence == :off and
                 render(view) =~ "You handed this thread off"
             end,
             5_000
           )

    # Start a new session directly (as a flow, peer message, or another tab would — no watch broadcast).
    {:ok, s2_id} = Runtime.start_session(pm, kind: :chat, thread_id: thread.id)
    assert s2_id != s1_id
    s2 = Repo.get!(Session, s2_id)
    assert s2.handoff_from_id == s1_id

    # Wait for ThreadLive to auto-attach via presence announcement before sending
    # a FakeHarness reply (FakeHarness does not persist turns to disk).
    assert eventually(
             fn -> :sys.get_state(view.pid).socket.assigns.session_id == s2_id end,
             5_000
           )

    :ok =
      Runtime.send_message(
        s2_id,
        "bg-wake-1",
        "Background wake\n!reply Reattached over presence"
      )

    assert eventually(
             fn ->
               assigns = :sys.get_state(view.pid).socket.assigns
               html = render(view)

               assigns.session_id == s2_id and
                 assigns.presence != :off and
                 not (html =~ "You handed this thread off") and
                 html =~ "continuity-divider" and
                 html =~ "Reattached over presence"
             end,
             5_000
           )

    html = render(view)
    {before_pos, _} = :binary.match(html, "Prior project reply")
    {divider_pos, _} = :binary.match(html, ~s(id="continuity-divider-))
    {reply_pos, _} = :binary.match(html, "Reattached over presence")
    assert before_pos < divider_pos
    assert divider_pos < reply_pos
  end
end
