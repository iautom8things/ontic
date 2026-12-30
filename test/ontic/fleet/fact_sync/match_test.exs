defmodule Ontic.Fleet.FactSync.MatchTest do
  # Which project of a linked machine is the same as one here.
  use Ontic.DataCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.platform.fact_sync_match"

  alias Ontic.Fleet.FactSync.Match
  alias Ontic.Projects

  setup do
    {:ok, u: System.unique_integer([:positive])}
  end

  defp project!(attrs) do
    {:ok, project} = Projects.create(:owner, Map.merge(%{domain: :work}, attrs))
    project
  end

  defp find(domain \\ "work", repo, slug) do
    case Match.find(
           %{"domain" => domain, "repo" => repo, "slug" => slug},
           Match.here([:work, :personal])
         ) do
      {:ok, %{project: project}} -> project.id
      {:error, why} -> why
    end
  end

  test "a repository matches in any case and under another slug, in its own domain", %{u: u} do
    birch = project!(%{name: "Birch #{u}", slug: "birch-#{u}", repo_key: "Northwind/Birch-#{u}"})

    assert find("northwind/birch-#{u}", "elsewhere") == birch.id
    assert find("NORTHWIND/BIRCH-#{u}", "birch-#{u}") == birch.id
    assert find("personal", "northwind/birch-#{u}", "birch-#{u}") == :none
    # Another repository under the same slug is another project.
    assert find("northwind/other-#{u}", "birch-#{u}") == :none
  end

  test "a slug matches when neither side has a repository, and one side alone says why", %{u: u} do
    fern = project!(%{name: "Fern #{u}", slug: "fern-#{u}"})
    project!(%{name: "Birch #{u}", slug: "birch-#{u}", repo_key: "northwind/birch-#{u}"})

    assert find(nil, "fern-#{u}") == fern.id
    assert find("northwind/fern-#{u}", "fern-#{u}") == :repository_there
    assert find(nil, "birch-#{u}") == :repository_here
    assert find(nil, "nothing-#{u}") == :none

    # The machine that asked reads the reason from its own side.
    assert Match.heard("repository_there") == :repository_here
    assert Match.words(:repository_here, "annex") =~ "a repository here and none on annex"
  end

  test "two projects with one repository match nothing, here and from there", %{u: u} do
    one = project!(%{name: "One #{u}", slug: "one-#{u}", repo_key: "northwind/two-#{u}"})
    project!(%{name: "Two #{u}", slug: "two-#{u}", repo_key: "Northwind/Two-#{u}"})

    assert find("northwind/two-#{u}", "one-#{u}") == :two
    here = Match.here([:work])
    entry = Enum.find(here, &(&1.project.id == one.id))
    assert Match.own(entry, here) == {:error, :two}
  end

  test "an archived project is not here, and an identity Ontic cannot read finds nothing", %{u: u} do
    gone = project!(%{name: "Gone #{u}", slug: "gone-#{u}"})
    {:ok, _} = Projects.archive(:owner, gone)

    assert find(nil, "gone-#{u}") == :none
    assert Match.find(%{"slug" => "gone-#{u}"}, Match.here([:work])) == {:error, :none}
    assert Match.find("gone", []) == {:error, :none}
  end
end
