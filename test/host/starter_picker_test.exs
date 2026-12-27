defmodule Ontic.Host.StarterPickerTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :host
  import Phoenix.LiveViewTest
  import Ontic.ToolsHelpers, only: [put_env: 2]
  alias Ontic.{Bw, Paths, Repo, Repos}
  alias Ontic.Ontology.Fact
  alias Ontic.Projects.Project

  setup :register_and_log_in_owner

  setup do
    root = Ontic.TestTmp.dir!("picker")
    repo = Path.join(File.cwd!(), "tmp/picker-#{Ecto.UUID.generate()}")
    File.mkdir_p!(repo)
    on_exit(fn -> File.rm_rf!(repo) end)
    env = for {"GIT_" <> _ = key, _} <- System.get_env(), do: {key, nil}

    git = fn args ->
      assert {_, 0} = System.cmd("git", args, cd: repo, env: env, stderr_to_stdout: true)
    end

    git.(~w(init -q -b main))
    git.(~w(config user.name Test))
    git.(~w(config user.email test@example.test))
    File.mkdir_p!(Path.join(repo, "decisions"))
    File.write!(Path.join(repo, "decisions/a.md"), "We use Elixir for workers.")
    File.write!(Path.join(repo, "decisions/b.md"), "We use PostgreSQL for events.")
    File.write!(Path.join(repo, "README.md"), "We use SQLite for testing.")
    git.(~w(add .))
    git.(~w(commit -qm first))
    put_env(Paths, Keyword.put(Ontic.Env.fetch!(Paths), :state, root))
    put_env(Ontic.Instances.Config, seed_set: :starter, domains: [:personal])
    put_env(Repos, roots: [])
    put_env(Bw, impl: Bw.CLI, boards: [])
    put_env(Bw.CLI, env: [{"HOME", root}, {"XDG_DATA_HOME", root}])
    put_env(Bw.Distribution, bundle_dir: root)

    File.ln_s!(
      System.find_executable("bw-stock") || System.find_executable("bw"),
      Path.join(root, "bw")
    )

    %{repo: repo, root: root}
  end

  defp choose(view, folder),
    do: view |> form("#repo-picker", repo: %{folder: folder}) |> render_submit()

  @tag spec: "ontic.web.project.req.add_local_board"
  test "a board that cannot attach says why", %{
    conn: conn,
    repo: repo
  } do
    {:ok, _} =
      Ontic.Projects.create(:owner, %{slug: "shop", name: "Shop", domain: :work, workdir: repo})

    {:ok, view, _} = live(conn, "/projects")
    choose(view, repo)
    view |> element("#add-local-board") |> render_click()
    render_async(view, 5000)

    assert has_element?(
             view,
             "#local-board-failure",
             "Shop already works in this folder in the other domain."
           )
  end

  @tag spec: "ontic.web.project.req.add_local_board"
  @tag spec: "ontic.ontology.req.starter_confirmation"
  test "an unscanned folder supports Keep, Edit and Skip and preselects the new ticket board", %{
    conn: conn,
    repo: repo
  } do
    {:ok, view, _} = live(conn, "/projects")
    choose(view, Paths.vault_dir())
    assert has_element?(view, "#repo-folder-refusal")
    choose(view, String.replace_prefix(repo, Paths.home(), "~"))
    assert has_element?(view, "#add-local-board")

    assert has_element?(view, "#starter-board", "An existing local board stays available offline")

    assert has_element?(
             view,
             "#starter-board",
             "Without a local board, Ontic uses a private board"
           )

    assert has_element?(
             view,
             "#starter-board",
             "a remote is unreachable and no other remote has a board"
           )

    refute Repo.get_by(Project, workdir: repo)
    view |> element("#add-local-board") |> render_click()
    render_async(view, 30_000)
    project = Repo.get_by!(Project, workdir: repo)
    assert has_element?(view, "#decision-keep")

    [token] =
      render(view)
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#decision-keep")
      |> LazyHTML.attribute("phx-value-suggestion")

    view |> element("#decision-keep") |> render_click()

    for action <- ~w(keep-decision skip-decision edit-decision) do
      render_click(view, action, %{"suggestion" => token})
    end

    render_submit(view, "keep-decision", %{
      "suggestion" => token,
      "decision" => %{"text" => "Stale edit"}
    })

    assert has_element?(view, "#starter-board", "We use PostgreSQL for events.")
    refute has_element?(view, "#decision-edit")
    refute Repo.get_by(Fact, project_id: project.id, value_text: "We use PostgreSQL for events.")
    refute Repo.get_by(Fact, project_id: project.id, value_text: "Stale edit")

    assert Repo.get_by!(Fact, project_id: project.id, value_text: "We use Elixir for workers.").review ==
             :confirmed

    view |> element("#decision-change") |> render_click()
    view |> element("#decision-cancel") |> render_click()
    refute has_element?(view, "#decision-edit")
    view |> element("#decision-change") |> render_click()

    view
    |> form("#decision-edit", decision: %{text: "Store events in PostgreSQL."})
    |> render_submit()

    assert Repo.get_by!(Fact, project_id: project.id, value_text: "Store events in PostgreSQL.").review ==
             :confirmed

    before = Repo.aggregate(Fact, :count)
    view |> element("#decision-skip") |> render_click()
    target = "/projects/#{project.slug}?tab=tickets"
    assert_redirect(view, target)
    assert Repo.aggregate(Fact, :count) == before
    refute Repo.get_by(Fact, project_id: project.id, value_text: "We use SQLite for testing.")
    [board] = Ontic.Projects.BoardLinks.for_project(project)
    Bw.Store.put_for_test(%{path: repo <> "-other", domain: :personal}, [])
    Bw.Store.put_for_test(board, [])
    {:ok, board_view, _} = live(conn, target)
    render_async(board_view)

    refute has_element?(board_view, "#add-local-board")

    assert has_element?(
             board_view,
             "#bwt-create-#{board.slug}[href='/tickets/new?board=#{board.slug}']"
           )

    {:ok, new, _} = live(conn, "/tickets/new?board=#{board.slug}")
    assert has_element?(new, "#ticket-board-picker-button", board.name)

    assert has_element?(
             new,
             "#ticket-board-picker-menu [data-value='#{board.slug}'][aria-checked=true]"
           )

    assert has_element?(
             new,
             "#ticket-board-picker-menu [data-value='#{board.slug}-other'][aria-checked=false]"
           )
  end

  @tag spec: "ontic.web.project.req.add_local_board"
  test "a failed attach can retry from a tracked project outside scan roots", %{
    conn: conn,
    repo: repo,
    root: root
  } do
    File.rename!(Path.join(root, "bw"), Path.join(root, "saved"))
    {:ok, view, _} = live(conn, "/projects")
    choose(view, repo)
    view |> element("#add-local-board") |> render_click()
    render_async(view, 30_000)
    assert has_element?(view, "#local-board-failure", "Beadwork is missing")
    refute Repo.get_by(Project, workdir: repo)

    for executable <- ~w(false true) do
      File.ln_s!(System.find_executable(executable), Path.join(root, "bw"))
      view |> element("#add-local-board") |> render_click()
      render_async(view, 30_000)
      assert has_element?(view, "#local-board-failure", "Beadwork is missing")
      refute Repo.get_by(Project, workdir: repo)
      File.rm!(Path.join(root, "bw"))
    end

    File.rename!(Path.join(root, "saved"), Path.join(root, "bw"))
    entry = Repos.Catalog.selected(repo)
    {:ok, project} = Repos.ensure_project(:owner, entry.repo_key, entry: entry)
    refute Repos.by_key(project.repo_key)
    assert {:ok, ^repo} = Bw.Provision.ensure(repo, "demo", project.id)
    assert {:ok, _} = Bw.add_board_path(:owner, repo, project.domain, watch_on_home: false)
    assert {:ok, _} = Ontic.Projects.BoardLinks.link(project, repo)
    assert [%{path: ^repo}] = Ontic.Projects.BoardLinks.for_project(project)
    refute Repos.Starter.confirmed?(project)
    {:ok, index, _} = live(conn, "/projects")
    choose(index, repo)
    target = "/projects/#{project.slug}?tab=tickets"
    assert_redirect(index, target)

    put_env(Ontic.Instances.Config, seed_set: :home, domains: [:personal])
    {:ok, legacy, _} = live(conn, target)
    render_async(legacy)
    assert has_element?(legacy, "[id^=bwt-create-]")
    refute has_element?(legacy, "#starter-board")

    put_env(Ontic.Instances.Config, seed_set: :starter, domains: [:personal])
    {:ok, board, _} = live(conn, target)
    render_async(board)
    board |> element("#add-local-board") |> render_click()
    render_async(board, 30_000)
    assert has_element?(board, "#decision-keep")
    assert Repos.Starter.confirmed?(project)
    assert [%{path: ^repo}] = Ontic.Projects.BoardLinks.for_project(project)
  end
end
