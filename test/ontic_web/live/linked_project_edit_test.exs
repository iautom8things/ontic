Code.require_file("../../ontic/worktrees/fixtures.exs", __DIR__)

defmodule OnticWeb.LinkedProjectEditTest do
  # Edit, Archive, Restore and Reload of a project that only the linked machine annex has. What
  # annex answers comes from this machine's own code, asked for the domains its link serves.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.project.req.linked_edit"

  import Phoenix.LiveViewTest
  import Ontic.WorktreeFixtures

  alias Ontic.{FleetStub, Projects, Repo}
  alias Ontic.Fleet.Pins
  alias Ontic.Uploads
  alias OnticWeb.LinkedProjectEdit
  alias OnticWeb.Peer.ProjectController

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    %{project: project} = found = project!(repo!())

    {:ok, project} =
      Projects.update(:owner, project, %{name: "Harbour", description: "Ships and quays."})

    %{found | project: project}
  end

  defp annex!(project, opts \\ []) do
    test = self()
    domains = opts[:domains] || [:work, :personal]
    caps = opts[:caps] || ~w(project_edit)
    entry = %{"slug" => project.slug, "name" => "Harbour", "domain" => to_string(project.domain)}

    snapshot =
      Map.merge(FleetStub.snapshot(), %{
        "leads" => [entry |> Map.put("lead", nil) |> Map.merge(opts[:listed] || %{})],
        "capabilities" => Map.new(caps, &{&1, true})
      })

    FleetStub.online!("annex", snapshot, fn conn ->
      case {conn.method, String.split(conn.request_path, "/", trim: true)} do
        {"GET", ["peer", "v1", "projects", slug]} ->
          case Projects.get_by_slug(slug, as: :owner) do
            nil ->
              conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"error" => "no project"})

            p ->
              Req.Test.json(
                conn,
                Map.merge(
                  %{
                    "slug" => p.slug,
                    "name" => p.name,
                    "kind" => p.kind,
                    "domain" => p.domain,
                    "description" => p.description,
                    "archived" => p.archived_at != nil,
                    "workers" => [],
                    "boards" => []
                  },
                  opts[:entry] || %{}
                )
              )
          end

        {"GET", ["peer", "v1", "operator", "projects", slug, "edit"]} ->
          sent(conn, LinkedProjectEdit.answer(slug, domains))

        {"POST", ["peer", "v1", "operator", "projects", slug, "uploads"]} ->
          %{"name" => name} = Plug.Conn.fetch_query_params(conn).query_params
          if name =~ "slow", do: wait(test)

          conn
          |> Plug.Conn.assign(:peer_domains, domains)
          |> ProjectController.upload(%{"slug" => slug, "name" => name})

        {"POST", ["peer", "v1", "operator", "projects", slug, "edit"]} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          json = Jason.decode!(body)
          send(test, {:sent, json})
          sent(conn, LinkedProjectEdit.run(slug, json, domains))

        _other ->
          conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"error" => "not found"})
      end
    end)
  end

  defp wait(test) do
    send(test, {:taking, self()})

    receive do
      :go -> :ok
    after
      5_000 -> :ok
    end
  end

  defp sent(conn, {:ok, json}), do: Req.Test.json(conn, json)

  defp sent(conn, :none),
    do: conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"error" => "no such project"})

  defp sent(conn, {:error, why}),
    do: conn |> Plug.Conn.put_status(422) |> Req.Test.json(%{"error" => why})

  defp there!(conn, project, query \\ "") do
    {:ok, view, _html} = live(conn, "/instances/annex/projects/#{project.slug}#{query}")
    settle(view)
    view
  end

  # The project and its form, and the project again after an act.
  defp settle(view), do: for(_read <- 1..4, do: render_async(view))

  defp click(view, selector) do
    view |> element(selector) |> render_click()
    settle(view)
    view
  end

  defp type(view, fields) do
    view |> form("#project-form", project: fields) |> render_change()
    view
  end

  defp save(view, fields) do
    result = view |> form("#project-form", project: fields) |> render_submit()
    if is_binary(result), do: settle(view)
    view
  end

  test "Edit saves only what changed, and a new short name leads to its page", c do
    annex!(c.project)
    view = there!(c.conn, c.project)
    assert has_element?(view, "#remote-project-description", "Ships and quays.")
    click(view, "#remote-edit-project")

    # The same fields as here, without the machine the PM runs on.
    {:ok, own, _html} = live(c.conn, "/projects/#{c.project.slug}/edit")
    ids = &(&1 |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("#project-form [name]"))
    names = &(&1 |> ids.() |> LazyHTML.attribute("name") |> Enum.uniq())
    assert names.(view) == names.(own) -- ["pm_machine"]

    assert has_element?(view, "#project-form #project-name[value=Harbour]")
    assert has_element?(view, "#project-submit[disabled]")
    save(view, %{description: "Ships,\r\nquays and cranes.", kind: "program"})

    assert_received {:sent, %{"changes" => changes}}

    assert changes == %{
             "description" => %{"was" => "Ships and quays.", "now" => "Ships,\nquays and cranes."},
             "kind" => %{"was" => "unit", "now" => "program"}
           }

    refute has_element?(view, "#edit-project-sheet")
    assert has_element?(view, "#remote-project-description", "quays and cranes.")
    saved = Repo.reload!(c.project)
    assert %{kind: :program, description_source: :manual, name: "Harbour"} = saved
    assert saved.lead_agent_id == c.pm.id

    click(view, "#remote-edit-project")
    view |> form("#project-form", project: %{slug: "harbour-two"}) |> render_submit()
    assert_redirect(view, "/instances/annex/projects/harbour-two")
  end

  test "a field that changed there meanwhile is not overwritten, and the text stays", c do
    annex!(c.project)
    view = there!(c.conn, c.project, "?edit=true")
    {:ok, _} = Projects.update(:owner, c.project, %{name: "Old harbour", workdir: "/tmp/quay"})

    save(view, %{name: "New harbour"})
    assert has_element?(view, "#edit-project-stale", "Changed on annex meanwhile: Name.")
    assert has_element?(view, "#project-name[value='New harbour']")
    assert Repo.reload!(c.project).name == "Old harbour"

    click(view, "#edit-project-reload")
    assert has_element?(view, "#project-name[value='Old harbour']")
    save(view, %{name: "New harbour"})
    assert %{name: "New harbour", workdir: "/tmp/quay"} = Repo.reload!(c.project)
  end

  test "a refusal keeps the text, a close asks, and a project that is gone clears the page", c do
    {:ok, _} = Projects.create(:owner, %{name: "Port", slug: "port", domain: :work})
    annex!(c.project)
    view = there!(c.conn, c.project, "?edit=true")

    save(view, %{slug: "port"})
    assert has_element?(view, "#edit-project-error", "Another project has this short name.")
    assert has_element?(view, "#project-slug[value=port]")

    type(view, %{slug: "Port !"})
    assert has_element?(view, "#project-submit[disabled]")
    click(view, "#edit-project-close")
    assert has_element?(view, "#edit-project-leaving", "Close and lose your edit?")
    click(view, "#edit-project-stay")

    type(view, %{slug: c.project.slug, name: "Kept words"})
    {:ok, _} = Projects.update(:owner, c.project, %{slug: "moved-away"})
    save(view, %{name: "Kept words"})
    assert has_element?(view, "#remote-project-missing")
    refute has_element?(view, "#edit-project-sheet")
    refute has_element?(view, "#remote-project-more")
    refute render(view) =~ "Ships and quays."
  end

  test "Archive, Undo, Restore and Reload act there", c do
    annex!(c.project)
    view = there!(c.conn, c.project)
    click(view, "#remote-menu-archive")
    assert %{archived_at: %DateTime{}} = Repo.reload!(c.project)
    assert has_element?(view, "#remote-project-archived", "Archived")
    refute has_element?(view, "#remote-menu-archive")
    assert render(view) =~ "Archived Harbour."

    click(view, "#toast-info-undo")
    assert Repo.reload!(c.project).archived_at == nil
    refute has_element?(view, "#remote-project-archived")

    {:ok, _} = Projects.archive(:owner, c.project)
    click(view, "#remote-menu-reload")
    assert render(view) =~ "Reloaded."
    click(view, "#remote-head-restore")
    assert Repo.reload!(c.project).archived_at == nil
  end

  @tag spec: "ontic.web.project.req.linked_pin"
  test "one that is not pinned there can be pinned here", c do
    annex!(c.project, listed: %{"rail_pinned" => false})
    view = there!(c.conn, c.project)
    assert has_element?(view, "#remote-head-pin[aria-label='Pin to sidebar']")
    click(view, "#remote-head-pin")
    assert has_element?(view, "#remote-head-pin[aria-label='Unpin from sidebar']")
    assert Pins.pinned?({"annex", c.project.slug}, false)
  end

  @tag spec: "ontic.web.project.req.linked_pin"
  test "Pin and its Undo stay on this machine", c do
    annex!(c.project)
    key = {"annex", c.project.slug}
    view = there!(c.conn, c.project)
    assert has_element?(view, "#remote-head-pin[aria-label='Unpin from sidebar']")
    click(view, "#remote-head-pin")
    refute Pins.pinned?(key, true)
    assert has_element?(view, "#remote-head-pin[aria-label='Pin to sidebar']")
    click(view, "#toast-info-undo")
    assert Pins.pinned?(key, true)
    assert has_element?(view, "#remote-head-pin[aria-label='Unpin from sidebar']")

    :ok = Pins.pin(key, false)
    assert Pins.pinned?({"other", c.project.slug}, true)
    refute Pins.pinned?({"other", c.project.slug}, false)
    :ok = Pins.pin(key, false)

    assert has_element?(
             there!(c.conn, c.project),
             "#remote-head-pin[aria-label='Pin to sidebar']"
           )

    refute_received {:sent, _json}
  end

  describe "uploads" do
    @describetag spec: "ontic.web.project.req.linked_upload"

    # Each file by itself: the test's browser ends all files of one pick with the first.
    defp pick(view, name, content),
      do:
        view
        |> file_input("#upload-form", :transcript, [%{name: name, content: content}])
        |> render_upload(name)

    test "a file goes to that machine as it is, one after the other", c do
      annex!(c.project, caps: ~w(project_edit project_uploads))
      view = there!(c.conn, c.project)
      assert has_element?(view, "#remote-menu-upload")
      talk = "WEBVTT\n\n" <> String.duplicate("00:00.000 --> 00:01.000\nTide talk\n", 5_000)
      pick(view, "slow talk.vtt", talk)
      assert_receive {:taking, there}, 5_000
      pick(view, "deck.pdf", <<"%PDF-1.4", 0, 255>>)
      assert view |> element("#uploads") |> render() =~ "Sending to annex"
      assert Uploads.list(c.project) == []

      send(there, :go)
      settle(view)
      refute has_element?(view, "#uploads")
      assert render(view) =~ "Uploaded deck.pdf. Ontic can&#39;t read this kind of file"

      assert [%{name: "deck.pdf"}, %{name: "slow talk.vtt", path: path}] =
               Uploads.list(c.project)

      assert File.read!(path) == talk
    end

    test "one taken back on its way is not saved, and the next one goes", c do
      annex!(c.project, caps: ~w(project_edit project_uploads))
      view = there!(c.conn, c.project)
      pick(view, "slow.vtt", "a")
      assert_receive {:taking, _there}, 5_000
      pick(view, "notes.md", "b")
      view |> element("button[aria-label='Remove slow.vtt']") |> render_click()
      settle(view)
      refute has_element?(view, "#uploads")
      assert [%{name: "notes.md"}] = Uploads.list(c.project)
    end

    test "an older Ontic takes none and is named", c do
      annex!(c.project)
      FleetStub.older!("annex")
      view = there!(c.conn, c.project)
      pick(view, "a.md", "a")
      settle(view)
      assert render(view) =~ "annex runs an older Ontic, so it takes no files from here."
      assert Uploads.list(c.project) == []
    end
  end

  test "an older Ontic is named, and nothing is sent to it", c do
    annex!(c.project, caps: [])
    FleetStub.older!("annex")
    view = there!(c.conn, c.project, "?edit=true")
    assert has_element?(view, "#edit-project-error", "annex runs an older Ontic")
    click(view, "#remote-menu-archive")

    assert render(view) =~
             "annex runs an older Ontic, so its projects cannot be changed from here."

    assert Repo.reload!(c.project).archived_at == nil
    refute_received {:sent, _json}
  end

  test "a project that is only shared has Reload alone", c do
    annex!(c.project, entry: %{"shared" => true, "description" => nil})
    view = there!(c.conn, c.project, "?edit=true")
    assert has_element?(view, "#remote-menu-reload")

    for id <- ~w(edit-project-sheet remote-edit-project remote-menu-archive),
        do: refute(has_element?(view, "##{id}"))
  end

  test "a link for one domain reads and changes nothing of the other one", c do
    slug = c.project.slug
    both = [:work, :personal]
    only = [:personal]
    other = project!(repo!("other"), domain: :work)
    {:ok, _} = Projects.update(:owner, other.project, %{name: "Secret works"})
    {:ok, _} = Ontic.Agents.update(:owner, other.pm, %{name: "Secret PM"}, other.pm.version)

    {:ok, project} =
      Projects.update(:owner, c.project, %{
        parent_id: other.project.id,
        lead_agent_id: other.pm.id
      })

    assert LinkedProjectEdit.answer(slug, [:work]) == :none
    assert LinkedProjectEdit.run(slug, %{"archive" => true}, [:work]) == :none
    assert LinkedProjectEdit.run(slug, %{"changes" => %{}}, [:work]) == :none

    assert {:ok, %{"project" => %{"parent_id" => parent}}} = LinkedProjectEdit.answer(slug, both)
    assert parent == other.project.id

    {:ok, json} = LinkedProjectEdit.answer(slug, only)
    assert %{"parent_id" => "", "lead_agent_id" => ""} = json["project"]
    assert json["domains"] == ["personal"]
    text = Jason.encode!(json)

    for word <- ["Secret", other.project.id, other.pm.id, other.project.workdir],
        do: refute(text =~ word)

    change = fn field, was, now ->
      LinkedProjectEdit.run(slug, %{"changes" => %{field => %{"was" => was, "now" => now}}}, only)
    end

    assert {:ok, _json} = change.("name", "Harbour", "Quay")
    assert {:error, _gone} = change.("parent_id", "", other.project.id)
    assert {:error, _gone} = change.("lead_agent_id", "", other.pm.id)
    assert {:error, "Your machine's link" <> _} = change.("domain", "personal", "work")

    assert {:error, "This folder cannot be used" <> _} =
             change.("workdir", project.workdir, other.project.workdir)

    assert {:error, "That short name cannot" <> _} = change.("slug", slug, other.project.slug)
    assert {:error, "This machine does not know all" <> _} = change.("autonomy", "", "x")

    kept = Repo.reload!(project)
    assert kept.name == "Quay"

    assert {kept.parent_id, kept.lead_agent_id, kept.workdir, kept.domain, kept.slug} ==
             {other.project.id, other.pm.id, project.workdir, :personal, slug}
  end

  # More ways a Mac names the vault and what is around it.
  defp other_paths(vault) do
    {:ok, real} = Ontic.Files.realpath(vault)

    if match?({:unix, :darwin}, :os.type()) do
      %{major_device: device, inode: inode} = File.stat!(Path.join(vault, "daily"))

      for(
        top <- ~w(/System/Volumes/Data /.nofollow),
        to <- [real, Path.dirname(real)],
        do: top <> to
      ) ++
        [
          String.replace_suffix(vault, "vault", "VAULT"),
          "/System/Volumes/Data",
          "/System/Volumes",
          "/.nofollow",
          "/.vol/#{device}/#{inode}"
        ]
    else
      []
    end
  end

  test "a link for one domain cannot set the working folder to the vault or around it", c do
    root = Path.join(File.cwd!(), ".linked-vault-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)
    vault = Path.join(root, "notes/vault")
    beside = Path.join(root, "notes/vault-tools")
    for dir <- [Path.join(vault, "daily"), beside], do: File.mkdir_p!(dir)
    link = Path.join(root, "link")
    File.ln_s!(vault, link)
    env = Ontic.Env.get(Ontic.Paths, [])
    Ontic.TestEnv.put(Ontic.Paths, Keyword.put(env, :vault, vault))
    rules = [{root, :personal}]
    Ontic.TestEnv.put(Ontic.Repos, roots: [root], domain_rules: rules, work_owners: [])

    save = fn folder, domains ->
      was = Repo.reload!(c.project).workdir
      changes = %{"workdir" => %{"was" => was, "now" => folder}}
      LinkedProjectEdit.run(c.project.slug, %{"changes" => changes}, domains)
    end

    for folder <- [
          vault,
          Path.join(vault, "daily"),
          Path.join(vault, "not-made-yet"),
          Path.join(root, "notes"),
          "/",
          link,
          Path.join(link, "not-made-yet"),
          Path.join(beside, "../vault")
          | other_paths(vault)
        ] do
      assert {:error, "This folder cannot be used" <> _} = save.(folder, [:personal])
      assert Repo.reload!(c.project).workdir == c.project.workdir
    end

    assert {:ok, %{"project" => %{"workdir" => ^beside}}} = save.(beside, [:personal])
    assert {:ok, %{"project" => %{"workdir" => ^vault}}} = save.(vault, [:work, :personal])
  end

  test "a link for one domain sets a working folder that is known to be of it alone", c do
    root = Path.join(File.cwd!(), ".linked-edit-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)

    for dir <- ~w(own/quay own/mixed/work work/dock plain/own),
        do: File.mkdir_p!(Path.join(root, dir))

    File.ln_s!(Path.join(root, "plain"), Path.join(root, "own/link"))

    rules =
      for {dir, of} <- [
            {"own", :personal},
            {"plain/own", :personal},
            {"own/mixed/work", :work},
            {"own/soon", :work},
            {"work", :work}
          ],
          do: {Path.join(root, dir), of}

    Ontic.TestEnv.put(Ontic.Repos, roots: [root], domain_rules: rules, work_owners: [])

    save = fn folder, domains ->
      was = Repo.reload!(c.project).workdir
      changes = %{"workdir" => %{"was" => was, "now" => folder}}
      LinkedProjectEdit.run(c.project.slug, %{"changes" => changes}, domains)
    end

    held = %{name: c.project.slug <> " held", slug: c.project.slug <> "-held", domain: :work}
    {:ok, _} = Projects.create(:owner, Map.put(held, :workdir, Path.join(root, "own/held")))

    said =
      for dir <-
            ~w(plain work/dock own/mixed own/MIXED own/mixed/WORK own/link gone own/soon own/soon/er own/held/in own/link/gone own/.ssh) do
        assert {dir, {:error, why}} = {dir, save.(Path.join(root, dir), [:personal])}
        assert Repo.reload!(c.project).workdir == c.project.workdir, dir
        why
      end

    assert [words] = Enum.uniq(said)
    assert words =~ "on the machine itself"

    # One that is not there yet, in a folder of its own.
    later = Path.join(root, "own/later/on")
    assert {:ok, %{"project" => %{"workdir" => ^later}}} = save.(later, [:personal])

    # By a rule, by a project of its own, and any folder over a link for both.
    quay = Path.join(root, "own/quay")
    assert {:ok, %{"project" => %{"workdir" => ^quay}}} = save.(quay, [:personal])
    shared = project!(repo!("shared")).project.workdir
    assert {:ok, %{"project" => %{"workdir" => ^shared}}} = save.(shared, [:personal])
    plain = Path.join(root, "plain")
    assert {:ok, %{"project" => %{"workdir" => ^plain}}} = save.(plain, [:work, :personal])
  end

  test "a link for one domain takes the checkout of a repo that is of its domain alone", c do
    root = Path.join(File.cwd!(), ".linked-twin-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)
    [own, work, found] = for dir <- ~w(own/twin work/twin found), do: Path.join(root, dir)
    for dir <- [own, work, found], do: File.mkdir_p!(dir)
    rules = for {dir, of} <- [{"own", :personal}, {"work", :work}], do: {Path.join(root, dir), of}

    Ontic.TestEnv.put(Ontic.Repos, roots: [root], domain_rules: rules, work_owners: ["northwind"])

    # The catalog calls a repo personal when one of its checkouts is.
    for {path, others, owner} <- [{own, [work], "northwind"}, {found, [], "someone"}] do
      :ok =
        Ontic.Repos.Catalog.put_for_test(%{
          repo_key: "#{owner}/twin-#{System.unique_integer([:positive])}",
          remote_owner: owner,
          basename: "twin",
          display_name: "twin",
          path: path,
          alternate_paths: others,
          domain: :personal,
          domain_source: :domain_rule
        })
    end

    save = fn folder ->
      was = Repo.reload!(c.project).workdir
      changes = %{"workdir" => %{"was" => was, "now" => folder}}
      LinkedProjectEdit.run(c.project.slug, %{"changes" => changes}, [:personal])
    end

    assert {:error, "This folder cannot be used" <> _} = save.(work)

    for path <- [own, found],
        do: assert({:ok, %{"project" => %{"workdir" => ^path}}} = save.(path))
  end
end
