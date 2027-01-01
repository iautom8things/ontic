defmodule OnticWeb.LinkedUsageTest do
  # /usage with linked machines: their logins under Limits, their sums under Activity.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.linked_usage"

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, ToolsHelpers}
  alias OnticWeb.InstancesComponents

  @on Base.encode16("annex", case: :lower)
  @part "#usage-machine-" <> @on
  @pre "#usage-on-" <> @on

  setup :register_and_log_in_owner

  setup do
    bin = Path.expand("../../support/bin/agent-usage", __DIR__)
    fixture = Path.expand("../../fixtures/claude/agent_usage.json", __DIR__)
    Ontic.TestEnv.put(Ontic.Usage, bin: bin, env: [{"FAKE_AGENT_USAGE_OUT", fixture}])
    FleetStub.use_stub!()
    ToolsHelpers.seed!()
  end

  @spent %{
    turns: 3,
    sessions: 1,
    input: 900,
    cache_read: 0,
    cache_write: 0,
    output: 100,
    cost_usd: 2.5,
    reported: true,
    domain: :work
  }
  @silent %{input: 0, output: 0, cost_usd: nil, reported: false}

  defp sums(conn) do
    now = DateTime.utc_now()

    Req.Test.json(conn, %{
      since: now,
      by_profile: [
        Map.merge(@spent, %{harness: :codex, profile: "ci"}),
        @spent |> Map.merge(@silent) |> Map.merge(%{harness: :antigravity, profile: "default"}),
        Map.merge(@spent, %{harness: :codex, profile: "diary", domain: :personal})
      ],
      by_project: [Map.merge(@spent, %{slug: "garden", name: "Garden"})],
      pauses: [
        %{
          id: "0197a000-0000-7000-8000-000000000001",
          harness: :codex,
          profile: "ci",
          domain: :work,
          agent: "Garden PM",
          ended_at: now
        }
      ]
    })
  end

  defp annex!(capabilities, answer \\ &sums/1) do
    test = self()

    login = %{
      "harness" => "codex",
      "profile" => "ci",
      "domain" => "work",
      "fetched_at" => DateTime.utc_now(),
      "windows" => [%{"window" => "7d", "state" => "ok", "used" => 57, "elapsed" => 48}],
      "extra" => []
    }

    snapshot = %{"capabilities" => capabilities, "logins" => [login]}

    FleetStub.online!("annex", snapshot, fn
      %{request_path: "/peer/v1/operator/usage"} = conn ->
        conn = Plug.Conn.fetch_query_params(conn)
        send(test, {:asked, conn.query_params})
        answer.(conn)

      conn ->
        Plug.Conn.send_resp(conn, 404, "")
    end)
  end

  defp open(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    view
  end

  test "Limits shows a login only that machine has, and asks for no activity", %{conn: conn} do
    annex!(%{"usage" => true})
    view = open(conn, "/usage")

    login = "#" <> InstancesComponents.usage_anchor(:codex, "ci") <> "-on-" <> @on
    assert has_element?(view, login <> " [data-instance=annex]")
    assert has_element?(view, login <> "-7d", "57% used")
    assert has_element?(view, "#usage-claude-776f726b")
    refute_received {:asked, _params}
  end

  test "a machine that cannot read limits still shows those of a linked one", %{conn: conn} do
    Ontic.TestEnv.put(Ontic.Usage, bin: "/nowhere/agent-usage")
    window = %{"window" => "7d", "state" => "ok", "used" => 57, "elapsed" => 48}
    login = %{"harness" => "codex", "profile" => "ci", "domain" => "work", "windows" => [window]}
    FleetStub.peer!("annex", %{status: :online, snapshot: %{"logins" => [login]}})

    view = open(conn, "/usage")
    assert has_element?(view, "#usage-unknown", "Limits unknown on this machine.")
    row = "#" <> InstancesComponents.usage_anchor(:codex, "ci") <> "-on-" <> @on <> "-7d"
    assert has_element?(view, row, "57% used")
    refute has_element?(view, "#usage-codex-failed")
  end

  test "Refresh limits has each linked machine measure too, and says who did not", %{conn: conn} do
    test = self()
    window = &%{"window" => "7d", "state" => "ok", "used" => &1, "elapsed" => 48}

    login =
      &%{
        "harness" => "codex",
        "profile" => "ci",
        "domain" => "work",
        "fetched_at" => DateTime.utc_now(),
        "windows" => [window.(&1)],
        "extra" => []
      }

    snapshot = %{"capabilities" => %{"measure_limits" => true}, "logins" => [login.(57)]}

    FleetStub.online!("annex", snapshot, fn
      %{method: "POST", request_path: "/peer/v1/operator/usage/measure"} = conn ->
        send(test, {:measures, self()})

        receive do
          :answer -> Req.Test.json(conn, %{"logins" => [login.(91)]})
          :time_out -> Req.Test.transport_error(conn, :timeout)
        end
    end)

    # An older Ontic cannot do it, and one that is away is not asked.
    FleetStub.peer!("shed", %{status: :online, snapshot: %{"logins" => []}})
    FleetStub.older!("shed")
    FleetStub.peer!("birch", %{status: :offline, snapshot: %{"logins" => [login.(3)]}})
    view = open(conn, "/usage")
    row = "#" <> InstancesComponents.usage_anchor(:codex, "ci") <> "-on-" <> @on <> "-7d"
    note = &("#usage-limits-note-" <> Base.encode16(&1, case: :lower))
    assert has_element?(view, row, "57% used")

    view |> element("#usage-refresh") |> render_click()
    assert_receive {:measures, peer}
    assert has_element?(view, note.("annex"), "Checking the limits on annex.")
    send(peer, :answer)
    render_async(view)
    assert has_element?(view, row, "91% used")
    refute has_element?(view, note.("annex"))
    assert has_element?(view, note.("shed"), "shed needs an update before its limits")
    assert has_element?(view, note.("birch"), "birch is out of reach.")

    view |> element("#usage-refresh") |> render_click()
    assert_receive {:measures, peer}
    send(peer, :time_out)
    render_async(view)
    assert has_element?(view, row, "91% used")
    assert has_element?(view, note.("annex"), "annex did not answer in time.")
  end

  test "Activity shows that machine's sums after the ones here, the rest behind a tap",
       %{conn: conn} do
    annex!(%{"usage" => true})
    view = open(conn, "/usage?tab=activity")
    assert_received {:asked, %{"range" => "week"}}

    assert has_element?(view, "#usage-spent")
    assert has_element?(view, @part <> " [data-instance=annex]")
    # A cost nobody reported is not zero: the total says that it leaves it out. What the
    # link does not serve is not counted.
    assert has_element?(view, @pre <> "-total-cost", "$2.50")
    assert has_element?(view, @pre <> "-total-cost dt", "Reported API price")
    assert has_element?(view, @pre <> "-total-tokens", "1000")
    refute has_element?(view, @part, "diary")
    assert has_element?(view, @pre <> "-details-toggle[aria-expanded=false]")
    assert has_element?(view, @pre <> "-details.hidden", "Garden PM")
    assert has_element?(view, @pre <> "-details [data-cost]", "Not reported")
    assert has_element?(view, @part <> " a[href='/instances/annex/projects/garden']", "Garden")

    view |> element("#usage-range-day") |> render_click()
    render_async(view)
    assert_received {:asked, %{"range" => "day"}}
  end

  test "its rows have the menu of the rows here, and lead to that machine", %{conn: conn} do
    annex!(%{"usage" => true})
    view = open(conn, "/usage?tab=activity")
    session = "0197a000-0000-7000-8000-000000000001"

    for {row, label, path} <- [
          {"-by-project-garden", "Open project", "/instances/annex/projects/garden"},
          {"-pause-" <> session, "Open session", "/instances/annex/sessions/" <> session},
          {"-by-profile-codex-ci-work", "Open annex", "/instances?item=annex&tab=machines"}
        ] do
      id = @pre <> row
      assert has_element?(view, id)

      view
      |> element("#usage-menus")
      |> render_hook("ctx_open", %{"row" => String.trim_leading(id, "#")})

      assert has_element?(view, "#usage-ctx-menu a[href='#{path}']", label)
    end
  end

  @tag spec: "ontic.web.shell.req.usage_tools"
  test "its closed row says how much it worked, and it opens its tools", %{conn: conn} do
    tools = %{
      rows: [
        %{tool: "Bash", calls: 12, failed: 2, denied: 1, ms: 60_000, asked: 3, waited_ms: 9_000},
        %{tool: "Read", calls: "many"},
        %{calls: 4}
      ],
      from: nil
    }

    annex!(%{"usage" => true}, fn conn ->
      conn = sums(conn)
      body = conn.resp_body |> Jason.decode!() |> Map.merge(%{ran_ms: 2_700_000, tools: tools})
      %{conn | resp_body: Jason.encode!(body)}
    end)

    view = open(conn, "/usage?tab=activity")
    assert has_element?(view, @pre <> "-details-toggle", "2 sessions, 6 turns, 45 min")

    assert has_element?(
             view,
             @pre <> "-details " <> @pre <> "-tools-toggle",
             "12 calls, 2 failed. Stopped for you 3 times, 1 denied."
           )

    assert has_element?(view, @pre <> "-tools-rows [data-tool=Bash]", "Stopped 3 times")
    assert has_element?(view, @pre <> "-tools-rows [data-tool=Read]", "0 calls")
  end

  test "an older Ontic that answers without its tools is told apart from none", %{conn: conn} do
    annex!(%{"usage" => true})
    view = open(conn, "/usage?tab=activity")
    assert has_element?(view, @pre <> "-details-toggle", "2 sessions, 6 turns")

    assert has_element?(
             view,
             @pre <> "-tools-older",
             "annex needs an update before it shows its tools."
           )

    refute has_element?(view, @pre <> "-tools")
  end

  test "a machine that cannot say gives its reason and can be asked again", %{conn: conn} do
    annex!(%{"usage" => true}, &Plug.Conn.send_resp(&1, 500, ""))
    view = open(conn, "/usage?tab=activity")
    assert has_element?(view, @part, "annex had an error and could not answer.")
    assert has_element?(view, "#usage-spent")
    assert_received {:asked, _params}

    view |> element(@part <> " button[phx-click=ask_machine]") |> render_click()
    render_async(view)
    assert_received {:asked, _params}
  end

  test "an older Ontic is not asked, and the page says so", %{conn: conn} do
    annex!(%{})
    FleetStub.older!("annex")
    view = open(conn, "/usage?tab=activity")
    assert has_element?(view, @part, "annex runs an older Ontic, so its activity is not shown.")
    refute has_element?(view, @pre <> "-total-cost")
    refute_received {:asked, _params}
  end
end
