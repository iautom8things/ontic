defmodule OnticWeb.LinkedUsageTest do
  # /usage with linked machines: their logins and pauses under Limits, their tools under Spend.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.linked_usage"

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, ToolsHelpers}
  alias OnticWeb.{InstancesComponents, LinkedUsage}

  @on Base.encode16("annex", case: :lower)
  @pre "#usage-on-" <> @on
  @note "#usage-tools-note-" <> @on
  @tools %{
    rows: [
      %{tool: "Bash", calls: 12, failed: 2, denied: 1, ms: 60_000, asked: 3, waited_ms: 9_000},
      %{tool: "Read", calls: "many"},
      %{calls: 4}
    ],
    from: nil
  }

  setup :register_and_log_in_owner

  setup do
    bin = Path.expand("../../support/bin/agent-usage", __DIR__)
    fixture = Path.expand("../../fixtures/claude/agent_usage.json", __DIR__)
    Ontic.TestEnv.put(Ontic.Usage, bin: bin, env: [{"FAKE_AGENT_USAGE_OUT", fixture}])
    FleetStub.use_stub!()
    ToolsHelpers.seed!()
  end

  # What an Ontic answers that names the period it was asked for, as this one does.
  defp answer(conn) do
    now = DateTime.utc_now()

    pause = %{
      id: "0197a000-0000-7000-8000-000000000001",
      harness: :codex,
      profile: "ci",
      domain: :work,
      agent: "Garden PM",
      ended_at: now
    }

    secret = %{pause | id: "0197a000-0000-7000-8000-000000000002", domain: :personal}
    body = %{since: now, by_profile: [], by_project: [], pauses: [pause, secret], tools: @tools}
    period = Plug.Conn.fetch_query_params(conn).query_params["period"]
    Req.Test.json(conn, if(period, do: Map.put(body, :period, period), else: body))
  end

  defp annex!(capabilities, answer \\ &answer/1) do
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

  test "Limits shows a login only that machine has", %{conn: conn} do
    annex!(%{"usage" => true})
    view = open(conn, "/usage")

    login = "#" <> InstancesComponents.usage_anchor(:codex, "ci") <> "-on-" <> @on
    assert has_element?(view, login <> " [data-instance=annex]")
    assert has_element?(view, login <> "-7d", "57% used")
    assert has_element?(view, "#usage-claude-776f726b")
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

      conn ->
        Plug.Conn.send_resp(conn, 404, "")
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

  test "its pauses stand among those here, and lead to that machine", %{conn: conn} do
    annex!(%{"usage" => true})
    view = open(conn, "/usage")
    assert_received {:asked, %{"range" => "month"} = params}
    refute is_map_key(params, "period")

    assert has_element?(view, "#usage-pauses-toggle", "1 in the last 30 days")
    row = "usage-pause-0197a000-0000-7000-8000-000000000001"
    path = "/instances/annex/sessions/0197a000-0000-7000-8000-000000000001"
    assert has_element?(view, "##{row}[href='#{path}']", "Garden PM")
    assert has_element?(view, "##{row} [data-instance=annex]")
    view |> element("#usage-menus") |> render_hook("ctx_open", %{"row" => row})
    assert has_element?(view, "#usage-ctx-menu a[href='#{path}']", "Open session")
  end

  @tag spec: "ontic.web.shell.req.usage_tools"
  test "its tools are those of the time that Spend shows", %{conn: conn} do
    annex!(%{"usage" => true})
    view = open(conn, "/usage?tab=spend&period=2026-12")
    assert_received {:asked, %{"period" => "2026-12"}}

    assert has_element?(
             view,
             @pre <> "-tools-toggle",
             "12 calls, 2 failed. Stopped for you 3 times, 1 denied."
           )

    assert has_element?(view, @pre <> "-tools [data-instance=annex]")
    assert has_element?(view, @pre <> "-tools-rows [data-tool=Bash]", "Stopped 3 times")
    assert has_element?(view, @pre <> "-tools-rows [data-tool=Read]", "0 calls")

    view |> element("#spend-period-all") |> render_click()
    render_async(view)
    assert_received {:asked, %{"period" => "all"}}
  end

  test "an older Ontic that answers for another time shows no tools, and says why",
       %{conn: conn} do
    annex!(%{"usage" => true}, fn conn ->
      answer(%{conn | query_params: %{}, query_string: ""})
    end)

    view = open(conn, "/usage?tab=spend")
    assert has_element?(view, @note, "annex needs an update before it shows its tools")
    refute has_element?(view, @pre <> "-tools")
  end

  @tag spec: "ontic.web.shell.req.usage_tools"
  test "this machine answers with the tools of the period, in the domain of the link" do
    assert {:ok, %{"period" => "2026-12", "tools" => %{"rows" => []}}} =
             LinkedUsage.answer(%{"range" => "day", "period" => "2026-12"}, [:work])

    assert {:ok, %{"tools" => _} = json} =
             LinkedUsage.answer(%{"range" => "day", "period" => "soon"}, [:work, :personal])

    refute is_map_key(json, "period")
  end

  test "a machine that cannot say gives its reason and can be asked again", %{conn: conn} do
    annex!(%{"usage" => true}, &Plug.Conn.send_resp(&1, 500, ""))
    view = open(conn, "/usage?tab=spend")
    assert has_element?(view, @note, "annex had an error and could not answer.")
    assert has_element?(view, "#usage-spend")
    assert_received {:asked, _params}

    view |> element(@note <> " button[phx-click=ask_machine]") |> render_click()
    render_async(view)
    assert_received {:asked, _params}
  end

  test "an older Ontic is not asked, and both tabs say so", %{conn: conn} do
    annex!(%{})
    FleetStub.older!("annex")
    why = "annex runs an older Ontic, so its pauses and tools are not shown."
    view = open(conn, "/usage?tab=spend")
    assert has_element?(view, @note, why)
    refute has_element?(view, @note <> " button")
    assert has_element?(open(conn, "/usage"), "#usage-pauses-rows", why)
    refute_received {:asked, _params}
  end
end
