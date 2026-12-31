defmodule OnticWeb.LinkedPullRequestsTest do
  # The cards of the pull requests a thread on another machine watches
  # (ontic.web.threads.req.linked_pull_requests).
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.linked_pull_requests"

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, ToolsHelpers}
  alias Ontic.Fleet.Store

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!(thread_backoff: [20])
    ToolsHelpers.seed!()
    :ok
  end

  defp snapshot(fields \\ %{}) do
    watch = %{
      "id" => "watch-1",
      "repo_slug" => "acme/crane",
      "pr_number" => 7,
      "domain" => "work",
      "target_kind" => "agent",
      "target_ref" => "triage-pm",
      "target_name" => "Triage PM",
      "status" => "active",
      "last_succeeded_at" => "2026-12-30T09:00:00Z"
    }

    Map.put(FleetStub.snapshot(), "pr_watches", [Map.merge(watch, fields)])
  end

  defp pull(id, names),
    do: Map.merge(%{"id" => id, "type" => "pull_request", "at" => "2026-12-30T09:00:00Z"}, names)

  defp annex!(entries, earlier) do
    page = %{
      "thread" => %{"slug" => "triage-pm", "kind" => "chat", "name" => "Triage PM"},
      "entries" => entries,
      "cursor" => "older",
      "status" => "idle"
    }

    test = self()

    FleetStub.online!("annex", snapshot(), fn conn ->
      if String.ends_with?(conn.request_path, "/stream") do
        {owner, ref} = conn.private.req_private.ontic_thread
        data = "event: page\ndata: #{Jason.encode!(page)}\n\n"
        send(owner, {:remote_thread, ref, {:data, data}})
        send(test, :page_sent)
        receive do: (:close_stream -> Plug.Conn.send_resp(conn, 200, ""))
      else
        Req.Test.json(conn, %{"entries" => earlier, "cursor" => nil})
      end
    end)
  end

  defp cards(view) do
    view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("#entries [data-pr-receipt]")
  end

  test "a pull request has one card, which follows its checks on annex", %{conn: conn} do
    annex!(
      [
        pull("pr-watch-1", %{"watch" => "watch-1"}),
        # The wake about it names it by its number alone.
        pull("pr-acme/crane-7", %{"repo" => "acme/crane", "number" => 7}),
        # annex forgot this one.
        pull("pr-gone", %{"watch" => "gone"})
      ],
      [pull("pr-acme/crane-7", %{"repo" => "acme/crane", "number" => 7})]
    )

    {:ok, view, _html} = live(conn, "/instances/annex/chat/triage-pm")
    assert_receive :page_sent
    assert has_element?(view, "#pr-watch-1", "Watching acme/crane #7")
    assert Enum.count(cards(view)) == 1
    assert has_element?(view, "#entry-pr-gone[hidden]")
    # A tap opens the watch by the id that annex knows.
    assert has_element?(view, "#pr-watch-1-strip[phx-value-id='watch-1']")

    before = view |> element("#pr-watch-1") |> render()
    failed = %{"checks_state" => "failure", "required_failed" => 2, "checks_total" => 5}
    Store.update("annex", &%{&1 | snapshot: snapshot(failed)})
    send(view.pid, :fleet_refreshed)
    assert view |> element("#pr-watch-1") |> render() != before
    assert Enum.count(cards(view)) == 1

    # Its place is the first one drawn, also when an older one comes in above.
    view |> element("#show-earlier") |> render_click()
    render_async(view)
    assert Enum.count(cards(view)) == 1
  end
end
