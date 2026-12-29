defmodule OnticWeb.StudioLiveTest do
  # async: false -- the example stands in for stored trials through the application environment
  use OnticWeb.ConnCase, async: false

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias OnticWeb.StudioExample

  setup :register_and_log_in_owner

  # The example with only the experiments the test names, kept where the page can read it.
  defmodule Some do
    def put(experiments), do: Ontic.TestEnv.put(:studio_some, experiments)
    def experiments, do: Application.get_env(:ontic, :studio_some, [])
    def experiment(id), do: Enum.find(experiments(), &(&1.id == id))
    def trends, do: []
  end

  # The example with an Auto whose answer the test sets.
  defmodule Asked do
    defdelegate experiment(id), to: StudioExample
    def place(_id, _name), do: :ok

    def auto(_id) do
      send(Application.get_env(:ontic, :studio_test), {:asked, self()})
      receive(do: ({:pick, answer} -> answer))
    end

    def step(id, step, _protected) do
      send(Application.get_env(:ontic, :studio_test), {:started, id, step})
      :ok
    end
  end

  setup do
    Ontic.TestEnv.put(:studio_source, StudioExample)
    :ok
  end

  @tag spec: "ontic.studio.results"
  test "with no experiment it says where one starts", %{conn: conn} do
    Ontic.TestEnv.put(:studio_source, OnticWeb.Studio.Source)
    {:ok, view, _html} = live(conn, ~p"/evals")
    assert has_element?(view, "#studio-empty", "Choose an agent to try a change")
    assert has_element?(view, "#studio-empty-agents[href='/agents']")
    refute has_element?(view, "#studio-experiments")
    refute has_element?(view, "#studio-question")
  end

  @tag spec: "ontic.studio.results"
  test "a question with nothing to show has no tab, and the list keeps the one they read",
       %{conn: conn} do
    {setup, clean} = Enum.split_with(StudioExample.experiments(), &(&1.question == "setup"))
    Ontic.TestEnv.put(:studio_source, Some)
    Some.put(clean)

    {:ok, view, _html} = live(conn, ~p"/evals")
    assert has_element?(view, "#experiment-repo-tasks")
    refute has_element?(view, "#studio-question")
    refute has_element?(view, "#studio-empty")

    Some.put(setup ++ clean)
    send(view.pid, :list)
    assert has_element?(view, "#studio-question-setup")
    assert has_element?(view, "#experiment-repo-tasks")
    refute has_element?(view, "#experiment-asks-first")
  end

  @tag spec: "ontic.studio.results"
  test "a row that waits says so and shows no count", %{conn: conn} do
    planned = StudioExample.experiment("planned")
    waiting = Map.put(StudioExample.experiment("takes-away"), :status, :waiting)
    Ontic.TestEnv.put(:studio_source, Some)
    Some.put([planned, waiting, StudioExample.experiment("greeting")])

    {:ok, view, _html} = live(conn, ~p"/evals")
    assert has_element?(view, "#experiment-planned [data-stage=planned]", "Planned")
    assert has_element?(view, "#experiment-takes-away [data-stage=waiting]", "Known cases")
    refute has_element?(view, "#experiment-planned [data-counts]")
    refute has_element?(view, "#experiment-takes-away [data-counts]")
    assert has_element?(view, "#experiment-greeting [data-counts]", "19 of 20")
    assert has_element?(view, "#experiment-greeting [data-verdict]", "No difference seen")
  end

  @tag spec: "ontic.studio.trends"
  test "Over time draws a card for each task, and says why one has no line", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/evals?of=time")
    assert has_element?(view, "#trend-release polyline")
    assert has_element?(view, "#trend-release a[href='/evals/c'][aria-label*='18 of 20 passed']")
    assert has_element?(view, "#trend-triage [data-hollow]")
    assert has_element?(view, "#trend-triage-few", "No line yet")
    refute has_element?(view, "#studio-experiments")
  end

  @tag spec: "ontic.studio.results"
  test "the two questions never share a list", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/evals")
    assert has_element?(view, "#experiment-asks-first")
    refute has_element?(view, "#experiment-repo-tasks")
    assert has_element?(view, "#studio-asks", "Does a text change what your agent does here?")

    view |> element("#studio-question-clean") |> render_click()

    assert has_element?(
             view,
             "#studio-asks",
             "Which program is best at a task? Each run gets an empty room and never sees the answer."
           )

    assert has_element?(view, "#experiment-repo-tasks")
    refute has_element?(view, "#experiment-asks-first")
  end

  @tag spec: "ontic.studio.results"
  test "a row says that a round runs, whatever verdict it has", %{conn: conn} do
    first = StudioExample.experiment("short-answers")
    second = Map.put(StudioExample.experiment("asks-first"), :status, :running)
    Ontic.TestEnv.put(:studio_source, Some)
    Some.put([first, second, StudioExample.experiment("greeting")])

    {:ok, view, _html} = live(conn, ~p"/evals")
    assert has_element?(view, "#experiment-short-answers [data-stage=running]", "Running")
    refute has_element?(view, "#experiment-short-answers [data-verdict]")

    # The first round's verdict stands while the second round runs.
    assert has_element?(view, "#experiment-asks-first [data-stage=running]", "Running")
    assert has_element?(view, "#experiment-asks-first [data-verdict=helps]", "Helps")

    refute has_element?(view, "#experiment-greeting [data-stage]")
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

  @tag spec: "ontic.studio.machine"
  test "a start says where it runs, and why a machine cannot take it", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/evals/planned?start=1")
    refute has_element?(view, "#studio-machines")

    {:ok, view, _html} = live(conn, ~p"/evals/elsewhere?start=1")
    assert has_element?(view, "#studio-machine-laptop", "This machine")
    assert has_element?(view, "#studio-machine-buildbox input[checked]")
    refute has_element?(view, "#studio-machine-cedar")
    assert has_element?(view, "#studio-machines-off", "cedar is offline.")
    assert has_element?(view, "#studio-takes", "once for the program on buildbox")

    view |> form("#studio-machines", machine: "laptop") |> render_change()
    assert has_element?(view, "#studio-refusal", "This is an example.")

    {:ok, view, _html} = live(conn, ~p"/evals/away")
    assert has_element?(view, "#studio-standing", "It waits for buildbox.")
    assert has_element?(view, "#studio-reason", "could not reach buildbox")

    # A reason that names no machine holds for all of them, and stands there once.
    room = "A clean room runs on this machine only."
    here = %{name: "laptop", here: true, picked: true, why: nil}
    others = for name <- ~w(buildbox cedar), do: %{here | name: name, picked: false, why: room}
    walled = Map.put(StudioExample.experiment("elsewhere"), :machines, [here | others])
    Ontic.TestEnv.put(:studio_source, Some)
    Some.put([walled])
    {:ok, view, _html} = live(conn, ~p"/evals/elsewhere?start=1")

    assert view |> element("#studio-machines-off") |> render() |> String.split(room) |> length() ==
             2

    Ontic.TestEnv.put(:studio_source, StudioExample)
    {:ok, view, _html} = live(conn, ~p"/evals/asks-first/first/2?view=files")
    assert has_element?(view, "#files-new-left-out", "Stayed on buildbox")
    refute has_element?(view, "#files-today-left-out")
  end

  defp says(view, answer) do
    assert_receive {:asked, asking}
    send(asking, {:pick, answer})
    render_async(view)
  end

  @tag spec: "ontic.studio.auto"
  test "Auto names the machine and why, and only that one starts", %{conn: conn} do
    Ontic.TestEnv.put(:studio_source, Asked)
    Ontic.TestEnv.put(:studio_test, self())
    why = "buildbox has the most free capacity now."
    pick = %{machine: "buildbox", why: why, room?: true, refused: ["annex did not answer."]}

    {:ok, view, _html} = live(conn, ~p"/evals/elsewhere?start=1")
    refute has_element?(view, "#studio-auto")
    view |> form("#studio-machines", machine: "Auto") |> render_change()
    assert has_element?(view, "#studio-start-go[disabled]")
    says(view, {:ok, pick})
    assert has_element?(view, "#studio-machine-auto input[checked]")
    refute has_element?(view, "#studio-machine-buildbox input[checked]")
    assert has_element?(view, "#studio-auto", "Auto picked buildbox")
    assert has_element?(view, "#studio-auto", why)
    assert has_element?(view, "#studio-auto", "annex did not answer.")

    # It filled up before the tap, so the page says so and waits for another one.
    wait = "The runs wait on laptop until a place is free."
    full = {:ok, %{machine: "laptop", why: wait, room?: false, refused: []}}
    view |> element("#studio-start-go") |> render_click()
    says(view, full)
    refute_received {:started, _, _}
    assert has_element?(view, "#studio-refusal", "Nothing started")
    assert has_element?(view, "#studio-auto", "No machine has room now")
    assert has_element?(view, "#studio-auto", wait)

    view |> element("#studio-start-go") |> render_click()
    says(view, full)
    assert_received {:started, "elsewhere", :start}
  end

  @tag spec: "ontic.studio.auto"
  test "a machine picked by its name ends Auto, and no answer says so", %{conn: conn} do
    Ontic.TestEnv.put(:studio_source, Asked)
    Ontic.TestEnv.put(:studio_test, self())
    {:ok, view, _html} = live(conn, ~p"/evals/elsewhere?start=1")
    view |> form("#studio-machines", machine: "Auto") |> render_change()
    says(view, {:error, "It is running already."})
    assert has_element?(view, "#studio-refusal", "It is running already.")
    refute has_element?(view, "#studio-auto")

    view |> form("#studio-machines", machine: "Auto") |> render_change()
    view |> form("#studio-machines", machine: "laptop") |> render_change()
    says(view, {:error, "Too late."})
    refute has_element?(view, "#studio-auto")
    refute has_element?(view, "#studio-refusal")
  end

  @tag spec: "ontic.studio.judges"
  test "each judge stands apart, and one without a passed test is not asked", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/evals/asks-first/first/2?view=judges")
    assert has_element?(view, "#pair-judges", "The judges do not agree")
    assert has_element?(view, "#pair-judges-a", "Prefers New text")
    assert has_element?(view, "#pair-judges-ask", "4 short runs")

    {:ok, view, _html} = live(conn, ~p"/evals/shorter/first/1?view=judges")
    refute has_element?(view, "#pair-judges-ask")
    assert has_element?(view, "#pair-judges-codex", "Did not pass its test")

    view |> element("#pair-judges-claude-test", "40 short runs") |> render_click()
    render_async(view)
    assert has_element?(view, "#pair-judges-refusal", "This is an example.")
  end
end
