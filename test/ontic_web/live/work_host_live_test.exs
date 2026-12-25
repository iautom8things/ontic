defmodule OnticWeb.WorkHostLiveTest do
  # A work host's database: the work seed set on an empty database, then
  # every main page.
  # async: false -- truncates the baseline seeds inside the sandbox to seed a work host
  use OnticWeb.ConnCase, async: false

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.{Agents, Instances, Ontology, Projects}

  # Before the sign-in, since a SQLite build empties the whole database.
  setup do
    Ontic.DataCase.truncate_seeds!()

    Ontic.TestEnv.put(Instances.Config,
      id: Ecto.UUID.generate(),
      domains: [:work],
      seed_set: :work
    )

    :ok = Ontology.Seeds.run!()
    :ok = Ontology.Seeds.run!()
    :ok
  end

  setup :register_and_log_in_owner

  @tag spec: ["ontic.platform.seed_sets", "ontic.platform.instances_local"]
  test "the work seed set runs on the work profile without triage/chief, and local instance keeps its id across rename" do
    profile = if Ontic.Runtime.Profiles.profileless?(), do: "default", else: "work"

    assert Enum.sort(for a <- Agents.list(), do: a.slug) ==
             ~w(diagnose helper plain project-manager worker)

    assert Projects.list(as: :owner) == []
    assert Ontic.Repo.aggregate(Ontic.Pending.Item, :count) == 0

    for agent <- Agents.list() do
      assert agent.version == 1
      assert Agents.current_version(agent).profile == profile
    end

    changes = Ontic.Repo.aggregate(Ontic.Ledger.Change, :count)
    :ok = Ontology.Seeds.run!()
    assert Ontic.Repo.aggregate(Ontic.Ledger.Change, :count) == changes

    row = Instances.local!()
    assert row.id == Instances.Config.current().id
    assert {row.domains, row.self} == {[:work], true}

    Ontic.TestEnv.put(
      Instances.Config,
      Keyword.put(Ontic.Env.get(Instances.Config), :name, "annex")
    )

    assert %{id: id, name: "annex", host: "annex"} = Instances.reconcile!()
    assert id == row.id
    assert [_one] = Ontic.Repo.all(Ontic.Projects.Instance)
  end

  @tag spec: "ontic.web.shell.req.work_host_pages"
  test "every main page loads without chief of staff, Home and /threads read Home, and /agents/new defaults to work",
       %{conn: conn} do
    assert Agents.get("chief-of-staff") == nil
    {:ok, project} = Projects.create(:owner, %{name: "Birch", domain: :work})

    for path <- ~w(/workers /projects /agents /instances) do
      assert {:ok, _view, _html} = live(conn, path), "#{path} did not load"
    end

    {:ok, home, _html} = live(conn, ~p"/")
    assert page_title(home) =~ "Home"
    assert has_element?(home, "#nav-home", "Home")
    refute has_element?(home, "#nav-home", "Chief of staff")
    assert has_element?(home, "#instance-menu-local [data-domain=work]", "Work")
    refute has_element?(home, "#instance-menu-local [data-domain=personal]")
    refute has_element?(home, "#thread-state")
    refute has_element?(home, "#thread-info")

    {:ok, threads, _html} = live(conn, ~p"/threads")
    render_async(threads)
    assert has_element?(threads, "#threads-home", "Home")
    refute has_element?(threads, "#threads-home", "Chief of staff")

    {:ok, new_agent, _html} = live(conn, ~p"/agents/new")

    assert has_element?(
             new_agent,
             "#agent-project-menu [data-value='#{project.id}'][aria-checked=true]"
           )
  end

  @tag spec: "ontic.platform.enabled_harnesses"
  test "Instances shows a canary row only for an enabled harness", %{conn: conn} do
    Ontic.TestEnv.put(Instances.Config,
      id: Ecto.UUID.generate(),
      domains: [:work],
      seed_set: :work,
      enabled_harnesses: [:claude]
    )

    Ontic.TestEnv.put(Ontic.Usage, bin: "no-such-agent-usage")
    {:ok, view, _html} = live(conn, ~p"/instances?tab=mcp")
    render_async(view)
    assert has_element?(view, "#canary-claude")
    refute has_element?(view, "#canary-codex")
    refute has_element?(view, "#harness-codex")
  end

  @tag spec: "ontic.agents.seed_project_manager_template"
  test "editing and restoring /agents/project-manager affects PMs made afterwards and not before",
       %{conn: conn} do
    Ontic.TestEnv.put(Ontic.Identity, display_name: "Ada", board_labels: ["review-ada"])

    {:ok, before_project} = Projects.create(:owner, %{name: "Before Web", domain: :work})
    {:ok, before_pm} = Ontic.Projects.Lead.ensure(:owner, before_project)
    before_text = Agents.current_version(before_pm).instructions

    {:ok, index, _html} = live(conn, ~p"/agents")
    assert has_element?(index, "#agents-templates #agent-row-project-manager")

    {:ok, view, _html} = live(conn, ~p"/agents/project-manager")
    render_async(view)

    edited = "Web PM for {{project}}, owner {{owner}}, label {{review_label}}."
    view |> form("#instructions-form", instructions: edited) |> render_submit()
    assert has_element?(view, "#toast-info", "Saved as v2.")

    {:ok, after_project} = Projects.create(:owner, %{name: "After Web", domain: :work})
    {:ok, after_pm} = Ontic.Projects.Lead.ensure(:owner, after_project)

    assert Agents.current_version(after_pm).instructions ==
             "Web PM for After Web, owner Ada, label review-ada."

    assert Agents.current_version(Agents.get(before_pm.id)).instructions == before_text

    view |> element("#restore-1") |> render_click()
    assert has_element?(view, "#toast-info", "Restored v1 as v3.")

    {:ok, restored_project} = Projects.create(:owner, %{name: "Restored Web", domain: :work})
    {:ok, restored_pm} = Ontic.Projects.Lead.ensure(:owner, restored_project)

    assert Agents.current_version(restored_pm).instructions =~
             "You are the project manager for Restored Web."
  end
end
