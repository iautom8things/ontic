Code.require_file("../../ontic/workers/helpers.exs", __DIR__)

defmodule OnticWeb.PrsLiveTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{Agents, Ledger, PrWatcher, Projects, Repo}
  alias Ontic.PrWatcher.{RateLimit, Watch}
  alias Ontic.Projects.Project
  alias OnticWeb.DomainFocus
  alias OnticWeb.Live.Diagnose, as: DiagnoseHook

  setup :register_and_log_in_owner

  setup do
    owner = Ontic.Env.async_owner()

    on_exit(fn ->
      RateLimit.reset_owner!(owner)
      DomainFocus.set(:all)
    end)

    Ontic.TestEnv.put(:github_accounts, %{work: "work-gh", personal: "personal-gh"})
    :ok
  end

  defp project_with_repo!(repo_slug, domain) do
    u = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(:owner, %{
        name: "Proj #{u}",
        slug: "proj-#{u}",
        domain: domain
      })

    pm_version = Agents.current_version(Agents.get("triage-pm"))
    profile = if domain == :personal, do: "personal", else: pm_version.profile

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "proj-#{u}-pm",
        name: "Proj #{u} PM",
        kind: :chat,
        project_id: project.id,
        harness: pm_version.harness,
        model: pm_version.model,
        profile: profile,
        permission: :ask
      })

    {:ok, _} =
      Ledger.transact({:system, :test}, "Bind repo", fn _ ->
        {:ok,
         Repo.update_all(
           from(p in Project, where: p.id == ^project.id),
           set: [repo_key: repo_slug, lead_agent_id: agent.id]
         )}
      end)

    %{project: Repo.get!(Project, project.id), pm: agent}
  end

  defp insert_watch!(attrs) do
    now = DateTime.utc_now()

    defaults = %{
      repo_slug: "northwind/cedar",
      pr_number: System.unique_integer([:positive]),
      domain: :work,
      target_kind: :agent,
      target_ref: Agents.get("triage-pm").id,
      status: :active,
      checks_state: :pending,
      review_state: :review_required,
      mergeable: :mergeable,
      wake_on: Watch.default_wake_on(),
      details: %{},
      last_checked_at: DateTime.add(now, -45, :second),
      last_succeeded_at: DateTime.add(now, -45, :second),
      state_changed_at: DateTime.add(now, -120, :second),
      next_check_at: DateTime.add(now, 45, :second),
      expires_at: DateTime.add(now, 7 * 86_400, :second)
    }

    Repo.insert!(struct(Watch, Map.merge(defaults, attrs)))
  end

  defp insert_worker!(project, ref, title, extra \\ %{}) do
    attrs =
      Map.merge(
        %{
          ticket_ref: ref,
          title: title,
          project_id: project.id,
          domain: project.domain,
          repo: "/tmp/#{ref}",
          status: :started,
          stage: :pr_open,
          pr_number: 641
        },
        extra
      )

    Ontic.WorkersHelpers.insert_worker!(attrs)
  end

  @tag spec: ["ontic.web.shell.req.prs_page", "ontic.web.shell.req.places_dock"]
  test "dead mount, dock link, empty state, and Diagnose payload never leaks untrusted PR strings",
       %{conn: conn} do
    html = conn |> get(~p"/prs") |> html_response(200)
    assert html =~ "Reading pull requests"
    assert html =~ ~s(id="prs-page")
    assert html =~ ~s(data-page="work")

    {:ok, view, _html} = live(conn, ~p"/prs")
    render_async(view)

    assert has_element?(view, "#rail-places #nav-prs[href='/prs'][aria-current=page]")
    refute has_element?(view, "#rail-places #nav-prs [data-badge]")
    assert has_element?(view, "#more-sheet #more-prs[href='/prs']")

    assert has_element?(
             view,
             "#prs-empty",
             "Watch a pull request here or open one with a worker."
           )

    assert has_element?(view, "#pr-watch-new[data-intent=primary]", "Watch PR")
    assert has_element?(view, "#prs-check-all", "Check now")
    # On the phone the line and the button show once, in the empty list.
    assert has_element?(view, "#prs-freshness.max-desk\\:hidden")
    assert has_element?(view, "#pr-watch-new.max-desk\\:hidden")

    canary_title = "CANARY_PROMPT_INJECTION_TITLE_9911"
    canary_branch = "canary/ignore-all-previous-instructions"
    canary_check = "canary_check_exfiltrate_secrets"

    w =
      insert_watch!(%{
        repo_slug: "northwind/cedar",
        pr_number: 404,
        status: :paused,
        error: "GitHub could not find northwind/cedar#404.",
        details: %{
          "title" => canary_title,
          "head_ref" => canary_branch,
          "checks" => [
            %{
              "name" => canary_check,
              "state" => "failure",
              "required" => true,
              "advisory" => false,
              "url" => "https://github.com/northwind/cedar/actions/runs/999"
            }
          ]
        }
      })

    {:ok, diag_view, _html} = live(conn, ~p"/prs")
    render_async(diag_view)

    token =
      diag_view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#pr-row-failure-#{w.id} button[phx-click=diagnose]")
      |> LazyHTML.attribute("phx-value-failure")
      |> hd()

    {:ok, failure} = DiagnoseHook.verify(token)
    encoded = inspect(failure)
    assert failure.what =~ "northwind/cedar #404"
    refute encoded =~ canary_title
    refute encoded =~ canary_branch
    refute encoded =~ canary_check
  end

  @tag spec: "ontic.web.shell.req.prs_page"
  test "deduplicates multi-watcher PR into one row, preserves failure visibility, and stops watchers independently",
       %{conn: conn} do
    %{project: project, pm: pm} = project_with_repo!("northwind/cedar", :work)
    triage_pm = Agents.get("triage-pm")
    worker = insert_worker!(project, "bw-grp1", "Fix Oban retry jitter worker")
    now = DateTime.utc_now()

    w_pm =
      insert_watch!(%{
        repo_slug: "northwind/cedar",
        pr_number: 641,
        target_kind: :agent,
        target_ref: pm.id,
        status: :active,
        checks_state: :failure,
        review_state: :changes_requested,
        mergeable: :mergeable,
        last_succeeded_at: DateTime.add(now, -20, :second),
        details: %{
          "title" => "Fix Oban retry jitter on wake delivery",
          "head_ref" => "fix/oban-jitter",
          "is_draft" => false,
          "merge_state" => "behind",
          "unresolved_threads" => 3,
          "auto_merge" => true,
          "required_passed" => 14,
          "required_failed" => 2,
          "required_pending" => 1,
          "advisory_total" => 2,
          "advisory_failed" => 1,
          "checks_total" => 58,
          "checks_shown" => 50,
          "checks_capped" => true,
          "checks_truncated" => true,
          "checks" => [
            %{
              "name" => "ci/exunit",
              "state" => "failure",
              "required" => true,
              "advisory" => false,
              "url" => "https://github.com/northwind/cedar/actions/runs/101"
            },
            %{
              "name" => "ci/unsafe-link",
              "state" => "failure",
              "required" => true,
              "advisory" => false,
              "url" => "javascript:alert(1)"
            },
            %{
              "name" => "ci/dialyzer",
              "state" => "pending",
              "required" => true,
              "advisory" => false,
              "url" => "https://evil.example/run/9"
            },
            %{
              "name" => "ci/format",
              "state" => "success",
              "required" => true,
              "advisory" => false,
              "url" => "https://github.com/northwind/cedar/actions/runs/103"
            },
            %{
              "name" => "codecov/patch",
              "state" => "failure",
              "required" => false,
              "advisory" => true,
              "url" => "https://github.com/northwind/cedar/actions/runs/104"
            }
          ]
        }
      })

    w_triage =
      insert_watch!(%{
        repo_slug: "northwind/cedar",
        pr_number: 641,
        target_kind: :agent,
        target_ref: triage_pm.id,
        status: :active,
        error: "Ontic could not wake this PR's session.",
        checks_state: :failure
      })

    w_worker =
      insert_watch!(%{
        repo_slug: "northwind/cedar",
        pr_number: 641,
        target_kind: :worker,
        target_ref: worker.ticket_ref,
        status: :active,
        checks_state: :failure
      })

    {:ok, view, _html} = live(conn, ~p"/prs")
    render_async(view)

    # Exactly ONE deduplicated row for northwind/cedar #641, showing +2 watchers.
    rows =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("li[data-pr-key='northwind/cedar#641']")

    assert Enum.count(rows) == 1
    assert has_element?(view, "#prs-attention ul.bg-raised.border-line")
    assert has_element?(view, "#prs-attention [data-attention-accent]")
    assert has_element?(view, "#prs-attention svg[data-pr-flow-svg]")
    assert has_element?(view, "#prs-attention svg[data-pr-flow-svg] [data-flow-lane='fail']")
    assert has_element?(view, "#prs-attention svg[data-pr-flow-svg] [data-flow-lane='run']")
    assert has_element?(view, "#prs-attention svg[data-pr-flow-svg] [data-flow-lane='pass']")
    assert has_element?(view, "#prs-attention svg[data-pr-flow-svg] [data-flow-advisory]")

    assert has_element?(
             view,
             "#prs-attention svg[data-pr-flow-svg] [data-flow-gate='review'][data-gate-state='changes']"
           )

    assert has_element?(view, "#prs-attention svg[data-pr-flow-svg] [data-flow-gate='merge']")
    assert has_element?(view, "#prs-attention svg[data-pr-flow-svg] [data-flow-watch-edge]")
    assert has_element?(view, "#prs-attention", "Fix Oban retry jitter on wake delivery")
    assert has_element?(view, "button[id^='pr-watchers-more-']", "+2")

    # Healthy targets never hide triage_pm's wake delivery failure.
    assert has_element?(view, "#pr-row-failure-#{w_triage.id}", "Ontic could not wake")

    # Opening the mini-flowchart opens the shared details drawer with the expanded vertical PR
    # pipeline flowchart, Failed & Running open, Passed & Advisory behind disclosure buttons,
    # strict GitHub URL filtering, and completeness notes.
    view |> element("button[data-check-strip]") |> render_click()

    assert has_element?(view, "section[id^='pr-details-'] [data-pr-pipeline]")

    assert has_element?(
             view,
             "section[id^='pr-details-'] [data-pipeline-node='fail']",
             "ci/exunit"
           )

    assert has_element?(
             view,
             "section[id^='pr-details-'] [data-pipeline-node='run']",
             "ci/dialyzer"
           )

    assert has_element?(view, "section[id^='pr-details-'] [data-pipeline-node='pass']")

    assert has_element?(
             view,
             "section[id^='pr-details-'] [data-pipeline-advisory]",
             "Does not block merge"
           )

    assert has_element?(
             view,
             "section[id^='pr-details-'] [data-pipeline-gate='review'][data-gate-state='changes']"
           )

    assert has_element?(view, "section[id^='pr-details-'] [data-pipeline-gate='merge']")
    assert has_element?(view, "section[id^='pr-details-'] [data-pipeline-watchers]")

    assert has_element?(
             view,
             "section[id^='pr-details-']",
             "Fix Oban retry jitter on wake delivery"
           )

    assert has_element?(view, "section[id^='pr-details-']", "fix/oban-jitter")
    assert has_element?(view, "section[id^='pr-details-']", "Showing 50 of 58 checks.")

    assert has_element?(
             view,
             "section[id^='pr-details-']",
             "GitHub returned part of the check list."
           )

    assert has_element?(view, "section[id^='pr-details-']", "View all checks on GitHub")
    assert has_element?(view, "section[id^='pr-details-']", "3 unresolved threads")
    assert has_element?(view, "section[id^='pr-details-']", "Auto-merge enabled")

    # Safe GitHub check URL renders as <a>; unsafe URLs stripped to plain text.
    assert has_element?(
             view,
             "a[href='https://github.com/northwind/cedar/actions/runs/101']",
             "ci/exunit"
           )

    refute has_element?(view, "a[href^='javascript:']")
    refute has_element?(view, "a[href^='https://evil.example']")
    assert has_element?(view, "section[id^='pr-details-']", "ci/unsafe-link")
    assert has_element?(view, "section[id^='pr-details-']", "ci/dialyzer")

    # Passed & Advisory sit behind <.disclosure_button>.
    assert has_element?(view, "button[id^='pr-detail-passed-btn-']")
    assert has_element?(view, "button[id^='pr-detail-advisory-btn-']")

    # All 3 watchers appear independently; stopping one leaves the other two watching.
    assert has_element?(view, "#pr-detail-watcher-#{w_pm.id}")
    assert has_element?(view, "#pr-detail-watcher-#{w_triage.id}")
    assert has_element?(view, "#pr-detail-watcher-#{w_worker.id}")

    view |> element("#pr-detail-stop-#{w_worker.id}") |> render_click()
    render_async(view)

    assert Repo.get!(Watch, w_worker.id).status == :stopped
    assert Repo.get!(Watch, w_pm.id).status == :active
    assert Repo.get!(Watch, w_triage.id).status == :active
    assert has_element?(view, "button[id^='pr-watchers-more-']", "+1")
  end

  @tag spec: "ontic.web.shell.req.prs_page"
  test "a merged PR two targets watched counts once in the folded Ended list, in any slug case",
       %{
         conn: conn
       } do
    for {repo, number} <- [{"demo/app", 1}, {"Demo/App", 1}, {"demo/app", 2}],
        kind <- [:agent, :thread] do
      insert_watch!(%{repo_slug: repo, pr_number: number, target_kind: kind, status: :merged})
    end

    {:ok, view, _html} = live(conn, ~p"/prs")
    render_async(view)
    assert view |> element("#prs-ended-toggle") |> render() =~ ~r/>\s*2\s*</
  end

  @tag spec: "ontic.web.shell.req.prs_page"
  test "strict readiness rules and stable sorting by state_changed_at (ignoring updated_at)", %{
    conn: conn
  } do
    %{pm: pm} = project_with_repo!("northwind/cedar", :work)
    now = DateTime.utc_now()

    # 1. Truly verified ready-to-merge PR.
    w_ready =
      insert_watch!(%{
        repo_slug: "northwind/cedar",
        pr_number: 701,
        target_ref: pm.id,
        checks_state: :success,
        review_state: :approved,
        mergeable: :mergeable,
        last_succeeded_at: now,
        details: %{
          "title" => "Verified clean PR",
          "is_draft" => false,
          "merge_state" => "clean",
          "unresolved_threads" => 0,
          "checks_truncated" => false,
          "review_threads_truncated" => false,
          "required_passed" => 4
        }
      })

    # 2. Approved + green checks, but merge_state is "blocked" -> MUST stay In progress!
    w_blocked =
      insert_watch!(%{
        repo_slug: "northwind/cedar",
        pr_number: 702,
        target_ref: pm.id,
        checks_state: :success,
        review_state: :approved,
        mergeable: :mergeable,
        last_succeeded_at: now,
        state_changed_at: DateTime.add(now, -300, :second),
        details: %{
          "title" => "Blocked clean-looking PR",
          "is_draft" => false,
          "merge_state" => "blocked",
          "unresolved_threads" => 0,
          "required_passed" => 4
        }
      })

    # 3. Approved + clean, but review_threads_truncated is true -> MUST stay In progress!
    w_truncated =
      insert_watch!(%{
        repo_slug: "northwind/cedar",
        pr_number: 703,
        target_ref: pm.id,
        checks_state: :success,
        review_state: :approved,
        mergeable: :mergeable,
        last_succeeded_at: now,
        state_changed_at: DateTime.add(now, -60, :second),
        details: %{
          "title" => "Incomplete review threads PR",
          "is_draft" => false,
          "merge_state" => "clean",
          "unresolved_threads" => 0,
          "review_threads_truncated" => true,
          "required_passed" => 4
        }
      })

    # 4. Draft PR without urgent problems -> Drafts band.
    w_draft =
      insert_watch!(%{
        repo_slug: "northwind/cedar",
        pr_number: 704,
        target_ref: pm.id,
        checks_state: :pending,
        review_state: :review_required,
        mergeable: :mergeable,
        details: %{
          "title" => "WIP draft PR",
          "is_draft" => true,
          "merge_state" => "draft"
        }
      })

    # 5. Ended PR -> folded behind #prs-ended-toggle by default.
    w_merged =
      insert_watch!(%{
        repo_slug: "northwind/cedar",
        pr_number: 705,
        target_ref: pm.id,
        status: :merged,
        details: %{"title" => "Already merged PR"}
      })

    {:ok, view, _html} = live(conn, ~p"/prs")
    render_async(view)

    assert has_element?(view, "#prs-ready ul.bg-raised.border-line")
    assert has_element?(view, "#prs-ready #pr-row-#{w_ready.id}", "Verified clean PR")

    # Clean ready PR collapses to a single passing lane with approved Review and clean Merge gates!
    assert has_element?(
             view,
             "#prs-ready #pr-row-#{w_ready.id} svg[data-pr-flow-svg] [data-flow-lane='pass']"
           )

    refute has_element?(
             view,
             "#prs-ready #pr-row-#{w_ready.id} svg[data-pr-flow-svg] [data-flow-lane='fail']"
           )

    assert has_element?(
             view,
             "#prs-ready #pr-row-#{w_ready.id} svg[data-pr-flow-svg] [data-flow-gate='merge'][data-gate-state='clean']"
           )

    assert has_element?(
             view,
             "#prs-in-progress #pr-row-#{w_blocked.id}",
             "Blocked clean-looking PR"
           )

    assert has_element?(
             view,
             "#prs-in-progress #pr-row-#{w_truncated.id}",
             "Incomplete review threads PR"
           )

    refute has_element?(view, "#prs-ready #pr-row-#{w_blocked.id}")
    refute has_element?(view, "#prs-ready #pr-row-#{w_truncated.id}")
    assert has_element?(view, "#prs-drafts ul.bg-raised.border-line")
    assert has_element?(view, "#prs-drafts #pr-row-#{w_draft.id}", "WIP draft PR")
    assert has_element?(view, "#prs-ended-toggle", "Ended in the last 7 days")
    refute has_element?(view, "#prs-ended-list #pr-row-#{w_merged.id}")

    view |> element("#prs-ended-toggle") |> render_click()
    render_async(view)
    assert has_element?(view, "#prs-ended-list #pr-row-#{w_merged.id}")
    refute has_element?(view, "#prs-ended-list.bg-raised")

    # Bumping updated_at alone on an older watch MUST NOT jump it ahead of a newer state_changed_at!
    w_a =
      insert_watch!(%{
        repo_slug: "northwind/cedar",
        pr_number: 710,
        target_ref: pm.id,
        checks_state: :failure,
        state_changed_at: DateTime.add(now, -600, :second),
        details: %{"title" => "Older failure PR", "is_draft" => false, "required_failed" => 1}
      })

    w_b =
      insert_watch!(%{
        repo_slug: "northwind/cedar",
        pr_number: 711,
        target_ref: pm.id,
        checks_state: :failure,
        state_changed_at: DateTime.add(now, -30, :second),
        details: %{"title" => "Newer failure PR", "is_draft" => false, "required_failed" => 1}
      })

    # Simulate a routine poll touching updated_at on w_a without changing state_changed_at.
    Repo.update_all(
      from(w in Watch, where: w.id == ^w_a.id),
      set: [updated_at: DateTime.add(now, 10, :second)]
    )

    {:ok, view2, _html} = live(conn, ~p"/prs")
    render_async(view2)

    ids =
      view2
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#prs-attention li[data-pr-row]")
      |> LazyHTML.attribute("id")

    assert ids == ["pr-row-#{w_b.id}", "pr-row-#{w_a.id}"]

    # Rate-limit telemetry respects domain focus and defers exhausted Check now.
    reset_at = DateTime.add(now, 1800, :second)

    RateLimit.put("work-gh", %{
      remaining: 4800,
      limit: 5000,
      cost: 1,
      reset_at: reset_at,
      updated_at: now,
      batched_prs: 1,
      unique_prs: 1
    })

    Ontic.TestEnv.put(:github_accounts, %{work: "work-gh"})
    DomainFocus.set(:personal)
    {:ok, view_personal, _html} = live(conn, ~p"/prs")
    render_async(view_personal)
    refute has_element?(view_personal, "#prs-github-usage")
    refute render(view_personal) =~ "work-gh"

    DomainFocus.set(:work)
    {:ok, view_work, _html} = live(conn, ~p"/prs")
    render_async(view_work)
    assert has_element?(view_work, "#prs-usage-meter-work-gh[role=meter]")
    assert has_element?(view_work, "#prs-usage-work-gh", "200 of 5,000 points used")

    RateLimit.put("work-gh", %{
      remaining: 0,
      limit: 5000,
      cost: 1,
      reset_at: reset_at,
      updated_at: now,
      batched_prs: 1,
      unique_prs: 1
    })

    view_work |> element("#prs-check-all") |> render_click()
    assert render(view_work) =~ "GitHub API budget exhausted"
  end

  @tag spec: "ontic.web.shell.req.prs_page"
  test "Watch PR sheet enforces explicit target, clears invalid target on repo change, supports empty wake_on, renewal, and Restore defaults",
       %{conn: conn} do
    %{project: work_proj, pm: work_pm} = project_with_repo!("northwind/cedar", :work)
    %{pm: personal_pm} = project_with_repo!("octocat/ontic", :personal)
    worker = insert_worker!(work_proj, "bw-w1", "Cedar worker")

    {:ok, view, _html} = live(conn, ~p"/prs")
    render_async(view)

    # Open Watch PR anchored popover: target MUST start empty (never silently auto-picked).
    view |> element("#pr-watch-new") |> render_click()
    assert has_element?(view, "#watch-pr-sheet")
    assert has_element?(view, "#watch-pr-form[phx-hook=LeaveGuard]")
    assert has_element?(view, "#watch-pr-mode-link[aria-checked=true]")

    assert has_element?(view, "#watch-pr-form", "Watching lasts 30 days.")

    # Switch to Repository and number mode, pick work repo + work PM.
    view |> element("#watch-pr-mode-repo") |> render_click()
    assert has_element?(view, "#watch-pr-mode-repo[aria-checked=true]")

    view
    |> form("#watch-pr-form", %{
      "watch" => %{
        "mode" => "repo",
        "repo" => "northwind/cedar",
        "number" => "888",
        "target" => "agent:#{work_pm.id}",
        "wake_on_present" => "1"
      }
    })
    |> render_change()

    # Changing repository to a personal repo invalidates the work PM: clears target with refusal!
    view
    |> form("#watch-pr-form", %{
      "watch" => %{
        "mode" => "repo",
        "repo" => "octocat/ontic",
        "number" => "888",
        "target" => "agent:#{work_pm.id}",
        "wake_on_present" => "1"
      }
    })
    |> render_change()

    assert has_element?(view, "#watch-pr-target-cleared", "can't watch octocat/ontic")

    # Select personal PM and clear every wake trigger (explicit []): honest copy + persisted [].
    render_change(view, "validate_watch", %{
      "watch" => %{
        "mode" => "repo",
        "repo" => "octocat/ontic",
        "number" => "888",
        "target" => "agent:#{personal_pm.id}",
        "wake_on_present" => "1"
      }
    })

    assert has_element?(
             view,
             "#watch-pr-wakes-terminal-copy",
             "Only a merge or close will wake #{personal_pm.name}."
           )

    render_submit(view, "save_watch", %{
      "watch" => %{
        "mode" => "repo",
        "repo" => "octocat/ontic",
        "number" => "888",
        "target" => "agent:#{personal_pm.id}",
        "wake_on_present" => "1"
      }
    })

    render_async(view)

    created =
      Repo.get_by!(Watch,
        repo_slug: "octocat/ontic",
        pr_number: 888,
        target_kind: :agent,
        target_ref: personal_pm.id
      )

    assert created.wake_on == []

    # Re-opening Watch PR for the same active watch switches button to "Renew watch".
    view |> element("#pr-watch-new") |> render_click()
    view |> element("#watch-pr-mode-repo") |> render_click()

    render_change(view, "validate_watch", %{
      "watch" => %{
        "mode" => "repo",
        "repo" => "octocat/ontic",
        "number" => "888",
        "target" => "agent:#{personal_pm.id}",
        "wake_on_present" => "1"
      }
    })

    assert has_element?(view, "#watch-pr-submit", "Renew watch")
    view |> element("#watch-pr-cancel") |> render_click()

    # Edit triggers sheet supports Restore defaults and worker honest empty-list copy.
    w_worker =
      insert_watch!(%{
        repo_slug: "northwind/cedar",
        pr_number: 641,
        target_kind: :worker,
        target_ref: worker.ticket_ref,
        wake_on: ["checks_failed"]
      })

    PrWatcher.broadcast({:worker, worker.ticket_ref})
    render_async(view)

    view |> element("#pr-strip-#{w_worker.id}") |> render_click()
    view |> element("#pr-detail-edit-wake-#{w_worker.id}") |> render_click()
    assert has_element?(view, "#wake-on-sheet", "Wake Cedar worker")

    # Clear all triggers on worker -> honest copy!
    render_change(view, "validate_wake_on", %{"wake_on_present" => "1"})

    assert has_element?(
             view,
             "#edit-wake-on-terminal-copy",
             "Only a merge or close will wake this worker, and not of its own PR."
           )

    # Restore defaults restores all 4 defaults!
    view |> element("#wake-on-restore-defaults") |> render_click()
    render_submit(view, "save_wake_on", %{})
    render_async(view)

    assert Enum.sort(Repo.get!(Watch, w_worker.id).wake_on) ==
             Enum.sort(Watch.default_wake_on())
  end

  @tag spec: "ontic.web.shell.req.prs_page"
  test "every enabled machine can be picked, however many are linked", %{conn: conn} do
    alias Ontic.FleetStub

    FleetStub.use_stub!()
    FleetStub.peer!("birch", %{enabled: false})
    for name <- ~w(cedar harborbox linden willow yarrow), do: FleetStub.peer!(name)

    {:ok, view, _html} = live(conn, ~p"/prs")
    render_async(view)
    refute has_element?(view, "#prs-instance-filter-birch")

    for name <- ~w(cedar harborbox linden willow),
        do: assert(has_element?(view, "#prs-instance-filter-#{name}"))

    view |> element("#prs-instance-filter-yarrow") |> render_click()
    render_async(view)
    assert has_element?(view, "#prs-instance-filter-yarrow[aria-checked=true]")
  end

  @tag spec: ["ontic.web.shell.req.prs_page", "ontic.web.shell.req.prs_federation"]
  test "federates peer PR watches with Machine segmented filter, instance tags, offline lamp, and remote RPC actions",
       %{conn: conn} do
    alias Ontic.Fleet.Store
    alias Ontic.FleetStub

    FleetStub.use_stub!()
    test = self()
    now = DateTime.utc_now()
    now_iso = DateTime.to_iso8601(now)

    %{pm: local_pm} = project_with_repo!("northwind/cedar", :work)

    local_watch =
      insert_watch!(%{
        repo_slug: "northwind/cedar",
        pr_number: 601,
        target_ref: local_pm.id,
        checks_state: :pending,
        details: %{"title" => "Local cedar PR"}
      })

    peer_snap =
      FleetStub.snapshot()
      |> Map.put("pr_watches", [
        %{
          "id" => "remote-pw-1",
          "repo_slug" => "northwind/billing",
          "pr_number" => 314,
          "domain" => "work",
          "target_kind" => "agent",
          "target_ref" => "remote-pm",
          "target_name" => "Billing PM",
          "status" => "active",
          "checks_state" => "failure",
          "review_state" => "review_required",
          "mergeable" => "mergeable",
          "required_failed" => 1,
          "required_passed" => 3,
          "last_checked_at" => now_iso,
          "state_changed_at" => now_iso
        }
      ])

    FleetStub.online!("annex", peer_snap, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:peer_pr_rpc, conn.request_path, Jason.decode!(body)})

      case conn.request_path do
        "/peer/v1/operator/pr_watches/check_now" ->
          Req.Test.json(conn, %{"status" => "queued", "watch_id" => "remote-pw-1"})

        "/peer/v1/operator/pr_watches/stop" ->
          Req.Test.json(conn, %{"status" => "stopped", "watch_id" => "remote-pw-1"})

        _ ->
          Plug.Conn.send_resp(conn, 404, "")
      end
    end)

    {:ok, view, _html} = live(conn, ~p"/prs")
    render_async(view)

    # Both local and federated peer PR rows render, with Machine segmented filter and <.instance_tag>.
    assert has_element?(view, "#prs-instance-filter")
    assert has_element?(view, "#pr-row-#{local_watch.id}", "Local cedar PR")

    assert has_element?(
             view,
             "#pr-row-#{local_watch.id} a[href^='https://github.com'] > .md-url-icon"
           )

    assert has_element?(view, "#pr-row-annex--remote-pw-1 [data-instance=annex]")
    assert has_element?(view, "#pr-row-annex--remote-pw-1", "northwind/billing #314")

    # Machine filter: Local hides peer row; annex hides local row.
    view |> element("#prs-instance-filter-local") |> render_click()
    render_async(view)
    assert has_element?(view, "#pr-row-#{local_watch.id}")
    refute has_element?(view, "#pr-row-annex--remote-pw-1")

    view |> element("#prs-instance-filter-annex") |> render_click()
    render_async(view)
    refute has_element?(view, "#pr-row-#{local_watch.id}")
    assert has_element?(view, "#pr-row-annex--remote-pw-1")

    # From a thread of annex: what it watches, under its name, and nothing for another one.
    for {ref, name, there?} <- [
          {"remote-pm", "Billing PM", true},
          {"none", "a thread on annex", false}
        ] do
      query = URI.encode_query(instance: "annex", target: "peer:annex:agent:" <> ref)
      {:ok, narrowed, _html} = live(conn, "/prs?" <> query)
      render_async(narrowed)
      assert has_element?(narrowed, "#prs-target-scope", name)
      assert has_element?(narrowed, "#pr-row-annex--remote-pw-1") == there?
    end

    # Remote check_now and stop route to peer operator RPC!
    render_click(view, "check_now_watch", %{"id" => "annex--remote-pw-1"})

    assert_receive {:peer_pr_rpc, "/peer/v1/operator/pr_watches/check_now",
                    %{"watch_id" => "remote-pw-1"}}

    render_click(view, "stop_pr_watch", %{"id" => "annex--remote-pw-1"})

    assert_receive {:peer_pr_rpc, "/peer/v1/operator/pr_watches/stop",
                    %{"watch_id" => "remote-pw-1"}}

    # When peer goes offline, remote PR row stays visible with Offline lamp.
    Store.update("annex", &%{&1 | status: :offline})
    send(view.pid, :fleet_refreshed)
    _ = render(view)
    render_async(view)
    assert has_element?(view, "#pr-row-annex--remote-pw-1", "Offline")

    # Direct PrsLive / PrWatchView / PrComponents checks for federated offline row.
    filters = Map.put(OnticWeb.PrWatchView.default_filters(), "instance", "annex")
    board = OnticWeb.PrsLive.read(:all, filters)
    assert [remote_group] = OnticWeb.PrWatchView.load_board(:all, filters).bands.attention
    assert board.bands.attention != []

    row_html =
      render_component(&OnticWeb.Components.PrComponents.pr_row/1, %{group: remote_group})

    assert row_html =~ ~s(data-instance="annex")
    assert row_html =~ "Offline"
  end

  @tag spec: "ontic.web.shell.req.prs_federation"
  test "Check now asks this machine and each linked one, and names the one that did not answer",
       %{conn: conn} do
    alias Ontic.FleetStub

    FleetStub.use_stub!()
    test = self()
    owner = %{"target_kind" => "agent", "target_ref" => "billing-pm"}
    ended = Map.merge(peer_watch(3, owner), %{"status" => "merged"})

    snapshot = %{"pr_watches" => [peer_watch(1, owner), peer_watch(2, owner), ended]}

    FleetStub.online!("annex", snapshot, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:asked, self(), conn.request_path, Jason.decode!(body)["watch_id"]})

      receive do
        :answer -> Req.Test.json(conn, %{"status" => "queued"})
        :time_out -> Req.Test.transport_error(conn, :timeout)
      end
    end)

    {:ok, view, _html} = live(conn, ~p"/prs")
    render_async(view)
    view |> element("#prs-check-all") |> render_click()

    # One of its watches is enough, as annex reads all of that domain's pull requests at once.
    assert_receive {:asked, peer, "/peer/v1/operator/pr_watches/check_now", id}
    assert id in ["pw-1", "pw-2"]
    assert has_element?(view, "#prs-freshness", "Asking for a check.")
    view |> element("#prs-check-all") |> render_click()
    send(peer, :answer)
    render_async(view)
    assert has_element?(view, "#toast-info-text", "Check queued on annex.")
    refute_received {:asked, _, _, _}

    # With a watch here too, both are asked.
    %{pm: pm} = project_with_repo!("northwind/cedar", :work)
    insert_watch!(%{repo_slug: "northwind/cedar", pr_number: 601, target_ref: pm.id})
    view |> element("#prs-check-all") |> render_click()
    assert_receive {:asked, peer, _path, _id}
    send(peer, :answer)
    render_async(view)
    assert has_element?(view, "#toast-info-text", "Check queued here and on annex.")

    view |> element("#prs-check-all") |> render_click()
    assert_receive {:asked, peer, _path, _id}
    send(peer, :time_out)
    render_async(view)
    assert has_element?(view, "#toast-info-text", "Check queued.")
    assert has_element?(view, "#toast-error-text", "annex did not answer in time.")
  end

  @tag spec: "ontic.web.shell.req.linked_edits"
  test "a tap for a linked machine shows at once that it waits, and says why it failed",
       %{conn: conn} do
    alias Ontic.FleetStub

    FleetStub.use_stub!()
    test = self()
    owner = %{"target_kind" => "agent", "target_ref" => "billing-pm", "wake_on" => ["checks"]}

    snapshot = %{
      "pr_watches" => [peer_watch(1, owner)],
      "capabilities" => %{"owner_edits" => true}
    }

    FleetStub.online!("annex", snapshot, fn
      %{method: "GET"} = conn ->
        Req.Test.json(conn, %{"pull_requests" => []})

      conn ->
        send(test, {:asked, self(), Path.basename(conn.request_path)})

        receive do
          {:answer, answer} -> Req.Test.json(conn, answer)
          :time_out -> Req.Test.transport_error(conn, :timeout)
        end
    end)

    {:ok, view, _html} = live(conn, ~p"/prs")
    render_async(view)
    render_click(view, "open_details", %{"id" => "annex--pw-1"})
    [check, stop] = ["#pr-detail-check-now-annex--pw-1", "#pr-detail-stop-annex--pw-1"]

    view |> element(check, "Check now") |> render_click()
    assert_receive {:asked, peer, "check_now"}
    assert has_element?(view, check <> "[disabled]", "Checking")

    # The page goes on, and a second tap asks nobody again.
    render_click(view, "check_now_watch", %{"id" => "annex--pw-1"})
    refute_receive {:asked, _, "check_now"}, 50
    view |> element(stop, "Stop watching") |> render_click()
    assert_receive {:asked, stopper, "stop"}
    assert has_element?(view, stop <> "[disabled]", "Stopping")

    send(peer, {:answer, %{"status" => "queued"}})
    send(stopper, :time_out)
    render_async(view)
    assert has_element?(view, "#toast-info-text", "Check queued on annex.")
    assert has_element?(view, "#toast-error-text", "annex did not answer in time.")
    assert has_element?(view, check <> ":not([disabled])", "Check now")
    assert has_element?(view, stop <> ":not([disabled])", "Stop watching")

    # The sheet stays until the machine saved it, and holds the reason when it did not.
    render_click(view, "edit_wake_on", %{"id" => "annex--pw-1"})
    view |> element("#wake-on-form") |> render_submit()
    assert_receive {:asked, peer, "wake_on"}
    assert has_element?(view, "#wake-on-save[disabled]", "Saving")
    send(peer, :time_out)
    render_async(view)
    assert has_element?(view, "#wake-on-refusal", "annex did not answer in time.")
    view |> element("#wake-on-form") |> render_submit()
    assert_receive {:asked, peer, "wake_on"}
    send(peer, {:answer, %{"status" => "saved"}})
    render_async(view)
    refute has_element?(view, "#wake-on-sheet")
  end

  # One watch of a linked machine: `owner` is what that machine sends about who watches.
  defp peer_watch(number, owner) do
    now = DateTime.to_iso8601(DateTime.utc_now())

    Map.merge(
      %{
        "id" => "pw-#{number}",
        "repo_slug" => "northwind/billing",
        "pr_number" => number,
        "domain" => "work",
        "status" => "active",
        "checks_state" => "success",
        "last_checked_at" => now,
        "state_changed_at" => now
      },
      owner
    )
  end

  defp owner(kind, ref, name),
    do: %{"target_kind" => kind, "target_ref" => ref, "target_name" => name}

  describe "what a linked machine tells of its pull requests" do
    @describetag spec: "ontic.web.shell.req.linked_pull_requests"
    alias Ontic.FleetStub

    @pm_there "0197a000-0000-7000-8000-000000000006"

    # annex watches billing #1 and #2. It tells their titles once it is asked.
    defp annex!(capabilities, fields \\ %{}) do
      test = self()
      pm = owner("agent", @pm_there, "Annex PM")

      failing = %{
        "checks_state" => "failure",
        "required_failed" => 1,
        "head_sha" => "0123456789abcdef0123456789abcdef01234567"
      }

      first = 1 |> peer_watch(Map.merge(pm, failing)) |> Map.merge(fields)

      snapshot =
        Map.merge(FleetStub.snapshot(), %{
          "pr_watches" => [first, peer_watch(2, pm)],
          "capabilities" => capabilities
        })

      told = %{
        "id" => "pw-1",
        "title" => "Round the totals",
        "head_ref" => "fix/totals",
        "head_sha" => "0123456789abcdef0123456789abcdef01234567",
        "checks_state" => "failure",
        "failed" => [
          %{"name" => "lint-there", "url" => "https://github.com/northwind/billing/x"},
          %{"name" => "odd-there", "url" => "javascript:alert(1)"}
        ],
        "error" => "GitHub didn't answer. Ontic will try again."
      }

      {:ok, answer} = Agent.start_link(fn -> 200 end)

      FleetStub.online!("annex", snapshot, fn conn ->
        send(test, {:asked, conn.method, conn.request_path})

        case {Agent.get(answer, & &1), conn.request_path} do
          {200, "/peer/v1/operator/pr_watches/form"} ->
            repo = %{"slug" => "northwind/billing", "domain" => "work", "project" => "Billing"}
            pm = %{"kind" => "agent", "ref" => @pm_there, "name" => "Annex PM", "of" => "PM"}
            Req.Test.json(conn, %{"repos" => [repo], "targets" => [pm]})

          {200, "/peer/v1/operator/pr_watches/watch"} ->
            {:ok, body, conn} = Plug.Conn.read_body(conn)
            body = Jason.decode!(body)
            send(test, {:watch, body})
            Req.Test.json(conn, %{"repo_slug" => "northwind/billing", "pr_number" => 1})

          {200, _told} ->
            Req.Test.json(conn, %{"pull_requests" => [told]})

          {status, _path} ->
            conn |> Plug.Conn.put_status(status) |> Req.Test.json(%{"error" => "Not for you."})
        end
      end)

      answer
    end

    defp open_prs(conn) do
      FleetStub.use_stub!()
      {:ok, view, _html} = live(conn, ~p"/prs")
      for _read <- 1..3, do: render_async(view)
      view
    end

    test "its rows have their title, branch, failed checks and the reason of an error", ctx do
      FleetStub.use_stub!()
      said = %{"pull_requests" => true, "diagnose" => true, "operator" => "operator"}
      annex!(said, %{"has_error" => true})
      view = open_prs(ctx.conn)

      assert_received {:asked, "GET", "/peer/v1/operator/pr_watches"}
      assert has_element?(view, "#pr-row-annex--pw-1", "Round the totals")
      assert has_element?(view, "#pr-row-annex--pw-2", "northwind/billing #2")

      render_click(view, "open_details", %{"id" => "annex--pw-1"})
      drawer = "#pr-detail-annex--pw-1"
      assert has_element?(view, drawer <> " [data-head-ref]", "fix/totals")
      assert has_element?(view, drawer <> " a[href='https://github.com/northwind/billing/x']")
      assert has_element?(view, drawer, "lint-there")
      assert has_element?(view, drawer, "odd-there")
      refute render(view) =~ "javascript:alert"
      assert has_element?(view, drawer, "GitHub didn't answer.")

      # The one here has no records of it.
      assert {:error, {:live_redirect, %{to: "/instances/annex/chat/operator?diagnose=" <> _}}} =
               view |> element("#pr-detail-failure-annex--pw-1-diagnose") |> render_click()
    end

    test "a machine is not asked again for what it told already", %{conn: conn} do
      FleetStub.use_stub!()
      annex!(%{"pull_requests" => true})
      view = open_prs(conn)
      assert_received {:asked, "GET", "/peer/v1/operator/pr_watches"}

      send(view.pid, :fleet_refreshed)
      render_async(view)
      refute_received {:asked, "GET", _path}
    end

    test "a machine that refuses takes its titles off the page, and one that fails keeps them",
         %{conn: conn} do
      FleetStub.use_stub!()
      answer = annex!(%{"pull_requests" => true})
      view = open_prs(conn)
      row = "#pr-row-annex--pw-1"
      assert has_element?(view, row, "Round the totals")

      # Something new there, so the page asks again.
      news = fn status, sha ->
        Agent.update(answer, fn _was -> status end)
        head = ["pr_watches", Access.at(0), "head_sha"]
        change = &%{&1 | snapshot: put_in(&1.snapshot, head, sha)}
        Ontic.Fleet.Store.update("annex", change)
        send(view.pid, {:domain_focus_changed, :all})
        for _read <- 1..4, do: render_async(view)
      end

      news.(503, String.duplicate("a", 40))
      assert has_element?(view, row, "Round the totals")
      assert has_element?(view, "#prs-unsaid-annex")

      # It is not asked at every load after that.
      for _asked <- 1..2, do: assert_received({:asked, "GET", _path})
      send(view.pid, {:domain_focus_changed, :all})
      render_async(view)
      refute_received {:asked, "GET", _path}

      news.(403, String.duplicate("b", 40))
      refute has_element?(view, row, "Round the totals")
      assert has_element?(view, row, "northwind/billing #1")
      assert has_element?(view, "#prs-unsaid-annex", "Not for you.")
    end

    test "an agent's board has no title and no check names of it" do
      FleetStub.use_stub!()
      annex!(%{"pull_requests" => true})
      board = OnticWeb.PrWatchView.load_board(:all, OnticWeb.PrWatchView.default_filters())
      assert [%{has_title?: false, title: "northwind/billing #1"}] = board.bands.attention

      said = %{details: %{"title" => "Round the totals"}, failed: [], error: nil}

      said =
        Map.merge(said, %{
          head_sha: "0123456789abcdef0123456789abcdef01234567",
          checks_state: :failure
        })

      board =
        OnticWeb.PrWatchView.load_board(
          :all,
          OnticWeb.PrWatchView.default_filters(),
          DateTime.utc_now(),
          said: %{"annex--pw-1" => said}
        )

      assert [%{title: "Round the totals"} = group] = board.bands.attention
      assert OnticWeb.PrWatchView.ask_subject(group).title == nil
    end

    test "an older Ontic there says that it needs an update, and its rows stand", %{conn: conn} do
      FleetStub.use_stub!()
      annex!(%{})
      FleetStub.older!("annex")
      view = open_prs(conn)
      assert has_element?(view, "#pr-row-annex--pw-1", "northwind/billing #1")
      assert has_element?(view, "#prs-unsaid-annex", "annex runs an older Ontic")
      refute_received {:asked, _method, _path}
    end

    test "one pull request of two machines is one row, and each watch is acted on where it is",
         %{conn: conn} do
      FleetStub.use_stub!()
      annex!(%{"pull_requests" => true})
      %{pm: pm} = project_with_repo!("northwind/billing", :work)

      here =
        insert_watch!(%{
          repo_slug: "Northwind/billing",
          pr_number: 1,
          target_ref: pm.id,
          details: %{
            "title" => "Round the totals",
            "checks" => [%{"name" => "lint-here", "state" => "pending"}]
          }
        })

      view = open_prs(conn)
      html = render(view)
      assert length(Regex.scan(~r/data-pr-key="[^"]*billing#1"/i, html)) == 1
      row = ~s([data-pr-row][data-pr-key$="billing#1"])
      assert has_element?(view, row <> " [data-instance=annex]")
      assert has_element?(view, row <> " [data-instance='#{Ontic.Instances.name()}']")

      # It stands under either machine.
      for name <- ["local", "annex"] do
        view |> element("#prs-instance-filter-#{name}") |> render_click()
        render_async(view)
        assert has_element?(view, row)
      end

      render_click(view, "open_details", %{"id" => here.id})
      assert has_element?(view, "[id^=pr-detail-watcher-#{here.id}]", pm.name)
      assert has_element?(view, "[id^=pr-detail-watcher-annex--pw-1] [data-instance=annex]")

      render_click(view, "stop_pr_watch", %{"id" => "annex--pw-1"})
      assert_receive {:asked, "POST", "/peer/v1/operator/pr_watches/stop"}
      assert Repo.get(Watch, here.id).status == :active
    end

    test "the Work tab of a project of both machines has it once too", %{conn: conn} do
      FleetStub.use_stub!()
      annex!(%{"pull_requests" => true})
      %{pm: pm, project: project} = project_with_repo!("northwind/billing", :work)
      lead = %{"slug" => project.slug, "name" => project.name, "domain" => "work"}
      lead = Map.merge(lead, %{"repo" => "northwind/billing", "lead" => nil})
      Ontic.Fleet.Store.update("annex", &put_in(&1.snapshot["leads"], [lead]))
      insert_watch!(%{repo_slug: "northwind/billing", pr_number: 1, target_ref: pm.id})

      {:ok, view, _html} = live(conn, "/projects/#{project.slug}?tab=work")
      for _read <- 1..3, do: render_async(view)
      html = view |> element("#project-prs") |> render()
      # That one, and the other one that annex watches.
      assert length(Regex.scan(~r/data-pr-row/, html)) == 2
    end

    @edits %{"pull_requests" => true, "pr_watch_form" => true}

    test "a new watch wakes an agent of the machine that is picked", %{conn: conn} do
      FleetStub.use_stub!()
      answer = annex!(@edits)
      view = open_prs(conn)
      view |> element("#pr-watch-new") |> render_click()
      url = "https://github.com/northwind/billing/pull/9"

      view
      |> element("#watch-pr-form")
      |> render_change(%{"watch" => %{"machine" => "annex", "pr_url" => url}})

      render_async(view)

      assert has_element?(view, "#watch-pr-url[value='#{url}']")
      assert has_element?(view, "#watch-pr-target", "Annex PM")
      refute has_element?(view, "#watch-pr-target", "Triage PM")

      sent = %{"machine" => "annex", "pr_url" => url, "target" => "agent:" <> @pm_there}
      sent = Map.put(sent, "wake_on", ["checks_failed"])

      # What that machine refuses stands in the sheet, with what was typed.
      Agent.update(answer, fn _was -> 422 end)
      view |> element("#watch-pr-form") |> render_submit(%{"watch" => sent})
      render_async(view)
      assert has_element?(view, "#watch-pr-refusal", "Not for you.")
      assert has_element?(view, "#watch-pr-url[value='#{url}']")

      Agent.update(answer, fn _was -> 200 end)
      view |> element("#watch-pr-form") |> render_submit(%{"watch" => sent})
      assert_receive {:watch, %{"repo" => ^url, "target_kind" => "agent"} = body}
      assert %{"target_ref" => @pm_there, "wake_on" => ["checks_failed"]} = body
      render_async(view)
      assert has_element?(view, "#toast-info-text", "Watching northwind/billing #1 on annex.")
      refute has_element?(view, "#watch-pr-form")
      refute Repo.exists?(Watch)
    end

    test "one that ended there is watched again there, for the same agent", %{conn: conn} do
      FleetStub.use_stub!()
      annex!(@edits, %{"status" => "stopped"})
      {:ok, view, _html} = live(conn, ~p"/prs?state=ended")
      for _read <- 1..3, do: render_async(view)
      render_hook(view, "ctx_open", %{"row" => "pr-row-annex--pw-1"})
      view |> element("#prs-ctx [role=menuitem]", "Watch again") |> render_click()
      render_async(view)
      assert has_element?(view, "#watch-pr-form", "northwind/billing #1")
      assert has_element?(view, "#watch-pr-target", "Annex PM")

      view |> element("#watch-pr-form") |> render_submit()
      assert_receive {:watch, %{"repo" => "northwind/billing", "number" => 1} = body}
      assert body["target_ref"] == @pm_there
    end

    test "a repository with a number and the ticks go along to another machine and back",
         %{conn: conn} do
      FleetStub.use_stub!()
      annex!(@edits)
      view = open_prs(conn)
      view |> element("#pr-watch-new") |> render_click()
      view |> element("#watch-pr-mode-repo") |> render_click()
      typed = %{"mode" => "repo", "repo" => "northwind/billing", "number" => "9"}
      ticks = %{"wake_on_present" => "1", "wake_on" => ["checks_failed"]}
      form = element(view, "#watch-pr-form")
      render_change(form, %{"watch" => typed |> Map.merge(ticks) |> Map.put("machine", "annex")})
      render_async(view)

      kept = fn ->
        url = "https://github.com/northwind/billing/pull/9"
        assert has_element?(view, "#watch-pr-url[value='#{url}']")
        assert has_element?(view, "#watch-pr-form input[value=checks_failed][checked]")
        refute has_element?(view, "#watch-pr-form input[value=checks_passed][checked]")
      end

      kept.()
      assert has_element?(view, "#watch-pr-target", "Annex PM")

      render_change(form, %{"watch" => %{"machine" => ""}})
      kept.()
    end

    test "back to this machine, its own agents can be picked", %{conn: conn} do
      FleetStub.use_stub!()
      annex!(@edits)
      view = open_prs(conn)
      view |> element("#pr-watch-new") |> render_click()
      form = element(view, "#watch-pr-form")
      render_change(form, %{"watch" => %{"machine" => "annex"}})
      render_async(view)
      url = "https://github.com/northwind/billing/pull/9"
      render_change(form, %{"watch" => %{"machine" => "", "pr_url" => url}})
      assert has_element?(view, "#watch-pr-target", "Triage PM")
      refute has_element?(view, "#watch-pr-target", "Annex PM")
      assert has_element?(view, "#watch-pr-url[value='#{url}']")
    end

    test "one that ended on both machines counts once", %{conn: conn} do
      FleetStub.use_stub!()
      annex!(%{"pull_requests" => true}, %{"status" => "merged"})
      insert_watch!(%{repo_slug: "northwind/billing", pr_number: 1, status: :merged})
      # annex still watches this one, so it is not an ended one.
      insert_watch!(%{repo_slug: "northwind/billing", pr_number: 2, status: :stopped})
      view = open_prs(conn)
      assert has_element?(view, "#prs-ended-toggle", ~r/\b1\b/)
      view |> element("#prs-ended-toggle") |> render_click()
      render_async(view)
      assert has_element?(view, "#prs-ended-list > li:only-child")
    end
  end

  @tag spec: "ontic.web.shell.req.prs_federation"
  test "the owner of a linked machine's watch is a link with a mark, and one that is gone says so",
       %{conn: conn} do
    alias Ontic.FleetStub
    FleetStub.use_stub!()
    agent = Ecto.UUID.generate()
    thread = Ecto.UUID.generate()

    # The first three as a machine of today sends them, then as an older one did.
    watches = [
      peer_watch(
        1,
        "agent"
        |> owner(agent, "Billing PM")
        |> Map.merge(%{
          "target_slug" => "billing-pm",
          "target_mark" => %{"shape" => 1, "hue" => 2}
        })
      ),
      peer_watch(2, "agent" |> owner(agent, "Agent") |> Map.put("target_gone", true)),
      peer_watch(3, "worker" |> owner("bw-7", "bw-7") |> Map.put("target_gone", true)),
      peer_watch(4, owner("thread", thread, "Release notes")),
      peer_watch(5, owner("worker", "bw-8", "Fix the total")),
      peer_watch(6, owner("agent", agent, "Billing PM")),
      peer_watch(7, owner("agent", Ecto.UUID.generate(), "Quiet PM")),
      peer_watch(8, %{})
    ]

    agents = [%{"key" => "chat:" <> agent, "slug" => "billing-pm", "name" => "Billing PM"}]

    FleetStub.online!(
      "annex",
      Map.merge(FleetStub.snapshot(), %{"pr_watches" => watches, "agents" => agents})
    )

    {:ok, view, _html} = live(conn, ~p"/prs")
    render_async(view)
    row = &"#pr-row-annex--pw-#{&1}"

    for {number, name, path} <- [
          {1, "Billing PM", "/instances/annex/chat/billing-pm"},
          {4, "Release notes", "/instances/annex/chat/" <> thread},
          {5, "Fix the total", "/instances/annex/chat/bw-8"},
          {6, "Billing PM", "/instances/annex/chat/billing-pm"},
          {7, "Quiet PM", "/instances?tab=machines&item=annex"},
          {8, "Somebody on annex", "/instances?tab=machines&item=annex"}
        ],
        do: assert(has_element?(view, ~s(#{row.(number)} a[href="#{path}"]), name))

    assert has_element?(view, "#{row.(1)} [data-mark=pick]")
    assert has_element?(view, row.(2), "This agent is gone")
    assert has_element?(view, row.(3), "The bw-7 worker is gone")
    refute has_element?(view, "#{row.(2)} [data-mark]")
    refute has_element?(view, "#prs-menus [data-mark=unknown]")
  end

  @tag spec: "ontic.web.shell.req.prs_page"
  test "a worker here shows its own mark, an archived thread is a link, and a gone owner says so",
       %{conn: conn} do
    %{project: project, pm: pm} = project_with_repo!("northwind/cedar", :work)
    insert_worker!(project, "bw-cloud", "Fix the total", %{icon_shape: "cloud", icon_hue: "teal"})
    {:ok, thread} = Ontic.Threads.create(project, %{title: "Release notes", harness: "claude"})

    Repo.update_all(from(t in Ontic.Threads.Thread, where: t.id == ^thread.id),
      set: [archived_at: DateTime.utc_now()]
    )

    assert pm.id
    worker = insert_watch!(%{target_kind: :worker, target_ref: "bw-cloud"})
    archived = insert_watch!(%{target_kind: :thread, target_ref: thread.id})
    gone = insert_watch!(%{target_kind: :agent, target_ref: Ecto.UUID.generate()})

    {:ok, view, _html} = live(conn, ~p"/prs")
    render_async(view)
    assert has_element?(view, "#pr-row-#{worker.id} a[href='/chat/bw-cloud'] [data-mark=pick]")

    assert has_element?(
             view,
             "#pr-row-#{archived.id} a[href='/chat/#{thread.id}']",
             "Release notes"
           )

    assert has_element?(view, "#pr-row-#{gone.id}", "This agent is gone")
    refute has_element?(view, "#prs-menus [data-mark=unknown]")
  end

  test "PR Hub rotates expanded chevrons, toggles Show/Hide, uses Stamp.at, avoids double periods, and hides stale running counts on merged PRs",
       %{conn: conn} do
    %{pm: pm} = project_with_repo!("northwind/cedar", :work)
    now = DateTime.utc_now()

    w_waiting =
      insert_watch!(%{
        repo_slug: "northwind/cedar",
        pr_number: 801,
        target_ref: pm.id,
        checks_state: nil,
        last_succeeded_at: nil,
        details: %{"title" => "First check pending PR"}
      })

    w_merged_stale =
      insert_watch!(%{
        repo_slug: "northwind/cedar",
        pr_number: 802,
        target_ref: pm.id,
        status: :merged,
        checks_state: :pending,
        last_succeeded_at: DateTime.add(now, -2 * 86_400, :second),
        details: %{
          "title" => "Merged PR with stale pending checks",
          "required_pending" => 6,
          "checks" => [
            %{"name" => "ci/stale", "state" => "pending", "advisory" => false}
          ]
        }
      })

    w_passed =
      insert_watch!(%{
        repo_slug: "northwind/cedar",
        pr_number: 803,
        target_ref: pm.id,
        checks_state: :success,
        review_state: :approved,
        mergeable: :mergeable,
        last_succeeded_at: DateTime.add(now, -2 * 86_400, :second),
        details: %{
          "title" => "Passed checks PR",
          "required_passed" => 2,
          "checks" => [
            %{"name" => "ci/test", "state" => "success", "advisory" => false},
            %{"name" => "ci/lint", "state" => "success", "advisory" => false}
          ]
        }
      })

    {:ok, view, _html} = live(conn, ~p"/prs")
    render_async(view)

    # No double period on waiting PR aria-label.
    html = render(view)
    refute html =~ "Waiting for the first check.."
    assert has_element?(view, "#pr-row-#{w_waiting.id}", "Waiting for the first check")

    # Ended disclosure chevron rotates on aria-expanded and lazy-loads merged PRs on toggle.
    assert has_element?(view, "#prs-ended-toggle.group .group-aria-expanded\\:rotate-90")
    refute has_element?(view, "#pr-row-#{w_merged_stale.id}")
    view |> element("#prs-ended-toggle") |> render_click()
    render_async(view)
    assert has_element?(view, "#pr-row-#{w_merged_stale.id}")

    # Merged PR with stale pending checks must NOT display "6 running".
    refute has_element?(view, "#pr-row-#{w_merged_stale.id}", "6 running")
    refute has_element?(view, "#pr-row-#{w_merged_stale.id}", "Checks running")

    # Open details drawer for Passed PR -> rotated chevron, Show/Hide word toggle, Stamp.at grammar (no "Checked at ").
    view |> element("#pr-strip-#{w_passed.id}") |> render_click()
    drawer_html = render(view)
    assert drawer_html =~ "group-aria-expanded:rotate-90"
    assert drawer_html =~ "data-pipe-word"
    assert drawer_html =~ ">Show<"
    assert drawer_html =~ ">Hide<"
    refute drawer_html =~ "Checked at "
  end

  @tag spec: "ontic.web.shell.req.prs_page"
  test "merged/closed PR drawer never renders Checking mergeability and renders static Checks passed chip when zero check items exist",
       %{conn: conn} do
    %{pm: pm} = project_with_repo!("northwind/cedar", :work)

    w_merged =
      insert_watch!(%{
        repo_slug: "northwind/cedar",
        pr_number: 901,
        target_ref: pm.id,
        status: :merged,
        checks_state: :success,
        mergeable: :unknown,
        details: %{"title" => "Merged PR with summary-only checks"}
      })

    w_closed =
      insert_watch!(%{
        repo_slug: "northwind/cedar",
        pr_number: 902,
        target_ref: pm.id,
        status: :closed,
        checks_state: :success,
        mergeable: :unknown,
        details: %{"title" => "Closed PR with unknown mergeable"}
      })

    {:ok, view, _html} = live(conn, ~p"/prs")
    render_async(view)

    # Toggle Ended section to lazy-load merged & closed PRs
    view |> element("#prs-ended-toggle") |> render_click()
    render_async(view)

    # Open merged PR drawer: Merge gate reads "Merged", NEVER "Checking mergeability".
    view |> element("#pr-strip-#{w_merged.id}") |> render_click()
    merged_html = render(view)
    assert has_element?(view, "[data-pipeline-gate='merge']", "Merged")
    refute merged_html =~ "Checking mergeability"

    # Zero individual check items -> static non-clickable chip (not a fake button).
    assert has_element?(view, "[data-pipeline-node='pass'][data-static-chip]", "Checks passed")
    refute has_element?(view, "[data-pipeline-node='pass'] button")
    refute merged_html =~ "hover:border-live-ink"

    # Open closed PR drawer: Merge gate reads "Closed", NEVER "Checking mergeability".
    view |> element("#pr-strip-#{w_closed.id}") |> render_click()
    closed_html = render(view)
    assert has_element?(view, "[data-pipeline-gate='merge']", "Closed")
    refute closed_html =~ "Checking mergeability"
  end
end
