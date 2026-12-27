defmodule OnticWeb.ThreadStopTest do
  # Stop on a parent offers to stop what it started
  # (ontic.web.threads.req.stop_what_it_started).
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.{FakeHarness, Helpers, Repo, Runtime, ToolsHelpers}
  alias Ontic.Sessions.Session

  setup :register_and_log_in_owner

  setup do
    owner = self()
    ToolsHelpers.clean_secrets(%{})
    seeded = ToolsHelpers.seed!()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    {:ok, pm} = Runtime.start_session(seeded.pm, kind: :chat)
    :ok = Runtime.send_message(pm, "m-1", "!hang")
    runs!(pm)
    %{pm: pm, path: ~p"/chat/#{seeded.pm.slug}"}
  end

  defp soon(fun), do: eventually(fun, 20_000)
  defp status(id), do: Repo.get!(Session, id).status
  defp runs!(id), do: assert(soon(fn -> match?(%{turn: 1}, Runtime.info(id)) end))

  defp ask!(asker) do
    {:ok, %{session_id: id}} =
      Helpers.ask(Repo.get!(Session, asker), %{brief: "!hang", harness: "claude"})

    runs!(id)
    id
  end

  defp page(conn, path) do
    {:ok, view, _html} = live(conn, path)

    assert soon(fn -> :sys.get_state(view.pid).socket.assigns[:loading_history] == nil end)
    view
  end

  defp stop(view), do: view |> element("#composer-stop") |> render_click()

  @tag spec: "ontic.web.threads.req.stop_what_it_started"
  test "Stop ends the turn alone and offers what it started, and a press stops that too",
       %{conn: conn, pm: pm, path: path} do
    child = ask!(pm)
    grandchild = ask!(child)
    view = page(conn, path)
    refute has_element?(view, "#composer-stop-offer")

    stop(view)
    render_async(view, 5_000)
    assert has_element?(view, "#composer-stop-offer", "2 agents it started still run")
    assert has_element?(view, "#stop-started", "Stop them too")
    assert soon(fn -> status(pm) == :idle end)
    assert [:running, :running] = Enum.map([child, grandchild], &status/1)

    view |> element("#stop-started") |> render_click()
    render_async(view, 20_000)
    assert soon(fn -> Enum.map([child, grandchild], &status/1) == [:ended, :ended] end)
    refute has_element?(view, "#composer-stop-offer")
    assert status(pm) == :idle
  end

  @tag spec: "ontic.web.threads.req.stop_what_it_started"
  test "Keep running takes the offer away, and an agent that started nothing makes none",
       %{conn: conn, pm: pm, path: path} do
    view = page(conn, path)
    stop(view)
    render_async(view, 5_000)
    refute has_element?(view, "#composer-stop-offer")

    child = ask!(pm)
    stop(view)
    render_async(view, 5_000)
    assert has_element?(view, "#composer-stop-offer", "An agent it started still runs")
    assert has_element?(view, "#stop-started", "Stop it too")
    view |> element("#keep-started") |> render_click()
    refute has_element?(view, "#composer-stop-offer")
    assert status(child) == :running
  end

  @tag spec: "ontic.web.threads.req.stop_what_it_started"
  test "Stop all in the inspector reaches every helper while the parent sleeps",
       %{conn: conn, pm: pm, path: path} do
    [one, two] = for _ <- 1..2, do: ask!(pm)
    below = ask!(one)
    :ok = Runtime.stop_turn(pm)
    assert soon(fn -> status(pm) == :idle end)

    view = page(conn, path)
    render_hook(view, "inspect_tab", %{"tab" => "work"})
    render_async(view, 5_000)
    view |> element("#insp-helpers-stop") |> render_click()
    render_async(view, 20_000)
    assert soon(fn -> Enum.all?([one, two, below], &(status(&1) == :ended)) end)
    refute has_element?(view, "#insp-helpers-stop")
  end
end
