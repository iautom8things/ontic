defmodule OnticWeb.NewProjectLiveTest do
  # The wizard at /projects/new through OnticWeb.NewProjectLive.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.{Agents, Domains, FleetStub, Instances, Ontology, Projects, Repo, Repos}
  alias Ontic.Repos.Catalog

  setup :register_and_log_in_owner

  # Beside the checkout, since the folders for temporary files are closed.
  setup do
    root = Path.join(File.cwd!(), ".wizard-test-#{System.unique_integer([:positive])}")
    for name <- ~w(own work loose), do: File.mkdir_p!(Path.join(root, name))
    on_exit(fn -> File.rm_rf!(root) end)
    on_exit(&Catalog.reset!/0)

    rules = [{Path.join(root, "own"), :personal}, {Path.join(root, "work"), :work}]

    Ontic.ToolsHelpers.put_env(Repos,
      roots: [root],
      domain_rules: rules,
      work_owners: ["northwind"]
    )

    %{root: root, own: Path.join(root, "own"), work: Path.join(root, "work")}
  end

  # A repo on disk, as the catalog lists it.
  defp repo!(parent, name, opts) do
    path = Path.join(parent, name)
    File.mkdir_p!(Path.join(path, ".git"))
    File.write!(Path.join(path, ".git/HEAD"), "ref: refs/heads/main\n")
    remote = opts[:remote]

    if remote do
      url = "[remote \"origin\"]\n  url = git@github.com:#{remote}.git\n"
      File.write!(Path.join(path, ".git/config"), url)
    end

    :ok =
      Catalog.put_for_test(%{
        repo_key: remote || "local:box:#{name}",
        remote_owner: remote && Path.dirname(remote),
        basename: name,
        display_name: name,
        path: path,
        alternate_paths: [],
        domain: opts[:domain] || :personal,
        domain_source: :domain_rule,
        bw_listed?: false,
        has_bw_board?: false,
        last_activity_at: DateTime.utc_now()
      })

    path
  end

  defp open(conn) do
    {:ok, view, _} = live(conn, ~p"/projects/new")
    render_async(view)
    view
  end

  defp change(view, fields, target),
    do: view |> form("#wizard-form", fields) |> render_change(%{"_target" => target})

  defp pick(view, path, machine \\ Instances.name()),
    do: change(view, %{source: machine <> ":" <> path}, ["source"])

  defp next(view), do: view |> form("#wizard-form") |> render_submit()

  # The third step of a project without a folder.
  defp team(view, name, domain) do
    change(view, %{mode: "none"}, ["mode"])
    next(view)
    change(view, %{project: %{name: name, domain: domain}}, ["project", "name"])
    change(view, %{project: %{domain: domain}}, ["project", "domain"])
    next(view)
    assert has_element?(view, "#wizard-pms")
    view
  end

  defp slug!, do: "plum-#{System.unique_integer([:positive])}"
  defp project(slug), do: Projects.get_by_slug(slug, as: :owner)

  describe "the steps" do
    @tag spec: "ontic.web.project.req.new_project"
    test "a repo fills in the name, the address and the domain, and is made with its PM", c do
      name = "loom-cli-#{System.unique_integer([:positive])}"
      path = repo!(c.own, name, remote: "octocat/#{name}")
      view = open(c.conn)

      assert has_element?(view, "#wizard-next[disabled]", "Continue")
      assert has_element?(view, "#wizard-why", "Pick a folder to continue")
      assert has_element?(view, "#wizard-step-2[disabled]")
      assert has_element?(view, "#wizard-repos [data-repo=#{name}]", "github.com/octocat/#{name}")

      pick(view, path)
      assert has_element?(view, "#wizard-says", "Git repo")
      assert has_element?(view, "#wizard-says", "Personal domain detected")
      assert has_element?(view, "#wizard-says", "No bw board")
      assert has_element?(view, "#wizard-summary", "Loom cli")
      assert has_element?(view, "#wizard-summary [data-domain=personal]")
      refute has_element?(view, "#wizard-why", "Pick")

      next(view)
      assert has_element?(view, "#wizard-step-2[aria-current=step]")
      assert has_element?(view, "#wizard-step-1", "Done")
      assert has_element?(view, "#wizard-address", "/projects/#{name}")
      assert has_element?(view, "#wizard-domain-personal [data-detected]")

      # The address follows the name until it is set by hand.
      slug = slug!()
      change(view, %{project: %{name: slug}}, ["project", "name"])
      assert has_element?(view, "#wizard-address", "/projects/#{slug}")
      view |> element("#wizard-address-edit") |> render_click()
      change(view, %{project: %{slug: "Not good"}}, ["project", "slug"])
      assert has_element?(view, "#wizard-next[disabled]")
      assert render(view) =~ "Lowercase letters, digits and dashes"
      change(view, %{project: %{slug: slug <> "-own"}}, ["project", "slug"])
      change(view, %{project: %{name: "Loom", description: "Weaves."}}, ["project", "name"])
      assert has_element?(view, "#wizard-summary", "/projects/#{slug}-own")

      next(view)
      refute has_element?(view, "#wizard-hosts")
      refute has_element?(view, "#wizard-places")

      {:ok, page, _} = next(view) |> follow_redirect(c.conn, "/projects/#{slug}-own")
      assert has_element?(page, "#toast-info", "Created Loom with Loom PM as its PM.")
      project = project(slug <> "-own")

      assert %{name: "Loom", domain: :personal, workdir: ^path, description: "Weaves."} = project
      pm = Agents.get(project.lead_agent_id)
      assert %{name: "Loom PM", kind: :chat} = pm
      assert pm.project_id == project.id
    end

    @tag spec: "ontic.web.project.req.new_project"
    test "a folder no rule places leaves the domain open, and nothing starts on Work", c do
      File.mkdir_p!(Path.join(c.root, "loose/kites"))
      view = open(c.conn)
      path = Path.join(c.root, "loose/kites")
      change(view, %{q: path}, ["q"])
      render_async(view)
      pick(view, path)
      assert has_element?(view, "#wizard-says", "No domain detected")
      next(view)

      assert has_element?(view, "#wizard-domain-open")
      refute has_element?(view, "#wizard-form input[name='project[domain]'][checked]")
      assert has_element?(view, "#wizard-why", "Pick a domain to continue")
      next(view)
      assert has_element?(view, "#wizard-step-2[aria-current=step]")

      change(view, %{project: %{domain: "work"}}, ["project", "domain"])
      refute has_element?(view, "#wizard-next[disabled]")

      # A way back keeps what was picked.
      view |> element("#wizard-back") |> render_click()
      assert has_element?(view, "#wizard-summary [data-domain=work]")
      view |> element("#wizard-step-3") |> render_click()
      assert has_element?(view, "#wizard-pms")

      # The pick was for that folder. One of another domain sets its own.
      own = repo!(c.own, "teapot", remote: "octocat/teapot")
      view |> element("#wizard-step-1") |> render_click()
      change(view, %{q: own}, ["q"])
      render_async(view)
      pick(view, own)
      assert has_element?(view, "#wizard-summary [data-domain=personal]")
    end

    @tag spec: "ontic.web.project.req.form_domain_refusal"
    test "Work is refused on a personal repo, and taken by one without a remote among the work folders",
         c do
      own = repo!(c.own, "kettle", remote: "octocat/kettle")
      view = open(c.conn)
      pick(view, own)
      next(view)
      change(view, %{project: %{domain: "work"}}, ["project", "domain"])

      assert has_element?(
               view,
               "#wizard-domain-refusal",
               "This folder holds kettle, a personal repo. Pick Personal, or another folder."
             )

      assert has_element?(view, "#wizard-next[disabled]")
      change(view, %{project: %{domain: "personal"}}, ["project", "domain"])
      refute has_element?(view, "#wizard-domain-refusal")
      refute has_element?(view, "#wizard-next[disabled]")

      begun = repo!(c.work, "begun", domain: :personal)
      view = open(c.conn)
      pick(view, begun)
      next(view)
      assert has_element?(view, "#wizard-domain-work [data-detected]")
      refute has_element?(view, "#wizard-domain-refusal")
      refute has_element?(view, "#wizard-next[disabled]")
    end

    @tag spec: "ontic.web.project.req.new_project"
    test "the filter finds repos and paths, and a repo with a project cannot be picked", c do
      taken = repo!(c.own, "taken", remote: "octocat/taken")
      repo!(c.own, "teapot", remote: "octocat/teapot")
      {:ok, _} = Projects.create(:owner, %{name: slug!(), domain: :personal, workdir: taken})
      view = open(c.conn)
      assert has_element?(view, "[data-repo=taken] input[disabled]")
      assert has_element?(view, "[data-repo=taken]", "Already in Ontic")

      change(view, %{q: "teap"}, ["q"])
      refute has_element?(view, "[data-repo=taken]")
      render_hook(view, "first-match", %{"q" => "teap"})
      assert has_element?(view, "#wizard-summary", "Teapot")

      change(view, %{q: "nothing like it"}, ["q"])
      assert has_element?(view, "#wizard-none", "No detected repo matches “nothing like it”.")
      change(view, %{q: Path.join(c.own, "gone")}, ["q"])
      render_async(view)
      assert has_element?(view, "#wizard-none", "That folder is not there")
      change(view, %{q: taken}, ["q"])
      render_async(view)
      assert has_element?(view, "#wizard-none", "taken is already in Ontic.")
    end

    @tag spec: "ontic.web.project.req.new_project"
    test "a new folder is made with Git when the project is", c do
      repo!(c.own, "teapot", remote: "octocat/teapot")
      view = open(c.conn)
      change(view, %{mode: "new"}, ["mode"])
      assert has_element?(view, "#wizard-parent", "own")
      change(view, %{folder: "teapot"}, ["folder"])
      assert has_element?(view, "#wizard-next[disabled]")
      assert render(view) =~ "teapot is there already."

      name = slug!()
      change(view, %{folder: name}, ["folder"])
      assert has_element?(view, "#wizard-creates", Path.join("own", name))
      assert has_element?(view, "#wizard-bw[aria-checked=false]")
      next(view)
      refute File.exists?(Path.join(c.own, name))
      next(view)
      # The page may have left already, so this is what the submit answered.
      html = next(view)
      assert html =~ "Making the folder"
      assert html =~ "Creating"
      assert_redirect(view, "/projects/" <> name, 5_000)

      path = Path.join(c.own, name)
      assert File.dir?(Path.join(path, ".git"))
      assert %{domain: :personal, workdir: ^path} = project(name)
    end

    @tag spec: "ontic.web.project.req.new_project"
    test "an address another project has is refused, and a folder name that got taken says so",
         c do
      {:ok, held} = Projects.create(:owner, %{name: "Held", slug: slug!(), domain: :work})
      view = open(c.conn)
      change(view, %{mode: "none"}, ["mode"])
      next(view)
      change(view, %{project: %{name: held.slug, domain: "work"}}, ["project", "name"])
      assert render(view) =~ "Held has this address already."
      assert has_element?(view, "#wizard-next[disabled]")

      repo!(c.own, "teapot", remote: "octocat/teapot")
      view = open(c.conn)
      name = slug!()
      change(view, %{mode: "new"}, ["mode"])
      change(view, %{folder: name}, ["folder"])
      next(view)
      next(view)
      File.mkdir!(Path.join(c.own, name))
      next(view)
      render_async(view)
      assert has_element?(view, "#wizard-error", "#{name} is there already.")
      assert has_element?(view, "#wizard-step-1[aria-current=step]")
      refute project(name)
    end

    @tag spec: "ontic.web.project.req.new_project"
    test "more options set the kind, the parent and the handover", %{conn: conn} do
      {:ok, parent} = Projects.create(:owner, %{name: "Orchard", slug: slug!(), domain: :work})
      slug = slug!()
      view = open(conn)
      change(view, %{mode: "none"}, ["mode"])
      next(view)
      change(view, %{project: %{name: slug}}, ["project", "name"])
      change(view, %{project: %{domain: "work"}}, ["project", "domain"])
      view |> element("#wizard-kind-initiative") |> render_click()
      fields = %{parent_id: parent.id, handover_from: "garden-chief"}
      change(view, %{project: fields}, ["project", "handover_from"])
      next(view)
      next(view)

      assert_redirect(view, "/projects/" <> slug, 5_000)
      assert %{kind: :initiative, handover_from: "garden-chief"} = made = project(slug)
      assert made.parent_id == parent.id
    end

    @tag spec: "ontic.ontology.req.projects_have_nodes"
    test "a project made from a node shows the facts already filed there", %{conn: conn} do
      Ontology.Seeds.run!()
      triage = Projects.get_by_slug("triage", as: :owner)
      slug = slug!()

      {:ok, node} =
        Ontology.create_node(:owner, %{kind: :project, name: slug, project_id: triage.id})

      view = conn |> open() |> team(slug, "work")
      next(view)
      assert_redirect(view, "/projects/" <> slug, 5_000)
      assert project(slug).node_id == node.id
    end
  end

  describe "the PM" do
    @tag spec: "ontic.web.project.req.inline_pm"
    test "a new PM is made in the project's domain and starts no turn", %{conn: conn} do
      sessions = Repo.aggregate(Ontic.Sessions.Session, :count)

      for domain <- ~w(work personal) do
        slug = slug!()
        view = conn |> open() |> team(slug, domain)
        assert has_element?(view, "#wizard-pm-new input[checked]")
        assert has_element?(view, "#wizard-pm-new", "Create #{slug} PM")
        next(view)
        {_path, flash} = assert_redirect(view, 5_000)
        assert flash["info"] == "Created #{slug} with #{slug} PM as its PM."
        pm = Agents.get(project(slug).lead_agent_id)
        version = Agents.current_version(pm)
        assert Domains.domain_of({version.harness, version.profile}) == project(slug).domain
      end

      assert Repo.aggregate(Ontic.Sessions.Session, :count) == sessions
    end

    @tag spec: "ontic.web.project.req.inline_pm"
    test "an agent leads it, or nobody does", %{conn: conn} do
      Ontology.Seeds.run!()
      agent = Agents.get("triage-pm")
      slug = slug!()
      view = conn |> open() |> team(slug, "work")
      change(view, %{pm: "agent"}, ["pm"])
      assert has_element?(view, "#wizard-why", "Pick an agent to continue")
      assert has_element?(view, "#wizard-next[disabled]")
      change(view, %{agent: agent.id}, ["agent"])
      assert has_element?(view, "#wizard-summary", agent.name)
      next(view)
      assert_redirect(view, "/projects/" <> slug, 5_000)
      assert project(slug).lead_agent_id == agent.id

      slug = slug!()
      view = conn |> open() |> team(slug, "work")
      change(view, %{pm: "none"}, ["pm"])
      assert has_element?(view, "#wizard-summary", "No PM for now")
      next(view)
      {_path, flash} = assert_redirect(view, 5_000)
      assert flash["info"] == "Created #{slug}."
      refute project(slug).lead_agent_id
    end

    @tag spec: "ontic.web.project.req.inline_pm"
    test "with no login for a PM the project is made, and its page says why", %{conn: conn} do
      config = Ontic.Env.get(Ontic.Instances.Config, [])
      Ontic.TestEnv.put(Ontic.Instances.Config, Keyword.put(config, :enabled_harnesses, []))
      no_agent = OnticWeb.Live.Shell.thread_error(:no_agent)
      slug = slug!()
      view = conn |> open() |> team(slug, "work")
      {:ok, page, _} = next(view) |> follow_redirect(conn, "/projects/" <> slug)
      assert has_element?(page, "#toast-error", "Created #{slug}, but not its PM. #{no_agent}")
      refute project(slug).lead_agent_id
    end
  end

  describe "the linked machines" do
    # A linked machine that asks the test for each answer.
    defp linked!(name, domains \\ [:work]) do
      test = self()
      FleetStub.use_stub!()

      FleetStub.online!(name, FleetStub.snapshot(), fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        asked = if body == "", do: URI.decode_query(conn.query_string), else: Jason.decode!(body)
        send(test, {:asked, self(), conn.method, conn.request_path, asked})

        receive do
          {:answer, answer} -> Req.Test.json(conn, answer)
          :time_out -> Req.Test.transport_error(conn, :timeout)
        end
      end)

      Ontic.Fleet.Store.update(name, &%{&1 | allowed_domains: domains})
    end

    @projects "/peer/v1/operator/projects"

    @tag spec: "ontic.web.project.req.set_up_from_form"
    test "a machine without a folder to copy waits for a switch, and a failure is said", c do
      linked!("cedar")
      view = open(c.conn)
      slug = slug!()
      change(view, %{mode: "none"}, ["mode"])
      next(view)
      # Only the last of what was typed is asked about.
      change(view, %{project: %{name: "Pl", domain: "work"}}, ["project", "domain"])
      change(view, %{project: %{name: slug}}, ["project", "name"])
      assert_receive {:asked, peer, "GET", @projects, %{"slug" => ^slug}}, 2_000
      refute_receive {:asked, _, _, _, _}, 500
      next(view)
      assert has_element?(view, "#wizard-place-cedar", "Looking there")
      send(peer, {:answer, %{state: :can}})
      render_async(view)
      assert has_element?(view, "#wizard-tick-cedar[aria-checked=false]")
      assert has_element?(view, "#wizard-summary", "No other machine")
      view |> element("#wizard-tick-cedar") |> render_click()
      assert has_element?(view, "#wizard-summary [data-also=cedar]")

      next(view)
      assert_receive {:asked, peer, "POST", @projects, %{"slug" => ^slug, "pin" => %{}}}
      assert project(slug)
      assert has_element?(view, "#wizard-run [data-state=now]", "Setting up on cedar")
      next(view)
      refute_receive {:asked, _, _, _, _}, 50
      send(peer, :time_out)
      {path, flash} = assert_redirect(view, 5_000)
      assert path == "/projects/" <> slug
      assert flash["error"] =~ "cedar did not answer in time."
    end

    @tag spec: "ontic.web.project.req.set_up_from_form"
    test "a checkout there starts switched on, and a clone off", c do
      name = "quay-#{System.unique_integer([:positive])}"
      path = repo!(c.work, name, remote: "northwind/#{name}", domain: :work)
      linked!("cedar")
      view = open(c.conn)
      pick(view, path)
      key = "northwind/#{name}"
      assert_receive {:asked, peer, "GET", @projects, %{"repo" => ^key}}, 2_000
      send(peer, {:answer, %{state: :can}})
      # It is looked for in the same place there.
      assert_receive {:asked, peer, "GET", "/peer/v1/operator/folders", %{"path" => "~" <> _}}
      there = %{name: name, path: path, display_path: "~/quay", remote: "github.com/#{key}"}
      send(peer, {:answer, %{folder: there, crumbs: [], places: [], entries: []}})
      render_async(view)
      assert has_element?(view, "#wizard-says", "Checkout ready on cedar")
      assert has_element?(view, "#wizard-summary [data-also=cedar]", "Ready")
      next(view)
      next(view)
      assert has_element?(view, "#wizard-place-cedar", "Checkout found at ~/quay")
      assert has_element?(view, "#wizard-tick-cedar[aria-checked=true]")
      view |> element("#wizard-tick-cedar") |> render_click()
      assert has_element?(view, "#wizard-tick-cedar[aria-checked=false]")
    end

    @tag spec: "ontic.web.project.req.set_up_from_form"
    test "the PM runs on the picked machine, which makes the only one", c do
      linked!("cedar")
      slug = slug!()
      view = c.conn |> open() |> team(slug, "work")
      here = Instances.name()
      assert has_element?(view, "#wizard-hosts input[value='#{here}'][checked]")
      assert_receive {:asked, peer, "GET", @projects, %{"slug" => ^slug}}, 2_000
      send(peer, {:answer, %{state: :can}})
      render_async(view)
      change(view, %{host: "cedar"}, ["host"])
      refute has_element?(view, "#wizard-place-cedar")
      next(view)
      assert_receive {:asked, peer, "POST", @projects, %{"slug" => ^slug, "pin" => nil}}
      refute project(slug).lead_agent_id
      assert has_element?(view, "#wizard-run [data-state=now]", "Starting #{slug} PM on cedar")
      there = %{slug: slug, name: slug, lead: %{slug: "plum-pm", name: "Plum PM"}}
      send(peer, {:answer, %{project: there}})
      assert_receive {:asked, peer, "POST", @projects <> "/lead", %{"take" => true}}
      pin = %{number: 1, machine: "cedar", at: "2026-12-20T10:00:00Z"}
      send(peer, {:answer, %{pin: pin}})
      {_path, flash} = assert_redirect(view, 5_000)
      assert flash["info"] =~ "Its PM runs on cedar."
      assert project(slug).lead_pin["machine"] == "cedar"
      refute project(slug).lead_agent_id
    end

    @tag spec: "ontic.web.project.req.set_up_from_form"
    test "the project stays when the PM did not start on the picked machine", c do
      linked!("cedar")
      slug = slug!()
      view = c.conn |> open() |> team(slug, "work")
      change(view, %{host: "cedar"}, ["host"])
      next(view)
      assert_receive {:asked, peer, "POST", @projects, %{"slug" => ^slug}}
      send(peer, :time_out)
      {path, flash} = assert_redirect(view, 5_000)
      assert path == "/projects/" <> slug
      assert flash["error"] =~ "its PM did not start on cedar. cedar did not answer in time."
      refute project(slug).lead_agent_id
    end

    @tag spec: "ontic.web.project.req.set_up_from_form"
    test "a machine of the other domain is locked", %{conn: conn} do
      linked!("cedar", [:work])
      view = conn |> open() |> team("Letters", "personal")
      assert has_element?(view, "#wizard-place-cedar", "Takes work projects only, so Letters")
      refute has_element?(view, "#wizard-tick-cedar")
      refute has_element?(view, "#wizard-hosts")
      refute_receive {:asked, _, _, _, _}, 500
    end

    @tag spec: "ontic.web.project.req.set_up_from_form"
    test "a folder on a linked machine starts there, also without a PM", c do
      linked!("cedar")
      view = open(c.conn)
      view |> element("#wizard-browse") |> render_click()
      view |> element("#folder-machine-cedar") |> render_click()
      folders = "/peer/v1/operator/folders"
      assert_receive {:asked, peer, "GET", ^folders, %{"path" => ""}}
      kites = %{name: "kites", path: "/home/other/kites", display_path: "~/kites", domain: "work"}
      home = %{name: "~", path: "/home/other", display_path: "~", domain: nil}
      crumb = %{name: "~", path: "/home/other"}
      list = %{folder: home, crumbs: [crumb], places: [crumb], entries: [kites], cut: false}
      send(peer, {:answer, list})
      render_async(view)
      view |> element("#folder-list [data-path='/home/other/kites']") |> render_click()
      view |> element("#folder-choose") |> render_click()
      refute has_element?(view, "#folder-sheet")
      assert has_element?(view, "#wizard-summary", "~/kites")
      assert has_element?(view, "#wizard-summary [data-instance=cedar]")

      next(view)
      slug = slug!()
      change(view, %{project: %{name: slug}}, ["project", "name"])
      next(view)
      change(view, %{pm: "none"}, ["pm"])
      assert_receive {:asked, peer, "GET", @projects, %{"folder" => "/home/other/kites"}}, 2_000
      send(peer, {:answer, %{state: :can}})
      render_async(view)
      assert has_element?(view, "#wizard-tick-cedar[aria-checked=true][disabled]")
      next(view)

      assert_receive {:asked, peer, "POST", @projects, asked}
      assert %{"slug" => ^slug, "folder" => "/home/other/kites", "no_pm" => true} = asked
      assert project(slug).workdir == nil
      send(peer, {:answer, %{project: %{slug: slug, name: slug, lead: nil}}})
      assert_redirect(view, "/projects/" <> slug, 5_000)
    end
  end

  describe "the folder picker" do
    @tag spec: "ontic.web.project.req.folder_picker"
    test "walks the folders, makes one and gives it to the wizard", c do
      repo!(c.own, "teapot", remote: "octocat/teapot")
      File.mkdir_p!(Path.join(c.own, "notes/2026"))
      File.mkdir_p!(Path.join(c.own, ".attic"))
      view = open(c.conn)
      change(view, %{mode: "new"}, ["mode"])
      view |> element("#wizard-browse-parent") |> render_click()
      render_async(view)
      row = &"#folder-list [data-path='#{Path.join(c.own, &1)}']"

      assert has_element?(view, "#folder-crumbs [aria-current=location]", "own")
      assert has_element?(view, row.("notes") <> "[aria-selected=false]")
      refute has_element?(view, row.(".attic"))
      # With one machine there is nothing to switch.
      refute has_element?(view, "#folder-machine")

      view |> element(row.("teapot")) |> render_click()
      assert has_element?(view, row.("teapot") <> "[aria-selected=true]")
      assert has_element?(view, "#folder-target", "Pick a folder outside the repo teapot.")
      assert has_element?(view, "#folder-choose[disabled]")

      view |> element("#folder-hidden") |> render_click()
      render_async(view)
      assert has_element?(view, row.(".attic"))
      view |> form("#folder-sift", %{q: "not"}) |> render_change()
      refute has_element?(view, row.("teapot"))
      assert has_element?(view, row.("notes") <> "[aria-selected=true]")

      view |> element(row.("notes") <> " button") |> render_click()
      render_async(view)
      assert has_element?(view, "#folder-crumbs [aria-current=location]", "notes")
      view |> element("#folder-up") |> render_click()
      render_async(view)
      assert has_element?(view, row.("notes") <> "[aria-selected=true]")

      view |> element("#folder-new") |> render_click()
      view |> form("#folder-make", %{name: "notes"}) |> render_submit()
      render_async(view)
      assert has_element?(view, "#folder-make", "notes is there already.")
      view |> form("#folder-make", %{name: "herbs"}) |> render_submit()
      render_async(view)
      render_async(view)
      assert File.dir?(Path.join(c.own, "herbs"))
      assert has_element?(view, row.("herbs") <> "[aria-selected=true]")
      assert has_element?(view, "#folder-target", "No Git repo · Personal")

      view |> element("#folder-choose") |> render_click()
      refute has_element?(view, "#folder-sheet")
      assert has_element?(view, "#wizard-parent", "herbs")
    end

    @tag spec: "ontic.web.project.req.folder_picker"
    test "a typed path opens, and the close leaves the field before the sheet", c do
      taken = repo!(c.own, "taken", remote: "octocat/taken")
      {:ok, _} = Projects.create(:owner, %{name: slug!(), domain: :personal, workdir: taken})
      view = open(c.conn)
      view |> element("#wizard-browse") |> render_click()
      render_async(view)
      assert has_element?(view, "#folder-choose[disabled]")
      assert has_element?(view, "#folder-target", "Pick a folder inside this one.")

      view |> element("#folder-type") |> render_click()
      view |> form("#folder-go", %{path: Path.join(c.own, "gone")}) |> render_submit()
      render_async(view)
      assert has_element?(view, "#folder-sheet", "That folder is not there")
      view |> form("#folder-go", %{path: c.own}) |> render_submit()
      render_async(view)
      refute has_element?(view, "#folder-go")
      assert has_element?(view, "#folder-crumbs [aria-current=location]", "own")
      view |> element("#folder-list [data-path='#{taken}']", "In Ontic") |> render_click()
      assert has_element?(view, "#folder-target", "taken is already in Ontic.")
      assert has_element?(view, "#folder-choose[disabled]")

      view |> element("#folder-type") |> render_click()
      view |> element("#folder-cancel") |> render_click()
      refute has_element?(view, "#folder-go")
      assert has_element?(view, "#folder-sheet")
      view |> element("#folder-cancel") |> render_click()
      refute has_element?(view, "#folder-sheet")
    end
  end
end
