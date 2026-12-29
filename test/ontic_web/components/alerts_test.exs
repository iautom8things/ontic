defmodule OnticWeb.AlertsTest do
  # Alerts on this device (ontic.web.shell.req.alerts): the sheet renders
  # from the settings the browser sends, and the page sends what waits
  # only while alerts are on.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform

  import Phoenix.LiveViewTest

  alias Ontic.Agents.Presence
  alias OnticWeb.Live.Shell

  setup :register_and_log_in_owner

  # The first alerts_attention push that carries the item, past any push
  # another change made first.
  defp pushed(view, id) do
    assert_push_event(view, "alerts_attention", %{items: items})
    Enum.find(items, &(&1.id == id)) || pushed(view, id)
  end

  defp load(view, settings, permission) do
    view
    |> element("#alerts")
    |> render_hook("alerts_load", %{"settings" => settings, "permission" => permission})

    open(view)
  end

  # The phone's way in, in More's preferences, which render once More
  # opens; the sheet renders only while open.
  defp open(view) do
    view |> element("#tab-more") |> render_click()
    view |> element("#more-alerts-open") |> render_click()
  end

  @tag spec: ["ontic.web.shell.req.alerts", "ontic.web.shell.req.preferences"]
  test "the preferences' switch is the sheet's main one, in every open group", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/settings")
    view |> element("#rail-settings") |> render_click()
    assert has_element?(view, "#settings-alerts-switch[aria-checked=false][data-alerts-on]")

    view
    |> element("#alerts")
    |> render_hook("alerts_load", %{"settings" => %{"on" => true}, "permission" => "granted"})

    assert has_element?(view, "#settings-alerts-switch[aria-checked=true]")
    assert has_element?(view, "#alerts-switch[aria-checked=true]")

    view |> element("#settings-alerts-switch") |> render_click()
    assert_push_event(view, "alerts_save", %{"on" => false})
    assert has_element?(view, "#alerts-switch[aria-checked=false]")

    view |> element("#settings-alerts-open") |> render_click()
    assert has_element?(view, "#alerts-sheet[data-anchor='#settings-alerts-open']")
  end

  @tag spec: "ontic.web.shell.req.alerts"
  test "the switch turns on only when the browser says yes", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/instances")

    # Saved on, but the browser has not been asked: the switch reads off.
    load(view, %{"on" => true}, "default")
    assert has_element?(view, "#alerts-on[aria-checked=false]")
    refute has_element?(view, "#alerts-on[disabled]")

    # Their tap starts the ask; the switch waits for the answer.
    view |> element("#alerts-on") |> render_click()
    assert has_element?(view, "#alerts-on[aria-checked=false]")

    # They close the prompt without answering.
    view |> element("#alerts") |> render_hook("alerts_permission", %{"permission" => "default"})
    assert has_element?(view, "#alerts-on[aria-checked=false]")
    assert has_element?(view, "#alerts-test[disabled]")
    assert_push_event(view, "alerts_save", %{"on" => false})
    refute_push_event(view, "alerts_attention", %{})

    view |> element("#alerts") |> render_hook("alerts_permission", %{"permission" => "granted"})
    assert has_element?(view, "#alerts-on[aria-checked=true]")
    assert_push_event(view, "alerts_save", %{"on" => true})
    assert_push_event(view, "alerts_attention", %{items: _items})
  end

  @node System.find_executable("node")

  @tag spec: "ontic.web.shell.req.alerts", skip: is_nil(@node) && "needs node"
  test "the hook sends a test at once, says what became of it and survives a reconnect" do
    {out, status} =
      System.cmd(@node, ["--test", "test/browser/alerts.mjs"], stderr_to_stdout: true)

    assert status == 0, out
  end

  @tag spec: "ontic.web.shell.req.alerts"
  test "the sheet says what became of a test alert", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/instances")
    load(view, %{"on" => true}, "granted")
    refute view |> element("#alerts-test-result") |> render() =~ "sent"

    for {result, line} <- [
          {"app", "alerts from Ontic are off in System Settings, Notifications."},
          {"app_taken", "because a Focus such as Do Not Disturb is on."},
          {"app_listed", "with no banner"},
          {"app_refused", "macOS does not allow alerts from Ontic."},
          {"app_failed", "Not sent. No room."},
          {"shown", "Sent at "},
          {"held", "held it back"},
          {"denied", "Not sent. Notifications are blocked for this site."},
          {"unsupported", "Not sent. This browser can&#39;t show alerts."}
        ] do
      view
      |> element("#alerts")
      |> render_hook("alerts_tested", %{"result" => result, "reason" => "No room"})

      assert view |> element("#alerts-test-result[role=status]") |> render() =~ line
    end

    # The next time the sheet opens it says nothing of an old test.
    view |> element("#alerts-close") |> render_click()
    open(view)
    refute view |> element("#alerts-test-result") |> render() =~ "Not sent"
  end

  @tag spec: "ontic.web.shell.req.alerts"
  test "a thread that gets stuck alerts from any page, under any focus", %{conn: conn} do
    Ontic.ToolsHelpers.seed!()
    u = System.unique_integer([:positive])

    {:ok, project} =
      Ontic.Projects.create(:owner, %{name: "Alerts #{u}", slug: "alerts-#{u}", domain: :work})

    {:ok, %{agent: agent}} =
      Ontic.Agents.create(:owner, %{
        slug: "alerts-#{u}-pm",
        name: "Alerts #{u} PM",
        kind: :chat,
        project_id: project.id,
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :ask
      })

    {:ok, view, _html} = live(conn, ~p"/instances")
    load(view, %{"on" => true}, "granted")
    assert_push_event(view, "alerts_attention", %{items: items})
    refute Enum.any?(items, &String.starts_with?(&1.id, "stuck:#{agent.slug}:"))

    session =
      Ontic.ToolsHelpers.session!(agent, %{
        status: :ended,
        end_reason: :crashed,
        ended_at: DateTime.utc_now()
      })

    # The read a status change arms on every page's rail.
    send(view.pid, {:thread_changed, {:agent, agent.slug}})
    {token, _timer} = :sys.get_state(view.pid).socket.private.ontic_threads
    send(view.pid, {:shell_threads, token})

    id = "stuck:#{agent.slug}:#{session.id}"
    assert %{kind: "stuck", path: "/chat/" <> _} = pushed(view, id)

    threads = Ontic.Agents.list() |> Presence.threads()
    assert Enum.any?(Shell.stuck_items(threads), &(&1.id == id))

    OnticWeb.DomainFocus.set(:personal)
    {:ok, view, _html} = live(conn, ~p"/instances")
    load(view, %{"on" => true}, "granted")
    assert %{kind: "stuck"} = pushed(view, id)
  end
end
