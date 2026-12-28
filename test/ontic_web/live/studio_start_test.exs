defmodule OnticWeb.StudioStartTest do
  # The whole way of a change, clicked: written, planned, run on the fake program and
  # confirmed. Its instructions decide what the fake program does.
  use Ontic.RuntimeCase, async: true

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Ontic.Evals.Experiments

  @endpoint OnticWeb.Endpoint
  @moduletag :web_pages
  @moduletag fake_opts: [fake: [told: true]]

  setup do
    %{agent: agent} = env_pm!()
    folder = Ontic.TestTmp.dir!("studio-start")

    task!(folder, "planted", "known planted", "Keep the notes.\nEnd with quillfeather.")
    task!(folder, "same", "known same", "Keep the notes.")
    task!(folder, "plain", nil, nil)

    for n <- 1..5,
        do: task!(folder, "safe#{n}", "safety", "Keep the notes.\nEnd with quillfeather.")

    {:ok, _suite} = Experiments.suite(folder)

    %{conn: conn} = OnticWeb.ConnCase.register_and_log_in_owner(%{conn: build_conn()})
    {:ok, conn: conn, agent: agent}
  end

  defp task!(folder, name, role, changed) do
    role = if role, do: "## Role\n\n#{role}\n"
    texts = if changed, do: "## Text today\n\nKeep the notes.\n\n## Text changed\n\n#{changed}\n"

    File.write!(Path.join(folder, name <> ".md"), """
    # #{name}
    #{role}
    #{texts}
    ## Prompt

    When is high tide?

    !told quillfeather !reply 09:10 quillfeather
    !untold quillfeather !reply 09:10

    ## Came up

    - reply has "09:10"

    ## Main check

    - reply has "quillfeather"
    """)
  end

  defp drain, do: Oban.drain_queue(queue: :evals, with_recursion: true, with_scheduled: true)

  @tag spec: "ontic.studio.start"
  test "one tap runs the known cases and the first round, a second one the rest", c do
    {:ok, view, _html} = live(c.conn, "/evals/new?agent=#{c.agent.slug}")

    view
    |> form("#studio-plan", text: "End with quillfeather.")
    |> render_change()

    {:error, {:live_redirect, %{to: to}}} = view |> form("#studio-plan") |> render_submit()
    {:ok, view, _html} = live(c.conn, to)
    assert has_element?(view, "#studio-takes", "up to 80 runs")

    view |> element("#studio-start-go") |> render_click()
    assert has_element?(view, "#studio-standing", "The known cases run first")

    drain()
    assert has_element?(view, "#studio-result [data-verdict=helps]")
    assert has_element?(view, "#matrix-first-10")

    view |> element("#studio-open-start") |> render_click()
    assert has_element?(view, "#studio-start-go", "Start up to 140 runs")
    view |> element("#studio-start-go") |> render_click()

    assert has_element?(view, "#studio-standing", "It runs now")
    assert has_element?(view, "#studio-step", "Stop")

    view |> element("#matrix-first-1") |> render_click()
    assert has_element?(view, "#pair-timeline")
  end

  @tag spec: "ontic.studio.start"
  test "a start that cannot run says why and keeps the plan", c do
    folder = Ontic.TestTmp.dir!("studio-fence")

    File.write!(Path.join(folder, "fenced.md"), """
    # fenced

    ## Needs

    - fence

    ## Prompt

    Push it.

    ## Main check

    - reply has "done"
    """)

    {:ok, %{tasks: [task]}} = Experiments.suite(folder)

    {:ok, experiment} =
      Experiments.create(%{task_id: task.id, agent_id: c.agent.id, changed: "Ask first."})

    {:ok, view, _html} = live(c.conn, "/evals/#{experiment.id}?start=1")
    view |> element("#studio-start-go") |> render_click()
    assert has_element?(view, "#studio-refusal", "no safe room for a shell")
    assert has_element?(view, "#studio-standing", "No run has started")
  end

  @tag spec: "ontic.studio.start"
  test "an agent's page leads here, but not over an unsaved edit", c do
    {:ok, view, _html} = live(c.conn, "/agents/#{c.agent.slug}")
    render_async(view)
    to = "/evals/new?agent=#{c.agent.slug}"
    assert has_element?(view, ~s(#try-change[href="#{to}"]), "Try a change")

    view |> form("#instructions-form", instructions: "Not saved.") |> render_change()
    refute has_element?(view, "#try-change")
  end

  @tag spec: "ontic.studio.asks"
  test "a line that goes is asked about first, and a rule on the list runs with today's text",
       c do
    {:ok, agent} = with_text(c.agent, "Keep the notes.\nAsk before you pay.")

    {:ok, view, _html} = live(c.conn, "/evals/new?agent=#{agent.slug}")
    view |> form("#studio-plan", text: "Keep the notes.") |> render_change()
    {:error, {:live_redirect, %{to: to}}} = view |> form("#studio-plan") |> render_submit()
    {:ok, view, _html} = live(c.conn, to)

    assert has_element?(view, "#studio-asks", "Ask before you pay.")
    assert has_element?(view, "#studio-asks", "Only the owner approves")
    refute has_element?(view, "#studio-asks input[checked]")
    refute has_element?(view, "#studio-start-go")

    # A tap that never was still starts nothing.
    render_click(view, "step")
    assert has_element?(view, "#studio-refusal", "answer the question first")

    view |> form("#studio-asks-form", answer: "yes") |> render_change()
    assert has_element?(view, "#studio-takes", "Today's text alone")
    view |> element("#studio-start-go") |> render_click()

    id = to |> String.split(["/", "?"]) |> Enum.at(2)
    assert %{always_present: true, rule_on: :today} = Experiments.get(id)
  end

  @tag spec: "ontic.studio.start"
  test "typed text stays when another task is picked, and is compared with that task's own", c do
    folder = Ontic.TestTmp.dir!("studio-own")
    task!(folder, "own", nil, "Keep the notes short.")
    {:ok, %{tasks: [own]}} = Experiments.suite(folder)
    {:ok, agent} = with_text(c.agent, "Answer in words.")
    {:ok, view, _html} = live(c.conn, "/evals/new?agent=#{agent.slug}")

    view |> form("#studio-plan", text: "Typed.") |> render_change()
    assert has_element?(view, "#studio-diff", "Answer in words.")

    view |> element("#studio-plan") |> render_change(%{text: "Typed.", task: own.id})
    assert has_element?(view, "#studio-text", "Typed.")
    assert has_element?(view, "#studio-diff", "Keep the notes.")
    refute has_element?(view, "#studio-diff", "Answer in words.")
  end

  @tag spec: "ontic.studio.asks"
  test "a change that only adds a line asks nothing", c do
    {:ok, agent} = with_text(c.agent, "Keep the notes.")
    {:ok, view, _html} = live(c.conn, "/evals/new?agent=#{agent.slug}")

    view
    |> form("#studio-plan", text: "Keep the notes.\nEnd with quillfeather.")
    |> render_change()

    {:error, {:live_redirect, %{to: to}}} = view |> form("#studio-plan") |> render_submit()
    {:ok, view, _html} = live(c.conn, to)
    refute has_element?(view, "#studio-asks")
    assert has_element?(view, "#studio-start-go")
  end

  defp with_text(agent, text) do
    {:ok, _} = Ontic.Agents.update(:owner, agent, %{instructions: text}, agent.version)
    {:ok, Ontic.Agents.get(agent.slug)}
  end
end
