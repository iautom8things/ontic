defmodule OnticWeb.HouseLiveTest do
  # Ontic's own model in the pages, against a test registry of Claude and
  # Codex profiles and a stub runner: the Profiles card in each state and
  # its Change sheet, Suggest a name with its Undo, and the descriptions in
  # Session info, the Rename sheet, the project head, /projects and the
  # project form. Every thread and project is new to this test.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.{ClaudeTranscript, House, Projects, Repo, Threads}
  alias Ontic.House.Run

  setup :register_and_log_in_owner

  setup do
    root = Ontic.TestTmp.dir!("house-live-registry")

    for {harness, names} <- [claude: ~w(personal work), codex: ~w(personal)] do
      dir = Path.join(root, "#{harness}-profiles")
      File.mkdir_p!(dir)
      profiles = Map.new(names, &{&1, %{"config_dir" => Path.join(root, &1)}})
      File.write!(Path.join(dir, "config.json"), Jason.encode!(%{"profiles" => profiles}))
    end

    Ontic.TestEnv.put(Ontic.Runtime.Profiles, root: root, check_installed: false)

    Ontic.TestEnv.put(Ontic.House,
      enabled: false,
      runner: fn _pick, _system, _prompt ->
        {:ok,
         %{text: ~s({"title": "Lisbon in March", "description": "A family trip."}), usage: %{}}}
      end
    )

    :ok
  end

  @tag spec: "ontic.house.req.settings_card"
  test "the card reads Default, tracks runs and failures, saves a pick, and guards work-only hosts",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/instances?tab=profiles")
    render_async(view)

    assert has_element?(view, "#profiles-tab > #house-card:first-of-type")
    assert has_element?(view, "#house-pick [data-profile='personal']")
    assert has_element?(view, "#house-default", "Default")

    assert has_element?(
             view,
             "#house-caption",
             "Names new threads and describes projects. No runs yet."
           )

    refute has_element?(view, "#house-note")

    Repo.insert!(%Run{task: "name_thread", harness: :claude, model: "haiku", profile: "personal"})
    send(view.pid, {:house_ran, nil})
    assert has_element?(view, "#house-caption", "1 today, last at")

    view |> element("#house-change") |> render_click()
    assert has_element?(view, "#house-sheet")
    assert has_element?(view, "#house-runs-on-claude-work")
    assert has_element?(view, "#house-model-haiku")

    render_click(view, "house-profile", %{"harness" => "claude", "profile" => "work"})
    view |> element("#house-save") |> render_click()

    refute has_element?(view, "#house-sheet")
    refute has_element?(view, "#house-default")
    assert has_element?(view, "#house-pick [data-profile='work']")
    assert has_element?(view, "#house-note", "Personal ones keep their names")
    assert %{profile: "work", saved?: true} = House.pick()

    # A failed last run renders Diagnose, and a work-only host disables personal profiles.
    Repo.insert!(%Run{
      task: "describe_project",
      harness: :claude,
      model: "haiku",
      profile: "personal",
      error: "it gave no answer within 60 seconds"
    })

    Ontic.TestEnv.put(Ontic.Instances.Config, domains: [:work])
    {:ok, view, _html} = live(conn, ~p"/instances?tab=profiles")
    render_async(view)

    assert has_element?(
             view,
             "#house-failure-message",
             "Last run failed. It gave no answer within 60 seconds."
           )

    assert has_element?(view, "#house-failure-diagnose")

    view |> element("#house-change") |> render_click()
    assert has_element?(view, "#house-runs-on-claude-personal-input[disabled]")
    assert has_element?(view, "#house-runs-on-claude-personal", "serves work only")
    refute has_element?(view, "#house-runs-on-claude-work-input[disabled]")
  end

  @tag spec: "ontic.house.req.suggest_name"
  test "Suggest a name renames the thread with a toast whose Undo puts the title back", %{
    conn: conn
  } do
    {:ok, thread} =
      Threads.create_standalone(%{harness: :claude, profile: "personal"}, by: :owner)

    {:ok, thread} = Threads.update(thread, %{title: "Mine"}, by: :owner)
    session!(thread, "Plan the Lisbon trip in March with the kids")

    {:ok, view, _html} = live(conn, ~p"/chat/#{thread.id}")
    assert has_element?(view, "#thread-suggest-name")
    assert has_element?(view, "#thread-description-input")

    view |> element("#thread-suggest-name") |> render_click()
    assert eventually(fn -> has_element?(view, "#toast-info", "Named it “Lisbon in March”.") end)
    assert %{title: "Lisbon in March", title_source: :ontic} = Repo.reload!(thread)

    view |> element("#toast-info-undo") |> render_click()
    assert %{title: "Mine", title_source: :manual} = Repo.reload!(thread)
  end

  @tag skip: awaits(:search)
  @tag spec: "ontic.house.req.descriptions_shown"
  test "thread and project descriptions save as the owner's, render in UI, and match Cmd K search",
       %{conn: conn} do
    word = "zanzibar#{System.unique_integer([:positive])}"

    {:ok, thread} =
      Threads.create_standalone(%{harness: :claude, profile: "personal"}, by: :owner)

    {:ok, view, _html} = live(conn, ~p"/chat/#{thread.id}")

    view
    |> form("#thread-title-form", %{title: "Trip", description: "Planning #{word} in March."})
    |> render_submit()

    assert %{description: "Planning " <> _, description_source: :manual} = Repo.reload!(thread)
    render_click(view, "info")
    assert has_element?(view, "#session-info-description", "Planning #{word} in March.")

    name = "Desc #{System.unique_integer([:positive])}"
    {:ok, project} = Projects.create(:owner, %{name: name, domain: :personal})

    {:ok, view, _html} = live(conn, ~p"/projects/#{project.slug}/edit")

    view
    |> form("#project-form", %{project: %{description: "A #{word} planner."}})
    |> render_submit()

    assert %{description: "A " <> _, description_source: :manual} = Repo.reload!(project)

    {:ok, view, _html} = live(conn, ~p"/projects/#{project.slug}")
    assert has_element?(view, "#project-description", "A #{word} planner.")

    {:ok, view, _html} = live(conn, ~p"/projects")
    assert has_element?(view, "#project-row-description-#{project.slug}", "A #{word} planner.")

    found = Ontic.Search.search(word, only: [:threads, :projects])
    assert Enum.any?(found.threads, &match?(%{thread: %{id: id}} when id == thread.id, &1))
    assert Enum.any?(found.projects, &(&1.id == project.id))
  end

  defp session!(thread, prompt) do
    {id, pointer} =
      ClaudeTranscript.write!([ClaudeTranscript.prompt(prompt, "2026-12-11T10:00:00Z")], "house")

    version = Ontic.Agents.current_version(Ontic.Agents.get(thread.agent_id))

    Repo.insert!(%Ontic.Sessions.Session{
      agent_id: thread.agent_id,
      agent_version_id: version.id,
      thread_id: thread.id,
      kind: :chat,
      harness: :claude,
      model: "opus",
      profile: thread.profile,
      domain: :personal,
      status: :ended,
      end_reason: :idle,
      started_at: DateTime.utc_now(),
      ended_at: DateTime.utc_now(),
      harness_session_id: id,
      pointer: pointer
    })
  end

  defp eventually(fun, tries \\ 50) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> receive(after: (20 -> eventually(fun, tries - 1)))
    end
  end
end
