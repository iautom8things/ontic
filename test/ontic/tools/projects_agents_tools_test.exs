defmodule Ontic.Tools.ProjectsAgentsToolsTest do
  # projects.* and agents.* over /mcp under the owner's friction ruling of
  # 2026-12-04: a move from personal to work waits as a field_change hold;
  # every other change applies at once as an agent_changed item with
  # Restore; an agent's new project starts personal.
  use OnticWeb.ConnCase, async: true

  @moduletag :tools

  import Ecto.Query
  import Ontic.ToolsHelpers

  alias Ontic.{Agents, Projects, Repo}
  alias Ontic.Holds.Hold
  alias Ontic.Pending.Item

  setup :clean_secrets

  setup do
    seeded = seed!()
    u = System.unique_integer([:positive])

    {:ok, proj} =
      Projects.create(:owner, %{name: "Tools work #{u}", slug: "tw-#{u}", domain: :work})

    pm_v = Agents.current_version(seeded.pm)

    {:ok, %{agent: target_pm}} =
      Agents.create(:owner, %{
        slug: "tw-pm-#{u}",
        name: "Tools PM #{u}",
        kind: :chat,
        project_id: proj.id,
        harness: pm_v.harness,
        model: pm_v.model,
        profile: pm_v.profile,
        permission: pm_v.permission,
        tools: pm_v.tools
      })

    Map.merge(seeded, %{
      chief_b: seeded.chief |> session!(turn: 2) |> bearer!(),
      target_pm: target_pm
    })
  end

  defp changed_items(refs_key, id) do
    Repo.all(
      from i in Item,
        where: i.kind == :agent_changed and fragment("?->>? = ?", i.refs, ^refs_key, ^id)
    )
  end

  @tag spec: "ontic.tools.agent_definition_read"
  test "agents.get reads the whole definition for the agents that may change one, and no other",
       ctx do
    pm = ctx.target_pm

    {:ok, _} =
      Agents.update(:owner, pm, %{instructions: "Plan the work.", tools: ["status.*"]}, 1)

    assert {:ok, %{"agent" => %{"version" => 2}, "definition" => definition} = answer} =
             call_tool(ctx.chief_b, "agents.get", %{"agent" => pm.slug})

    assert %{"instructions" => "Plan the work.", "tools" => ["status.*"]} = definition
    assert "workers.start" in answer["switched_off"]
    assert %{"host" => nil} = definition

    {:ok, _} = Agents.update(:owner, pm, %{default_instance: "attic"}, 2)

    assert {:ok, %{"definition" => %{"host" => "attic"}}} =
             call_tool(ctx.chief_b, "agents.get", %{"agent" => pm.slug})

    assert {:tool_error, _} = call_tool(ctx.chief_b, "agents.get", %{"agent" => "nobody"})

    holders =
      for definition <- Agents.Seeds.definitions(ctx.target_pm.project_id, :home),
          held = Ontic.Tools.held(definition, definition.kind),
          Ontic.Tools.grants?(held, "agents.get"),
          do: definition.slug

    assert holders == ["chief-of-staff", "operator"]
  end

  @tag spec: "ontic.tools.owner_fields_held"
  @tag spec: "ontic.look.req.tool_grant"
  @tag spec: "ontic.agents.runs_on_domain_rule"
  test "agents.update names the local reads it left out", ctx do
    assert {:ok, %{"message" => message, "definition" => %{"tools" => ["recall"]}}} =
             call_tool(ctx.chief_b, "agents.update", %{
               "agent" => ctx.target_pm.slug,
               "tools" => ["recall", "local.driver_list"]
             })

    assert message =~ "does not have them: local.driver_list."
  end

  @tag spec: "ontic.domains.req.other_fields_act"
  test "agents.update applies tools and permission changes immediately with an agent_changed item",
       ctx do
    pm = ctx.target_pm
    tools = Agents.current_version(pm).tools ++ ["look.set_tokens"]

    assert {:ok, %{"version" => 2, "item" => item_id}} =
             call_tool(ctx.chief_b, "agents.update", %{
               "agent" => pm.slug,
               "tools" => tools,
               "permission" => "ask"
             })

    pm = Agents.get(pm.slug)
    assert pm.version == 2
    assert "look.set_tokens" in Agents.current_version(pm).tools
    assert Agents.current_version(pm).permission == :ask
    assert %Item{kind: :agent_changed, offers: ["restore"]} = Repo.get!(Item, item_id)
    assert length(changed_items("agent_id", pm.id)) == 1
    assert Repo.aggregate(from(h in Hold, where: h.kind == :field_change), :count) == 0
    assert "look.set_tokens" in (pm |> session!() |> bearer!() |> tool_names())
  end

  @tag spec: "ontic.tools.owner_fields_held"
  @tag spec: "ontic.domains.req.owner_only_fields"
  @tag spec: "ontic.domains.req.agent_projects_personal"
  test "agent-created projects honor explicit domain and updating domain applies without a field_change hold",
       ctx do
    assert {:ok, %{"project" => %{"domain" => "personal"}}} =
             call_tool(ctx.chief_b, "projects.create", %{
               "name" => "Garage remodel"
             })

    env = Projects.get_by_slug("garage-remodel", as: :owner)
    assert env.domain == :personal
    pm = Repo.get!(Ontic.Agents.Agent, env.lead_agent_id)
    assert {pm.project_id, pm.name} == {env.id, "Garage remodel PM"}

    assert {:ok, %{"project" => %{"domain" => "work"}}} =
             call_tool(ctx.chief_b, "projects.update", %{
               "project" => "garage-remodel",
               "domain" => "work"
             })

    assert Repo.get!(Projects.Project, env.id).domain == :work
    assert Repo.aggregate(from(h in Hold, where: h.kind == :field_change), :count) == 0
  end

  @tag spec: "ontic.tools.owner_fields_held"
  test "the PM of an agent's new project may do no more than that agent" do
    chief = Ontic.Agents.get("chief-of-staff")

    for {permission, slug} <- [ask: "asks", run_free: "runs"] do
      bearer = chief |> session!(%{mode: permission}) |> bearer!()
      assert {:ok, _} = call_tool(bearer, "projects.create", %{"name" => slug, "slug" => slug})
      project = Projects.get_by_slug(slug, as: :owner)
      pm = Repo.get!(Ontic.Agents.Agent, project.lead_agent_id)
      assert Agents.current_version(pm).permission == permission
    end
  end

  describe "projects.list and repo projects" do
    setup ctx do
      on_exit(&Ontic.Repos.Catalog.reset!/0)
      Ontic.Repos.Catalog.reset!()

      for {key, path, domain} <- [
            {"northwind/cedar-tools", "/Users/example/dev/work/cedar-tools", :work},
            {"northwind/birch-tools", "/Users/example/dev/work/birch-tools", :work},
            {"specleddev/specled_tools", "/Users/example/dev/home/specled_tools", :personal}
          ] do
        :ok =
          Ontic.Repos.Catalog.put_for_test(%{
            repo_key: key,
            basename: Path.basename(path),
            display_name: Path.basename(path),
            path: path,
            domain: domain
          })
      end

      {:ok, _} = Projects.create(:owner, %{name: "Garage list tools", domain: :personal})
      {:ok, cedar} = Ontic.Repos.ensure_project(:owner, "northwind/cedar-tools")
      Map.merge(ctx, %{cedar: cedar, pm_b: ctx.pm |> session!() |> bearer!()})
    end

    @tag spec: "ontic.tools.projects_list"
    test "a work session lists only work projects and work repos; a personal one sees all", ctx do
      assert {:ok, %{"projects" => rows, "more" => 0}} =
               call_tool(ctx.pm_b, "projects.list", %{"include_unopened_repos" => true})

      assert [
               %{"slug" => "triage", "lead_agent_slug" => "triage-pm", "materialized" => true},
               %{"slug" => "tw-" <> _, "materialized" => true},
               %{
                 "slug" => "cedar-tools",
                 "repo_key" => "northwind/cedar-tools",
                 "workdir" => "/Users/example/dev/work/cedar-tools",
                 "rail_pinned" => false,
                 "materialized" => true
               },
               %{
                 "name" => "birch-tools",
                 "repo_key" => "northwind/birch-tools",
                 "materialized" => false
               }
             ] = rows

      assert Enum.all?(rows, &(&1["domain"] == "work"))

      assert {:ok, %{"projects" => all}} =
               call_tool(ctx.chief_b, "projects.list", %{"include_unopened_repos" => true})

      assert length(all) == 6

      assert {:ok, %{"projects" => [%{"repo_key" => "northwind/birch-tools"}]}} =
               call_tool(ctx.chief_b, "projects.list", %{
                 "query" => "BIRCH-TOOLS",
                 "include_unopened_repos" => true
               })

      assert {:ok, %{"projects" => [_one], "more" => 5}} =
               call_tool(ctx.chief_b, "projects.list", %{
                 "limit" => 1,
                 "include_unopened_repos" => true
               })
    end

    @tag spec: "ontic.tools.mcp_on_agent_endpoint"
    @tag spec: "ontic.domains.req.other_fields_act"
    test "projects.update treats null/blank as absent, clears non-repo workdir, and refuses moving a repo checkout",
         ctx do
      assert {:ok, %{"project" => _}} =
               call_tool(ctx.chief_b, "projects.create", %{
                 "name" => "Workshop",
                 "kind" => nil,
                 "slug" => " ",
                 "workdir" => "/Users/example/dev/workshop"
               })

      assert {:ok, %{"item" => _}} =
               call_tool(ctx.chief_b, "projects.update", %{
                 "project" => "workshop",
                 "name" => nil,
                 "kind" => "",
                 "workdir" => nil
               })

      assert %{name: "Workshop", kind: :unit, workdir: nil} =
               Repo.get_by!(Projects.Project, slug: "workshop")

      assert {:tool_error, message} =
               call_tool(ctx.chief_b, "projects.update", %{
                 "project" => "cedar-tools",
                 "workdir" => "/Users/example/dev/home/specled_tools"
               })

      assert message ==
               "Nothing was saved: workdir is the repo's checkout. Only Owner can change it."

      assert Repo.get!(Projects.Project, ctx.cedar.id).workdir ==
               "/Users/example/dev/work/cedar-tools"

      assert {:ok, %{"project" => %{"name" => "Cedar Tools"}}} =
               call_tool(ctx.chief_b, "projects.update", %{
                 "project" => "cedar-tools",
                 "name" => "Cedar Tools"
               })
    end
  end
end
