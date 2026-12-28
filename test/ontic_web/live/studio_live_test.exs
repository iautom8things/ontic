defmodule OnticWeb.StudioLiveTest do
  # async: false -- the example stands in for stored trials through the application environment
  use OnticWeb.ConnCase, async: false

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  setup :register_and_log_in_owner

  setup do
    Ontic.TestEnv.put(:studio_source, OnticWeb.StudioExample)
    :ok
  end

  @tag spec: "ontic.studio.results"
  test "with no experiment it says where one starts", %{conn: conn} do
    Ontic.TestEnv.put(:studio_source, OnticWeb.Studio.Source)
    {:ok, view, _html} = live(conn, ~p"/evals")
    assert has_element?(view, "#studio-empty")
  end

  @tag spec: "ontic.studio.results"
  test "the two questions never share a list", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/evals")
    assert has_element?(view, "#experiment-asks-first")
    refute has_element?(view, "#experiment-repo-tasks")

    view |> element("#studio-question-clean") |> render_click()
    assert has_element?(view, "#experiment-repo-tasks")
    refute has_element?(view, "#experiment-asks-first")
  end

  @tag spec: "ontic.studio.results"
  test "a result says what could still hide, and its marks show score or ending", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/evals/greeting")
    assert has_element?(view, "#studio-result [data-verdict]", "No difference seen")
    assert has_element?(view, "#studio-hidden", "could still cost")

    {:ok, view, _html} = live(conn, ~p"/evals/asks-first")
    assert has_element?(view, "#matrix-first-5[aria-label*='failed']")
    view |> element("#studio-by-ending") |> render_click()
    assert has_element?(view, "#matrix-first-5[aria-label*='Hung']")
  end

  @tag spec: "ontic.studio.results"
  test "a pair shows where its runs part, and only the text that differs", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/evals/asks-first/first/2")
    assert has_element?(view, "#pair-timeline-parts")

    view |> element("#pair-view-text") |> render_click()
    assert has_element?(view, "[data-layer=agent]", "Differs")
    assert has_element?(view, "[data-layer=house]", "Same")
  end

  @tag spec: "ontic.studio.results"
  test "times of two machines are left out", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/evals/repo-tasks/flaky/5?left=claude&right=grok")
    refute has_element?(view, "#run-claude", "Time")
    refute has_element?(view, "#pair-timeline", "0:05")
    {:ok, view, _html} = live(conn, ~p"/evals/repo-tasks/flaky/5?left=claude&right=codex")
    assert has_element?(view, "#run-claude", "Time")
  end

  @tag spec: "ontic.studio.results"
  test "a judge is only offered where one spoke", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/evals/greeting/first/1")
    refute has_element?(view, "#pair-view-judges")
  end

  @tag spec: "ontic.studio.results"
  test "a pair that does not exist leads back to its experiment", %{conn: conn} do
    assert {:error, {:live_redirect, %{to: "/evals/greeting"}}} =
             live(conn, ~p"/evals/greeting/first/99")
  end

  @tag spec: "ontic.studio.results"
  test "a change is written, planned and started, and each step says what it takes", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/evals/new?agent=helper")
    refute has_element?(view, "#studio-next")

    view |> form("#studio-plan", text: "Ask before you push.") |> render_change()
    assert has_element?(view, "#studio-changes", "Ask before you push.")

    assert {:error, {:live_redirect, %{to: to}}} = view |> form("#studio-plan") |> render_submit()
    {:ok, view, _html} = live(conn, to)
    assert has_element?(view, "#studio-takes", "up to 80 runs")
    assert has_element?(view, "#studio-start-go", "Start up to 120 runs")

    view |> element("#studio-start-go") |> render_click()
    refute has_element?(view, "#studio-start")
  end
end
