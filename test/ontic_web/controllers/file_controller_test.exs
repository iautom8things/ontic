defmodule OnticWeb.FileControllerTest do
  # /files/:source_id through the browser endpoint.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  alias Ontic.{Files, Ledger, Ontology, Paths, Projects, Repo, Uploads}
  alias Ontic.Ontology.Source
  alias OnticWeb.FileController

  @key "ops-key-bytes-7f3c"
  @offset 1840

  setup do
    Ontology.Seeds.run!()
    root = Ontic.TestTmp.dir!("file-ctrl-paths")

    Ontic.TestEnv.put(Ontic.Paths,
      lib: Path.join(root, "lib"),
      state: Path.join(root, "state"),
      config: Path.join(root, "config"),
      logs: Path.join(root, "logs"),
      downloads: Path.join(root, "downloads"),
      vault: Path.join(root, "vault")
    )

    triage = Projects.get_by_slug("triage", as: :owner)

    vault = Paths.vault_dir()
    File.mkdir_p!(Path.join(vault, "field-notes"))
    File.mkdir_p!(Paths.config_dir())
    key = Path.join(Paths.config_dir(), "ops.key")
    File.write!(key, @key)
    html = Path.join(vault, "field-notes/triage.html")
    File.write!(html, "<h1>Triage</h1><script>document.title = 'ran'</script>")
    link = Path.join(vault, "link.txt")
    File.rm(link)
    File.ln_s!(key, link)

    on_exit(fn ->
      File.rm(key)
      File.rm(link)
      File.rm(html)
    end)

    %{triage: triage, key: key, html: html, link: link, vault: vault}
  end

  defp artifact!(project, path) do
    locator = %{"path" => path}

    {:ok, {_change, source}} =
      Ledger.transact({:system, :fixture}, "artifact source", fn _change ->
        {:ok,
         Repo.insert!(%Source{
           kind: :artifact,
           locator: locator,
           locator_key: Source.locator_key(locator),
           title: Path.basename(path),
           observed_at: DateTime.utc_now(),
           project_id: project.id
         })}
      end)

    source
  end

  defp upload!(project, name, content) do
    tmp = Path.join(Ontic.TestTmp.dir!("files-upload"), name)
    File.write!(tmp, content)
    {:ok, %{source: source, upload: upload}} = Uploads.store(:owner, project, tmp, name)
    %{source: source, upload: upload}
  end

  defp counts do
    for table <- ~w(changes sources uploads facts), into: %{} do
      {table, Repo.query!("SELECT count(*) FROM #{table}").rows |> hd() |> hd()}
    end
  end

  setup :register_and_log_in_owner

  @tag spec: "ontic.web.project.req.files_allowlist"
  test "only a real path inside the vault, uploads or a repo is served", ctx do
    served = artifact!(ctx.triage, ctx.html)

    refused = [
      artifact!(ctx.triage, ctx.key),
      artifact!(ctx.triage, Path.join(ctx.vault, "../config/ops.key")),
      artifact!(ctx.triage, ctx.link)
    ]

    assert ctx.conn |> get(~p"/files/#{served.id}") |> response(200) =~ "<h1>Triage</h1>"

    for source <- refused do
      body = ctx.conn |> get(~p"/files/#{source.id}") |> response(404)
      refute body =~ @key
    end

    for id <- [Ecto.UUID.generate(), "not-a-uuid"] do
      refute ctx.conn |> get("/files/#{id}") |> response(404) =~ @key
    end

    repo = Ontic.TestTmp.dir!("triage-repo")
    readme = Path.join(repo, "README.md")
    notes = Path.join(repo, "NOTES.md")
    File.write!(readme, "Support triage repo")
    File.write!(notes, "Support triage notes")
    {:ok, _} = Projects.update(:owner, ctx.triage, %{workdir: repo})

    {:ok, other} =
      Projects.create(:owner, %{name: "Vendor audit", slug: "vendor-audit", domain: :work})

    assert ctx.conn |> get(~p"/files/#{artifact!(ctx.triage, readme).id}") |> response(200) =~
             "Support triage repo"

    assert ctx.conn |> get(~p"/files/#{artifact!(other, notes).id}") |> response(404) ==
             "Not found"
  end

  @tag spec: "ontic.web.project.req.files_login_read_only"
  test "no session redirects to sign-in, writes are refused, and the agent endpoint has no /files",
       ctx do
    %{source: source, upload: upload} =
      upload!(ctx.triage, "teams-2026-11-18.vtt", "WEBVTT\n\nZack: poller every 45 seconds\n")

    stat = File.stat!(upload.path)
    before = counts()

    anon = build_conn() |> get(~p"/files/#{source.id}")
    assert redirected_to(anon) =~ "/log"
    refute anon.resp_body =~ "poller"

    for method <- [:post, :delete, :put] do
      refused = dispatch(ctx.conn, OnticWeb.Endpoint, method, "/files/#{source.id}", nil)
      assert refused.status == 404
      refute refused.resp_body =~ "poller"
    end

    head = ctx.conn |> head(~p"/files/#{source.id}")
    assert head.status == 200
    assert head.resp_body == ""

    agent =
      build_conn()
      |> put_req_header("authorization", "Bearer ops-key-for-tests")
      |> dispatch(OnticWeb.AgentEndpoint, :get, "/files/#{source.id}", nil)

    assert agent.status == 404
    refute agent.resp_body =~ "poller"

    assert File.stat!(upload.path) == stat
    assert counts() == before
  end

  @tag spec: "ontic.web.project.req.files_sandbox"
  test "a file over 16 MB downloads from disk instead of rendering", ctx do
    big = :binary.copy("a", 16_000_001)
    %{source: source} = upload!(ctx.triage, "allhands.vtt", big)
    conn = get(ctx.conn, ~p"/files/#{source.id}")

    assert response(conn, 200) == big
    assert get_resp_header(conn, "content-type") == ["application/octet-stream; charset=utf-8"]
    assert [~s(attachment; filename="allhands.vtt") <> _] = disposition(conn)

    assert get_resp_header(conn, "content-security-policy") == [
             "sandbox; frame-ancestors 'self'"
           ]
  end

  @tag spec: "ontic.web.project.req.files_sandbox"
  test "every response is sandboxed, text is escaped, HTML is HTML, and Open lands at the cited offset",
       ctx do
    %{source: notes} = upload!(ctx.triage, "notes.txt", "<script>alert(1)</script>")
    html = artifact!(ctx.triage, ctx.html)

    lead = "WEBVTT\n\n" <> String.duplicate("00:00.000 --> 00:01.000\nFiller line\n", 60)
    lead = binary_part(lead, 0, @offset)

    %{upload: vtt} =
      upload!(
        ctx.triage,
        "teams-2026-11-18.vtt",
        lead <> "Zuri: the poller runs every 45 seconds\n"
      )

    {:ok, %{fact: fact}} =
      Ontology.assert({:system, :fixture}, %{
        subject_id: ctx.triage.node_id,
        predicate: "note",
        value: "Polls every 45 seconds",
        project_id: ctx.triage.id,
        sources: [
          %{kind: :upload, locator: %{upload_id: vtt.id, offset: @offset}, title: vtt.name}
        ]
      })

    {:ok, %{sources: [%{source: cited}]}} = Ontology.explain(fact.id, as: :owner)
    open = Files.href(cited)
    assert open == "/files/#{cited.id}#o-#{@offset}"

    text = ctx.conn |> get(~p"/files/#{notes.id}")
    assert get_resp_header(text, "content-security-policy") == ["sandbox; frame-ancestors 'self'"]
    assert text.resp_body =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
    refute text.resp_body =~ "<script>alert(1)"

    page = ctx.conn |> get(~p"/files/#{html.id}")
    assert get_resp_header(page, "content-security-policy") == ["sandbox; frame-ancestors 'self'"]
    assert [type] = get_resp_header(page, "content-type")
    assert type =~ "text/html"
    assert page.resp_body =~ "<script>document.title"

    [path, anchor] = String.split(open, "#")
    landed = ctx.conn |> get(path)

    assert get_resp_header(landed, "content-security-policy") == [
             "sandbox; frame-ancestors 'self'"
           ]

    assert [_, after_anchor] = String.split(landed.resp_body, ~s(<mark id="#{anchor}"></mark>))
    assert String.starts_with?(after_anchor, "Zuri: the poller runs every 45 seconds")

    missing = FileController.show(ctx.conn, %{"source_id" => Ecto.UUID.generate()})
    assert missing.status == 404

    assert get_resp_header(missing, "content-security-policy") == [
             "sandbox; frame-ancestors 'self'"
           ]
  end

  @tag spec: [
         "ontic.platform.refused_read_shown",
         "ontic.platform.stalled_read_shown",
         "ontic.web.project.req.files_allowlist"
       ]
  test "a file macOS refuses answers 403 with its name and why, and a missing one 404", ctx do
    n = System.unique_integer([:positive])
    shut = Path.join(ctx.vault, "shut-#{n}")
    inside = Path.join(shut, "notes.md")
    locked = Path.join(ctx.vault, "locked-#{n}.md")
    File.mkdir_p!(shut)
    File.write!(inside, "Shut notes")
    File.write!(locked, "Locked notes")

    for path <- [shut, locked] do
      File.chmod!(path, 0o000)

      on_exit(fn ->
        File.chmod(path, 0o755)
        File.rm_rf(path)
      end)
    end

    for {path, name} <- [{inside, "notes.md"}, {locked, "locked-#{n}.md"}] do
      refused = ctx.conn |> get(~p"/files/#{artifact!(ctx.triage, path).id}")
      assert refused.status == 403

      assert refused.resp_body =~
               "Could not read #{name}: permission denied. macOS may be keeping Ontic out of that folder"

      assert get_resp_header(refused, "content-security-policy") == [
               "sandbox; frame-ancestors 'self'"
             ]
    end

    gone = artifact!(ctx.triage, Path.join(ctx.vault, "gone-#{n}.md"))
    assert ctx.conn |> get(~p"/files/#{gone.id}") |> response(404) == "Not found"
  end

  @tag spec: [
         "ontic.web.threads.req.image_attachments",
         "ontic.web.threads.req.file_attachments"
       ]
  test "attachment GET needs a login, rejects invalid ids, and downloads SVG and files with sandbox headers",
       %{conn: conn} do
    bad_id = "work-#{String.duplicate("a", 36)}-#{String.duplicate("b", 64)}.png"
    assert conn |> get(~p"/files/a/#{bad_id}") |> response(404) == "Not found"

    svg = ~s(<svg xmlns="http://www.w3.org/2000/svg" width="1" height="1"></svg>)

    assert {:ok, image} =
             Ontic.Attachments.put({:personal, Ecto.UUID.generate()}, svg, "shape.svg")

    url = Ontic.Attachments.href(image) <> "?thumb=1"

    assert build_conn() |> get(url) |> redirected_to() == "/login"

    served = get(conn, url)
    assert response(served, 200) == svg

    assert get_resp_header(served, "content-security-policy") == [
             "sandbox; frame-ancestors 'self'"
           ]

    assert get_resp_header(served, "x-content-type-options") == ["nosniff"]
    assert get_resp_header(served, "content-type") == ["image/svg+xml"]
    assert [disposition] = get_resp_header(served, "content-disposition")
    assert String.starts_with?(disposition, "attachment;")

    assert {:ok, pdf} =
             Ontic.Attachments.put_file(
               {:work, Ecto.UUID.generate()},
               Ontic.TestTmp.file!("%PDF-1.7\n%%EOF\n"),
               "Q3 deck.pdf"
             )

    pdf_resp = get(conn, Ontic.Attachments.href(pdf))
    assert response(pdf_resp, 200) == "%PDF-1.7\n%%EOF\n"
    assert get_resp_header(pdf_resp, "content-type") == ["application/octet-stream"]
    assert get_resp_header(pdf_resp, "x-content-type-options") == ["nosniff"]
    assert [pdf_disp] = get_resp_header(pdf_resp, "content-disposition")
    assert String.starts_with?(pdf_disp, "attachment;")

    # HTML they attached is text to download, never a page.
    assert {:ok, html} =
             Ontic.Attachments.put_file(
               {:work, Ecto.UUID.generate()},
               Ontic.TestTmp.file!("<script>alert(1)</script>"),
               "page.html"
             )

    html_resp = get(conn, Ontic.Attachments.href(html))
    assert response(html_resp, 200) == "<script>alert(1)</script>"
    assert get_resp_header(html_resp, "content-type") == ["text/plain; charset=utf-8"]

    assert [~s(attachment; filename="page.html") <> _] =
             get_resp_header(html_resp, "content-disposition")

    # A name ending like a picture never makes a file one, and a real picture
    # attached as a file downloads.
    for {bytes, name} <- [
          {"<script>alert(1)</script>" <> <<0>>, "broken.png"},
          {"GIF89a" <> :binary.copy(<<0>>, 9_000_000), "long.gif"}
        ] do
      assert {:ok, ref} =
               Ontic.Attachments.put_file(
                 {:work, Ecto.UUID.generate()},
                 Ontic.TestTmp.file!(bytes),
                 name
               )

      file_resp = get(conn, Ontic.Attachments.href(ref))
      assert response(file_resp, 200) == bytes
      assert get_resp_header(file_resp, "content-type") == ["application/octet-stream"]
      assert [disposition] = disposition(file_resp)
      assert String.starts_with?(disposition, ~s(attachment; filename="#{name}"))

      if name == "broken.png",
        do: assert(["attachment" <> _] = disposition(get(conn, ~p"/files/a/#{ref.id}")))
    end
  end

  defp disposition(conn), do: get_resp_header(conn, "content-disposition")

  describe "/files/artifacts/:id/thumb" do
    @tag spec: ["ontic.artifacts.thumbs", "ontic.web.project.req.files_login_read_only"]
    test "serves a picture behind the login, and none of an artifact that does not stand", ctx do
      version = "0123456789abcdef"

      thumb! = fn node ->
        path =
          Path.join([
            Ontic.Artifacts.Thumbs.dir(),
            to_string(node.domain),
            "#{node.id}-dark-#{version}.png"
          ])

        File.mkdir_p!(Path.dirname(path))
        File.write!(path, Ontic.Parts.SnapStub.png())
        on_exit(fn -> File.rm(path) end)
        "/files/artifacts/#{node.id}/thumb?theme=dark&v=#{version}"
      end

      node! = fn name, props, kind ->
        {:ok, node} =
          Ontology.create_node({:system, :fixture}, %{
            kind: kind,
            name: name,
            props: props,
            project_id: ctx.triage.id
          })

        node
      end

      page = node!.("Page", %{"path" => "/x/page.html"}, "artifact")
      url = thumb!.(page)
      served = get(ctx.conn, url)
      assert response(served, 200) == Ontic.Parts.SnapStub.png()

      for {header, value} <- [
            {"content-type", "image/png"},
            {"content-security-policy", "sandbox; frame-ancestors 'self'"},
            {"x-content-type-options", "nosniff"},
            {"cache-control", "private, max-age=86400"}
          ],
          do: assert(get_resp_header(served, header) == [value])

      assert build_conn() |> get(url) |> redirected_to() =~ "/log"

      assert build_conn()
             |> put_req_header("authorization", "Bearer ops-key-for-tests")
             |> dispatch(OnticWeb.AgentEndpoint, :get, url, nil)
             |> Map.fetch!(:status) == 404

      held = node!.("Held", %{"path" => "/x/page.html", "hold" => "h-1"}, "artifact")
      person = node!.("Alice", %{"path" => "/x/page.html"}, "person")
      retired = node!.("Retired", %{"path" => "/x/page.html"}, "artifact")

      {:ok, _} =
        Ledger.transact({:system, :fixture}, "retire artifact", fn _change ->
          {:ok, Repo.update!(Ecto.Changeset.change(retired, retired_at: DateTime.utc_now()))}
        end)

      refused =
        for(node <- [held, person, retired], do: thumb!.(node)) ++
          [
            "/files/artifacts/not-a-uuid/thumb?theme=dark&v=#{version}",
            "/files/artifacts/#{Ecto.UUID.generate()}/thumb?theme=dark&v=#{version}",
            "/files/artifacts/#{page.id}/thumb?theme=light&v=#{version}",
            "/files/artifacts/#{page.id}/thumb?theme=dark&v=..",
            "/files/artifacts/#{page.id}/thumb"
          ]

      for url <- refused do
        refusal = get(ctx.conn, url)
        assert response(refusal, 404) == "Not found"

        assert get_resp_header(refusal, "content-security-policy") == [
                 "sandbox; frame-ancestors 'self'"
               ]
      end
    end
  end

  describe "/files/artifacts/:id" do
    @png Base.decode64!(
           "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAFUlEQVR4nGP8z8Dwn4GBgYEJRIAwAB8XAgICR7MUAAAAAElFTkSuQmCC"
         )

    defp artifact_node!(project, name, props, kind \\ "artifact") do
      {:ok, node} =
        Ontology.create_node({:system, :fixture}, %{
          kind: kind,
          name: name,
          props: props,
          project_id: project.id
        })

      node
    end

    @tag spec: ["ontic.artifacts.file_preview", "ontic.web.project.req.files_login_read_only"]
    test "serves validated raster behind login with sandbox headers and refuses invalid, secret, SVG and corrupt nodes",
         ctx do
      dir = Ontic.TestTmp.dir!("artifact-http-refuse")
      good_png = Path.join(dir, "good.png")
      File.write!(good_png, @png)

      good_node = artifact_node!(ctx.triage, "good.png", %{"path" => good_png})
      served = get(ctx.conn, ~p"/files/artifacts/#{good_node.id}")
      assert response(served, 200) == @png
      assert get_resp_header(served, "content-type") == ["image/png"]

      assert get_resp_header(served, "content-security-policy") == [
               "sandbox; frame-ancestors 'self'"
             ]

      assert get_resp_header(served, "x-content-type-options") == ["nosniff"]
      assert get_resp_header(served, "cache-control") == ["private, no-cache"]

      assert build_conn() |> get(~p"/files/artifacts/#{good_node.id}") |> redirected_to() =~
               "/log"

      for method <- [:post, :put, :delete] do
        assert dispatch(
                 ctx.conn,
                 OnticWeb.Endpoint,
                 method,
                 "/files/artifacts/#{good_node.id}",
                 nil
               ).status ==
                 404
      end

      assert build_conn()
             |> put_req_header("authorization", "Bearer ops-key-for-tests")
             |> dispatch(OnticWeb.AgentEndpoint, :get, "/files/artifacts/#{good_node.id}", nil)
             |> Map.fetch!(:status) == 404

      secret_png = Path.join(Paths.config_dir(), "secret.png")
      File.write!(secret_png, @png)
      on_exit(fn -> File.rm(secret_png) end)

      secret_link = Path.join(dir, "secret-link.png")
      File.ln_s!(secret_png, secret_link)

      svg_path = Path.join(dir, "diagram.svg")
      File.write!(svg_path, ~s(<svg xmlns="http://www.w3.org/2000/svg"></svg>))

      truncated_png = Path.join(dir, "truncated.png")
      File.write!(truncated_png, binary_part(@png, 0, 24))

      no_sos_jpg = Path.join(dir, "no-sos.jpg")

      File.write!(
        no_sos_jpg,
        <<0xFF, 0xD8, 0xFF, 0xC0, 11::16, 8, 4::16, 5::16, 1, 1, 0x11, 0, 0xFF, 0xD9>>
      )

      empty_scan_jpg = Path.join(dir, "empty-scan.jpg")

      File.write!(
        empty_scan_jpg,
        <<0xFF, 0xD8, 0xFF, 0xC0, 11::16, 8, 4::16, 5::16, 1, 1, 0x11, 0, 0xFF, 0xDA, 8::16, 1, 1,
          0, 0, 63, 0, 0xFF, 0xD9>>
      )

      retired = artifact_node!(ctx.triage, "retired.png", %{"path" => good_png})

      {:ok, _} =
        Ledger.transact({:system, :fixture}, "retire artifact", fn _change ->
          {:ok, Repo.update!(Ecto.Changeset.change(retired, retired_at: DateTime.utc_now()))}
        end)

      held = artifact_node!(ctx.triage, "held.png", %{"path" => good_png, "hold" => "h-1"})
      person = artifact_node!(ctx.triage, "Alice Image", %{"path" => good_png}, "person")
      secret_node = artifact_node!(ctx.triage, "secret.png", %{"path" => secret_png})
      link_node = artifact_node!(ctx.triage, "secret-link.png", %{"path" => secret_link})
      svg_node = artifact_node!(ctx.triage, "diagram.svg", %{"path" => svg_path})
      trunc_node = artifact_node!(ctx.triage, "truncated.png", %{"path" => truncated_png})
      no_sos_node = artifact_node!(ctx.triage, "no-sos.jpg", %{"path" => no_sos_jpg})
      empty_scan_node = artifact_node!(ctx.triage, "empty-scan.jpg", %{"path" => empty_scan_jpg})

      missing_node =
        artifact_node!(ctx.triage, "gone.png", %{"path" => Path.join(dir, "gone.png")})

      for id <- [
            "not-a-uuid",
            Ecto.UUID.generate(),
            retired.id,
            held.id,
            person.id,
            secret_node.id,
            link_node.id,
            svg_node.id,
            trunc_node.id,
            no_sos_node.id,
            empty_scan_node.id,
            missing_node.id
          ] do
        resp = get(ctx.conn, "/files/artifacts/#{id}")
        assert response(resp, 404) == "Not found"

        assert get_resp_header(resp, "content-security-policy") == [
                 "sandbox; frame-ancestors 'self'"
               ]

        assert get_resp_header(resp, "x-content-type-options") == ["nosniff"]
      end
    end
  end
end
