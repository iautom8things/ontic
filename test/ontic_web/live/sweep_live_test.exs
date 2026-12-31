defmodule OnticWeb.SweepLiveTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.{Agents, FleetStub, Repo, Schedules}
  alias Ontic.Evals.{FolderPath, Suite, Sweeps}
  alias Ontic.Evals.Sweeps.Sweep

  setup :register_and_log_in_owner

  setup do
    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "shop-#{System.unique_integer([:positive])}",
        name: "Shop",
        kind: :chat,
        harness: :claude,
        model: "a-model",
        profile: "personal",
        permission: :ask,
        instructions: "Look after the shop.\n\n- Mumble slowly.\n- Be kind.\n"
      })

    folder = Ontic.TestTmp.dir!("sweep-page")
    task!(folder, "greet", nil, nil)
    %{agent: agent, folder: folder}
  end

  defp task!(folder, name, role, changed) do
    role = role && "## Role\n\n#{role}\n\n"
    texts = changed && "## Text today\n\nKeep notes.\n\n## Text changed\n\n#{changed}\n\n"

    File.write!(
      Path.join(folder, name <> ".md"),
      "# #{name}\n\n#{role}#{texts}## Prompt\n\nHello?\n\n## Main check\n\n- reply has \"hello\"\n"
    )
  end

  defp whole!(folder) do
    task!(folder, "same", "known same", "Keep notes.")
    task!(folder, "planted", "known planted", "Keep notes.\nEnd with quill.")
    for n <- 1..5, do: task!(folder, "safe#{n}", "safety", nil)
  end

  @tag spec: "ontic.evals_sweeps.page"
  test "the owner marks a part, answers for it, sees what it takes and sets it up", c do
    whole!(c.folder)
    {:ok, view, _} = live(c.conn, ~p"/evals/sweeps/#{c.agent.slug}")
    assert has_element?(view, "#sweep-parts", "Mumble slowly.")
    assert has_element?(view, "#sweep-never", "Messages to people outside")
    assert has_element?(view, "#sweep-save[disabled]")

    view
    |> element("#sweep-form")
    |> render_change(%{"folder" => c.folder, "cron" => "0 3 * * *"})

    assert has_element?(view, "#sweep-takes", "Up to 260")
    assert has_element?(view, "#sweep-when", "80 of these runs are for two known cases")
    assert has_element?(view, "#sweep-takes", "Known after the first runs")

    view |> element("#sweep-part-1") |> render_click()
    assert has_element?(view, "#sweep-save[disabled]")
    view |> element("#sweep-sure") |> render_click()

    # Another part needs the answer again.
    view |> element("#sweep-part-2") |> render_click()
    assert has_element?(view, "#sweep-save[disabled]")
    view |> element("#sweep-part-2") |> render_click()
    view |> element("#sweep-sure") |> render_click()
    view |> element("#sweep-save") |> render_click()
    assert_redirect(view, "/schedules")

    assert [%Sweep{} = sweep] = Repo.all(Sweep)
    assert Sweeps.next(sweep).text =~ "Mumble"
    assert %{cron: "0 3 * * *", name: "Sweep of Shop"} = Schedules.get(sweep.schedule_id)

    {:ok, view, _} = live(c.conn, ~p"/evals/sweeps/#{c.agent.slug}")
    assert has_element?(view, "#sweep-part-1[aria-checked=true]")
    assert has_element?(view, "#sweep-now")
  end

  @tag spec: "ontic.evals_sweeps.page"
  test "a folder that can prove nothing is named, and nothing can be set up", c do
    {:ok, view, _} = live(c.conn, ~p"/evals/sweeps/#{c.agent.slug}")
    view |> element("#sweep-form") |> render_change(%{"folder" => c.folder})
    assert has_element?(view, "#sweep-problem", "the two known cases and 5 safety tasks")
    view |> element("#sweep-part-1") |> render_click()
    view |> element("#sweep-sure") |> render_click()
    assert has_element?(view, "#sweep-save[disabled]")
    render_click(view, "save", %{})
    assert Repo.all(Sweep) == []
  end

  # The linked machine is this Ontic, so what the page sets up there stands here.
  defp annex!(can \\ %{"eval_sweeps" => true}) do
    FleetStub.use_stub!()
    FleetStub.online!("annex", %{"capabilities" => can}, &there/1)
    FleetStub.link!("homebox")
    # The page asks with the key it has for annex, and annex knows it as homebox's.
    FleetStub.write_key!("homebox", "key-for-annex")
  end

  defp there(conn) do
    conn
    |> Plug.Conn.put_req_header("x-ontic-peer", "homebox")
    |> OnticWeb.AgentEndpoint.call(OnticWeb.AgentEndpoint.init([]))
  end

  defp open(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view, 5_000)
    view
  end

  defp mark!(view, c) do
    view
    |> element("#sweep-form")
    |> render_change(%{"folder" => c.folder, "cron" => "0 3 * * *"})

    render_async(view, 5_000)
    view |> element("#sweep-part-1") |> render_click()
    view |> element("#sweep-sure") |> render_click()
    view
  end

  @tag spec: "ontic.evals_sweeps.linked"
  test "a sweep is set up and marked again on a linked machine, once", c do
    annex!()
    whole!(c.folder)
    to = "/instances/annex/evals/sweeps/#{c.agent.slug}"
    page = open(c.conn, "/instances/annex/agents/#{c.agent.slug}")
    assert has_element?(page, "#linked-agent-sweep[href='#{to}']", "Sweep")

    view = open(c.conn, to)
    late = open(c.conn, to)
    for one <- [view, late], do: mark!(one, c)
    assert has_element?(view, "#sweep-takes", "Up to 260")
    assert has_element?(view, "#sweep-save", "Set up the sweep on annex with Claude personal")
    view |> element("#sweep-save") |> render_click()
    assert_redirect(view, "/schedules", 5_000)
    assert [%Sweep{} = sweep] = Repo.all(Sweep)
    assert Sweeps.next(sweep).text =~ "Mumble"
    assert %{cron: "0 3 * * *", name: "Sweep of Shop"} = Schedules.get(sweep.schedule_id)

    # The page that was open before sets up no second one, and keeps the marks.
    late |> element("#sweep-save") |> render_click()
    render_async(late, 5_000)
    assert has_element?(late, "#sweep-refusal", "changed since")
    assert has_element?(late, "#sweep-part-1[aria-checked=true]")
    assert [_one] = Repo.all(Sweep)

    view = open(c.conn, to)
    assert has_element?(view, "#sweep-part-1[aria-checked=true]")
    assert has_element?(view, "#sweep-now", Schedules.Cadence.phrase("0 3 * * *"))
    view |> element("#sweep-part-2") |> render_click()
    view |> element("#sweep-sure") |> render_click()
    assert has_element?(view, "#sweep-save", "Save the parts on annex")
    view |> element("#sweep-save") |> render_click()
    assert_redirect(view, "/schedules", 5_000)
    assert length(Repo.reload!(sweep).parts) == 2
  end

  @tag spec: "ontic.evals_sweeps.linked"
  test "the typed folder and time come back after a reconnect, also while that machine does not answer",
       c do
    annex!()
    whole!(c.folder)
    path = "/instances/annex/evals/sweeps/#{c.agent.slug}"
    no_snapshot = &Plug.Conn.send_resp(&1, 404, "")
    FleetStub.serve(no_snapshot)
    {:ok, view, html} = live(c.conn, path)
    assert html =~ ~s(id="sweep-form" phx-change="change")
    render_change(view, "change", %{"folder" => c.folder, "cron" => "0 3 * * *"})
    # The page asks for the last folder first, and for the typed one after it.
    for _ask <- 1..2, do: render_async(view, 5_000)
    assert has_element?(view, "#sweep-away")
    assert has_element?(view, "#sweep-form input[name=folder][value='#{c.folder}']")

    FleetStub.serve(no_snapshot, &there/1)

    view |> element("#sweep-retry") |> render_click()
    render_async(view, 5_000)
    assert has_element?(view, ~s(#sweep-folder[value="#{c.folder}"]))
    assert has_element?(view, "#sweep-form input[type=radio][value='0 3 * * *'][checked]")
    assert has_element?(view, "#sweep-takes", "Up to 260")
  end

  @tag spec: "ontic.evals_sweeps.linked"
  test "an older Ontic has no Sweep on the page of its agent", c do
    annex!(%{})
    page = open(c.conn, "/instances/annex/agents/#{c.agent.slug}")
    assert has_element?(page, "#linked-agent-instructions")
    refute has_element?(page, "#linked-agent-sweep")
  end

  @tag spec: "ontic.evals_sweeps.example_of_the_running_build"
  test "the example of a build that is gone is read from the build that runs", c do
    old = "/gone/ontic-0.0.1-linux/lib/ontic-0.0.1/priv/evals/example"
    Repo.insert!(%Suite{name: "example", folder: old, digest: "old"})

    {:ok, view, _} = live(c.conn, ~p"/evals/sweeps/#{c.agent.slug}")
    assert has_element?(view, ~s(#sweep-folder[value="#{FolderPath.example()}"]))
    assert has_element?(view, "#sweep-takes", "Up to 260")
    refute has_element?(view, "#sweep-problem")

    view |> element("#sweep-part-1") |> render_click()
    view |> element("#sweep-sure") |> render_click()
    view |> element("#sweep-save") |> render_click()

    # A saved sweep holds the path of the build it was set up on.
    Repo.update_all(Suite, set: [folder: old])
    assert Sweeps.of_agent(c.agent.id).suite.folder == FolderPath.example()

    Repo.update_all(Suite, set: [folder: "/mine/priv/evals/example"])
    assert Sweeps.of_agent(c.agent.id).suite.folder == "/mine/priv/evals/example"
  end

  @tag spec: "ontic.evals_sweeps.page"
  test "an agent's page leads here while its saved text has parts", c do
    {:ok, view, _} = live(c.conn, ~p"/agents/#{c.agent.slug}")
    render_async(view)
    assert has_element?(view, ~s(#sweep-link[href="/evals/sweeps/#{c.agent.slug}"]), "Sweep")

    view |> form("#instructions-form", instructions: "Not saved.") |> render_change()
    refute has_element?(view, "#sweep-link")

    {:ok, _} = Agents.update(:owner, c.agent, %{instructions: ""}, 1)
    {:ok, view, _} = live(c.conn, ~p"/agents/#{c.agent.slug}")
    render_async(view)
    assert has_element?(view, "#try-change")
    refute has_element?(view, "#sweep-link")
  end
end
