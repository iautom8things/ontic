defmodule OnticWeb.LinkedQuotaTest do
  # A turn that hit its quota on another of the owner's machines runs again from Home, on a
  # login that machine offers for the thread.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.attention.remote_quota_retry"

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, ToolsHelpers}
  alias Ontic.Fleet.Remote

  @thread "0193a0a0-0000-7000-8000-0000000000c3"
  @session "0193a0a0-0000-7000-8000-0000000000d4"
  @card "#object-peer-annex--quota-" <> @session
  @acts "/peer/v1/operator/threads/#{@thread}/act/"
  @offered %{
    "allowed" => [
      %{
        "harness" => "claude",
        "profile" => "spare",
        "label" => "Claude, spare",
        "domain" => "personal",
        "headroom" => 81.6
      },
      %{"harness" => "codex", "profile" => "home", "label" => "Codex, home", "headroom" => nil}
    ],
    "refused" => []
  }

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!(thread_backoff: [20])
    ToolsHelpers.seed!()
    :ok
  end

  # `reply` answers an act by its name with a status and a body.
  defp annex!(reply) do
    test = self()

    detail = %{
      "chat_slug" => @thread,
      "end_reason" => "quota",
      "harness" => "claude",
      "profile" => "main",
      "domain" => "personal",
      "reset_at" => "2026-12-30T06:00:00Z"
    }

    item = %{
      "id" => "quota-" <> @session,
      "kind" => "quota",
      "group" => "retry",
      "action" => "retry",
      "title" => "Late parcels: quota ran out",
      "who" => "Chat",
      "session_id" => @session,
      "detail" => detail,
      "digest" => Remote.digest(detail)
    }

    snapshot =
      Map.merge(FleetStub.snapshot(), %{
        "waiting" => [item],
        "capabilities" => %{"home_actions" => true}
      })

    FleetStub.online!("annex", snapshot, fn conn ->
      with "POST" <- conn.method, @acts <> act <- conn.request_path do
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:act, act, Jason.decode!(body)})
        {status, answer} = reply.(act)
        conn |> Plug.Conn.put_status(status) |> Req.Test.json(answer)
      else
        _read -> Plug.Conn.send_resp(conn, 503, "")
      end
    end)
  end

  defp home(conn) do
    {:ok, view, _html} = live(conn, "/")
    render_async(view)

    unless has_element?(view, @card),
      do: view |> element("#waiting-row-peer-annex--quota-#{@session}-open") |> render_click()

    view
  end

  test "Retry offers the logins that machine names and runs the turn there", %{conn: conn} do
    annex!(fn
      "retry_list" -> {200, @offered}
      "retry" -> {200, %{"session_id" => "s-2", "on" => "Codex, home"}}
    end)

    view = home(conn)
    assert_receive {:act, "retry_list", _}
    assert has_element?(view, @card <> "-reason", "resets")
    assert has_element?(view, @card <> "-retry-claude-spare", "82% left")
    assert has_element?(view, @card <> ~s(-open[href="/instances/annex/chat/#{@thread}"]))
    assert has_element?(view, @card <> "-mark_handled", "Mark handled")

    view |> element(@card <> "-retry-codex-home", "Retry on Codex, home") |> render_click()
    render_async(view)
    assert_receive {:act, "retry", %{"pair" => "codex:home", "session_id" => @session}}
    assert has_element?(view, "#toast-info-text", "Running it again on Codex, home, on annex.")
    assert has_element?(view, @card <> "-retry-codex-home[disabled]")
  end

  test "a refusal stands on the card, which takes another tap", %{conn: conn} do
    annex!(fn
      "retry_list" -> {200, @offered}
      "retry" -> {422, %{"error" => "On annex: This thread is already running."}}
    end)

    view = home(conn)
    view |> element(@card <> "-retry-claude-spare") |> render_click()
    render_async(view)
    assert has_element?(view, @card, "This thread is already running.")
    assert has_element?(view, @card <> "-retry-claude-spare:not([disabled])")
  end

  test "a machine that does not say its logins gets no Retry", %{conn: conn} do
    annex!(fn "retry_list" -> {404, %{}} end)
    view = home(conn)
    assert_receive {:act, "retry_list", _}
    refute has_element?(view, @card <> " button[phx-click=att_retry]")
    refute has_element?(view, @card, "No other profile")
    assert has_element?(view, @card <> "-mark_handled")
  end

  test "the dialog behind Home's count offers the same Retry", %{conn: conn} do
    annex!(fn
      "retry_list" -> {200, @offered}
      "retry" -> {200, %{"session_id" => "s-2", "on" => "Claude, spare"}}
    end)

    {:ok, view, _html} = live(conn, "/settings")

    view |> element("#act-nav-home") |> render_click()
    render_async(view)
    card = String.replace(@card, "#", "#act-")
    view |> element(card <> "-retry-claude-spare") |> render_click()
    render_async(view)
    assert_receive {:act, "retry", %{"pair" => "claude:spare"}}
    refute has_element?(view, card)
  end
end
