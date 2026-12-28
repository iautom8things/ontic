defmodule OnticWeb.LinkedRowsTest do
  # The sidebar's actions on another machine's thread: the menu it opens, the row that
  # moves at once, and what it says when that machine refuses.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Ontic.RuntimeCase, only: [eventually: 2]
  import Phoenix.LiveViewTest

  alias Ontic.Fleet.{Remote, Store}
  alias Ontic.{FleetStub, ToolsHelpers}

  @id "0193a0a0-0000-7000-8000-00000000a001"
  @row "peer-thread-annex--" <> @id

  setup :register_and_log_in_owner

  setup do
    ToolsHelpers.seed!()
    FleetStub.use_stub!()
    :ok
  end

  defp annex!(answer, opts \\ []) do
    test = self()

    agent = %{
      "key" => "thread:" <> @id,
      "slug" => @id,
      "name" => "Fix the tunnel",
      "presence" => "idle",
      "harness" => "claude",
      "open" => true,
      "pinned" => false,
      "unread_reply" => false,
      "finished_at" => ago(60),
      "last_active_at" => ago(60),
      "domain" => "work"
    }

    snapshot = %{
      "waiting" => [],
      "workers" => [],
      "projects" => [],
      "agents" => [Map.merge(agent, opts[:agent] || %{})],
      "capabilities" => %{"row_acts" => opts[:acts] != false, "thread_tree" => true}
    }

    FleetStub.online!("annex", snapshot, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:asked, conn.request_path, body})

      case answer do
        :hold ->
          receive do: (:go -> Req.Test.json(conn, %{"record" => %{}}))

        {status, body} ->
          conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
      end
    end)
  end

  defp ago(minutes),
    do: DateTime.utc_now() |> DateTime.add(-minutes, :minute) |> DateTime.to_iso8601()

  @done {200, %{"record" => %{}, "outcome" => "done"}}

  defp open!(conn) do
    {:ok, view, _html} = live(conn, "/projects")
    view
  end

  defp menu(view) do
    view
    |> with_target("#rail")
    |> render_hook("ctx_open", %{"row" => @row, "x" => 120, "y" => 200})

    view
  end

  defp pick(view, id) do
    view |> menu() |> element("#rail-ctx-" <> id) |> render_click()
    render_async(view)
  end

  # A page reads the fleet again a moment after it changed.
  defp soon(fun), do: eventually(fun, 2_000)

  defp agent, do: Enum.find(Remote.agents(), &(&1.slug == @id))

  @tag spec: "ontic.web.shell.req.linked_rows"
  test "its menu offers what a thread here offers, and each act goes to its machine", %{
    conn: conn
  } do
    annex!(@done)
    view = conn |> open!() |> menu()

    for id <-
          ~w(copy-id copy-link rename pin unread settle hour tomorrow monday snooze-at archive),
        do: assert(has_element?(view, "#rail-ctx-" <> id), id)

    # What only works on this machine is not drawn.
    for id <- ~w(suggest-name move group new handoff read why),
        do: refute(has_element?(view, "#rail-ctx-" <> id), id)

    pick(view, "pin")
    assert_received {:asked, "/peer/v1/operator/rows/" <> _, _}
    assert agent().pinned
    assert soon(fn -> has_element?(menu(view), "#rail-ctx-unpin") end)

    pick(view, "unread")
    assert agent().unread_reply?
    assert soon(fn -> has_element?(menu(view), "#rail-ctx-read") end)
    pick(view, "read")
    refute agent().unread_reply?

    view |> menu() |> element("#rail-ctx-rename") |> render_click()
    view |> form("#rail-ctx-rename-form", %{"title" => "Tunnel is back"}) |> render_submit()
    render_async(view)
    assert agent().name == "Tunnel is back"
    assert soon(fn -> has_element?(view, "#" <> @row, "Tunnel is back") end)

    pick(view, "settle")
    path = "/peer/v1/operator/threads/#{@id}/act/settle"
    assert_received {:asked, ^path, _}
    assert soon(fn -> not has_element?(view, "#" <> @row) end)
    assert has_element?(view, "#toast-info", "Settled “Tunnel is back”.")
    view |> element("#toast-info-undo") |> render_click()
    undone = "/peer/v1/operator/threads/#{@id}/act/unsettle"
    assert_receive {:asked, ^undone, _}
  end

  @tag spec: "ontic.web.shell.req.linked_rows"
  test "a refusal puts the row back and says why", %{conn: conn} do
    annex!({422, %{error: "This thread is gone."}})
    view = open!(conn)
    pick(view, "archive")
    assert has_element?(view, "#toast-error", "This thread is gone.")
    assert soon(fn -> has_element?(view, "#" <> @row) end)
    assert agent().open
  end

  @tag spec: "ontic.web.shell.req.linked_rows"
  test "Settle on the row itself moves it before its machine answered", %{conn: conn} do
    annex!(:hold)
    view = open!(conn)
    view |> element("##{@row}-settle") |> render_click()
    assert_receive {:asked, _path, _body}
    refute agent().open
  end

  @tag spec: "ontic.web.shell.req.linked_rows"
  test "an older machine and one out of reach say so and offer nothing", %{conn: conn} do
    annex!(@done, acts: false)
    view = conn |> open!() |> menu()
    assert has_element?(view, "#rail-ctx-why", "annex runs an older Ontic.")
    refute has_element?(view, "#rail-ctx-settle")
    refute has_element?(view, "##{@row}-settle")

    Store.update("annex", &%{&1 | status: :offline})
    view = conn |> open!() |> menu()
    assert has_element?(view, "#rail-ctx-why", "annex is out of reach.")
    refute has_element?(view, "#rail-ctx-settle")
  end

  @tag spec: "ontic.web.shell.req.linked_rows"
  test "opening a thread clears the mark they left on it", %{conn: conn} do
    annex!(@done, agent: %{"unread_reply" => true})
    {:ok, _view, _html} = live(conn, "/instances/annex/chat/" <> @id)
    path = "/peer/v1/operator/threads/#{@id}/act/read"
    assert_receive {:asked, ^path, _}, 2_000
  end

  @tag spec: "ontic.web.shell.req.linked_rows"
  test "an agent's own chat has no Rename or Archive, and settles under its own name", %{
    conn: conn
  } do
    annex!(@done, agent: %{"key" => "chat:0193a0a0-0000-7000-8000-00000000a002"})
    view = conn |> open!() |> menu()
    for id <- ~w(pin unread settle hour), do: assert(has_element?(view, "#rail-ctx-" <> id), id)
    for id <- ~w(rename archive), do: refute(has_element?(view, "#rail-ctx-" <> id), id)

    pick(view, "settle")
    path = "/peer/v1/operator/threads/#{@id}/act/chat_settle"
    assert_received {:asked, ^path, _}
    view |> element("#toast-info-undo") |> render_click()
    undone = "/peer/v1/operator/threads/#{@id}/act/chat_unsettle"
    assert_receive {:asked, ^undone, _}
  end
end
