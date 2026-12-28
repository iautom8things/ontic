defmodule OnticWeb.Peer.ProjectSetupTest do
  # A project of another machine, asked for and set up here, and the two calls
  # that send it (ontic.agents.project_setup).
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform

  import Ontic.ToolsHelpers, only: [put_env: 2, seed!: 0]

  alias Ontic.{Agents, FleetStub, Projects, Repo}
  alias Ontic.Fleet.Remote
  alias Ontic.Projects.{BoardLinks, Lead, LeadPin, Project}
  alias Ontic.Repos.Catalog

  @path "/peer/v1/operator/projects"

  setup do
    FleetStub.use_stub!()
    FleetStub.write_key!("homebox", "operator-key")
    FleetStub.write_key!("homebox", "work-key", :agent_work)
    on_exit(&Catalog.reset!/0)
    Catalog.reset!()
    seed!()
    serves!(["work", "personal"])
    %{u: System.unique_integer([:positive])}
  end

  defp serves!(domains) do
    entry = %{name: "homebox", ssh_target: "me@homebox", allowed_domains: domains}
    File.write!(Ontic.Instances.peers_path(), Jason.encode!([entry]))
    File.chmod!(Ontic.Instances.peers_path(), 0o600)
  end

  defp call(method, body, key \\ "operator-key") do
    conn =
      build_conn()
      |> put_req_header("x-ontic-peer", "homebox")
      |> put_req_header("authorization", "Bearer #{key}")
      |> put_req_header("content-type", "application/json")

    if method == :get,
      do: dispatch(conn, OnticWeb.AgentEndpoint, :get, @path, body),
      else: dispatch(conn, OnticWeb.AgentEndpoint, :post, @path, Jason.encode!(body))
  end

  defp offer(body), do: call(:get, body) |> json_response(200)
  defp set_up(body), do: call(:post, body) |> json_response(200)

  defp wanted(fields),
    do: Map.merge(%{"slug" => "oak", "name" => "Oak", "domain" => "work"}, fields)

  # A checkout the catalog lists, whose clone has fetched a board or has none. The
  # rules say `rule` about its folder, the catalog's scan said `domain`.
  defp checkout!(repo, domain, opts \\ []) do
    rule = opts[:rule] || domain
    root = Ontic.TestTmp.physical_dir!("project-setup")
    source = Ontic.TestTmp.board!(Path.join(root, "source"), beadwork: false)
    if opts[:board], do: board!(source)
    path = Path.join(root, "clone")
    git!(root, ["clone", "-q", "file://" <> source, path])
    git!(path, ["remote", "set-url", "origin", "https://github.com/#{repo}.git"])
    owner = repo |> String.split("/") |> hd()
    put_env(Ontic.Repos, roots: [], domain_rules: [{root, rule}], work_owners: [owner])

    entry = %{
      repo_key: repo,
      remote_owner: owner,
      basename: "clone",
      display_name: "clone",
      path: path,
      alternate_paths: [],
      domain: domain,
      domain_source: :domain_rule,
      bw_listed?: false,
      last_activity_at: DateTime.utc_now()
    }

    :ok = Catalog.put_for_test(entry)
    path
  end

  defp board!(source) do
    git!(source, ~w(checkout -q --orphan beadwork))
    File.write!(Path.join(source, ".bwconfig"), "prefix = oak\n")
    git!(source, ~w(add .bwconfig))
    git!(source, ~w(commit -q -m board))
    git!(source, ~w(checkout -q main))
  end

  # A board with no code beside it: a bare origin, the local ticket branch and an
  # empty main.
  defp bare_origin_board!(root, path) do
    source = Ontic.TestTmp.board!(Path.join(root, "source"), beadwork: false)
    board!(source)
    origin = Path.join(root, "origin.git")
    git!(root, ["init", "-q", "--bare", "-b", "main", origin])
    git!(source, ["push", "-q", origin, "beadwork"])
    git!(root, ["clone", "-q", origin, path])
    git!(path, ["branch", "beadwork", "origin/beadwork"])
  end

  defp git!(dir, args) do
    env =
      [{"GIT_DIR", nil}, {"GIT_WORK_TREE", nil}, {"GIT_INDEX_FILE", nil}] ++
        for who <- ~w(AUTHOR COMMITTER),
            {key, value} <- [{"NAME", "Ontic test"}, {"EMAIL", "test@ontic.invalid"}],
            do: {"GIT_#{who}_#{key}", value}

    assert {_, 0} = System.cmd("git", args, cd: dir, env: env, stderr_to_stdout: true)
  end

  @tag spec: "ontic.agents.project_setup"
  test "a repository is set up once, with its name, its lead and the board it has", %{u: u} do
    repo = "northwind/oak-#{u}"
    path = checkout!(repo, :work, board: true)
    body = wanted(%{"repo" => repo, "slug" => "oak-#{u}", "name" => "Oak #{u} plan"})
    assert offer(body) == %{"state" => "can"}
    assert Repo.get_by(Project, repo_key: repo) == nil

    answer = set_up(Map.put(body, "permission", "ask"))

    assert %{"project" => %{"slug" => slug, "name" => name, "lead" => lead}, "note" => nil} =
             answer

    assert {slug, name} == {"oak-#{u}", "Oak #{u} plan"}

    project = Repo.get_by!(Project, repo_key: repo)
    assert {project.slug, project.domain, project.workdir} == {slug, :work, path}
    assert %{slug: lead_slug} = agent = Lead.lead(project)
    assert lead["slug"] == lead_slug
    assert Agents.current_version(agent).permission == :ask
    assert [%{path: ^path, explicit?: true}] = BoardLinks.for_project(project)

    # A second tap finds the same, and leaves the owner's later pick alone.
    {:ok, _} = Agents.update(:owner, agent, %{permission: :run_free}, agent.version)
    assert set_up(Map.put(body, "permission", "ask")) == answer
    assert offer(body) == %{"state" => "there", "project" => answer["project"]}
    assert Agents.current_version(Agents.get(lead_slug)).permission == :run_free
    assert [_one] = Agents.of_project(project.id)
  end

  @tag spec: "ontic.agents.project_setup"
  test "a repository with no board gets none, and a taken name another one", %{u: u} do
    repo = "northwind/elm-#{u}"
    checkout!(repo, :work)
    {:ok, _} = Projects.create(:owner, %{slug: "elm-#{u}", name: "Elm #{u}", domain: :work})

    body = wanted(%{"repo" => repo, "slug" => "elm-#{u}", "name" => "Elm #{u}"})
    assert %{"project" => %{"slug" => slug, "lead" => %{}}, "note" => note} = set_up(body)
    assert slug != "elm-#{u}"
    assert note =~ "Its repository has no ticket board on "
    assert BoardLinks.for_project(Repo.get_by!(Project, repo_key: repo)) == []
  end

  @tag spec: "ontic.agents.project_setup"
  test "with no repository the short name decides, in one domain and without a folder", %{u: u} do
    body = wanted(%{"slug" => "ash-#{u}", "name" => "Ash #{u}", "domain" => "personal"})
    assert offer(body) == %{"state" => "can"}
    assert %{"project" => %{"slug" => slug}, "note" => note} = set_up(body)
    assert note =~ "lists none for personal named ash-#{u}."
    assert %{domain: :personal, workdir: nil, repo_key: nil} = Repo.get_by!(Project, slug: slug)
    assert %{"state" => "there"} = offer(body)

    assert %{"state" => "cannot", "why" => why} = offer(%{body | "domain" => "work"})
    assert why =~ "has another project with the short name ash-#{u}."
    assert %{"error" => ^why} = call(:post, %{body | "domain" => "work"}) |> json_response(422)

    {:ok, _} = Projects.archive(:owner, Repo.get_by!(Project, slug: slug))
    assert %{"state" => "cannot", "why" => why} = offer(body)
    assert why =~ "is archived on "
  end

  @tag spec: "ontic.agents.project_setup"
  test "with no repository the listed board of its name and domain is linked", %{u: u} do
    root = Ontic.TestTmp.physical_dir!("project-setup-boards")
    [oak, elm, ash] = for name <- ~w(oak elm ash), do: Path.join(root, "#{name}-#{u}")
    for path <- [elm, ash], do: Ontic.TestTmp.board!(path)
    bare_origin_board!(root, oak)
    list = &put_env(Ontic.Bw, boards: &1)
    list.([{elm, :personal}])

    body = &wanted(%{"slug" => "#{&1}-#{u}", "name" => "#{&1} #{u}"})
    linked = &BoardLinks.for_project(Repo.get_by!(Project, slug: "#{&1}-#{u}"))

    # None of its name, and one of the other domain.
    for name <- ["oak", "elm"] do
      assert set_up(body.(name))["note"] =~ "lists none for work named #{name}-#{u}."
      assert linked.(name) == []
    end

    # A work board that the owner also added as personal is a personal one.
    list.([])
    {:ok, _} = Ontic.Bw.add_board_path(:owner, elm)
    list.([{elm, :work}])
    assert set_up(body.("elm"))["note"] =~ "lists none for work named elm-#{u}."

    # Listed later, a second click links it and a third changes nothing.
    list.([{oak, :work}, {elm, :personal}])
    assert %{"note" => note} = set_up(body.("oak"))
    assert note =~ ~r/Its ticket board oak-#{u} on \S+ is linked\./
    assert [%{path: ^oak, explicit?: true}] = linked.("oak")
    assert set_up(body.("oak"))["note"] =~ ~r/It has the ticket board oak-#{u} on \S+ already\./
    assert [_one] = linked.("oak")

    # Two folders with the name leave the choice to the owner.
    twin = Ontic.TestTmp.board!(Path.join([root, "twin", "ash-#{u}"]))
    list.([{ash, :work}, {twin, :work}])
    assert set_up(body.("ash"))["note"] =~ "lists several named ash-#{u}."
    assert linked.("ash") == []

    # Listed, and its folder is gone.
    list.([{Path.join(root, "gone/ash-#{u}"), :work}])
    assert set_up(body.("ash"))["note"] =~ ~r/ash-#{u} on \S+ could not be read\./
  end

  @tag spec: "ontic.agents.project_setup"
  test "a link for one domain makes nothing of the other and learns nothing of it", %{u: u} do
    repo = "me/diary-#{u}"
    path = checkout!(repo, :personal)
    ask = wanted(%{"repo" => repo, "slug" => "diary-#{u}"})
    absent = wanted(%{"repo" => "me/nowhere-#{u}", "slug" => "diary-#{u}"})

    # Linked for both, it says what is wrong.
    assert %{"state" => "cannot", "why" => why} = offer(ask)
    assert why =~ "belongs to the other domain"

    serves!(["work"])
    without_name = &String.replace(&1["why"], ~r"me/\w+-\d+", "REPO")
    assert without_name.(offer(ask)) == without_name.(offer(absent))

    # The same once a personal project stands for it.
    {:ok, project} = Ontic.Repos.ensure_project(:owner, repo)
    assert project.workdir == path
    assert without_name.(offer(ask)) == without_name.(offer(absent))

    personal = %{ask | "domain" => "personal"}
    assert %{"state" => "cannot", "why" => why} = offer(personal)
    assert why =~ "is not linked for personal projects."
    assert call(:post, personal).status == 422
    assert call(:post, ask).status == 422
    assert Lead.lead(Projects.get(project.id, as: :owner)) == nil

    assert call(:get, ask, "work-key").status == 403
    assert %{"state" => "cannot"} = offer(%{"slug" => "../x", "name" => "X", "domain" => "work"})
  end

  @tag spec: ["ontic.agents.project_setup", "ontic.access.req.one_domain_link"]
  test "who asks for a project's lead by a name of the other domain hears of no project", %{u: u} do
    {:ok, _} = Projects.create(:owner, %{slug: "diary-#{u}", name: "Diary", domain: :personal})
    here = &Ontic.Projects.Setup.here(wanted(%{"slug" => &1, "name" => "X"}), &2)
    assert here.("diary-#{u}", [:work]) == here.("nowhere-#{u}", [:work])
    assert {:cannot, why} = here.("diary-#{u}", [:work, :personal])
    assert why =~ "has another project with the short name"
  end

  @tag spec: "ontic.agents.project_setup"
  test "a checkout whose folder is of the other domain is neither made nor attached", %{u: u} do
    # The scan called it personal because another checkout is, or work before a rule changed.
    for {said, rule} <- [{:personal, :work}, {:work, :personal}] do
      repo = "northwind/fir-#{rule}-#{u}"
      checkout!(repo, said, rule: rule)
      body = wanted(%{"repo" => repo, "slug" => "fir-#{u}", "domain" => to_string(said)})
      assert %{"state" => "cannot", "why" => why} = offer(body)
      assert why =~ "has no checkout of #{repo}"
      assert call(:post, body).status == 422
      assert Repo.get_by(Project, repo_key: repo) == nil
    end

    # A tracked project whose folder was moved to another repository keeps no board of it.
    repo = "northwind/yew-#{u}"
    checkout!(repo, :work, board: true)
    {:ok, project} = Ontic.Repos.ensure_project(:owner, repo)
    other = checkout!("northwind/other-#{u}", :work, board: true)
    {:ok, project} = Projects.update(:owner, project, %{workdir: other})

    assert %{"note" => note} = set_up(wanted(%{"repo" => repo}))
    assert note =~ "Its ticket board could not be added on "
    assert BoardLinks.for_project(project) == []
  end

  @tag spec: "ontic.agents.project_setup"
  test "a lead of the other domain is not named to a link that does not serve it", %{u: u} do
    {:ok, home} = Projects.create(:owner, %{slug: "h-#{u}", name: "H #{u}", domain: :personal})
    {:ok, agent} = Lead.ensure(:owner, home)
    {:ok, plan} = Projects.create(:owner, %{slug: "p-#{u}", name: "P #{u}", domain: :work})
    {:ok, _} = Projects.update(:owner, plan, %{lead_agent_id: agent.id})
    body = wanted(%{"slug" => "p-#{u}", "name" => "P #{u}"})

    assert offer(body)["project"]["lead"]["slug"] == agent.slug
    serves!(["work"])
    assert %{"state" => "there", "project" => %{"lead" => nil}} = offer(body)
  end

  @tag spec: ["ontic.agents.project_setup", "ontic.agents.lead_pin"]
  test "a project that another machine leads gets no lead of its own", %{u: u} do
    pin = %{"number" => 1, "machine" => "homebox", "lead" => "yew-pm", "name" => "Yew PM"}
    body = wanted(%{"slug" => "yew-#{u}", "name" => "Yew", "pin" => pin})
    assert %{"project" => %{"slug" => slug, "lead" => nil}} = set_up(body)

    project = Projects.get_by_slug(slug, as: :owner)
    assert Lead.lead(project) == nil and Agents.of_project(project.id) == []
    assert %{machine: "homebox", lead: "yew-pm"} = LeadPin.read(project)

    # A second call changes nothing, and a worker's project needs no lead.
    assert %{"project" => %{"lead" => nil}} = set_up(body)
    assert Agents.of_project(project.id) == []
    assert {:ok, _thread} = Ontic.Threads.create(project, %{title: "By hand"}, by: :owner)
  end

  describe "the asking machine" do
    defp annex!(other, fields \\ %{}) do
      FleetStub.online!("annex", %{}, other)
      Ontic.Fleet.Store.update("annex", &Map.merge(&1, fields))
      Projects.get_by_slug("triage", as: :owner)
    end

    @tag spec: "ontic.agents.project_setup"
    test "gets paths that open here, and sends its lead's permission" do
      test = self()
      there = %{"slug" => "t", "name" => "T", "lead" => %{"slug" => "t-pm", "name" => "T PM"}}

      project =
        annex!(fn conn ->
          send(
            test,
            {:sent, conn.method, Plug.Conn.fetch_query_params(conn).query_params,
             conn.body_params}
          )

          if conn.method == "GET",
            do: Req.Test.json(conn, %{"state" => "there", "project" => there}),
            else:
              Req.Test.json(conn, %{"project" => %{there | "lead" => nil}, "note" => "No login."})
        end)

      lead = %{slug: "t-pm", name: "T PM", path: "/instances/annex/chat/t-pm"}
      shown = %{slug: "t", name: "T", path: "/instances/annex/projects/t", lead: lead}
      assert Remote.project_offer("annex", project) == {:ok, {:there, shown}}
      assert_received {:sent, "GET", %{"slug" => "triage", "domain" => "work"}, _}

      assert Remote.set_up_project("annex", project) == {:ok, %{shown | lead: nil}, "No login."}
      permission = to_string(Agents.current_version(Lead.lead(project)).permission)
      assert_received {:sent, "POST", _, %{"permission" => ^permission, "pin" => pin} = sent}
      assert sent["slug"] == "triage"
      assert %{"number" => 1, "lead" => lead} = pin
      assert lead == Lead.chat(project).slug
    end

    @tag spec: "ontic.agents.project_setup"
    test "says when the other one is older, away or not linked for the domain" do
      project = annex!(&Plug.Conn.send_resp(&1, 404, ~s({"errors":{"detail":"Not Found"}})))
      assert Remote.project_offer("annex", project) == {:error, :updating}
      assert Remote.set_up_project("annex", project) == {:error, :updating}

      # Nothing of the other domain leaves this machine.
      home = %{project | domain: :personal}
      why = "annex is not linked for personal projects."
      assert Remote.project_offer("annex", home) == {:ok, {:cannot, why}}
      assert Remote.set_up_project("annex", home) == {:error, {:refused, why}}
      assert Remote.project_offer("nowhere", project) == {:error, :offline}
    end
  end
end
