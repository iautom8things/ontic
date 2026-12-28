defmodule OnticWeb.SweepLiveTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.{Agents, Repo, Schedules}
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
