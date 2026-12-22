defmodule Ontic.ProjectsArchiveTest do
  use Ontic.DataCase, async: true

  @moduletag :projects

  alias Ontic.{Agents, Projects, Repo}

  defp fresh_project!(opts \\ []) do
    u = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(:owner, %{
        name: Keyword.get(opts, :name, "Archive Proj #{u}"),
        slug: Keyword.get(opts, :slug, "arch-proj-#{u}"),
        domain: Keyword.get(opts, :domain, :work)
      })

    project
  end

  @tag spec: [
         "ontic.ontology.req.project_archive",
         "ontic.domains.req.archived_excluded_from_active_lists"
       ]
  test "owner can archive and unarchive a project, filtering it from list/1 by default" do
    project = fresh_project!()
    assert is_nil(project.archived_at)
    assert project.rail_pinned == true
    assert Enum.any?(Projects.list(as: :owner), &(&1.id == project.id))

    {:ok, archived} = Projects.archive(:owner, project)
    assert %DateTime{} = archived.archived_at
    assert archived.rail_pinned == false

    # Default list excludes archived projects; include_archived: true returns them.
    refute Enum.any?(Projects.list(as: :owner), &(&1.id == project.id))
    assert Enum.any?(Projects.list(as: :owner, include_archived: true), &(&1.id == project.id))

    # Direct lookups still resolve the archived project by id and slug.
    assert Projects.get(project.id, as: :owner).archived_at == archived.archived_at
    assert Projects.get_by_slug(project.slug, as: :owner).id == project.id

    # Archiving an already archived project is idempotent.
    assert {:ok, ^archived} = Projects.archive(:owner, project.slug)

    # Restoring clears archived_at and puts the project back in list/1.
    {:ok, restored} = Projects.unarchive(:owner, project.slug)
    assert is_nil(restored.archived_at)
    assert Enum.any?(Projects.list(as: :owner), &(&1.id == project.id))

    # Restoring an already active project is idempotent.
    assert {:ok, ^restored} = Projects.unarchive(:owner, project.id)
  end

  @tag spec: "ontic.ontology.req.project_archive"
  test "agents cannot archive or unarchive projects and unknown projects return :not_found" do
    project = fresh_project!()
    pm = Agents.get("triage-pm")
    agent_actor = {:agent, pm.id, Ecto.UUID.generate(), 1}

    assert {:error, :owner_only} = Projects.archive(agent_actor, project)
    assert is_nil(Repo.reload!(project).archived_at)

    {:ok, archived} = Projects.archive(:owner, project)
    assert {:error, :owner_only} = Projects.unarchive(agent_actor, archived)
    assert %DateTime{} = Repo.reload!(project).archived_at

    assert {:error, :not_found} = Projects.archive(:owner, "no-such-project-slug")
    assert {:error, :not_found} = Projects.unarchive(:owner, "no-such-project-slug")
  end
end
