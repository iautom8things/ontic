defmodule OnticWeb.ThreadLastSeenTest do
  # What the server gives .ThreadScroll to find the last seen spot and their last message.
  # The hook itself runs in test/browser/phone/wave16_unread_jump.js.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Ontic.ClaudeTranscript, only: [prompt: 2, said: 3, write!: 1]
  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.ToolsHelpers
  alias OnticWeb.HookSource

  setup :register_and_log_in_owner

  setup do
    ToolsHelpers.clean_secrets(%{})
    seeded = ToolsHelpers.seed!()
    %{s: seeded}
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
  test "a thread names the visit before this one, beside its New since marker", ctx do
    visit = ~U[2026-12-09 07:02:30.000000Z]

    at = &(~U[2026-12-09 07:00:00Z] |> DateTime.add(&1, :minute) |> DateTime.to_iso8601())

    {id, pointer} =
      write!([
        prompt("Row 1.", at.(1)),
        said("row-2", "Row 2.", at.(2)),
        prompt("Row 3.", at.(3)),
        said("row-4", "Row 4.", at.(4))
      ])

    ToolsHelpers.session!(ctx.s.pm, %{
      harness: :claude,
      harness_session_id: id,
      pointer: pointer,
      status: :ended,
      end_reason: :idle,
      ended_at: ~U[2026-12-09 07:05:00.000000Z],
      last_visit_at: visit
    })

    view = open(ctx.conn, ~p"/chat/triage-pm")
    assert has_element?(view, "#thread-body[data-last-visit='#{DateTime.to_iso8601(visit)}']")
    assert has_element?(view, "#entry-new ~ div", "Row 3.")
    refute has_element?(view, "#entry-new ~ div", "Row 2.")

    # A first visit has no last one.
    view = open(ctx.conn, ~p"/chat/chief-of-staff")
    refute has_element?(view, "#thread-body[data-last-visit]")
  end

  @tag spec: [
         "ontic.web.threads.req.last_seen_spot",
         "ontic.web.threads.req.last_sent_jump"
       ]
  test "Last turn has no button in the header, and the hook says why a jump landed nowhere",
       ctx do
    view = open(ctx.conn, ~p"/chat/triage-pm")
    assert has_element?(view, "#thread-return[inert] #return-live [data-words]")
    refute has_element?(view, "#thread-header button[aria-label='Last turn']")
    refute has_element?(view, "#thread-header button", "Last turn")
    assert has_element?(view, "#thread-more #turn-index-toggle")

    for {why, words} <- [
          {"none", "You have not sent a message in this thread."},
          {"far", "Show earlier goes on from here."},
          {"newer", "Show newer until its end"}
        ] do
      view |> element("#thread-body") |> render_hook("last_sent_missing", %{"why" => why})
      assert has_element?(view, "#toast-info", words)
    end

    # Older pages come one by one, so the jump never lands on another message.
    scroll = HookSource.read!("lib/ontic_web/live/thread_live.ex", ".ThreadScroll")
    refute scroll =~ "scrollIntoView"
    assert scroll =~ ~s[if (btn && (btn.disabled || from === this.hunt.from)) return]
  end

  @tag spec: "ontic.web.threads.req.last_sent_jump"
  test "the palette offers the jump on a thread only", ctx do
    for {path, offered?} <- [{~p"/chat/triage-pm", true}, {~p"/projects", false}] do
      {:ok, view, _html} = live(ctx.conn, path)
      assert has_element?(view, "#palette-here button", "Annotate page")
      assert has_element?(view, "#palette-here button", "Last turn") == offered?
    end
  end
end
