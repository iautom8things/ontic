defmodule OnticWeb.LinkedFailedWorkerTest do
  # A worker that broke has its card, with Peek, in the thread of another machine that started it.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.threads.req.linked_lines"

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, ToolsHelpers}

  @path "/instances/annex/chat/triage-pm"
  @card "#worker-line-start-1"
  @peek "/peer/v1/operator/workers/crane-3/peek"

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!(thread_backoff: [20])
    ToolsHelpers.seed!()
    :ok
  end

  @line %{
    "id" => "start-1",
    "type" => "system",
    "at" => "2026-12-30T09:00:00Z",
    "text" => "The worker Count the slots stopped early.",
    "open" => "crane-3",
    "worker" => "crane-3",
    "inner" => true
  }

  @told %{
    "calls" => [
      %{
        "id" => "c-1",
        "status" => "failed",
        "label" => "Ran make slots",
        "detail" => "make slots"
      }
    ],
    "prose" => "Four slots are free.",
    "stderr" => nil,
    "error" => nil,
    "live" => false
  }

  defp snapshot(worker, more \\ %{}) do
    row =
      Map.merge(
        %{
          "ref" => "crane-3",
          "title" => "Count the slots",
          "state" => "ended_early",
          "end_reason" => "crashed",
          "crashed" => true,
          "last_error" => "The crane is gone.",
          "domain" => "work",
          "session_id" => "0193a0a0-0000-7000-8000-0000000000d4",
          "harness" => "claude",
          "at" => "2026-12-30T09:00:00Z"
        },
        worker
      )

    FleetStub.snapshot() |> Map.put("workers", [row]) |> Map.merge(more)
  end

  defp annex!(snapshot, told \\ @told) do
    test = self()

    page = %{
      "thread" => %{"slug" => "triage-pm", "name" => "Triage PM", "kind" => "chat"},
      "entries" => [@line],
      "cursor" => nil,
      "status" => "idle"
    }

    FleetStub.online!("annex", snapshot, fn conn ->
      case {conn.method, conn.request_path} do
        {"GET", "/peer/v1/operator/threads/triage-pm/stream"} ->
          {owner, ref} = conn.private.req_private.ontic_thread
          data = "event: page\ndata: #{Jason.encode!(page)}\n\n"
          send(owner, {:remote_thread, ref, {:data, data}})

          receive do
            :close_stream -> Plug.Conn.send_resp(conn, 200, "")
          end

        {"GET", @peek} ->
          send(test, :peeked)
          told = if is_function(told), do: told.(), else: told
          if told, do: Req.Test.json(conn, told), else: Plug.Conn.send_resp(conn, 404, "{}")

        {"POST", "/peer/v1/operator/workers/" <> act} ->
          send(test, {:asked, act})
          Req.Test.json(conn, %{"ticket_ref" => "crane-3"})

        _other ->
          Plug.Conn.send_resp(conn, 404, "{}")
      end
    end)
  end

  defp open!(conn) do
    {:ok, view, _html} = live(conn, @path)
    render_async(view)
    view
  end

  test "its card stands in place of the line, and Peek reads there once it opens", %{conn: conn} do
    annex!(snapshot(%{}))
    view = open!(conn)
    assert has_element?(view, "#entries " <> @card, "Count the slots")
    assert has_element?(view, @card, "The crane is gone.")
    assert has_element?(view, @card <> "-card-open, " <> @card <> "-open", "Open thread")
    assert has_element?(view, @card <> "-card-retry, " <> @card <> "-retry")
    refute has_element?(view, "#entries [data-system-body]")
    refute_received :peeked

    view |> element(@card <> "-peek") |> render_click()
    assert has_element?(view, "#worker-peek-title", "Count the slots")
    render_async(view)
    assert_receive :peeked
    assert has_element?(view, "#worker-peek-calls", "Ran make slots")
    assert has_element?(view, "#worker-peek-prose-text", "Four slots are free.")

    assert has_element?(
             view,
             "#worker-peek-open-thread[href='/instances/annex/chat/crane-3']"
           )

    view |> element("#worker-peek-dismiss") |> render_click()
    render_async(view)
    assert_receive {:asked, "dismiss"}
    view |> element("#worker-peek-close") |> render_click()
    refute has_element?(view, "#worker-peek-drawer")
  end

  test "the card goes once the worker runs again", %{conn: conn} do
    annex!(snapshot(%{}))
    view = open!(conn)
    assert has_element?(view, @card)

    FleetStub.peer!("annex", %{status: :online, snapshot: snapshot(%{"state" => "running"})})
    send(view.pid, :fleet_refreshed)
    refute has_element?(view, @card)
    refute has_element?(view, "#entries [data-system-body]")
  end

  test "a Peek that annex refuses leaves nothing but the sentence", %{conn: conn} do
    {:ok, answer} = Agent.start_link(fn -> @told end)
    annex!(snapshot(%{}), fn -> Agent.get(answer, & &1) end)
    view = open!(conn)
    view |> element(@card <> "-peek") |> render_click()
    render_async(view)
    assert has_element?(view, "#worker-peek-prose-text", "Four slots are free.")
    assert has_element?(view, "#worker-peek-drawer", "The crane is gone.")

    Agent.update(answer, fn _told -> nil end)
    %{socket: %{assigns: %{remote: %{key: key}}}} = :sys.get_state(view.pid)
    send(view.pid, {:remote_peek, key, "crane-3"})
    render_async(view)
    assert has_element?(view, "#worker-peek-calls", "annex did not answer")
    refute has_element?(view, "#worker-peek-drawer", "Four slots are free.")
    refute has_element?(view, "#worker-peek-drawer", "The crane is gone.")
  end

  test "Peek and the card go once annex shares the thread no more", %{conn: conn} do
    annex!(snapshot(%{}), %{@told | "live" => true})
    view = open!(conn)
    view |> element(@card <> "-peek") |> render_click()
    render_async(view)
    assert has_element?(view, "#worker-peek-prose-text", "Four slots are free.")

    # A thread that annex still lists would be asked for again.
    FleetStub.peer!("annex", %{status: :online, snapshot: snapshot(%{}, %{"agents" => []})})
    %{socket: %{assigns: %{remote: %{ref: ref, key: key}}}} = :sys.get_state(view.pid)
    send(view.pid, {:remote_thread, ref, {:closed, {:status, 403}}})
    refute has_element?(view, "#worker-peek-drawer")
    refute has_element?(view, @card)
    flush_peeks()

    # The read that was due finds no Peek, and news of the machine brings no card back.
    send(view.pid, {:remote_peek, key, "crane-3"})
    send(view.pid, :fleet_refreshed)
    refute has_element?(view, "#worker-peek-drawer, " <> @card)
    refute_received :peeked
  end

  defp flush_peeks do
    receive do
      :peeked -> flush_peeks()
    after
      0 -> :ok
    end
  end

  test "an older Ontic has the card without Peek, and a worker it names no more its line", %{
    conn: conn
  } do
    annex!(snapshot(%{}, %{"protocol_version" => nil}))
    view = open!(conn)
    assert has_element?(view, @card)
    refute has_element?(view, @card <> "-peek")

    FleetStub.peer!("annex", %{status: :online, snapshot: FleetStub.snapshot()})
    view = open!(conn)
    refute has_element?(view, @card)
    assert has_element?(view, "#entries [data-system-body]", "stopped early")
  end
end
