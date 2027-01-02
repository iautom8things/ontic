defmodule OnticWeb.HouseLiveTest do
  # Ontic's own model in the pages, against a test registry of Claude and
  # Codex profiles and a stub runner: the Profiles card in each state and
  # its Change sheet, Suggest a name with its Undo, and the descriptions in
  # Session info, the Rename sheet, the project head, /projects and the
  # project form. Every thread and project is new to this test.
  use OnticWeb.ConnCase, async: true, group: :logins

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

  defp profiles(conn) do
    {:ok, view, _html} = live(conn, ~p"/instances?tab=profiles")
    render_async(view)
    view
  end

  defp press(view, id), do: view |> element(id) |> render_click()

  @tag spec: "ontic.house.req.settings_card"
  test "each domain says what Automatic is, and takes a pick of its own or one for both", %{
    conn: conn
  } do
    view = profiles(conn)
    assert has_element?(view, "#profiles-tab > #job-models:first-of-type")
    assert has_element?(view, "#job-small-work", "Haiku on work")
    assert has_element?(view, "#job-small-personal", "Haiku on personal")
    assert has_element?(view, "#job-small-caption", "No runs yet.")

    Repo.insert!(%Run{task: "name_thread", harness: :claude, model: "haiku", profile: "personal"})
    send(view.pid, {:house_ran, nil})
    assert has_element?(view, "#job-small-caption", "1 today, last at")

    press(view, "#job-small-work-change")
    assert has_element?(view, "#house-automatic[data-state=checked]", "Haiku on work")
    assert has_element?(view, "#house-runs-on-claude-work")
    refute has_element?(view, "#house-runs-on-claude-personal")
    refute has_element?(view, "#house-model")

    press(view, "#house-runs-on-claude-work-input")
    assert has_element?(view, "#house-model-haiku[data-state=checked]")
    press(view, "#house-model-sonnet-input")
    assert has_element?(view, "#house-twin", "For both, Personal runs it on personal.")
    press(view, "#house-save")
    refute has_element?(view, "#house-sheet")
    assert has_element?(view, "#job-small-work [data-profile='work']")
    assert has_element?(view, "#job-small-personal", "Automatic")
    assert %{profile: "work", model: "sonnet", saved?: true} = House.pick(:work)
    assert %{saved?: false} = House.pick(:personal)

    press(view, "#job-small-work-change")
    press(view, "#house-save-both")
    assert %{profile: "personal", model: "sonnet", saved?: true} = House.pick(:personal)

    # Codex has no work login here, so there is no such pick for both.
    press(view, "#job-small-personal-change")
    press(view, "#house-runs-on-codex-personal-input")
    refute has_element?(view, "#house-save-both")
    press(view, "#house-automatic-input")
    press(view, "#house-save-both")
    assert [%{saved: nil}, %{saved: nil}] = House.settings()
  end

  @tag spec: ["ontic.house.req.settings_card", "ontic.house.req.starter_defaults"]
  test "a starter's small jobs say what Automatic is, and can be off", %{conn: conn} do
    Ontic.TestEnv.put(Ontic.Instances.Config,
      domains: [:personal],
      seed_set: :starter,
      enabled_harnesses: [:claude, :codex]
    )

    view = profiles(conn)
    assert has_element?(view, "#job-small-personal", "Automatic")
    assert has_element?(view, "#job-small-personal", "Haiku on")

    press(view, "#job-small-personal-change")
    press(view, "#house-off-input")
    press(view, "#house-save")
    assert has_element?(view, "#job-small-personal", "No model names or describes anything")

    view = profiles(conn)
    assert has_element?(view, "#job-small-personal", "Off")
    assert House.pick(:personal) == nil

    press(view, "#job-small-personal-change")
    press(view, "#house-automatic-input")
    press(view, "#house-save")
    assert has_element?(view, "#job-small-personal", "Haiku on")
  end

  @tag spec: "ontic.attention.card_ask_model"
  test "questions on a card take a model of their own", %{conn: conn} do
    view = profiles(conn)
    assert has_element?(view, "#job-ask-work", "The model of the card's agent")
    press(view, "#job-ask-work-change")
    press(view, "#house-runs-on-claude-work-input")
    press(view, "#house-model-sonnet-input")
    refute has_element?(view, "#house-effort")
    press(view, "#house-save-both")
    assert has_element?(view, "#job-ask-work", "Sonnet")
    assert has_element?(view, "#job-ask-personal", "Sonnet")
    assert has_element?(view, "#job-small-work", "Automatic")
    assert %{profile: "work", model: "sonnet"} = Ontic.Cards.Model.setting(:work).now
  end

  @tag spec: "ontic.tools.image_gen_setting"
  test "pictures take a login of each domain, or are off", %{conn: conn} do
    view = profiles(conn)
    assert has_element?(view, "#job-pictures-personal", "Automatic")
    press(view, "#job-pictures-personal-change")
    press(view, "#house-runs-on-codex-personal-input")
    refute has_element?(view, "#house-model")
    press(view, "#house-save")
    assert has_element?(view, "#job-pictures-personal [data-profile=personal]")

    press(view, "#job-pictures-personal-change")
    press(view, "#house-off-input")
    assert has_element?(view, "#house-off[data-state=checked]")
    press(view, "#house-save-both")
    assert has_element?(view, "#job-pictures-personal", "Off")
    assert has_element?(view, "#job-pictures-work", "Off")
    assert Enum.all?(Ontic.ImageGen.settings(), & &1.turned_off?)

    press(view, "#job-pictures-work-change")
    press(view, "#house-automatic-input")
    press(view, "#house-save")
    assert has_element?(view, "#job-pictures-work", "Automatic")
  end

  @tag spec: "ontic.agents.follows_pick"
  test "new threads and workers take a model and an effort, and the row says who follows", %{
    conn: conn
  } do
    {:ok, project} = Projects.create(:owner, %{name: "Harbor", domain: :personal})
    {:ok, thread} = Threads.create(project, %{}, by: :owner)
    agent = Ontic.Agents.get(thread.agent_id)
    assert agent.follows_pick

    view = profiles(conn)
    assert has_element?(view, "#job-start-personal", "Each agent's own model")
    assert has_element?(view, "#job-start-personal-agents", "would follow a pick")

    press(view, "#job-start-personal-change")
    refute has_element?(view, "#house-effort")
    press(view, "#house-runs-on-claude-personal-input")
    press(view, "#house-model-sonnet-input")
    press(view, "#house-effort-high-input")
    press(view, "#house-save")
    assert has_element?(view, "#job-start-personal", "Sonnet")
    assert has_element?(view, "#job-start-personal", "High")
    assert has_element?(view, "#job-start-work", "Automatic")
    assert has_element?(view, "#job-small-personal", "Automatic")

    assert %{profile: "personal", model: "sonnet", effort: :high} =
             Ontic.StartModels.setting(:personal).now

    # Its agent's page says so, and lets it go its own way and back.
    {:ok, page, _html} = live(conn, ~p"/agents/#{agent.slug}")
    render_async(page)
    assert has_element?(page, "#agent-follows", "Sonnet")
    press(page, "#agent-follow")
    assert has_element?(page, "#agent-follows", "does not follow New threads and workers.")
    refute Ontic.Agents.get(agent.id).follows_pick
    press(page, "#agent-follow")
    assert has_element?(page, "#agent-follows", "A change there gives it its own.")
    assert Ontic.Agents.get(agent.id).follows_pick
  end

  @tag spec: "ontic.house.req.settings_card"
  test "the card says why a pick waits, what became of an older one, and what failed", %{
    conn: conn
  } do
    {:ok, _} =
      Ontic.Ledger.transact(:owner, "A pick from before", fn _change ->
        pick = %{harness: :claude, model: "sonnet", profile: "work", from_before: true}

        {:ok,
         Repo.insert!(struct!(Ontic.JobModel, Map.merge(pick, %{job: :small, domain: :work})))}
      end)

    Repo.insert!(%Run{
      task: "describe_project",
      harness: :claude,
      model: "haiku",
      profile: "personal",
      error: "it gave no answer within 60 seconds"
    })

    view = profiles(conn)

    assert has_element?(
             view,
             "#job-small-from-before",
             "Your pick from before stays for Work. Personal is on Automatic now."
           )

    assert has_element?(
             view,
             "#house-failure-message",
             "Last run failed. It gave no answer within 60 seconds."
           )

    assert has_element?(view, "#house-failure-diagnose")

    signed_out = %{signed_in?: false, name: nil, at: DateTime.utc_now()}
    Ontic.HostCatalog.put_for_test(%{accounts: %{{:claude, "work"} => signed_out}})
    view = profiles(conn)
    assert has_element?(view, "#job-small-work", "Automatic")
    assert has_element?(view, "#job-small-work-why", "is signed out.")

    press(view, "#job-small-personal-change")
    press(view, "#house-save")
    refute has_element?(view, "#job-small-from-before")

    Ontic.TestEnv.put(Ontic.Instances.Config, domains: [:work])
    view = profiles(conn)
    refute has_element?(view, "#job-small-personal")
    press(view, "#job-small-work-change")
    assert has_element?(view, "#house-runs-on-claude-personal")
    refute has_element?(view, "#house-save-both")
  end

  @tag spec: "ontic.house.req.settings_card"
  test "without a login for personal text the card says which threads get a name", %{conn: conn} do
    registry = Ontic.Env.get(Ontic.Runtime.Profiles)[:root]
    config = Path.join(registry, "claude-profiles/config.json")
    File.write!(config, Jason.encode!(%{"profiles" => %{"work" => %{"config_dir" => registry}}}))
    Ontic.TestEnv.put(Ontic.Domains, defaults: %{personal: {:codex, "gpt-6-luna", "personal"}})

    view = profiles(conn)
    assert has_element?(view, "#job-small-personal", "No Claude login for personal")
    assert has_element?(view, "#job-small-personal-none", "that run on a work login")

    # Nor can new threads and workers take one there.
    for %{harness: harness, profile: profile} <- Ontic.StartModels.choices_for(:personal),
        do: {:ok, _} = Ontic.Domains.set_profile_disabled(:owner, {harness, profile}, true)

    view = profiles(conn)
    assert has_element?(view, "#job-start-personal", "Each agent's own model")
    assert has_element?(view, "#job-start-personal-no-login", "No login here is for Personal")
    refute has_element?(view, "#job-start-personal-agents")
    press(view, "#job-start-personal-change")
    assert has_element?(view, "#house-no-login", "none to pick")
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
