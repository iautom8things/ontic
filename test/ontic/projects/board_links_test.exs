defmodule Ontic.Projects.BoardLinksTest do
  use Ontic.DataCase, async: true

  @moduletag :projects

  alias Ontic.{Domains, Projects, Repo}
  alias Ontic.Bw.Store
  alias Ontic.Projects.{BoardLink, BoardLinks}

  setup do
    u = System.unique_integer([:positive])
    root = "/bwui-links/#{u}"

    personal = board!(root <> "/notes", :personal)
    work = board!(root <> "/api", :work)
    own = board!(root <> "/core", :work)

    {:ok, project} =
      Projects.create(:owner, %{
        name: "Core #{u}",
        slug: "core-#{u}",
        domain: :work,
        workdir: own.path
      })

    %{project: project, personal: personal, work: work, own: own, root: root, u: u}
  end

  @tag spec: "ontic.web.project.req.board_links"
  test "a project shows its explicit links first, then its folder's board, once each", t do
    assert [%{path: path, explicit?: false}] = BoardLinks.for_project(t.project)
    assert path == t.own.path

    assert {:ok, %BoardLink{}} = BoardLinks.link(t.project, t.work.path, by: :owner)

    assert [%{path: first, explicit?: true}, %{path: second, explicit?: false}] =
             BoardLinks.for_project(t.project)

    assert {first, second} == {t.work.path, t.own.path}

    # Linking the folder's own board tags it explicit and lists it once.
    assert {:ok, _} = BoardLinks.link(t.project, t.own.path, by: :owner)
    assert [_, _] = boards = BoardLinks.for_project(t.project)
    assert Enum.all?(boards, & &1.explicit?)
  end

  @tag spec: "ontic.workers.project_boards_display"
  test "the workers' project boards are the project's board links", t do
    {:ok, _} = BoardLinks.link(t.project, t.work.path, by: :owner)

    assert Ontic.Workers.Tickets.project_boards(t.project) == BoardLinks.for_project(t.project)

    assert Enum.map(Ontic.Workers.Tickets.project_boards(t.project), & &1.path) == [
             t.work.path,
             t.own.path
           ]
  end

  @tag spec: "ontic.web.project.req.board_links"
  test "a work project cannot link a personal board, and a personal project can link a work one",
       t do
    rule = "A work project cannot link a personal board."

    assert {:error, {:refused, ^rule}} =
             BoardLinks.link(t.project, t.personal.path, by: :owner)

    refute Repo.get_by(BoardLink, project_id: t.project.id)

    refused =
      Enum.find(BoardLinks.available_to_link(t.project), &(&1.board.path == t.personal.path))

    assert %{allowed?: false, reason: ^rule} = refused

    assert %{allowed?: true} =
             Enum.find(BoardLinks.available_to_link(t.project), &(&1.board.path == t.work.path))

    {:ok, personal_project} =
      Projects.create(:owner, %{name: "Home #{t.u}", slug: "home-#{t.u}", domain: :personal})

    assert {:ok, _} = BoardLinks.link(personal_project, t.work.path, by: :owner)
    assert [%{path: path}] = BoardLinks.for_project(personal_project)
    assert path == t.work.path
  end

  @tag spec: "ontic.web.project.req.board_links"
  @tag :tmp_dir
  test "a folder listed by two paths is offered once, by its real path", %{tmp_dir: dir} = t do
    {:ok, dir} = Ontic.Ops.Disk.realpath(dir)
    real = Path.join(dir, "ledger")
    File.mkdir_p!(real)
    [first, second] = for name <- ~w(short other), do: Path.join(dir, name)
    for link <- [first, second], do: File.ln_s!(real, link)

    offered = fn ->
      for %{board: board} <- BoardLinks.available_to_link(t.project),
          String.starts_with?(board.path, dir),
          do: board.path
    end

    board!(first, :work)
    board!(second, :work)
    assert [_one] = offered.()
    board!(real, :work)
    assert offered.() == [real]

    {:ok, _} = BoardLinks.link(t.project, first, by: :owner)
    assert offered.() == []
  end

  @tag spec: "ontic.web.project.req.board_links"
  test "Unlink stamps the row and Link clears the stamp, with one row throughout", t do
    assert {:error, :unlisted_board} =
             BoardLinks.link(t.project, t.root <> "/nowhere", by: :owner)

    {:ok, _} = BoardLinks.link(t.project, t.work.path, by: :owner)
    assert {:ok, %BoardLink{unlinked_at: %DateTime{}}} = BoardLinks.unlink(t.project, t.work.path)
    refute Enum.any?(BoardLinks.for_project(t.project), &(&1.path == t.work.path))

    assert {:error, :not_linked} = BoardLinks.unlink(t.project, t.work.path)
    assert {:error, :not_linked} = BoardLinks.unlink(t.project, t.own.path)

    {:ok, %BoardLink{unlinked_at: nil}} = BoardLinks.link(t.project, t.work.path, by: :owner)

    changeset = BoardLink.changeset(%BoardLink{}, %{board_path: "/a/b/../c"})
    assert Ecto.Changeset.get_change(changeset, :board_path) == "/a/c"

    assert Repo.aggregate(from(l in BoardLink, where: l.project_id == ^t.project.id), :count) == 1
  end

  defp board!(path, domain) do
    :ok = Store.put_for_test(%{path: path, domain: domain}, [])
    %{path: path, domain: domain}
  end
end
