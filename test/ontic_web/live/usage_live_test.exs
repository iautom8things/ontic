defmodule OnticWeb.UsageLiveTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.{Repo, ToolsHelpers}
  alias Ontic.Sessions.Turn
  alias OnticWeb.DomainFocus

  @fixture Path.expand("../../fixtures/claude/agent_usage.json", __DIR__)

  setup :register_and_log_in_owner

  setup do
    bin = Path.expand("../../support/bin", __DIR__)

    Ontic.TestEnv.put(Ontic.Usage,
      env: [
        {"PATH", bin <> ":" <> System.get_env("PATH", "")},
        {"FAKE_AGENT_USAGE_OUT", @fixture}
      ]
    )

    ToolsHelpers.seed!()
  end

  @tag spec: ["ontic.web.shell.req.usage_page", "ontic.web.shell.req.usage_pace"]
  test "Usage hides idle secondary limits and renders Antigravity third-party rows alongside default windows",
       %{conn: conn} do
    file = Path.expand("../../fixtures/claude/usage_secondary.json", __DIR__)
    bin = Path.expand("../../support/bin/agent-usage", __DIR__)
    Ontic.TestEnv.put(Ontic.Usage, bin: bin, env: [{"FAKE_AGENT_USAGE_OUT", file}])

    {:ok, view, _} = live(conn, ~p"/usage")
    render_async(view, 5_000)

    profile = "#usage-claude-706572736f6e616c"
    assert has_element?(view, profile <> "-5h[data-state=inactive]", "Not started")
    refute has_element?(view, profile <> "-5h-meter")
    assert has_element?(view, profile <> "-third-party-7d", "31%")
    refute has_element?(view, profile <> "-third-party-5h")
    assert has_element?(view, profile, "$12 left")
    assert has_element?(view, "#usage-antigravity-64656661756c74 > p", "Idle")

    fixture = Path.join(Ontic.TestTmp.dir!("usage-live-3p"), "agent_usage.json")
    future = DateTime.add(DateTime.utc_now(), 3_600) |> DateTime.to_iso8601()

    File.write!(
      fixture,
      Jason.encode!([
        %{
          "tool" => "antigravity",
          "profile" => "",
          "window" => "7d",
          "limit" => "default",
          "state" => "ok",
          "used_percent" => 26.0,
          "elapsed_percent" => 44.0,
          "ends_at" => future
        },
        %{
          "tool" => "antigravity",
          "profile" => "",
          "window" => "7d",
          "limit" => "3p",
          "state" => "blocked",
          "used_percent" => 100.0,
          "elapsed_percent" => 99.0,
          "ends_at" => future
        }
      ])
    )

    Ontic.TestEnv.put(Ontic.Usage, bin: bin, env: [{"FAKE_AGENT_USAGE_OUT", fixture}])
    {:ok, agy, _html} = live(conn, ~p"/usage")
    render_async(agy)

    assert has_element?(agy, "#usage-antigravity-64656661756c74-7d", "26%")
    assert has_element?(agy, "#usage-antigravity-64656661756c74-third-party-7d", "Third-party")
    assert has_element?(agy, "#usage-antigravity-64656661756c74-third-party-7d", "Used up")
  end

  @tag spec: "ontic.web.shell.req.usage_pace"
  test "a window with a sliver left reads 99% beside Near limit, never 100%", %{conn: conn} do
    file = Path.join(Ontic.TestTmp.dir!("usage-live-sliver"), "agent_usage.json")

    row = %{
      "tool" => "claude",
      "profile" => "personal",
      "window" => "5h",
      "limit" => "default",
      "state" => "ok",
      "used_percent" => 99.6,
      "elapsed_percent" => 78.0,
      "ends_at" => DateTime.utc_now() |> DateTime.add(3_600) |> DateTime.to_iso8601()
    }

    File.write!(file, Jason.encode!([row]))
    bin = Path.expand("../../support/bin/agent-usage", __DIR__)
    Ontic.TestEnv.put(Ontic.Usage, bin: bin, env: [{"FAKE_AGENT_USAGE_OUT", file}])

    {:ok, view, _html} = live(conn, ~p"/usage")
    render_async(view)

    for id <- ["#usage-claude-706572736f6e616c-5h", "#usage-closest-claude-706572736f6e616c-5h"] do
      assert has_element?(view, id, "99%")
      assert has_element?(view, id, "Near limit")
      refute has_element?(view, id, "100%")
      assert has_element?(view, id <> "-meter[data-tone=ink][aria-valuenow='99']")
    end
  end

  @tag spec: "ontic.web.shell.req.usage_page"
  test "the first paint waits on nothing, then limits and activity load", %{conn: conn, pm: pm} do
    work = session!(pm, :claude, "work", :work)
    personal = session!(pm, :antigravity, "personal", :personal)
    turn!(work, 2, %{"input" => 1_200, "output" => 300, "cost_usd" => 1.5})
    turn!(personal, 26, %{})

    # The dead mount starts neither read; the connected one starts both.
    {:ok, dead} = OnticWeb.UsageLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})
    assert dead.assigns.windows.loading and dead.assigns.summary.loading

    {:ok, view, html} = live(conn, ~p"/usage")
    assert html =~ "usage-windows"

    render_async(view)

    assert has_element?(view, "#usage-claude-776f726b-5h[data-state=inactive]")

    assert has_element?(
             view,
             "#usage-claude-776f726b-7d-meter[role=meter][aria-valuenow='46']"
           )

    assert has_element?(view, "#usage-claude-776f726b-7d-meter [data-mark]")
    refute has_element?(view, "#usage-claude-776f726b-5h-meter [data-mark]")
    assert has_element?(view, "#usage-claude-776f726b [data-domain=work]")
    # The head says once when the limits were checked; no row repeats it.
    assert has_element?(view, "#page-head #usage-checked", "Checked ")
    refute has_element?(view, "#usage-claude-776f726b", "Checked")
    # Nothing is near a limit or ahead of pace, so the strip is one calm line.
    assert has_element?(view, "#usage-closest-calm", "Reported limits have room.")
    refute has_element?(view, "#usage-closest ol")
    # A profile agent-usage cannot read folds into the closing line.
    refute has_element?(view, "#usage-claude-6b33")

    assert has_element?(
             view,
             ~s|#usage-signed-out a#usage-claude-6b33-signed-out[href="/instances?tab=profiles"] [data-profile]|,
             "k3"
           )

    assert has_element?(view, "#usage-claude-776f726b-7d", "34% of the week gone")

    assert has_element?(view, "#usage-range-week[aria-checked=true]")
    assert has_element?(view, "#usage-by-profile-claude-work-work", "$1.50")
    # Three tiles, and Tokens opens its breakdown on a tap.
    assert has_element?(view, "#usage-total-cost", "$1.50")
    assert has_element?(view, "#usage-total-tokens", "1500")
    assert has_element?(view, "#usage-total-turns", "1")

    assert has_element?(
             view,
             "#usage-tokens-toggle[aria-expanded=false][aria-controls=usage-tokens-breakdown]"
           )

    assert has_element?(view, "#usage-tokens-breakdown.hidden", "Uncached input")
    refute has_element?(view, "#usage-by-profile-antigravity-personal-personal")
    assert has_element?(view, "#usage-pauses-empty")

    view |> element("#usage-range-month") |> render_click()
    render_async(view)
    assert has_element?(view, "#usage-range-month[aria-checked=true]")

    assert has_element?(
             view,
             "#usage-by-profile-antigravity-personal-personal [data-tokens]",
             "Tokens and cost not reported"
           )

    DomainFocus.set(:work)
    render_async(view)
    refute has_element?(view, "#usage-by-profile-antigravity-personal-personal")
    assert has_element?(view, "#usage-by-profile-claude-work-work")
  end

  @tag spec: "ontic.web.shell.req.usage_page"
  test "the limits stand first, and the activity below waits for them", %{conn: conn, pm: pm} do
    turn!(session!(pm, :claude, "work", :work), 2, %{"input" => 1_200, "output" => 300})
    dir = Ontic.TestTmp.dir!("usage-live-slow")
    go = Path.join(dir, "go")
    slow = Path.join(dir, "agent-usage")
    File.write!(slow, "#!/bin/sh\nuntil [ -e '#{go}' ]; do sleep 0.02; done\ncat '#{@fixture}'\n")
    File.chmod!(slow, 0o755)
    Ontic.TestEnv.put(Ontic.Usage, bin: slow)

    {:ok, view, _html} = live(conn, ~p"/usage")
    assert has_element?(view, "#usage-windows-loading", "Checking limits")
    refute has_element?(view, "#usage-activity")

    File.touch!(go)
    html = render_async(view, 5_000)
    {limits, _} = :binary.match(html, ~s(id="usage-limits"))
    {activity, _} = :binary.match(html, ~s(id="usage-activity"))
    assert limits < activity

    # A new measure keeps the old limits up, so the activity stays too.
    File.rm!(go)
    view |> element("#usage-refresh") |> render_click()
    assert has_element?(view, "#usage-refresh[disabled]")
    assert has_element?(view, "#usage-limits")
    assert has_element?(view, "#usage-activity")
    File.touch!(go)
    render_async(view, 5_000)
  end

  @tag spec: ["ontic.web.shell.req.usage_page", "ontic.platform.enabled_harnesses"]
  test "a program that is off has no limits, and its past activity stays", %{conn: conn, pm: pm} do
    turn!(session!(pm, :claude, "work", :work), 2, %{"input" => 1_200, "output" => 300})
    :ok = Ontic.Instances.Harnesses.set(:owner, :claude, false)

    {:ok, view, _html} = live(conn, ~p"/usage")
    render_async(view)
    assert has_element?(view, "#usage-by-profile-claude-work-work")
    refute has_element?(view, "#usage-claude-776f726b")
    refute has_element?(view, "#usage-claude-failed")
  end

  @tag spec: "ontic.web.shell.req.usage_page"
  test "near-limit strip, pauses, disabling a profile, and Refresh fallbacks keep observed turns",
       %{conn: conn, pm: pm, triage: triage} do
    fixture = Path.join(Ontic.TestTmp.dir!("usage-live"), "agent_usage.json")

    File.write!(
      fixture,
      Jason.encode!([
        %{
          "tool" => "claude",
          "profile" => "personal",
          "window" => "7d",
          "limit" => "default",
          "state" => "ok",
          "used_percent" => 92.0,
          "elapsed_percent" => 80.0,
          "ends_at" => "2031-01-01T00:00:00Z"
        },
        %{
          "tool" => "claude",
          "profile" => "trial",
          "window" => "7d",
          "limit" => "default",
          "state" => "ok",
          "used_percent" => 20.0,
          "elapsed_percent" => 40.0,
          "ends_at" => "2031-01-01T00:00:00Z"
        }
      ])
    )

    Ontic.TestEnv.put(Ontic.Usage,
      env: [
        {"PATH", Path.expand("../../support/bin", __DIR__) <> ":" <> System.get_env("PATH", "")},
        {"FAKE_AGENT_USAGE_OUT", fixture}
      ]
    )

    work = ToolsHelpers.session!(pm, %{turn: 0, project_id: triage.id, domain: :work})
    turn!(work, 1, %{"input" => 500, "output" => 50})
    now = DateTime.utc_now()
    paused = pause!(pm, DateTime.add(now, -1, :hour), DateTime.add(now, 4, :hour))
    cleared = pause!(pm, DateTime.add(now, -2, :day), DateTime.add(now, -1, :day))

    {:ok, view, _html} = live(conn, ~p"/usage")
    render_async(view)

    assert has_element?(view, "#usage-claude-706572736f6e616c-7d", "Near limit")
    closest = "usage-closest-claude-706572736f6e616c-7d"
    assert has_element?(view, "##{closest}[data-level=near][tabindex='0']", "92%")

    view |> element("#usage-menus") |> render_hook("ctx_open", %{"row" => closest})
    assert has_element?(view, "#usage-ctx-menu [data-copy-menu=personal]")

    assert has_element?(
             view,
             "#usage-by-project-triage > a[href='/projects/triage'] [data-turns]"
           )

    assert has_element?(view, "#usage-pause-#{paused.id}[data-state=paused] [data-lamp=quiet]")
    assert has_element?(view, "#usage-pause-#{cleared.id}[data-state=cleared] [data-lamp=done]")

    # Disabling a fresh profile removes its card on ledger_changed without mutating seeds.
    trial_card = "#" <> OnticWeb.InstancesComponents.usage_anchor(:claude, "trial")
    assert has_element?(view, trial_card)
    {:ok, _} = Ontic.Domains.set_profile_disabled(:owner, {:claude, "trial"}, true)
    send(view.pid, {:ledger_changed, %{tables: ["profile_domains"]}})
    render(view)
    render_async(view)
    refute has_element?(view, trial_card)

    # Missing quota command shows Limits unknown while keeping observed activity.
    Ontic.TestEnv.put(Ontic.Usage, bin: "no-such-agent-usage")
    view |> element("#usage-refresh") |> render_click()
    render_async(view)
    assert has_element?(view, "#usage-unknown", "Limits unknown")
    assert has_element?(view, "#usage-activity", "550")

    # Command failure shows Diagnose.
    Ontic.TestEnv.put(Ontic.Usage, bin: "false")
    view |> element("#usage-refresh") |> render_click()
    render_async(view)
    assert has_element?(view, "#usage-claude-failed[data-failure]")
    assert has_element?(view, "#usage-claude-failed-diagnose")
  end

  defp session!(pm, harness, profile, domain) do
    ToolsHelpers.session!(pm, %{turn: 0, harness: harness, profile: profile, domain: domain})
  end

  defp pause!(pm, ended_at, reset_at) do
    ToolsHelpers.session!(pm, %{
      turn: 0,
      end_reason: :quota,
      status: :ended,
      ended_at: ended_at,
      reset_at: reset_at
    })
  end

  # A turn that started a little under `days` days ago.
  defp turn!(session, days, usage) do
    Repo.insert!(%Turn{
      session_id: session.id,
      seq: days,
      by: :owner,
      started_at: DateTime.add(DateTime.utc_now(), 3600 - days * 86_400, :second),
      project_id: session.project_id,
      usage: usage
    })
  end
end
