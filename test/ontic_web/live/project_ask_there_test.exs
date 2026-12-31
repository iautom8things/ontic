defmodule OnticWeb.ProjectAskThereTest do
  # What Handover and Backfill ask of a PM that runs on another machine, cedar.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.project.req.ask_pm_there"

  import Phoenix.LiveViewTest

  alias Ontic.Evals.Question
  alias Ontic.{FleetStub, Projects, Repo, ToolsHelpers}

  setup :register_and_log_in_owner

  # cedar runs the PM of the project and answers a message with `answer`.
  setup do
    ToolsHelpers.seed!()
    FleetStub.use_stub!()
    FleetStub.write_key!("cedar", "a-key-for-tests")
    n = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(:owner, %{name: "Orchard", domain: :work, repo_key: "owner/orchard-#{n}"})

    {:ok, _pm} = Projects.Lead.ensure(:owner, project)
    project = Projects.get(project.id, as: :owner)
    pin = %{"number" => 1, "machine" => "cedar", "at" => "2026-12-03T08:00:00Z"}

    entry = %{
      "slug" => "trees",
      "name" => "Orchard",
      "domain" => "work",
      "repo" => project.repo_key,
      "no_repo" => false,
      "lead_pin" => pin,
      "lead" => %{"slug" => "tree-pm", "name" => "Tree PM"}
    }

    answer = start_supervised!({Agent, fn -> {200, %{"state" => "queued"}} end})
    test = self()

    FleetStub.online!("cedar", Map.put(FleetStub.snapshot(), "leads", [entry]), fn conn ->
      case {conn.method, conn.request_path} do
        {"POST", "/peer/v1/operator/threads/tree-pm/send"} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test, {:sent, Jason.decode!(body)})
          said = Agent.get(answer, & &1)
          {status, json} = if is_function(said), do: said.(), else: said
          conn |> Plug.Conn.put_status(status) |> Req.Test.json(json)

        _other ->
          conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"error" => "No."})
      end
    end)

    {:ok, project} = Projects.LeadPin.learn(project, pin, "cedar")
    %{project: project, answer: answer}
  end

  # A project with a handover has that tab in place of Backfill.
  defp open(conn, project, "handover" = tab) do
    {:ok, project} = Projects.update(:owner, project, %{handover_from: "gardener"})
    show(conn, project, tab)
  end

  defp open(conn, project, tab), do: show(conn, project, tab)

  defp show(conn, project, tab) do
    {:ok, view, _html} = live(conn, ~p"/projects/#{project.slug}?tab=#{tab}")
    render_async(view, 5_000)
    view
  end

  test "a missed question is saved here and reaches the PM there", c do
    view = open(c.conn, c.project, "handover")
    text = "Who grafted the old pear?"
    view |> form("#missed-form", missed: %{text: text}) |> render_submit()
    assert render_async(view, 5_000) =~ "Added. Tree PM on cedar is looking for the answer."

    assert [%Question{missed: true}] = Repo.all_by(Question, project_id: c.project.id)
    assert_received {:sent, %{"text" => sent, "message_id" => "" <> _}}
    assert sent =~ text
    assert sent =~ "saved on #{Ontic.Instances.name()}"
    refute_received {:sent, _twice}
  end

  test "a refusal says why, and the question stays saved", c do
    Agent.update(c.answer, fn _ok -> {403, %{"error" => "This thread is closed."}} end)
    view = open(c.conn, c.project, "handover")
    view |> form("#missed-form", missed: %{text: "Who prunes?"}) |> render_submit()
    html = render_async(view, 5_000)
    assert html =~ "Added, but Tree PM did not get it."
    assert html =~ "This thread is closed."
    assert has_element?(view, "#hs-missed-lamp", "1 added")
  end

  test "Ask PM for sources asks for an answer in its thread, since its list would stay there",
       c do
    view = open(c.conn, c.project, "backfill")
    assert has_element?(view, "#bf-list-there", "Tree PM proposes on cedar stays there")
    view |> element("#bf-ask-pm") |> render_click()
    assert render_async(view, 5_000) =~ "Asked Tree PM on cedar. It answers in its thread there."
    assert_received {:sent, %{"text" => sent}}
    assert sent =~ "propose no list"
  end

  test "a second click while the first is on its way sends nothing", c do
    test = self()

    slow = fn ->
      send(test, {:holding, self()})
      receive do: (:go -> {200, %{"state" => "queued"}})
    end

    Agent.update(c.answer, fn _ok -> slow end)
    view = open(c.conn, c.project, "backfill")
    ask = fn -> view |> element("#bf-ask-pm") |> render_click() end
    ask.()
    assert_receive {:holding, first}, 5_000
    ask.()
    send(first, :go)
    assert render_async(view, 5_000) =~ "Asked Tree PM on cedar."
    assert_received {:sent, _once}
    refute_received {:sent, _twice}

    # Once it arrived they can ask again.
    Agent.update(c.answer, fn _slow -> {200, %{"state" => "queued"}} end)
    ask.()
    render_async(view, 5_000)
    assert_received {:sent, _again}
  end

  test "a machine that went out of reach since says so", c do
    view = open(c.conn, c.project, "backfill")
    Ontic.Fleet.Store.update("cedar", &Map.put(&1, :status, :offline))
    send(view.pid, :fleet_refreshed)
    render_async(view, 5_000)
    refute has_element?(view, "#bf-ask-pm")
    # The click was on its way as the button went.
    render_click(view, "bf-ask-pm")
    assert has_element?(view, "#toasts", "Its PM runs on cedar, which is out of reach.")
    refute_received {:sent, _nothing}
  end

  test "out of reach nothing is offered, and a question that is saved says so", c do
    Ontic.Fleet.Store.update("cedar", &Map.put(&1, :status, :offline))
    refute has_element?(open(c.conn, c.project, "backfill"), "#bf-ask-pm")
    view = open(c.conn, c.project, "handover")
    view |> form("#missed-form", missed: %{text: "Who prunes?"}) |> render_submit()
    assert render(view) =~ "Added, but its PM runs on cedar, which is out of reach."
    refute_received {:sent, _nothing}
  end
end
