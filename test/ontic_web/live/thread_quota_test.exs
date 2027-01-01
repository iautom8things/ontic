defmodule OnticWeb.ThreadQuotaTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [await_event: 2, eventually: 2]

  alias Ontic.{Agents, FakeHarness, Runtime, ToolsHelpers}
  alias OnticWeb.ThreadLive.Quota

  # Longer than Ontic.Usage lets its program run, so a slow machine fails no test.
  @read_ms to_timeout(second: 30)

  setup :register_and_log_in_owner

  setup do
    owner = self()
    ToolsHelpers.clean_secrets(%{})
    seeded = ToolsHelpers.seed!()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)

    version = Agents.current_version(seeded.pm)
    %{s: seeded, harness: version.harness, profile: version.profile}
  end

  @tag spec: "ontic.web.threads.req.composer_quota"
  test "Usage shows every reading and ticks only while open", %{
    conn: conn,
    harness: h,
    profile: p
  } do
    idle = %{row(h, p, "5h", 0, nil, nil) | "state" => "inactive"}

    credit =
      Map.merge(idle, %{
        "limit" => "extra credits",
        "state" => "blocked",
        "detail" => "$598.71/$2,000.00"
      })

    failed = %{row(:claude, "failed", "-", nil, nil, nil) | "state" => "error"}

    usage!([
      idle,
      credit,
      failed,
      row(:codex, "other", "7d", 45, 50, DateTime.add(DateTime.utc_now(), 600))
    ])

    {:ok, view, _} = live(conn, "/chat/triage-pm")
    render_async(view)
    refute :sys.get_state(view.pid).socket.private[:usage_timer]
    render_click(view, "toggle_inspector")
    view |> element("#inspector-tabs-usage") |> render_click()
    view |> element("#usage-domain-all") |> render_click()

    assert has_element?(
             view,
             "#thread-inspector h4 svg.text-harness-codex use[href='#o-harness-codex']"
           )

    assert has_element?(view, "#thread-inspector h4", "Claude · failed")
    assert has_element?(view, "#thread-inspector p", "Unavailable")
    assert has_element?(view, "#thread-inspector p", "5h · Idle")

    assert has_element?(
             view,
             "#thread-inspector p",
             "Extra usage: $598.71 of $2,000.00 used · blocked"
           )

    assert length(ids(view, "#thread-inspector [role=meter]")) == 1
    before = :sys.get_state(view.pid).socket
    ref = before.private.usage_timer
    assert Process.cancel_timer(ref) in 1..60000
    send(view.pid, {:timeout, ref, :usage_tick})
    render(view)
    after_tick = :sys.get_state(view.pid).socket
    assert DateTime.after?(after_tick.assigns.usage_now, before.assigns.usage_now)
    assert after_tick.private.usage_loaded_at == before.private.usage_loaded_at
    timer = after_tick.private.usage_timer
    assert timer != ref
    view |> element("#inspector-close") |> render_click()
    refute Process.read_timer(timer)
  end

  @tag spec: "ontic.web.shell.req.usage_pace"
  test "the thread's login leads Usage, and its extra usage is one line in words", %{
    conn: conn,
    harness: h,
    profile: p
  } do
    credit =
      Map.merge(row(h, p, "-", nil, nil, nil), %{
        "limit" => "extra credits",
        "state" => "blocked",
        "detail" => "credit balance empty; $79.85/$2,000.00 of cap used"
      })

    usage!([
      row(:codex, "other", "7d", 45, 50, nil),
      row(h, p, "7d", 12, 50, nil),
      credit
    ])

    {:ok, view, _} = live(conn, "/chat/triage-pm")
    render_async(view)
    render_click(view, "toggle_inspector")
    view |> element("#inspector-tabs-usage") |> render_click()
    view |> element("#usage-domain-all") |> render_click()

    own = OnticWeb.Inspector.key(%{harness: h, profile: p})
    other = OnticWeb.Inspector.key(%{harness: :codex, profile: "other"})

    assert ids(view, "#thread-inspector section[id^=profile-]") == [
             "profile-#{own}",
             "profile-#{other}"
           ]

    assert has_element?(
             view,
             "section[aria-labelledby=usage-own-title] #profile-#{own}",
             "7d 12%"
           )

    assert has_element?(view, "section[aria-labelledby=usage-others-title] #profile-#{other}")

    assert has_element?(
             view,
             "#profile-#{own} p",
             "Extra usage: $79.85 of $2,000.00 used · credit balance empty"
           )

    # One row of tabs: the scope is a menu in the other logins' heading.
    assert has_element?(view, "#usage-domain-button[aria-haspopup=menu]", "All")
    refute has_element?(view, "#thread-inspector [role=radiogroup]#usage-domain")
  end

  @tag spec: "ontic.web.shell.req.usage_pace"
  test "Personal focus clears a Work pin and blocks Work and All until focus widens", %{
    conn: conn,
    harness: h,
    profile: work
  } do
    {:ok, personal} =
      Ontic.Threads.create_standalone(%{harness: h, profile: "personal"}, by: :owner)

    usage!([row(h, work, "7d", 84, 60, nil), row(h, "personal", "7d", 100, 95, nil)])
    {:ok, view, _} = live(conn, "/chat/#{personal.id}")
    render_async(view)
    render_click(view, "toggle_inspector")
    view |> element("#inspector-tabs-usage") |> render_click()
    view |> element("#usage-domain-work") |> render_click()
    assert has_element?(view, "#usage-rings [data-level=near]")
    assert has_element?(view, "#thread-inspector h4", work)

    OnticWeb.DomainFocus.set(:personal)
    assert_push_event(view, "usage-domain", %{pin: "auto"})

    for pin <- [nil, "work", "all"] do
      if pin, do: view |> element("#usage-domain-#{pin}") |> render_click()
      assert has_element?(view, "#usage-domain-auto[aria-checked=true]")
      assert has_element?(view, "#usage-rings [data-level=used_up]")
      assert has_element?(view, "#composer-quota[data-level=used_up]")
      refute has_element?(view, "#usage-rings [data-level=near]")
      refute has_element?(view, "#thread-inspector h4", work)

      refute has_element?(
               view,
               "#toolbar-rings [data-level=near], #more-rings [data-level=near], #usage-alert"
             )
    end

    OnticWeb.DomainFocus.set(:all)
    view |> element("#usage-domain-all") |> render_click()
    assert has_element?(view, "#usage-rings [data-level=used_up]")
    assert has_element?(view, "#usage-alert")
    assert has_element?(view, "#toolbar-rings [data-level=near]")
  end

  @tag spec: ["ontic.web.shell.req.places_dock", "ontic.web.threads.req.composer_quota"]
  test "a login with no mark shows under All and Work and never under Personal", %{conn: conn} do
    {:ok, thread} =
      Ontic.Threads.create_standalone(%{harness: :claude, profile: "default"}, by: :owner)

    # agent-usage names the login of Claude's own home "".
    usage!([row(:claude, "", "7d", 84, 60, nil), row(:claude, "personal", "7d", 100, 95, nil)])
    {:ok, view, _} = live(conn, "/chat/#{thread.id}")
    render_async(view)
    render_click(view, "toggle_inspector")
    view |> element("#inspector-tabs-usage") |> render_click()

    for {focus, unmarked?, personal?} <- [
          {:all, true, true},
          {:work, true, false},
          {:personal, false, true}
        ] do
      OnticWeb.DomainFocus.set(focus)
      render(view)
      if focus == :all, do: view |> element("#usage-domain-all") |> render_click()

      for strip <- ["#toolbar-rings", "#more-rings"] do
        assert has_element?(view, "#{strip} [data-level=near]") == unmarked?
        assert has_element?(view, "#{strip} [data-level=used_up]") == personal?
      end

      assert has_element?(view, "#toolbar-rings [aria-current=true]") == unmarked?
      assert has_element?(view, "#thread-inspector h4", "Claude · default") == unmarked?
      # Under Personal the panel follows its work thread, so it lists neither.
      assert has_element?(view, "#thread-inspector h4", "Claude · personal") == (focus == :all)
    end

    OnticWeb.DomainFocus.set(:work)
    assert has_element?(view, "#composer-quota[data-level=near]")
  end

  @tag spec: "ontic.web.shell.req.places_dock"
  test "the rings kept between pages count a login with no mark as work" do
    Ontic.TestEnv.put(:shell_cache_enabled, true)
    usage!([row(:claude, "", "7d", 84, 60, nil), row(:claude, "personal", "7d", 10, 60, nil)])
    [only: [:claude]] |> Ontic.Logins.windows() |> Enum.flat_map(& &1.profiles) |> cache_rings!()

    names = fn focus -> focus |> OnticWeb.Rail.cached_usage_rings() |> Enum.map(& &1.profile) end
    assert Enum.sort(names.(:all)) == ["default", "personal"]
    assert names.(:work) == ["default"]
    assert names.(:personal) == ["personal"]
  end

  defp cache_rings!(profiles), do: :ok = OnticWeb.Rail.cache_usage_profiles(profiles)

  @tag spec: ["ontic.web.threads.req.composer_quota", "ontic.web.shell.req.usage_pace"]
  test "rings open a profile and the usage pin follows navigation until reset", %{
    conn: conn,
    harness: h,
    profile: p
  } do
    usage!([
      row(h, p, "7d", 84, 60, "2031-01-02T09:00:00Z"),
      row(h, p, "5h", 40, 10, nil),
      row(h, "personal", "5h", 0, nil, nil) |> Map.put("state", "inactive"),
      row(h, "personal", "7d", 100, 95, nil)
    ])

    {:ok, view, _} = live(conn, "/chat/triage-pm")
    render_async(view)
    assert has_element?(view, "#usage-rings [data-window='7d'][data-level=near]")
    assert has_element?(view, "#usage-rings [data-window='5h'][data-level=ahead]")
    # In thread More the ring's row shuts More before the Inspector opens.
    assert has_element?(view, "#thread-more #usage-rings button[phx-click*='#thread-more']")
    view |> element("#usage-rings button:first-child") |> render_click()

    [key] =
      view
      |> element("#usage-reveal")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("data-key")

    view |> element("#usage-rings button:first-child") |> render_click()
    assert has_element?(view, "#usage-reveal[data-key]:not([data-key='#{key}'])")
    assert has_element?(view, "#thread-inspector", "7d 84% · Near limit")
    assert has_element?(view, "#thread-inspector", "5h 40% · Ahead of pace")
    assert has_element?(view, "#thread-inspector [role=meter][data-tone=ink] [data-mark]")
    refute has_element?(view, "#thread-inspector [data-window]")
    assert has_element?(view, "#inspector-usage-link[href*='tab=spend&thread=chat']")
    view |> element("#usage-domain-personal") |> render_click()
    assert has_element?(view, "#usage-rings [data-level=idle]")
    assert has_element?(view, "#usage-rings [data-level=used_up]")
    assert has_element?(view, "#thread-inspector [data-level=used_up]")
    refute has_element?(view, "#thread-inspector [data-level=near]")
    assert has_element?(view, "#composer-quota[data-level=used_up]", "100%")
    assert has_element?(view, "#composer-quota-sheet [data-profile]", "personal")
    # Home has no thread to inspect. It reads usage all the same, and its rings open /usage.
    render_patch(view, "/")
    render_async(view)
    assert has_element?(view, "#toolbar-rings [data-level]")
    render_hook(view, "toggle_inspector", %{})
    refute has_element?(view, "#thread-inspector")
    render_patch(view, "/chat/triage-pm")
    render_async(view)
    assert has_element?(view, "#composer-quota[data-level=used_up]", "100%")
    assert has_element?(view, "#composer-quota-sheet [data-profile]", "personal")
    render_click(view, "toggle_inspector")
    view |> element("#inspector-tabs-usage") |> render_click()
    view |> element("#usage-domain-auto") |> render_click()
    assert has_element?(view, "#composer-quota[data-level=near]")
    refute has_element?(view, "#usage-rings [data-level=idle]")
  end

  @tag spec: ["ontic.web.shell.req.usage_pace", "ontic.web.threads.req.composer_quota"]
  test "a window with a sliver left reads 99% and near its limit in the ring, Inspector and composer",
       %{conn: conn, harness: harness, profile: profile} do
    usage!([row(harness, profile, "5h", 99.6, 78, nil)])
    assert %{headroom: %{^profile => 1}} = Quota.read(harness, profile)

    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    render_async(view)
    render_click(view, "toggle_inspector")
    view |> element("#inspector-tabs-usage") |> render_click()

    assert has_element?(view, "#toolbar-rings [data-level=near]")
    refute has_element?(view, "#toolbar-rings [data-level=used_up]")
    assert has_element?(view, "#toolbar-rings [aria-label*='5h 99% used · Near limit']")
    assert has_element?(view, "#thread-inspector [data-level=near]", "5h 99% · Near limit")
    assert has_element?(view, "#thread-inspector [role=meter][data-tone=ink][aria-valuenow='99']")
    assert has_element?(view, "#composer-quota[data-level=near][aria-label*='99% used']", "99%")
  end

  @tag spec: "ontic.web.threads.req.composer_quota"
  test "a weekly limit near its end shows an inline gauge that opens the limits, with no banner or dismiss",
       %{conn: conn, harness: harness, profile: profile} do
    ends_at = "2031-01-02T09:00:00Z"

    usage!([
      row(harness, profile, "5h", 30, 10, nil),
      row(harness, profile, "7d", 82, 60, ends_at),
      row(harness, "personal", "7d", 10, 60, nil),
      row(harness, "k3", "7d", 50, 60, nil)
    ])

    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    render_async(view)

    # Right after the switches: no line above the field, no x.
    gauge =
      "#composer-switch + #composer-quota-slot > #composer-quota[data-level=near][aria-haspopup=dialog]"

    assert has_element?(view, gauge)

    assert has_element?(
             view,
             "#composer-quota [data-quota-meter] [role=meter][aria-valuenow='82']"
           )

    assert text(view, "#composer-quota") == "82% 7d"
    refute has_element?(view, "#composer-quota-hide")
    refute has_element?(view, "#composer-card > [role=status]")
    refute has_element?(view, "#composer-quota .bg-turn")

    # The gauge opens a panel popover held by the browser.
    assert view |> element("#composer-quota") |> render() =~ "composer-quota-sheet"

    # The desk popover follows a mark at the card's top edge, so it opens
    # above the card, never over the field.
    assert has_element?(view, "#composer-quota > #composer-quota-anchor.absolute.top-0")

    sheet =
      "#page-overlays #composer-quota-sheet[data-state=closed][data-anchor='#composer-quota-anchor']"

    assert has_element?(view, sheet)
    assert "desk:w-(--o-layout-panel)" in classes(view, "#composer-quota-sheet")
    assert has_element?(view, "#composer-quota-sheet [data-profile]", profile)

    for {window, used} <- [{"5h", "30"}, {"7d", "82"}] do
      assert has_element?(
               view,
               "#composer-quota-#{window}-meter [role=meter][aria-valuenow='#{used}']"
             )
    end

    # The weekly window's pace tick and its reset on the 24-hour clock.
    assert has_element?(view, "#composer-quota-7d-meter [data-mark]")

    assert has_element?(
             view,
             "#composer-quota-7d-meter [data-reset]",
             Ontic.Stamp.stamp(~U[2031-01-02 09:00:00Z])
           )

    # Roomier allowed profiles, roomiest first, each one tap away.
    rows = ids(view, "#composer-quota-switch [id^=composer-quota-switch-]")
    assert rows == ~w(composer-quota-switch-personal composer-quota-switch-k3)
    assert has_element?(view, "#composer-quota-switch-personal", "90% left")
    assert has_element?(view, "#composer-quota-usage[href='/usage']")

    # One tap picks that profile as the model switch's Profile group does,
    # and closes the popover. (Triage PM is a shared seed, so no pick here.)
    [click] =
      view
      |> doc()
      |> LazyHTML.query("#composer-quota-switch-personal")
      |> LazyHTML.attribute("phx-click")

    assert click =~ "pick_model"
    assert click =~ ~s("#{harness}:personal:)
    assert click =~ "composer-quota-sheet"
  end

  @tag spec: "ontic.web.threads.req.composer_quota"
  test "Quota.read gives the warning window, the profile's windows and each profile's headroom",
       %{harness: harness, profile: profile} do
    usage!([
      row(harness, profile, "5h", 85, 50, nil),
      row(harness, profile, "7d", 40, 50, nil),
      row(harness, "spare", "7d", 46, 50, nil)
    ])

    assert %{warning: warning, windows: windows, headroom: headroom} =
             Quota.read(harness, profile)

    assert %{window: "5h", used: 85} = warning
    assert Enum.map(windows, & &1.window) |> Enum.sort() == ~w(5h 7d)
    assert headroom == %{profile => 15, "spare" => 54}

    pairs = [
      %{harness: harness, profile: profile},
      %{harness: harness, profile: "spare"},
      %{harness: :codex, profile: "team"}
    ]

    assert Quota.roomier(pairs, harness, profile, headroom) == [%{profile: "spare", left: 54}]
  end

  @tag spec: "ontic.web.threads.req.session_info_usage"
  test "Session info reads the session's usage, its breakdown and the whole thread on a tap", %{
    conn: conn,
    s: s
  } do
    earlier =
      ToolsHelpers.session!(s.pm, %{
        status: :ended,
        ended_at: DateTime.utc_now(),
        end_reason: :handed_off,
        usage: %{"input" => 1_000, "cache_read" => 9_000, "output" => 2_000, "cost_usd" => 0.5}
      })

    ToolsHelpers.session!(s.pm, %{
      handoff_from_id: earlier.id,
      status: :idle,
      usage: %{
        "input" => 12_000,
        "cache_read" => 400_000,
        "cache_write" => 0,
        "output" => 38_000,
        "thinking" => 21_000,
        "cost_usd" => 1.24
      }
    })

    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    render_async(view)
    view |> element("#thread-info") |> render_click()

    assert has_element?(view, "#session-info-usage-line", "412k in, 38k out, $1.24 API price")

    assert has_element?(
             view,
             "#session-info-usage-toggle[aria-expanded=false][aria-controls=session-info-usage-breakdown]"
           )

    assert has_element?(view, "#session-info-usage-breakdown.hidden", "Uncached input")
    assert has_element?(view, "#session-info-usage-breakdown", "400k")
    assert has_element?(view, "#session-info-usage-breakdown dt", "Of which thinking")
    refute has_element?(view, "#session-info-usage [title]")
    refute has_element?(view, "#session-info-whole-line")

    view |> element("#session-info-whole") |> render_click()

    assert has_element?(
             view,
             "#session-info-whole-line",
             "Whole thread, 2 sessions: 422k in, 40k out, $1.74 API price"
           )
  end

  @tag spec: "ontic.web.threads.req.session_info_usage"
  test "Session info's usage holds a turn that finished while it was open", %{conn: conn, s: s} do
    {:ok, id} = Runtime.start_session(s.pm, kind: :chat)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    await_event(id, {:session_started, _})

    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    render_async(view)
    view |> element("#thread-info") |> render_click()
    assert has_element?(view, "#session-info-usage-line", "No usage yet")

    view
    |> element("#composer")
    |> render_hook("send", %{"text" => "!usage 1200 300\n!reply ok", "message_id" => "m-use"})

    await_event(id, {:turn_done, _})

    assert eventually(
             fn -> has_element?(view, "#session-info-usage-line", "1.2k in, 300 out") end,
             5_000
           )
  end

  @tag spec: ["ontic.harness.claude.req.usage_windows", "ontic.web.threads.req.composer_quota"]
  test "expired reset_at clears stale Used up state and refreshes an open thread", %{
    conn: conn
  } do
    {:ok, agy_thread} =
      Ontic.Threads.create_standalone(%{harness: :antigravity, profile: "personal"}, by: :owner)

    past = DateTime.add(DateTime.utc_now(), -3_600) |> DateTime.to_iso8601()
    future = DateTime.add(DateTime.utc_now(), 3_600) |> DateTime.to_iso8601()

    # Past-reset blocked windows never render as active Used up.
    usage!([
      row(:antigravity, "", "7d", 26, 44, future),
      row(:antigravity, "", "7d", 100, 99, past)
      |> Map.merge(%{"limit" => "3p", "state" => "blocked"}),
      row(:antigravity, "", "5h", 100, 99, past)
      |> Map.put("state", "blocked")
    ])

    {:ok, view, _html} = live(conn, "/chat/#{agy_thread.id}")
    render_async(view, @read_ms)

    refute has_element?(view, "#usage-rings [data-level=used_up]")
    refute has_element?(view, "#composer-quota")
    assert has_element?(view, "#usage-rings [data-window='5h'][data-level=idle]")

    view |> element("#usage-ring-antigravity-ZGVmYXVsdA") |> render_click()
    assert has_element?(view, "#thread-inspector", "5h · Idle")
    refute has_element?(view, "#thread-inspector", "Third-party")
    refute has_element?(view, "#thread-inspector", "Used up")

    # An open thread reads again half a second after the next reset, and clears Used up.
    file = usage!([row(:antigravity, "", "7d", 100, 99, future) |> Map.put("state", "blocked")])
    {:ok, open_view, _html} = live(conn, "/chat/#{agy_thread.id}")
    render_async(open_view, @read_ms)
    assert has_element?(open_view, "#usage-rings [data-window='7d'][data-level=used_up]")
    assert has_element?(open_view, "#composer-quota[data-level=used_up]")
    assert_in_delta quota_timer(open_view), to_timeout(hour: 1), to_timeout(minute: 5)

    File.write!(
      file,
      Jason.encode!([row(:antigravity, "", "7d", 0, nil, nil) |> Map.put("state", "inactive")])
    )

    quota_read(open_view)
    assert has_element?(open_view, "#usage-rings [data-window='7d'][data-level=idle]")
    refute has_element?(open_view, "#usage-rings [data-level=used_up]")
    refute has_element?(open_view, "#composer-quota")

    # Opening Inspector Usage on stale quota (a past ends_at) triggers a refresh via maybe_refresh_quota/1.
    File.write!(
      file,
      Jason.encode!([
        row(:antigravity, "", "7d", 84, 60, past)
      ])
    )

    {:ok, stale_view, _html} = live(conn, "/chat/#{agy_thread.id}")
    render_async(stale_view, @read_ms)
    assert has_element?(stale_view, "#usage-rings [data-window='7d'][data-level=near]")

    File.write!(
      file,
      Jason.encode!([
        row(:antigravity, "", "7d", 26, 44, future)
      ])
    )

    render_click(stale_view, "toggle_inspector")
    stale_view |> element("#inspector-tabs-usage") |> render_click()
    render_async(stale_view, @read_ms)
    assert has_element?(stale_view, "#usage-rings [data-window='7d'][data-level=room]")
    assert has_element?(stale_view, "#toolbar-rings [data-level=room]")
    assert has_element?(stale_view, "#more-rings [data-level=room]")
    refute has_element?(stale_view, "#usage-rings [data-level=near]")
  end

  @tag spec: "ontic.web.threads.req.composer_quota"
  test "a read that fails after a reset is tried once more, and no third time", %{conn: conn} do
    {:ok, thread} =
      Ontic.Threads.create_standalone(%{harness: :antigravity, profile: "personal"}, by: :owner)

    future = DateTime.add(DateTime.utc_now(), 3_600) |> DateTime.to_iso8601()
    used_up = row(:antigravity, "", "7d", 100, 99, future) |> Map.put("state", "blocked")
    file = usage!([used_up])
    {:ok, view, _html} = live(conn, "/chat/#{thread.id}")
    render_async(view, @read_ms)

    # A failed read before any reset waits for the reset, as ever.
    File.write!(file, "no numbers")
    quota_read(view)
    assert quota_timer(view) > to_timeout(minute: 5)

    past_reset(view)
    quota_read(view)
    assert has_element?(view, "#composer-quota[data-level=used_up]")
    assert quota_timer(view) in to_timeout(second: 30)..to_timeout(second: 65)

    quota_read(view)
    assert has_element?(view, "#composer-quota[data-level=used_up]")
    refute quota_timer(view)

    # Once a read works, the next reset has its own second try.
    File.write!(file, Jason.encode!([used_up]))
    quota_read(view)
    assert quota_timer(view) > to_timeout(minute: 5)
    File.write!(file, "no numbers")
    past_reset(view)
    quota_read(view)
    assert quota_timer(view) in to_timeout(second: 30)..to_timeout(second: 65)
  end

  # As the timer does, without waiting for it.
  defp quota_read(view) do
    send(view.pid, :refresh_quota)
    render_async(view, @read_ms)
  end

  defp quota_timer(view) do
    ref = :sys.get_state(view.pid).socket.assigns[:quota_timer]
    ref && Process.read_timer(ref)
  end

  # The limits the page holds reset a minute ago.
  defp past_reset(view) do
    ago = DateTime.add(DateTime.utc_now(), -60)

    :sys.replace_state(view.pid, fn state ->
      update_in(state.socket.private.shell_usage, fn profiles ->
        for p <- profiles, do: %{p | windows: Enum.map(p.windows, &%{&1 | ends_at: ago})}
      end)
    end)
  end

  @tag spec: ["ontic.web.shell.req.usage_pace", "ontic.platform.account_usage"]
  test "an account signed in under two profiles is one ring and one entry in Usage", %{
    conn: conn,
    harness: h,
    profile: p
  } do
    at = DateTime.utc_now()

    accounts =
      for {name, key} <- [{p, "a"}, {"another", "a"}, {"second", "b"}],
          into: %{},
          do: {{h, name}, %{signed_in?: true, name: key, key: key, since: nil, at: at}}

    Ontic.HostCatalog.put_for_test(%{
      profiles: %{h => [p, "another", "second"]},
      accounts: accounts
    })

    usage!(for name <- ["another", p, "second"], do: row(h, name, "7d", 40, 60, nil))
    {:ok, view, _} = live(conn, "/chat/triage-pm")
    render_async(view)

    key = &OnticWeb.Inspector.key(%{harness: h, profile: &1})
    rings = &(view |> ids("##{&1}-rings [id*=-ring-]") |> Enum.sort())
    drawn = fn strip, names -> names |> Enum.map(&"#{strip}-ring-#{key.(&1)}") |> Enum.sort() end
    # The open thread's login stands for its account, beside the other account.
    for strip <- ["toolbar", "more"], do: assert(rings.(strip) == drawn.(strip, [p, "second"]))

    view |> element("#toolbar-ring-#{key.(p)}") |> render_click()
    view |> element("#usage-domain-all") |> render_click()
    assert view |> ids("#thread-inspector section[id^=profile-]") |> length() == 2

    assert has_element?(view, "#usage-details-#{key.(p)}.hidden", "as another")

    # Home has no thread, so the account's first named profile stands for it.
    render_patch(view, "/")
    render_async(view)
    first = ["another", "second"]
    for strip <- ["toolbar", "more"], do: assert(rings.(strip) == drawn.(strip, first))
  end

  defp row(harness, profile, window, used, elapsed, ends_at) do
    %{
      "tool" => to_string(harness),
      "profile" => profile,
      "window" => window,
      "limit" => "default",
      "state" => "ok",
      "used_percent" => used,
      "elapsed_percent" => elapsed,
      "ends_at" => ends_at
    }
  end

  defp usage!(rows) do
    file =
      Path.join(
        Ontic.TestTmp.dir!("thread-quota"),
        "out-#{System.unique_integer([:positive])}.json"
      )

    File.write!(file, Jason.encode!(rows))
    bin = Path.expand("../../support/bin", __DIR__)

    Ontic.TestEnv.put(Ontic.Usage,
      env: [{"PATH", bin <> ":" <> System.get_env("PATH", "")}, {"FAKE_AGENT_USAGE_OUT", file}]
    )

    file
  end

  defp doc(view), do: view |> render() |> LazyHTML.from_fragment()

  defp text(view, selector),
    do:
      view
      |> doc()
      |> LazyHTML.query(selector)
      |> LazyHTML.text()
      |> String.split()
      |> Enum.join(" ")

  defp classes(view, selector) do
    view
    |> doc()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute("class")
    |> Enum.flat_map(&String.split/1)
  end

  defp ids(view, selector),
    do: view |> doc() |> LazyHTML.query(selector) |> LazyHTML.attribute("id")
end
