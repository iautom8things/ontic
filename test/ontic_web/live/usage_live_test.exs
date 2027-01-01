defmodule OnticWeb.UsageLiveTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Ecto.Query, only: [from: 2]
  import Ontic.RuntimeCase, only: [eventually: 2]
  import ExUnit.CaptureLog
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

    assert has_element?(
             view,
             "#usage-antigravity-64656661756c74",
             "Antigravity's own login. No profile is picked."
           )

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
      assert has_element?(view, id, ~r/99%\s*used/)
      assert has_element?(view, id, "Near limit")
      refute has_element?(view, id, "100%")
      assert has_element?(view, id <> "-meter[data-tone=ink][aria-valuenow='99']")
    end
  end

  @tag spec: "ontic.web.shell.req.usage_page"
  test "a used-up window keeps its pace tick", %{conn: conn} do
    file = Path.join(Ontic.TestTmp.dir!("usage-live-used-up"), "agent_usage.json")

    row = %{
      "tool" => "claude",
      "profile" => "personal",
      "window" => "7d",
      "limit" => "default",
      "state" => "blocked",
      "used_percent" => 100,
      "elapsed_percent" => 59.0,
      "ends_at" => DateTime.utc_now() |> DateTime.add(3, :day) |> DateTime.to_iso8601()
    }

    File.write!(file, Jason.encode!([row]))
    bin = Path.expand("../../support/bin/agent-usage", __DIR__)
    Ontic.TestEnv.put(Ontic.Usage, bin: bin, env: [{"FAKE_AGENT_USAGE_OUT", file}])

    {:ok, view, _html} = live(conn, ~p"/usage")
    render_async(view)

    for id <- ["#usage-claude-706572736f6e616c-7d", "#usage-closest-claude-706572736f6e616c-7d"],
        do:
          assert(
            has_element?(view, id <> "-meter[data-tone=stuck] [data-mark][style='left: 59.0%']")
          )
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

    assert has_element?(
             view,
             "#usage-claude-776f726b-7d p",
             ~r/^34% of the week gone · resets\x{A0}/u
           )

    assert has_element?(view, "#usage-claude-776f726b-7d", "46% used")

    assert has_element?(
             view,
             "#usage-claude-776f726b > p",
             "Extra usage: $79.85 of $2,000.00 used"
           )

    # Activity is a tab of its own, and the address keeps it with the range.
    assert has_element?(view, "#usage-tabs-limits[aria-checked=true]")
    refute has_element?(view, "#usage-activity")
    refute has_element?(view, "#usage-range")
    view |> element("#usage-tabs-activity") |> render_click()
    assert_patch(view, "/usage?tab=activity")
    refute has_element?(view, "#usage-windows")
    refute has_element?(view, "#usage-refresh")

    assert has_element?(view, "#usage-range-week[aria-checked=true]")
    assert has_element?(view, "#usage-by-profile-claude-work-work", "$1.50")
    # Three tiles, and Tokens opens its breakdown on a tap.
    assert has_element?(view, "#usage-total-cost", "$1.50")
    assert has_element?(view, "#usage-total-cost dt", ~r/^API price$/)
    assert has_element?(view, "#usage-activity [data-instance='#{Ontic.Instances.name()}']")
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
    assert_patch(view, "/usage?tab=activity&range=month")
    render_async(view)
    assert has_element?(view, "#usage-range-month[aria-checked=true]")

    assert has_element?(
             view,
             "#usage-by-profile-antigravity-personal-personal [data-tokens]",
             "Not reported"
           )

    assert has_element?(
             view,
             "#usage-by-profile-antigravity-personal-personal [data-cost]",
             "Not reported"
           )

    # The total leaves that login's cost out, and says so.
    assert has_element?(view, "#usage-total-cost dt", ~r/^Reported API price$/)

    DomainFocus.set(:work)
    render_async(view)
    refute has_element?(view, "#usage-by-profile-antigravity-personal-personal")
    assert has_element?(view, "#usage-by-profile-claude-work-work")
  end

  @tag spec: "ontic.web.shell.req.usage_tools"
  test "Tools is one line until it is opened, and each tool opens the rest", %{conn: conn, pm: pm} do
    session = session!(pm, :claude, "work", :work)
    turn!(session, 3, %{"input" => 10})

    tools = %{
      "Bash" => %{"calls" => 12, "failed" => 1, "ms" => 61_000},
      "mcp__jira__search_issues" => %{"calls" => 1, "asked" => 1, "waited_ms" => 720_000}
    }

    session |> turn!(2, %{"input" => 10}) |> Ecto.Changeset.change(tools: tools) |> Repo.update!()

    {:ok, view, _html} = live(conn, ~p"/usage?tab=activity")
    render_async(view)

    assert has_element?(
             view,
             "#usage-tools-toggle[aria-expanded=false][aria-controls=usage-tools-rows]",
             "Agents stopped for you once, 12 min in all."
           )

    assert has_element?(view, "#usage-tools-rows.hidden #usage-tools-from", "Counted since ")
    assert has_element?(view, "#usage-tools-rows li:first-child", "Jira: search_issues")
    assert has_element?(view, "[data-tool='mcp__jira__search_issues']", "Stopped once")
    assert has_element?(view, "[data-tool=Bash] button[aria-expanded=false]", "12 calls")
    assert has_element?(view, "[data-tool=Bash]", "Never stopped")
    assert has_element?(view, "[data-tool=Bash] dl.hidden", "1:01")
  end

  @tag spec: "ontic.web.shell.req.usage_page"
  test "a new range keeps the old numbers dimmed until its own land, a new focus clears them",
       %{conn: conn, pm: pm, triage: triage} do
    turn!(session!(pm, :claude, "work", :work), 2, %{"input" => 1_200, "output" => 300})
    turn!(session!(pm, :claude, "personal", :personal), 26, %{"input" => 700})
    {:ok, view, _html} = live(conn, ~p"/usage?tab=activity")
    render_async(view)
    assert has_element?(view, "#usage-spent[aria-busy=false]:not([inert])")

    # Read from the click's own answer, before the new numbers can land.
    page = view |> element("#usage-range-month") |> render_click() |> LazyHTML.from_fragment()
    assert text(page, "#usage-activity-busy") =~ "Adding up 30 days"
    assert text(page, "#usage-spent[aria-busy=true][inert] #usage-total-tokens") =~ "1500"
    assert text(page, "#usage-pauses-empty") =~ "the last 7 days"

    render_async(view)
    refute has_element?(view, "#usage-activity-busy")
    assert has_element?(view, "#usage-spent[aria-busy=false]:not([inert])", "2200")
    assert has_element?(view, "#usage-pauses-empty", "the last 30 days")

    row = "usage-by-project-#{triage.slug}"
    view |> element("#usage-menus") |> render_hook("ctx_open", %{"row" => row})
    assert has_element?(view, "#usage-ctx-menu")

    # Nothing of the other domain stays up while the new one is read.
    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        range: :month,
        tab: :limits,
        domain_focus: :personal,
        ctx: %{},
        summary: Phoenix.LiveView.AsyncResult.ok(%{})
      }
    }

    {:noreply, cleared} =
      OnticWeb.UsageLive.handle_info({:domain_focus_changed, :personal}, socket)

    assert %{ctx: nil, summary: %{ok?: false, result: nil}} = cleared.assigns

    DomainFocus.set(:personal)
    render_async(view)
    refute has_element?(view, "#usage-ctx-menu")
    assert has_element?(view, "#usage-total-tokens", "700")
  end

  @tag spec: "ontic.web.shell.req.usage_page"
  test "a range that cannot be added up says so once, with no older numbers under it",
       %{conn: conn, pm: pm} do
    session = session!(pm, :claude, "work", :work)
    turn!(session, 2, %{"input" => 1_200, "output" => 300})
    # A cost past any float, which only the 30 days hold.
    broken = turn!(session, 26, %{})

    Repo.update_all(
      from(t in Turn,
        where: t.id == ^broken.id,
        update: [set: [usage: fragment("'{\"cost_usd\": 1e400}'")]]
      ),
      []
    )

    {:ok, view, _html} = live(conn, ~p"/usage?tab=activity")
    render_async(view)
    assert has_element?(view, "#usage-total-tokens", "1500")

    capture_log(fn ->
      view |> element("#usage-range-month") |> render_click()
      render_async(view)
    end)

    assert has_element?(view, "#usage-activity-failed[data-failure]", "Could not add up 30 days.")
    assert has_element?(view, "#usage-activity-failed-diagnose")
    refute has_element?(view, "#usage-spent")

    Repo.delete!(broken)
    view |> element("#usage-activity-retry") |> render_click()
    render_async(view)
    assert has_element?(view, "#usage-range-month[aria-checked=true]")
    assert has_element?(view, "#usage-total-tokens", "1500")
    refute has_element?(view, "#usage-activity-failed")
  end

  @tag spec: "ontic.web.shell.req.usage_page"
  test "limits that cannot be read offer a refresh, and a failed refresh keeps the last ones",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/usage")
    render_async(view)
    config = Ontic.Env.get(Ontic.Instances.Config, [])
    Ontic.TestEnv.put(Ontic.Instances.Config, Keyword.put(config, :enabled_harnesses, :broken))

    capture_log(fn ->
      view |> element("#usage-refresh") |> render_click()
      render_async(view)
    end)

    assert has_element?(view, "#usage-refresh-failed-message", "Could not refresh the limits.")
    assert has_element?(view, "#usage-refresh-failed-diagnose")
    refute has_element?(view, "#usage-windows-failed")
    assert has_element?(view, "#usage-claude-776f726b-7d-meter")

    capture_log(fn ->
      {:ok, first, _html} = live(conn, ~p"/usage")
      render_async(first)
      assert has_element?(first, "#usage-windows-failed-message", "Could not read the limits.")
      assert has_element?(first, "#usage-windows-retry", "Refresh limits")
      refute has_element?(first, "#usage-refresh-failed")
    end)

    Ontic.TestEnv.put(Ontic.Instances.Config, config)
    view |> element("#usage-refresh-retry") |> render_click()
    render_async(view)
    refute has_element?(view, "#usage-refresh-failed")
  end

  @tag spec: "ontic.web.shell.req.usage_page"
  test "a cost total says it leaves a project out, also when its login reports a cost elsewhere",
       %{conn: conn, pm: pm, triage: triage} do
    {:ok, other} =
      Ontic.Projects.create(:owner, %{slug: "usage-no-cost", name: "No cost", domain: :work})

    for {project, usage} <- [
          {triage, %{"input" => 100, "cost_usd" => 1.5}},
          {other, %{"input" => 100}}
        ] do
      pm
      |> ToolsHelpers.session!(%{turn: 0, project_id: project.id, domain: :work})
      |> turn!(1, usage)
    end

    {:ok, view, _html} = live(conn, ~p"/usage?tab=activity")
    render_async(view)

    assert has_element?(view, "#usage-by-profile > li [data-cost]", "$1.50")
    refute has_element?(view, "#usage-by-profile [data-cost]", "Not reported")
    assert has_element?(view, "#usage-by-project-usage-no-cost [data-cost]", "Not reported")
    assert has_element?(view, "#usage-total-cost dt", ~r/^Reported API price$/)
  end

  @tag spec: ["ontic.web.shell.req.places_dock", "ontic.web.shell.req.usage_pace"]
  test "a ring carries no words, and each state that wants a look has its own sign" do
    window = &%{window: &1, limit: "default", state: &2, used: &3, elapsed: &4}

    ring = fn windows ->
      profile = %{harness: :claude, profile: "work", windows: windows}

      (&OnticWeb.Inspector.rings/1)
      |> render_component(profiles: [profile])
      |> LazyHTML.from_fragment()
    end

    count = fn html, selector -> html |> LazyHTML.query(selector) |> Enum.count() end

    calm = ring.([window.("7d", :ok, 40, 50), window.("5h", :inactive, nil, nil)])
    assert LazyHTML.text(calm) |> String.trim() == ""
    assert count.(calm, "[data-level=room] path") == 1
    assert count.(calm, "[data-level=idle] path") == 0

    loud = ring.([window.("7d", :ok, 92, 79), window.("5h", :ok, 46, 20)])
    # Near ends in a dot, and ahead has a gap where the clock stands.
    assert count.(loud, "[data-level=near] circle[fill=currentColor]") == 1
    assert count.(loud, "[data-level=ahead] path") == 2

    used_up = ring.([window.("7d", :blocked, 100, 55)])
    # Used up is one arc round the ring, with its gap at the clock.
    assert count.(used_up, "[data-level=used_up] path.text-stuck-ink") == 1
    assert count.(used_up, "[data-level=used_up] circle.text-stuck-ink") == 0
  end

  @tag spec: "ontic.web.shell.req.usage_pace"
  test "the toolbar's rings keep one order, and only the open thread's login leaves its place" do
    login = fn harness, profile, key ->
      window = %{window: "7d", limit: "default", state: :ok, used: 12, elapsed: 50}
      %{harness: harness, profile: profile, key: key, windows: [window], extra: []}
    end

    # The last two are one account, so one ring.
    logins = [
      login.(:grok, "default", nil),
      login.(:codex, "home", "key-b"),
      login.(:codex, "work", "key-a"),
      login.(:claude, "side", nil),
      login.(:claude, "work", "key-c"),
      login.(:claude, "default", "key-c")
    ]

    draw = fn logins, active ->
      (&OnticWeb.UsageStrip.render/1)
      |> render_component(
        id: "toolbar-rings",
        placement: :thread,
        current: false,
        active: active,
        linked: nil,
        machine: nil,
        cap?: false,
        profiles: logins
      )
    end

    names = fn html ->
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#toolbar-rings > *")
      |> LazyHTML.attribute("phx-value-profile")
      |> Enum.map(fn key ->
        [harness, name] = String.split(key, "-", parts: 2)
        "#{harness} #{Base.url_decode64!(name, padding: false)}"
      end)
    end

    rest = draw.(logins, nil)
    refute rest =~ "key-"
    refute rest =~ "bg-line"

    assert names.(rest) == [
             "claude work",
             "claude side",
             "codex work",
             "codex home",
             "grok default"
           ]

    assert names.(draw.(Enum.reverse(logins), nil)) == names.(rest)

    open = draw.(logins, {:codex, "home"})
    assert open =~ "bg-line"

    assert names.(open) ==
             ["codex home", "claude work", "claude side", "codex work", "grok default"]

    # Another profile of one account takes that account's own place.
    assert names.(draw.(logins, {:claude, "default"})) ==
             ["claude default", "claude side", "codex work", "codex home", "grok default"]
  end

  @tag spec: "ontic.web.shell.req.usage_page"
  test "a count keeps to one unit past every thousand", %{conn: conn, pm: pm, triage: triage} do
    for {tokens, words} <- [
          {9_999, "9999"},
          {977_400, "977k"},
          {999_500, "1.0M"},
          {878_000_000, "878.0M"},
          {999_950_000, "1.00B"},
          {1_317_200_000, "1.32B"}
        ] do
      session = ToolsHelpers.session!(pm, %{turn: 0, project_id: triage.id, domain: :work})
      turn = turn!(session, 1, %{"input" => tokens, "output" => 0, "cost_usd" => 0})
      {:ok, view, _html} = live(conn, ~p"/usage?tab=activity")
      render_async(view)

      for id <- ["#usage-total-tokens dd", "#usage-by-project-triage [data-tokens]"],
          do: assert(has_element?(view, id, words))

      assert has_element?(view, "#usage-by-project-triage [data-cost]", "$0.00")
      Repo.delete!(turn)
    end
  end

  @tag spec: "ontic.web.shell.req.usage_page"
  test "Activity waits for no limits, and its address opens it with its range", %{
    conn: conn,
    pm: pm
  } do
    turn!(session!(pm, :claude, "work", :work), 2, %{"input" => 1_200, "output" => 300})
    dir = Ontic.TestTmp.dir!("usage-live-slow")
    go = Path.join(dir, "go")
    slow = Path.join(dir, "agent-usage")
    File.write!(slow, "#!/bin/sh\nuntil [ -e '#{go}' ]; do sleep 0.02; done\ncat '#{@fixture}'\n")
    File.chmod!(slow, 0o755)
    Ontic.TestEnv.put(Ontic.Usage, bin: slow)

    {:ok, view, _html} = live(conn, ~p"/usage?tab=activity&range=month")
    assert has_element?(view, "#usage-range-month[aria-checked=true]")
    assert eventually(fn -> has_element?(view, "#usage-total-tokens", "1500") end, 2_000)

    view |> element("#usage-tabs-limits") |> render_click()
    assert_patch(view, "/usage?range=month")
    assert has_element?(view, "#usage-windows-loading", "Checking limits")
    File.touch!(go)
    render_async(view, 5_000)
    assert has_element?(view, "#usage-limits")

    # A new measure keeps the old limits up.
    File.rm!(go)
    view |> element("#usage-refresh") |> render_click()
    assert has_element?(view, "#usage-refresh[disabled]")
    assert has_element?(view, "#usage-limits")
    File.touch!(go)
    render_async(view, 5_000)
  end

  @tag spec: ["ontic.web.shell.req.usage_page", "ontic.platform.enabled_harnesses"]
  test "a program that is off has no limits, and its past activity stays", %{conn: conn, pm: pm} do
    turn!(session!(pm, :claude, "work", :work), 2, %{"input" => 1_200, "output" => 300})
    :ok = Ontic.Instances.Harnesses.set(:owner, :claude, false)

    {:ok, view, _html} = live(conn, ~p"/usage")
    render_async(view)
    refute has_element?(view, "#usage-claude-776f726b")
    refute has_element?(view, "#usage-claude-failed")
    view |> element("#usage-tabs-activity") |> render_click()
    assert has_element?(view, "#usage-by-profile-claude-work-work")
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

    view |> element("#usage-tabs-activity") |> render_click()

    assert has_element?(
             view,
             "#usage-by-project-triage > a[href='/projects/triage'] [data-turns]"
           )

    assert has_element?(view, "#usage-pause-#{paused.id}[data-state=paused] [data-lamp=quiet]")
    assert has_element?(view, "#usage-pause-#{cleared.id}[data-state=cleared] [data-lamp=done]")

    view |> element("#usage-tabs-limits") |> render_click()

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
    view |> element("#usage-tabs-activity") |> render_click()
    assert has_element?(view, "#usage-activity", "550")
    view |> element("#usage-tabs-limits") |> render_click()

    # Command failure shows Diagnose.
    Ontic.TestEnv.put(Ontic.Usage, bin: "false")
    view |> element("#usage-refresh") |> render_click()
    render_async(view)
    assert has_element?(view, "#usage-claude-failed[data-failure]")
    assert has_element?(view, "#usage-claude-failed-diagnose")
  end

  defp text(page, selector), do: page |> LazyHTML.query(selector) |> LazyHTML.text()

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
