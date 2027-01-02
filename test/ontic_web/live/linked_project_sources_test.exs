Code.require_file("../../ontic/backfill/backfill_helper.exs", __DIR__)

defmodule OnticWeb.LinkedProjectSourcesTest do
  # The sources, their files, the archive and the accounts of a project that only the linked
  # machine annex has. What annex answers comes from this machine's own code, asked for the
  # domains its link serves.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.project.req.linked_sources"

  import Ontic.BackfillHelper
  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, Ledger, Ontology, Paths, People, Projects, Repo}
  alias Ontic.Ontology.Source
  alias OnticWeb.{LinkedAccounts, LinkedArchive, LinkedSources}

  @uuid "4f1d2c3a-9e8b-4a7c-b6d5-1e2f3a4b5c6d"

  setup :register_and_log_in_owner

  setup do
    Ontic.ToolsHelpers.clean_secrets(%{})
    FleetStub.use_stub!()
    root = Ontic.TestTmp.dir!("linked-sources")
    env = Ontic.Env.get(Ontic.Paths, [])
    env = Keyword.merge(env, state: Path.join(root, "state"), vault: Path.join(root, "vault"))
    Ontic.TestEnv.put(Ontic.Paths, Keyword.put(env, :downloads, Path.join(root, "downloads")))
    for dir <- [Paths.vault_dir(), Paths.downloads_dir()], do: File.mkdir_p!(dir)
    %{work: project!("Harbour", :work, root), home: project!("Garden", :personal, root)}
  end

  defp project!(name, domain, root) do
    name = "#{name} #{System.unique_integer([:positive])}"
    slug = name |> String.downcase() |> String.replace(" ", "-")
    workdir = Path.join([root, "code", slug])
    File.mkdir_p!(workdir)
    fields = %{name: name, slug: slug, domain: domain, workdir: workdir}
    {:ok, project} = Projects.create(:owner, fields)
    project
  end

  defp source!(project, fields) do
    {:ok, {_change, source}} =
      Ledger.transact({:system, :fixture}, "A source for the test", fn _change ->
        source = struct!(%Source{project_id: project.id, observed_at: DateTime.utc_now()}, fields)
        {:ok, Repo.insert!(%{source | locator_key: Source.locator_key(source.locator)})}
      end)

    source
  end

  defp file!(project, name, content, more \\ %{}) do
    path = Path.join(project.workdir, name)
    File.write!(path, content)
    at!(project, path, more)
  end

  defp at!(project, path, more \\ %{}) do
    locator = Map.put(more, "path", path)
    source!(project, kind: :artifact, title: Path.basename(path), locator: locator)
  end

  defp annex!(project, opts \\ []) do
    test = self()
    domains = opts[:domains] || [project.domain]
    caps = opts[:caps] || ~w(project_sources project_archive project_accounts)
    entry = %{"slug" => project.slug, "name" => "Harbour", "domain" => to_string(project.domain)}
    entry = Map.merge(entry, opts[:entry] || %{})

    snapshot =
      Map.merge(FleetStub.snapshot(), %{
        "leads" => [Map.put(entry, "lead", nil)],
        "capabilities" => Map.new(caps, &{&1, true})
      })

    its = "/peer/v1/operator/projects/#{project.slug}/"

    FleetStub.online!("annex", snapshot, fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      part = String.replace_prefix(conn.request_path, its, "")
      send(test, {conn.method, part})

      case {conn.method, part} do
        {"GET", "/peer/v1/projects/" <> _slug} ->
          Req.Test.json(conn, Map.merge(entry, %{"workers" => [], "boards" => []}))

        {"GET", "sources"} ->
          sent(conn, LinkedSources.answer(project.slug, conn.query_params, domains))

        {"GET", "sources/" <> id} ->
          case LinkedSources.file(project.slug, id, domains) do
            {:ok, file} ->
              OnticWeb.Peer.Piece.send_piece(conn, conn.query_params, file.path, "x/y")

            other ->
              sent(conn, other)
          end

        {"GET", "archive"} ->
          sent(conn, LinkedArchive.answer(project.slug, conn.query_params, domains))

        {"GET", "accounts"} ->
          sent(conn, LinkedAccounts.answer(project.slug, domains))

        {"POST", "accounts"} ->
          with {:ok, said} <- LinkedAccounts.run(project.slug, Jason.decode!(body), domains) do
            {:ok, %{"said" => said}}
          end
          |> then(&sent(conn, &1))

        _other ->
          sent(conn, :none)
      end
    end)
  end

  defp sent(conn, {:ok, json}), do: Req.Test.json(conn, json)

  defp sent(conn, {:error, why}),
    do: conn |> Plug.Conn.put_status(422) |> Req.Test.json(%{"error" => why})

  defp sent(conn, :none),
    do: conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"error" => "not there"})

  defp settle(view), do: for(_read <- 1..4, do: render_async(view, 5_000))

  defp there!(conn, project, rest \\ "") do
    {:ok, view, _html} = live(conn, "/instances/annex/projects/#{project.slug}#{rest}")
    settle(view)
    view
  end

  test "Overview lists the sources, and a file opens as it does on that machine", c do
    notes = file!(c.work, "tide.txt", "High at six & low at noon", %{"offset" => 5})
    url = "https://example.atlassian.net/browse/HAR-1"
    issue = source!(c.work, kind: :jira_issue, locator: %{"key" => "HAR-1"}, url: url)
    annex!(c.work)
    view = there!(c.conn, c.work)
    assert has_element?(view, "#source-row-#{notes.id}", "tide.txt")
    assert has_element?(view, "#source-open-#{issue.id}[href='#{url}']")
    refute render(view) =~ c.work.workdir

    # Once for each time that Overview opens, not with every change there.
    assert_received {"GET", "sources"}
    send(view.pid, :read_linked_project)
    settle(view)
    refute_received {"GET", "sources"}

    [href] =
      view
      |> element("#source-open-#{notes.id}")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("href")

    assert href =~ "?name=tide.txt&at=5#o-5"
    [asked, _anchor] = String.split(href, "#")
    there = get(c.conn, asked)
    here = get(c.conn, "/files/#{notes.id}")
    assert response(there, 200) == response(here, 200)
    assert response(there, 200) =~ "low at noon"

    for name <- ~w(content-type content-disposition content-security-policy) do
      assert get_resp_header(there, name) == get_resp_header(here, name)
    end

    gone = String.replace(asked, notes.id, Ecto.UUID.generate())
    assert response(get(c.conn, gone), 404) == "Not found"
  end

  test "a file that is too large for the link stays there, and says so", c do
    most = Ontic.Files.page_bytes()
    large = file!(c.work, "tides.csv", String.duplicate("6", most + 1))
    whole = file!(c.work, "gates.csv", String.duplicate("6", most))
    annex!(c.work)
    at = "/instances/annex/projects/#{c.work.slug}/files/"

    assert response(get(c.conn, at <> large.id <> "?name=tides.csv"), 413) ==
             "tides.csv is over 16 MB. Open it on annex."

    # One piece of it came, and no more.
    assert_received {"GET", "sources/" <> _}
    refute_received {"GET", "sources/" <> _}
    assert response(get(c.conn, at <> whole.id <> "?name=gates.csv"), 200) =~ "666"
  end

  test "a link for one domain gets no source and no file of the other one", c do
    ours = file!(c.home, "seeds.txt", "Beans")
    theirs = file!(c.work, "tide.txt", "High at six")

    # The personal project cites a work source, which its own page here shows.
    {:ok, node} =
      Ontology.create_node(:owner, %{
        kind: "note",
        name: "Tide",
        project_id: c.home.id,
        domain: :personal
      })

    {:ok, %{fact: fact}} =
      Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: "note",
        value: "six",
        project_id: c.home.id
      })

    Ledger.transact({:system, :fixture}, "A citation for the test", fn _change ->
      {:ok, Repo.insert!(%Ontic.Ontology.FactSource{fact_id: fact.id, source_id: theirs.id})}
    end)

    ids = fn domains ->
      {:ok, json} = LinkedSources.answer(c.home.slug, %{}, domains)
      {Enum.sort(Enum.map(json["rows"], & &1["id"])), json["total"]}
    end

    assert ids.([:personal]) == {[ours.id], 1}
    assert ids.([:work, :personal]) == {Enum.sort([ours.id, theirs.id]), 2}
    assert LinkedSources.answer(c.home.slug, %{}, [:work]) == :none
    assert LinkedSources.file(c.home.slug, theirs.id, [:personal]) == :none
    assert {:ok, %{name: "seeds.txt"}} = LinkedSources.file(c.home.slug, ours.id, [:personal])
    assert LinkedSources.file(c.home.slug, "../x", [:personal]) == :none
  end

  test "a link gets files of the project's own folders and uploads alone, and no secrets", c do
    both = [:work, :personal]
    note = Path.join(Paths.vault_dir(), "note.txt")
    File.write!(note, "Mooring fees")
    vault = at!(c.work, note)
    ours = file!(c.work, "tide.txt", "High at six")
    env = file!(c.work, ".env", "KEY=1")
    template = file!(c.work, ".env.example", "KEY=")

    # A plain name that leads to a secret, a secret name that leads to a plain file, and a way out.
    [plain, named, out] =
      for {name, to} <- [{"notes.txt", ".env"}, {"id_rsa", "tide.txt"}, {"out.txt", note}] do
        path = Path.join(c.work.workdir, name)
        File.ln_s!(if(to == note, do: note, else: Path.join(c.work.workdir, to)), path)
        at!(c.work, path)
      end

    upload = fn project, name ->
      path = Path.join(Paths.downloads_dir(), name)
      File.write!(path, "Minutes")
      {:ok, stored} = Ontic.Uploads.store(:owner, project, path, name)
      stored
    end

    stored = upload.(c.work, "minutes.txt").source
    stored_env = upload.(c.work, ".env").source
    # A source of the work project at the upload of the personal one.
    other = at!(c.work, upload.(c.home, "beans.txt").upload.path)

    file = &LinkedSources.file(c.work.slug, &1.id, &2)

    for domains <- [[:work], both] do
      for source <- [ours, template, stored], do: assert({:ok, _file} = file.(source, domains))

      for source <- [env, plain, named, stored_env, other],
          do: assert(file.(source, domains) == :none)
    end

    for source <- [vault, out] do
      assert file.(source, [:work]) == :none
      assert {:ok, %{name: "note.txt"}} = file.(source, both)
    end

    opens = fn domains ->
      {:ok, json} = LinkedSources.answer(c.work.slug, %{}, domains)
      for %{"id" => id, "open" => [_ | _]} <- json["rows"], do: id
    end

    assert ours.id in opens.([:work])
    refute vault.id in opens.([:work])
    assert vault.id in opens.(both)
    assert stored.id in opens.(both)
    for source <- [env, stored_env], do: refute(source.id in opens.(both))
  end

  test "the archive reads there as it does on that machine, page by page", c do
    long = String.duplicate("The tide table is long. ", 100)

    records =
      for n <- 1..230 do
        case n do
          200 -> record(n, "Look for this one", uuid: @uuid)
          2 -> record(n, long)
          _ -> record(n, "Message #{n}")
        end
      end

    archive!(c.work, records, "harbour-a.jsonl")
    archive = Ontic.Archive.for_project(c.work)
    annex!(c.work)
    view = there!(c.conn, c.work, "/archive")
    {:ok, here, _html} = live(c.conn, "/projects/#{c.work.slug}/archive")
    settle(here)

    text = fn view ->
      view
      |> element("#archive-reader")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
    end

    assert text.(view) == text.(here)
    assert has_element?(view, "#archive-record", "harbour-a.jsonl")
    refute render(view) =~ Path.dirname(hd(archive.files).path)
    assert has_element?(view, "#page-head h1 + p", "Read only, on annex.")
    # Where an archive came from is a setting of the machine that has it.
    refute has_element?(view, "#archive-record", "From")

    refute has_element?(view, "#archive-records", "Message 150")
    view |> element("#archive-more") |> render_click()
    settle(view)
    assert has_element?(view, "#archive-records", "Message 150")

    folded = view |> element("#archive-records button", "Show full message")
    render_click(folded)
    settle(view)
    assert has_element?(view, "#archive-records button", "Show less")

    render_hook(view, "jump", %{"uuid" => @uuid})
    settle(view)
    assert has_element?(view, "#r-" <> @uuid, "Look for this one")
    refute has_element?(view, "#archive-records", "Message 150")

    render_hook(view, "jump", %{"uuid" => Ecto.UUID.generate()})
    settle(view)
    assert render(view) =~ "That message is not in this archive."

    File.rm!(hd(archive.files).path)
    gone = there!(c.conn, c.work, "/archive")
    assert has_element?(gone, "#archive-read-error", "harbour-a.jsonl is missing")
  end

  test "a project without an archive says so", c do
    annex!(c.work)

    assert has_element?(
             there!(c.conn, c.work, "/archive"),
             "#archive-empty",
             "No archive imported yet."
           )
  end

  # A Slack id has at least nine characters.
  defp seen_in!(name, projects) do
    number = System.unique_integer([:positive]) |> to_string() |> String.pad_leading(6, "0")
    raw = name <> number

    {:ok, {_change, account}} =
      Ledger.transact({:system, :test}, "Observed #{raw}", fn _change ->
        {:ok, People.observe_slack!(raw, ~U[2026-12-01 09:00:00.000000Z])}
      end)

    for project <- projects do
      ts = "#{System.unique_integer([:positive])}.1"
      locator = %{"channel" => "C0ACC00001", "ts" => ts}
      source!(project, kind: :slack_message, locator: locator, author_account_id: account.id)
    end

    account
  end

  @tag spec: "ontic.web.project.req.linked_accounts"
  test "Accounts links an account to a person there, or to a new one", c do
    ada = seen_in!("U0ADA", [c.work])
    ben = seen_in!("U0BEN", [c.work])

    {:ok, zuri} =
      Ontology.create_node(:owner, %{kind: :person, name: "Zuri Yale", project_id: c.work.id})

    annex!(c.work)
    view = there!(c.conn, c.work, "?tab=accounts")
    {:ok, here, _html} = live(c.conn, "/projects/#{c.work.slug}?tab=accounts")
    settle(here)
    assert has_element?(view, "#account-#{ada.id}", ada.external_id)

    text =
      &(&1
        |> element("#project-accounts")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.text())

    assert text.(view) == text.(here)

    render_click(view, "ppl-link", %{"account" => ada.id, "person" => zuri.id})
    settle(view)
    assert has_element?(view, "#person-accounts-#{zuri.id}", "Zuri Yale")
    assert Repo.reload!(ada).node_id == zuri.id

    render_click(view, "ppl-new", %{"account" => ben.id})
    view |> form("#new-person-form", person: %{name: "Ben Quill"}) |> render_submit()
    settle(view)
    assert render(view) =~ "to Ben Quill."
    assert has_element?(view, "#accounts-all-linked")
  end

  @tag spec: "ontic.web.project.req.linked_accounts"
  test "a link for one domain reads no word about the other one in Accounts", c do
    both = seen_in!("U0BOTH", [c.work, c.home])
    link = %{"account" => both.id, "name" => "Ada"}

    assert LinkedAccounts.run(c.work.slug, link, [:work]) ==
             {:error, "This account can only be linked on its own machine."}

    assert {:error, words} = LinkedAccounts.run(c.work.slug, link, [:work, :personal])
    assert words =~ "both work and personal"
    assert LinkedAccounts.run(c.work.slug, link, [:personal]) == :none
    assert LinkedAccounts.answer(c.work.slug, [:personal]) == :none

    # Only a person that the tab offers.
    {:ok, other} =
      Ontology.create_node(:owner, %{kind: :person, name: "Else", project_id: c.home.id})

    ada = seen_in!("U0ADA", [c.work])
    pick = %{"account" => ada.id, "person" => other.id}

    assert {:error, "That person is no longer" <> _} =
             LinkedAccounts.run(c.work.slug, pick, [:work])
  end

  test "an older Ontic is named, and a shared project asks nothing", c do
    annex!(c.work, caps: [])
    FleetStub.older!("annex")
    view = there!(c.conn, c.work)
    older = "annex runs an older Ontic, so its sources are not shown. Update it there."
    assert has_element?(view, "#linked-sources-silent", older)
    view = there!(c.conn, c.work, "?tab=accounts")
    assert has_element?(view, "#linked-accounts-silent", "annex runs an older Ontic")
    assert has_element?(there!(c.conn, c.work, "/archive"), "#archive-read-error", "older Ontic")
  end

  test "a project that is only shared shows none of it", c do
    annex!(c.work, entry: %{"shared" => true})
    view = there!(c.conn, c.work)
    refute has_element?(view, "#sec-sources")
    refute has_element?(view, "#tab-accounts")
    refute_received {"GET", "sources"}
  end
end
