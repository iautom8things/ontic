defmodule OnticWeb.ThreadReturnAndRefusalTest do
  # Where the button to the newest message stands, and how a refused switch reads. The hooks
  # run in test/browser/phone/wave16_unread_jump.js and scripts/phone_check.sh.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.ToolsHelpers
  alias OnticWeb.HookSource

  setup :register_and_log_in_owner

  setup do
    ToolsHelpers.clean_secrets(%{})
    %{seeds: ToolsHelpers.seed!()}
  end

  defp open(conn, path) do
    {:ok, view, _html} = live(conn, path)

    assert eventually(
             fn -> :sys.get_state(view.pid).socket.assigns[:loading_history] == nil end,
             5_000
           )

    view
  end

  @tag spec: "ontic.web.threads.req.last_seen_spot"
  test "the button to the newest message stands in the composer's row", %{conn: conn} do
    view = open(conn, ~p"/chat/triage-pm")

    assert has_element?(view, "#dock-band #thread-return[inert][data-running=false] #return-live")
    assert has_element?(view, "#return-live[aria-label='Jump to latest message'] [data-words]")
    assert has_element?(view, "#return-live [data-live-dot]")
  end

  @tag spec: "ontic.web.shell.req.diagnose_run_free"
  test "a refused permission reads as an error, never as a success", %{conn: conn} do
    if !Ontic.Agents.get("operator") do
      {:ok, _} =
        Ontic.Agents.create(:owner, %{
          slug: "operator",
          name: "Ontic Operator",
          kind: :chat,
          harness: :claude,
          model: "opus",
          profile: "personal"
        })
    end

    view = open(conn, ~p"/chat/operator")
    render_click(view, "pick_permission", %{"permission" => "ask"})

    assert has_element?(view, "#toast-error[role=alert]", "The Operator is not running.")
    refute has_element?(view, "#toast-info")
  end

  @tag spec: "ontic.web.threads.req.last_seen_spot"
  test "a scroll writes the place once it pauses, and leaving the page writes it at once" do
    scroll = HookSource.read!("lib/ontic_web/live/thread_live.ex", ".ThreadScroll")

    assert [_, _] = String.split(scroll, ".setItem(")
    assert scroll =~ "setTimeout(() => this.flushScroll(), SAVE_DELAY_MS)"
    assert scroll =~ ~s|[window, "pagehide", () => this.flushScroll(), true]|

    assert scroll =~
             ~r/destroyed\(\) \{\s+this\.gone = true\s+this\.saveScroll\(\)\s+this\.flushScroll\(\)/
  end

  @tag spec: "ontic.web.threads.req.mobile_composer_dock"
  test "a hidden warning does not keep the phone's composer open", %{conn: conn} do
    view = open(conn, ~p"/chat/triage-pm")

    # .Composer writes into this node on every send, so it is always there.
    assert has_element?(view, "#composer-refused[hidden] [role=alert]")

    dock = HookSource.read!("lib/ontic_web/components/thread_components.ex", ".ComposerDock")
    assert dock =~ "[role=alert]:not([hidden]):not([hidden] *)"
  end
end
