Code.require_file("../../ontic/backfill/backfill_helper.exs", __DIR__)

defmodule OnticWeb.ArchiveLiveTest do
  # The archive reader at /projects/:slug/archive (OnticWeb.ArchiveLive).
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest
  import Ontic.BackfillHelper

  alias Ontic.{Ontology, Paths, Repo}
  alias Ontic.Archive.ArchiveFile
  alias OnticWeb.{ArchiveLive, Nav}

  @uuid "4f1d2c3a-9e8b-4a7c-b6d5-1e2f3a4b5c6d"
  @token "ghp_" <> String.duplicate("aBcDeFgHiJkL", 3)

  setup :register_and_log_in_owner

  setup do
    Ontic.ToolsHelpers.clean_secrets(%{})
    %{triage: triage} = Ontic.ToolsHelpers.seed!()
    root = Ontic.TestTmp.dir!("archive-live-paths")

    Ontic.TestEnv.put(
      Ontic.Paths,
      Ontic.Env.get(Ontic.Paths, [])
      |> Keyword.put(:state, Path.join(root, "state"))
      |> Keyword.put(:downloads, Path.join(root, "downloads"))
    )

    for dir <- [Paths.downloads_dir(), Paths.archive_dir("triage")] do
      File.rm_rf!(dir)
      File.mkdir_p!(dir)
    end

    %{triage: triage}
  end

  defp reader(conn) do
    {:ok, view, _html} = live(conn, "/projects/triage/archive")
    render_async(view, 5_000)
    view
  end

  defp record_ids(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#archive-records article")
    |> LazyHTML.attribute("id")
  end

  describe "the reader" do
    @tag spec: [
           "ontic.handover.archive_reader_unredacted",
           "ontic.handover.scn.reader_shows_token_verbatim"
         ]
    test "#open-archive reaches the records in file order, the token verbatim, under its crumb",
         %{conn: conn, triage: triage} do
      records = [
        record(1, "Morning. What is on the triage queue?"),
        record(2, "Zuri wants the poller every 15 minutes, key " <> @token, uuid: @uuid),
        record(3, [%{"type" => "tool_result", "content" => "ok"}], role: "user")
      ]

      archive!(triage, records, "triage-chief-a.jsonl")

      {:ok, tab, _html} = live(conn, "/projects/triage?tab=handover")
      render_async(tab)
      assert has_element?(tab, "#open-archive[href='/projects/triage/archive']")

      {:ok, view, _html} =
        tab |> element("#open-archive") |> render_click() |> follow_redirect(conn)

      render_async(view, 5_000)

      assert record_ids(view) == ["r-" <> uuid(1), "r-" <> @uuid, "r-" <> uuid(3)]

      assert has_element?(
               view,
               "#r-#{@uuid}",
               "Zuri wants the poller every 15 minutes, key " <> @token
             )

      assert has_element?(view, "#r-#{uuid(3)}", "Tool result")
      assert has_element?(view, "#page-head h1 + p", "Read only.")
      assert has_element?(view, "#archive-record dd", "immutable")
      refute has_element?(view, "#page-head h1 + p", "imported")

      assert has_element?(view, "#crumbs", "Projects")
      assert has_element?(view, "#crumbs", "Support triage")
      assert has_element?(view, "#crumbs [aria-current=page]", "Archive")
      assert Nav.active(ArchiveLive, :show, %{"slug" => "triage"}) == {:projects, "triage"}
    end

    @tag spec: [
           "ontic.handover.archive_reader_unredacted",
           "ontic.handover.scn.source_open_anchors_record"
         ]
    test "Open on an archive_turn source links to its first record", %{conn: conn, triage: triage} do
      archive = archive!(triage, [record(1, "Who owns the poller?", uuid: @uuid)])

      {:ok, node} =
        Ontology.create_node(:owner, %{kind: :decision, name: "Poller", project_id: triage.id})

      {:ok, %{fact: fact}} =
        Ontology.assert({:system, :backfill}, %{
          subject_id: node.id,
          predicate: "note",
          value: "Zuri owns the poller",
          project_id: triage.id,
          sources: [
            %{kind: :archive_turn, locator: %{"archive_id" => archive.id, "uuid" => @uuid}}
          ]
        })

      source = Repo.get_by!(Ontic.Ontology.Source, kind: :archive_turn)
      {:ok, view, _html} = live(conn, "/projects/triage?fact=#{fact.ref}")
      render_async(view)

      assert has_element?(
               view,
               "#source-open-#{source.id}[href='/projects/triage/archive#r-#{@uuid}']"
             )

      assert ArchiveLive.source_href(triage, source) ==
               "/projects/triage/archive#r-#{@uuid}"
    end
  end

  @tag spec: "ontic.handover.archive_reader_unredacted"
  test "a tool result whose text is no string shows as the file holds it, beside the others",
       %{conn: conn, triage: triage} do
    result = &[%{"type" => "tool_result", "content" => [%{"type" => "text", "text" => &1}]}]

    archive!(triage, [
      record(1, "Before it"),
      record(2, result.(%{"odd" => "map"}), role: "user"),
      record(3, result.([%{"odd" => "list"}]), role: "user"),
      record(4, "After it")
    ])

    view = reader(conn)

    assert record_ids(view) == Enum.map(1..4, &("r-" <> uuid(&1)))
    assert has_element?(view, "#r-#{uuid(2)} pre", ~s({"odd":"map"}))
    assert has_element?(view, "#r-#{uuid(3)} pre", ~s([{"odd":"list"}]))
  end

  @tag spec: "ontic.platform.linux_host"
  test "expanding a cached record checks its bytes again", %{conn: conn, triage: triage} do
    Ontic.TestEnv.put(Ontic.Archive.Freeze, Ontic.Archive.Freeze.Verified)
    %{files: [file]} = archive!(triage, [record(1, String.duplicate("message ", 300))])
    view = reader(conn)
    assert has_element?(view, "#archive-record dd", "tamper-evident")
    File.chmod!(file.path, 0o600)
    File.write!(file.path, String.replace(File.read!(file.path), "message", "changed"))
    view |> element("#archive-block-#{uuid(1)}-0") |> render_click()
    assert has_element?(view, "#archive-read-error", "An archive file changed")
    assert has_element?(reader(conn), "#archive-read-error", "An archive file changed")
    refute has_element?(view, "#archive-records")
  end

  describe "access" do
    @tag spec: [
           "ontic.handover.archive_reader_owner_only",
           "ontic.handover.scn.reader_refuses_others"
         ]
    test "signed out redirects to sign-in, and the agent endpoint answers 404", %{triage: triage} do
      archive!(triage, [record(1, "key " <> @token, uuid: @uuid)])

      conn = get(build_conn(), "/projects/triage/archive")
      assert redirected_to(conn) == ~p"/login"
      refute conn.resp_body =~ @token

      agent =
        dispatch(build_conn(), OnticWeb.AgentEndpoint, :get, "/projects/triage/archive", nil)

      assert agent.status == 404
      refute agent.resp_body =~ @token
    end
  end

  describe "a missing file" do
    @tag spec: [
           "ontic.handover.archive_reader_file_missing",
           "ontic.handover.scn.reader_file_missing",
           "ontic.handover.scn.reader_file_vanishes"
         ]
    test "names the missing file, keeps the page alive and leaves the archive row as it was", %{
      conn: conn,
      triage: triage
    } do
      downloads = Paths.downloads_dir()

      paths =
        for {name, range} <- [{"triage-chief-a.jsonl", 1..3}, {"triage-chief-b.jsonl", 4..5}] do
          path = Path.join(downloads, name)

          File.write!(
            path,
            Enum.map_join(range, "", &(Jason.encode!(record(&1, "turn #{&1}")) <> "\n"))
          )

          path
        end

      {:ok, archive} = Ontic.Archive.import(triage, paths)
      before = Repo.all(ArchiveFile) |> Enum.map(&{&1.name, &1.sha256, &1.size}) |> Enum.sort()
      b = Enum.find(archive.files, &(&1.name == "triage-chief-b.jsonl"))
      File.chmod!(Path.dirname(b.path), 0o755)
      File.rm!(b.path)

      view = reader(conn)
      assert has_element?(view, "#archive-missing", "triage-chief-b.jsonl")
      refute has_element?(view, "#archive-records")
      assert has_element?(view, "#archive-missing", "missing from the project's archive folder")

      after_ = Repo.all(ArchiveFile) |> Enum.map(&{&1.name, &1.sha256, &1.size}) |> Enum.sort()
      assert after_ == before
    end
  end
end
