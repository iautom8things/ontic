defmodule OnticWeb.AgentPickersTest do
  # The agent pages against this machine's catalog (Ontic.HostCatalog): the
  # skills and mcpd mounts pickers with their notes, and the Runs on grid's
  # absent profiles, on a multi-profile and a profileless machine.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.{Agents, HostCatalog, Projects}
  alias OnticWeb.AgentComponents
  alias OnticWeb.AgentLive.Grid

  setup :register_and_log_in_owner

  @profiles %{
    claude: ["k3", "personal", "work"],
    codex: ["personal", "work", "team"],
    antigravity: ["personal"],
    grok: ["personal"]
  }

  @skills [
    %{name: "implement", description: "Build one ticket.", link: nil},
    %{name: "ship-it", description: "Ship finished work.", link: :worktree},
    %{name: "gone", description: nil, link: :broken}
  ]

  @mounts [
    %{name: "jira", profiles: ["claude-work", "codex-work", "ontic-work"]},
    %{name: "slack", profiles: nil}
  ]

  defp catalog!(fields \\ %{}) do
    HostCatalog.put_for_test(
      Map.merge(%{profiles: @profiles, skills: @skills, mounts: @mounts}, fields)
    )
  end

  defp create!(attrs) do
    u = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(:owner, %{name: "Pick #{u}", slug: "pick-#{u}", domain: :personal})

    defaults = %{
      slug: "picker-#{u}",
      name: "Picker #{u}",
      kind: :chat,
      project_id: project.id,
      harness: :claude,
      model: "opus",
      profile: "personal",
      permission: :run_free
    }

    {:ok, %{agent: agent}} = Agents.create(:owner, Map.merge(defaults, attrs))
    agent
  end

  defp list_options(view, field) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("##{field}-picker-pop")
    |> LazyHTML.attribute("data-options")
    |> case do
      [json] -> Jason.decode!(json)
      [] -> nil
    end
  end

  defp notes(view, field) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#notes-#{field} li")
    |> Enum.map(&LazyHTML.text/1)
    |> Enum.map(&String.trim/1)
  end

  @tag spec: "ontic.agents.skill_mount_pickers"
  test "/agents/new offers this machine's skills and mounts, and a pick or a typed name adds a chip",
       %{conn: conn} do
    catalog!()
    {:ok, view, _html} = live(conn, ~p"/agents/new")

    assert has_element?(view, "#skills-picker[data-kind=combobox]")
    assert has_element?(view, "#show-skills[aria-controls=skills-picker-list]")
    # The list's trigger lights ink once .Combobox sets aria-expanded to true.
    assert has_element?(view, "#show-skills[aria-expanded=false]")
    assert has_element?(view, "#show-mcpd_mounts[aria-expanded=false]")

    assert [
             %{"value" => "implement", "description" => "Build one ticket."},
             %{"value" => "ship-it", "tag" => "Worktree"},
             %{"value" => "gone", "tag" => "Missing"}
           ] = list_options(view, "skills")

    assert [
             %{
               "value" => "jira",
               "description" => "Only for Claude work, Codex work or Ontic work."
             },
             %{"value" => "slack"}
           ] =
             list_options(view, "mcpd_mounts")

    # A pick submits the add form with the picked name, as the .ChipInput hook does.
    view |> form("#add-skills", item: "implement") |> render_submit()
    assert_push_event(view, "chip-added", %{field: "skills"})
    assert has_element?(view, "#" <> AgentComponents.chip_id("skills", "implement"), "implement")

    # A name the list lacks still adds, and the notes say so.
    view |> form("#add-skills", item: "my own/skill") |> render_submit()
    assert has_element?(view, "#" <> AgentComponents.chip_id("skills", "my own/skill"))

    assert [pins, missing] = notes(view, "skills")
    assert pins =~ "Pinned skills come first in this agent's slash menu."
    assert missing == "This machine has no shared skill named my own/skill."
  end

  @tag spec: "ontic.agents.skill_mount_pickers"
  test "an agent page notes a mount fenced from its profile, a missing mount and mcpd switched off",
       %{conn: conn} do
    catalog!(%{mcpd_off?: true})
    agent = create!(%{mcpd_mounts: ["jira", "slack", "ghost"], skills: ["gone"]})
    {:ok, view, _html} = live(conn, ~p"/agents/#{agent.slug}")
    render_async(view)

    assert has_element?(view, "#chip-mcpd_mounts-jira")

    # The view's DOM drops the spaces between a harness and its profile tag;
    # the next test reads the fence note as the browser gets it.
    assert [
             "mcpd is switched off on this machine, so no mount reaches an agent until it is back on.",
             "mcpd on this machine has no mount named ghost.",
             "mcpd serves jira only to " <> _fence
           ] = notes(view, "mcpd_mounts")

    # Harnesses and profiles in the fence note carry their marks.
    assert has_element?(view, "#notes-mcpd_mounts [data-harness=codex]")
    assert has_element?(view, "#notes-mcpd_mounts [data-profile=personal][data-domain=personal]")
    assert has_element?(view, "#notes-mcpd_mounts [data-profile=work][data-domain=work]")

    assert "The folder for gone is gone from this machine." in notes(view, "skills")

    host = %{
      HostCatalog.snapshot()
      | checked_at: DateTime.utc_now(),
        mounts: @mounts,
        mcpd_off?: false
    }

    rows = Grid.rows(nil, [], %{host | profiles: @profiles})
    [fence] = AgentComponents.mount_notes(["jira"], host, :claude, "personal")
    html = render_component(&AgentComponents.picker_note/1, note: fence, rows: rows)
    doc = LazyHTML.from_fragment(html)

    assert doc |> LazyHTML.text() |> String.replace(~r/\s+/, " ") ==
             "mcpd serves jira only to Claude work, Codex work or Ontic work, so this agent on Claude personal will not get it."
  end

  @tag spec: "ontic.domains.req.runs_on_grid"
  test "the grid handles async catalog updates and profileless machines with absent profiles disabled",
       %{conn: conn} do
    {:ok, waiting, _html} = live(conn, ~p"/agents/new")
    assert list_options(waiting, "skills") == nil
    refute render(waiting) =~ "Not installed on this machine"

    catalog!(%{profiles: Map.put(@profiles, :claude, ["personal"])})
    assert_push_event(waiting, "catalog:skills", %{options: [%{value: "implement"} | _], hash: _})
    assert_push_event(waiting, "catalog:mcpd_mounts", %{options: [%{value: "jira"} | _]})
    assert has_element?(waiting, "#profile-claude-work", "Not installed on this machine")

    catalog!(%{
      profileless?: true,
      profiles: %{claude: ["default"], codex: ["default"], antigravity: ["personal"], grok: []}
    })

    {:ok, view, _html} = live(conn, ~p"/agents/new")
    assert has_element?(view, "#pick-claude-default")
    assert has_element?(view, "#pick-claude-work[disabled]")
    assert has_element?(view, "#profile-claude-work", "Not installed on this machine")
    refute has_element?(view, "#reason-claude-work")
    assert has_element?(view, "#harness-grok[disabled]", "Not installed on this machine")
    refute has_element?(view, "#harness-antigravity[disabled]")
  end

  @tag spec: "ontic.domains.req.runs_on_grid"
  @tag spec: "ontic.platform.profile_accounts"
  test "the grid and a thread's menu name each account, and a profile with no login cannot be picked",
       %{conn: conn} do
    at = DateTime.utc_now()

    once = %{
      profileless?: true,
      profiles: %{
        claude: ["default"],
        codex: ["default"],
        antigravity: ["default"],
        grok: ["solo"]
      },
      accounts: %{
        {:claude, "default"} => %{signed_in?: true, name: "sam@example.test, Acme", at: at},
        {:codex, "default"} => %{signed_in?: true, name: "sam@example.test", at: at},
        {:grok, "solo"} => %{signed_in?: false, name: nil, at: at}
      }
    }

    catalog!(once)

    {:ok, view, _html} = live(conn, ~p"/agents/new")
    assert has_element?(view, "#pick-claude-default", "sam@example.test, Acme")
    view |> element("#harness-codex") |> render_click()
    assert has_element?(view, "#pick-codex-default", "sam@example.test")

    [grok] = for row <- Grid.rows(nil, []), row.key == :grok, do: row
    solo = Enum.find(grok.profiles, &(&1.name == "solo"))
    assert %{allowed?: false, reason: "Not signed in. " <> _} = solo

    # Two profiles signed in to one account are one login.
    twice = fn name -> %{signed_in?: true, name: name, key: name, since: nil, at: at} end

    catalog!(%{
      profiles: %{claude: ["one", "two", "three"]},
      accounts: %{
        {:claude, "one"} => twice.("sam@example.test"),
        {:claude, "two"} => twice.("sam@example.test"),
        {:claude, "three"} => twice.("sam@example.test, Acme")
      }
    })

    version = %Ontic.Agents.Version{harness: :claude, profile: "two"}
    thread = %OnticWeb.ThreadLive.Thread{kind: :chat, version: version}
    {pairs, _, _} = OnticWeb.ThreadLive.Thread.choices(thread)
    assert for(%{harness: :claude} = p <- pairs, do: p.profile) |> Enum.sort() == ["three", "two"]
    catalog!(once)

    # A personal project lists the logins of this machine although none has a domain yet.
    project = %Projects.Project{domain: :personal}
    thread = %OnticWeb.ThreadLive.Thread{kind: :chat, project: project}
    {pairs, refused, _domains} = OnticWeb.ThreadLive.Thread.choices(thread)

    assert for(p <- pairs, do: {p.harness, p.profile, p.account}) == [
             {:claude, "default", "sam@example.test, Acme"},
             {:codex, "default", "sam@example.test"},
             {:antigravity, "default", nil}
           ]

    assert [{:grok, "solo", "Not signed in. Sign in to Grok on this machine first."}] = refused
  end

  @tag spec: "ontic.agents.runs_on_domain_rule"
  test "an open grid drops disabled profiles and restores enabled ones", %{conn: conn} do
    catalog!(%{profiles: Map.put(@profiles, :claude, ["personal", "trial"])})
    pair = {:claude, "trial"}
    {:ok, _} = Ontic.Domains.set_profile_domain(:owner, pair, :personal)
    {:ok, view, _} = live(conn, ~p"/agents/new")
    assert has_element?(view, "#pick-claude-trial")

    for disabled <- [true, false] do
      {:ok, _} = Ontic.Domains.set_profile_disabled(:owner, pair, disabled)
      send(view.pid, {:ledger_changed, %{tables: ["profile_domains"]}})
      assert has_element?(view, "#pick-claude-trial") == not disabled
    end
  end
end
