defmodule Ontic.SpacesTest do
  # Spaces inside Work and Personal (ontic.domains.req.spaces): ledgered
  # writes, a cache per test owner, the composite key that keeps a project
  # and its space on one side of the wall, and a space focus that narrows
  # inside its domain.
  use Ontic.DataCase, async: true

  @moduletag :domains

  import Ontic.Repo.Dialect, only: [query_error: 0, stored_id: 1]

  alias Ontic.{Projects, Repo, Spaces}
  alias OnticWeb.DomainFocus

  setup do
    on_exit(fn -> Spaces.forget_for_test() end)
    :ok
  end

  defp project!(name, domain) do
    {:ok, project} = Projects.create(:owner, %{name: name, domain: domain})
    project
  end

  @tag spec: "ontic.domains.req.spaces"
  test "a space is made, renamed and deleted through the ledger and shows in the cache at once" do
    assert Spaces.list() == []

    assert Spaces.Space.tints() == ~w(space-1 space-2 space-3 space-4)
    assert {:ok, homelab} = Spaces.create(:personal, "Home lab")
    assert %{slug: "home-lab", mark: "HL", tint: "space-1", domain: :personal} = homelab
    assert [%{id: id}] = Spaces.list()
    assert id == homelab.id

    assert Repo.query!("SELECT count(*) FROM change_rows WHERE table_name = 'spaces'").rows == [
             [1]
           ]

    # Another process outside this test sees none of it.
    parent = self()
    spawn(fn -> send(parent, {:outsider, Spaces.list()}) end)
    assert_receive {:outsider, []}

    assert {:ok, %{label: "Garage", mark: "GA", slug: "home-lab"}} =
             Spaces.rename(homelab.id, "Garage", "GA")

    assert Spaces.monogram("Northwind") == "N"
    assert {:ok, client} = Spaces.create(:work, "Client A", tint: "space-3", mark: "C")
    assert Enum.map(Spaces.list(), & &1.slug) == ["client-a", "home-lab"]
    assert Spaces.next_tint() == "space-2"
    assert {:error, %Ecto.Changeset{}} = Spaces.create(:work, "All")

    assert {:ok, %{moved: []}} = Spaces.delete(client.id)
    assert Enum.map(Spaces.list(), & &1.slug) == ["home-lab"]
  end

  @tag spec: "ontic.domains.req.spaces"
  test "a fifth space shares a tint, and a deleted one comes back under a free slug" do
    spaces =
      for name <- ~w(One Two Three Four Five) do
        {:ok, space} = Spaces.create(:work, name)
        space
      end

    assert Enum.map(spaces, & &1.tint) == ~w(space-1 space-2 space-3 space-4 space-1)
    assert length(DomainFocus.tiles()) == 8

    one = hd(spaces)
    assert {:ok, _} = Spaces.delete(one.id)
    assert {:ok, %{slug: "one"}} = Spaces.create(:work, "One")
    assert {:ok, %{slug: "one-2", label: "One"}} = Spaces.restore(one.id, [])
    assert length(Spaces.list()) == 6
  end

  @tag spec: "ontic.domains.req.spaces"
  test "a project and its space share a wall, by the code and by the database" do
    {:ok, space} = Spaces.create(:personal, "Homelab")
    cedar = project!("Cedar #{System.unique_integer([:positive])}", :work)

    assert {:error, {:wrong_wall, :personal}} = Spaces.move_project(cedar.id, space.id)

    garden = project!("Garden #{System.unique_integer([:positive])}", :personal)
    {:ok, _} = Spaces.move_project(garden.id, space.id)

    # Moving the project to Work while it sits in a personal space fails in the
    # database. SQLite does not name the key.
    assert_raise query_error(), ~r/projects_space_wall|FOREIGN KEY constraint failed/, fn ->
      Ontic.Ledger.transact(:owner, "Moved a project to work", fn _change ->
        Repo.query!("UPDATE projects SET domain = 'work' WHERE id = $1", [
          stored_id(garden.id)
        ])

        {:ok, nil}
      end)
    end
  end

  @tag spec: "ontic.web.shell.req.domain_switch"
  test "a space focus parses only a live slug and hides projects outside it in its domain" do
    {:ok, space} = Spaces.create(:personal, "Homelab")
    inside = project!("Garden #{System.unique_integer([:positive])}", :personal)
    outside = project!("Kitchen #{System.unique_integer([:positive])}", :personal)
    work = project!("Cedar #{System.unique_integer([:positive])}", :work)
    {:ok, _} = Spaces.move_project(inside.id, space.id)

    focus = {:space, "homelab"}
    assert DomainFocus.parse("space:homelab") == {:ok, focus}
    assert DomainFocus.parse("space:nowhere") == :error
    assert DomainFocus.wall(focus) == :personal
    assert DomainFocus.label(focus) == "Homelab"
    assert DomainFocus.order() == [:all, :work, :personal, focus]
    assert DomainFocus.step(:personal, :next) == focus
    assert DomainFocus.step(focus, :next) == :all
    assert DomainFocus.step(:all, :prev) == focus
    assert DomainFocus.step(:all, 4) == focus

    lookup = DomainFocus.lookup(focus: focus)
    assert DomainFocus.matches?(DomainFocus.domain_of(inside, lookup), focus)
    assert DomainFocus.matches?(lookup.projects[inside.id], focus)
    refute DomainFocus.matches?(lookup.projects[outside.id], focus)
    refute DomainFocus.matches?(lookup.projects[work.id], focus)
    assert DomainFocus.matches?(lookup.projects[outside.id], :personal)
    assert DomainFocus.matches?(nil, focus)

    # A project, and a thread, worker or session of one, hides under a
    # space it is not in.
    refute DomainFocus.matches?(DomainFocus.domain_of(outside, lookup), focus)
    refute DomainFocus.matches?(DomainFocus.domain_of({%{}, outside}, lookup), focus)
    chief = Ontic.Agents.get("chief-of-staff")
    in_session = Ontic.ToolsHelpers.session!(chief, %{project_id: inside.id, domain: :personal})
    out_session = Ontic.ToolsHelpers.session!(chief, %{project_id: outside.id, domain: :personal})
    lookup = DomainFocus.lookup(focus: focus, sessions: [in_session.id, out_session.id])

    for {session, shows?} <- [{in_session, true}, {out_session, false}] do
      rows = [
        %{kind: :worker, session: session},
        %{session: session, agent: chief, worker: nil},
        %Ontic.Attention.Row{
          id: "quota",
          group: :waiting,
          kind: :quota,
          source: :sessions,
          title: "Quota",
          data: %{session: session, agent: %{id: Ecto.UUID.generate()}}
        },
        %{slug: "bw-#{System.unique_integer([:positive])}", session_id: session.id}
      ]

      for row <- rows do
        assert DomainFocus.matches?(DomainFocus.domain_of(row, lookup), focus) == shows?,
               inspect(row, limit: 2)
      end
    end

    DomainFocus.set(focus)
    assert DomainFocus.get() == focus
    {:ok, _} = Spaces.delete(space.id, move: true)
    assert DomainFocus.get() == :all
  end
end
