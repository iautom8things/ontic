defmodule OnticWeb.LinkedReposTest do
  # The repositories of the linked machine annex on Projects. annex is this machine behind its own
  # peer routes, so both ends run. A repository that both have is listed once, so the page's tests
  # use one without a remote, which no other machine can have.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.project.req.linked_repos"

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, Instances, Ontology, Projects, Repo}
  alias Ontic.Projects.{Lead, Project}
  alias Ontic.Repos.Catalog
  alias OnticWeb.{AgentEndpoint, LinkedRepos}

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    Ontic.ToolsHelpers.seed!()
    %{root: Ontic.TestTmp.dir!("linked-repos"), n: System.unique_integer([:positive])}
  end

  # A checkout that the domain rules place by its remote's owner or by the catalog's word.
  defp repo!(c, name, domain, more \\ %{}) do
    path = Path.join(c.root, name)
    File.mkdir_p!(path)

    entry =
      Map.merge(
        %{
          repo_key: "local:box:#{c.n}/#{name}",
          remote_owner: nil,
          basename: name,
          display_name: name,
          path: path,
          alternate_paths: [],
          domain: domain,
          domain_source: :domain_rule,
          bw_listed?: false,
          has_bw_board?: false,
          last_activity_at: DateTime.utc_now()
        },
        more
      )

    :ok = Catalog.put_for_test(entry)
    entry
  end

  defp link!(domains) do
    FleetStub.write_key!("homebox", "key-for-annex")
    entry = %{name: "homebox", ssh_target: "me@homebox", allowed_domains: domains}
    File.write!(Instances.peers_path(), Jason.encode!([entry]))
    File.chmod!(Instances.peers_path(), 0o600)
  end

  defp annex!(domains \\ [:work, :personal], wait \\ fn _conn -> :ok end) do
    link!(domains)
    snapshot = Map.merge(FleetStub.snapshot(), %{"leads" => []})

    FleetStub.online!("annex", snapshot, fn conn ->
      wait.(conn)

      conn
      |> Plug.Conn.put_req_header("x-ontic-peer", "homebox")
      |> AgentEndpoint.call(AgentEndpoint.init([]))
    end)
  end

  defp open!(conn, path \\ "/projects") do
    {:ok, view, _html} = live(conn, path)
    render_async(view, 5_000)
    view
  end

  defp names do
    {:ok, repos} = LinkedRepos.read("annex")
    repos |> Enum.map(& &1.name) |> Enum.sort()
  end

  test "a repo there is listed, opens its sheet and becomes a project there", c do
    entry = repo!(c, "pier-tools", :personal, %{has_bw_board?: true})
    annex!()
    {:ok, [%{id: id, key: nil}]} = LinkedRepos.read("annex")

    view = open!(c.conn)
    row = "#peer-repo-row-annex-#{id}"
    assert has_element?(view, row, "pier-tools")
    assert has_element?(view, row, "Personal repo, no PM yet.")

    view |> element(row) |> render_click()
    render_async(view, 5_000)
    assert has_element?(view, "#repo-sheet-title", "pier-tools")
    assert has_element?(view, "#repo-sheet-machine", "annex")
    assert has_element?(view, "#repo-sheet-board", "It has a bw board you have not added.")
    assert has_element?(view, "#repo-sheet-facts", "Nothing about this repo yet.")
    refute has_element?(view, "#repo-sheet-path")
    # Neither its folder nor the key that names it crosses the link.
    sheet = view |> element("#repo-sheet") |> render()
    refute sheet =~ c.root
    refute sheet =~ entry.repo_key

    view |> element("#repo-track") |> render_click()
    {path, flash} = assert_redirect(view, 5_000)
    project = Repo.get_by!(Project, repo_key: entry.repo_key)
    assert path == "/instances/annex/projects/#{project.slug}"
    assert %{"info" => "Created pier-tools on annex."} = flash
    assert Lead.lead(project)
    assert names() == []
  end

  test "a repo with a folder of the other domain inside is not tracked over a link for one", c do
    entry = repo!(c, "pier-tools", :personal)
    inside = Path.join(entry.path, "office")
    fields = %{slug: "office-#{c.n}", name: "Office #{c.n}", domain: :work, workdir: inside}
    {:ok, _} = Projects.create(:owner, fields)
    annex!([:personal])
    {:ok, [%{id: id}]} = LinkedRepos.read("annex")

    assert {:ok, %{"refused" => why}} = LinkedRepos.run(%{"id" => id}, [:personal])
    assert why =~ "itself"
    refute Repo.get_by(Project, repo_key: entry.repo_key)
    assert {:ok, %{"slug" => _}} = LinkedRepos.run(%{"id" => id}, [:work, :personal])
  end

  test "a sheet that was closed stays closed when its answer comes late", c do
    repo!(c, "pier-tools", :personal)
    repo!(c, "quay-tools", :personal)
    test = self()

    # Each sheet waits until the test lets its answer go.
    annex!([:work, :personal], fn
      %{path_info: ["peer", "v1", "operator", "repos", id]} ->
        send(test, {:asked, id, self()})

        receive do
          :answer -> :ok
        end

      _other ->
        :ok
    end)

    {:ok, repos} = LinkedRepos.read("annex")

    [pier, quay] =
      for name <- ~w(pier-tools quay-tools), do: Enum.find(repos, &(&1.name == name)).id

    view = open!(c.conn)

    view |> element("#peer-repo-row-annex-#{pier}") |> render_click()
    assert has_element?(view, "#repo-sheet-reading")
    assert_receive {:asked, ^pier, late}, 5_000
    view |> element("#repo-sheet-close") |> render_click()
    refute has_element?(view, "#repo-sheet")

    # A late answer of the first is none for the second either.
    view |> element("#peer-repo-row-annex-#{quay}") |> render_click()
    assert_receive {:asked, ^quay, second}, 5_000
    send(late, :answer)
    send(second, :answer)
    render_async(view, 5_000)
    assert has_element?(view, "#repo-sheet-title", "quay-tools")

    view |> element("#repo-sheet-close") |> render_click()
    view |> element("#peer-repo-row-annex-#{pier}") |> render_click()
    assert_receive {:asked, ^pier, late}, 5_000
    view |> element("#repo-sheet-close") |> render_click()
    send(late, :answer)
    render_async(view, 5_000)
    refute has_element?(view, "#repo-sheet")
  end

  test "Chat makes the project and opens its PM there", c do
    entry = repo!(c, "pier-tools", :personal)
    annex!()
    {:ok, [%{id: id}]} = LinkedRepos.read("annex")

    view = open!(c.conn)
    view |> element("#peer-repo-chat-annex-#{id}") |> render_click()
    {path, _flash} = assert_redirect(view, 5_000)
    lead = Project |> Repo.get_by!(repo_key: entry.repo_key) |> Lead.lead()
    assert path == "/instances/annex/chat/#{lead.slug}"
  end

  test "a link for one domain gets no repo of the other one, and the same words for none", c do
    repo!(c, "letters", :personal)
    tools = repo!(c, "pier-tools", :personal)
    # Checkouts of one repository in both domains, and a folder of a work project.
    mixed = repo!(c, "mixed", :work)
    shared = repo!(c, "shared", :personal)
    fields = %{slug: "quay-#{c.n}", name: "Quay", domain: :work, workdir: shared.path}
    {:ok, _quay} = Projects.create(:owner, fields)

    annex!()
    {:ok, all} = LinkedRepos.read("annex")
    assert all |> Enum.map(& &1.name) |> Enum.sort() == ~w(letters mixed pier-tools shared)

    link!([:personal])
    assert names() == ~w(letters pier-tools)

    # The rules call a folder that they do not know personal, so "mixed" is of neither link.
    link!([:work])
    assert names() == []
    Ontic.TestEnv.put(Ontic.Repos, roots: [], domain_rules: [{mixed.path, :work}])
    assert names() == ["mixed"]

    gone = {:error, "That repo is not there any more. Refresh the list."}

    for id <- [Enum.find(all, &(&1.name == "letters")).id, "0000000000000000"] do
      assert LinkedRepos.open("annex", id) == gone
      assert LinkedRepos.act("annex", id) == gone
    end

    for entry <- [tools, mixed], do: refute(Repo.get_by(Project, repo_key: entry.repo_key))
  end

  test "its facts cross a link for one domain only when all they name is of that domain", c do
    entry = repo!(c, "pier-tools", :personal)

    {:ok, project} =
      Projects.create(:owner, %{slug: "pier-#{c.n}", name: "Pier", domain: :personal})

    {:ok, node} =
      Ontology.create_node(:owner, %{
        kind: :repo,
        name: "pier-tools",
        domain: :personal,
        props: %{"repo_key" => entry.repo_key}
      })

    for {value, id} <- [{"Holds the winch", project.id}, {"Nobody's note", nil}] do
      {:ok, _fact} =
        Ontology.assert(:owner, %{
          subject_id: node.id,
          predicate: "note",
          value: value,
          project_id: id
        })
    end

    annex!()
    {:ok, [%{id: id}]} = LinkedRepos.read("annex")
    assert {:ok, %{facts: [_one, _two]}} = LinkedRepos.open("annex", id)

    link!([:personal])
    assert {:ok, %{facts: [%{statement: said}]}} = LinkedRepos.open("annex", id)
    assert said =~ "Holds the winch"
  end

  test "the filters narrow them, and a repo that this machine has too is not listed twice", c do
    repo!(c, "pier-tools", :personal)
    shared = repo!(c, "quay", :personal, %{repo_key: "made-up/quay-#{c.n}"})
    annex!()
    {:ok, all} = LinkedRepos.read("annex")
    ids = Map.new(all, &{&1.name, &1.id})
    assert Enum.find(all, &(&1.name == "quay")).key == shared.repo_key

    view = open!(c.conn)
    assert has_element?(view, "#peer-repo-row-annex-#{ids["pier-tools"]}")
    refute has_element?(view, "#peer-repo-row-annex-#{ids["quay"]}")

    view |> form("#projects-filter", q: "nowhere") |> render_change()
    refute has_element?(view, "#peer-repos")
  end

  test "an older Ontic gets one line, and a machine that refuses takes its rows with it", c do
    repo!(c, "pier-tools", :personal)
    annex!()
    view = open!(c.conn)
    assert has_element?(view, "[id^=peer-repo-row-annex-]")

    File.write!(Instances.peers_path(), "[]")
    view |> element("#refresh-repos") |> render_click()
    render_async(view, 5_000)
    refute has_element?(view, "[id^=peer-repo-row-annex-]")
    assert has_element?(view, "#peer-repos-silent-annex")
  end

  test "an older Ontic there has one line", c do
    repo!(c, "pier-tools", :personal)
    annex!()
    FleetStub.older!("annex")
    view = open!(c.conn)
    line = "annex runs an older Ontic, so its repos are not shown. Update it there."
    assert has_element?(view, "#peer-repos-silent-annex", line)
    refute has_element?(view, "[id^=peer-repo-row-]")
  end

  test "an archived project keeps its repo off the list", c do
    entry = repo!(c, "pier-tools", :personal)
    {:ok, project} = Ontic.Repos.ensure_project(:owner, entry.repo_key)
    {:ok, _archived} = Projects.archive(:owner, project)
    annex!()
    assert names() == []
  end
end
