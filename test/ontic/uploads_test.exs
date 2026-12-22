defmodule Ontic.UploadsTest do
  use Ontic.DataCase, async: true

  @moduletag :ops
  use Oban.Testing, repo: Ontic.Repo

  alias Ontic.{Paths, Projects, Uploads}
  alias Ontic.Jobs.Backup

  @tag spec: "ontic.web.project.req.upload_retention"
  test "the nightly job removes only old files without upload rows" do
    Ontic.Ontology.Seeds.run!()

    dir = Ontic.TestTmp.dir!("upload-retention")
    paths_root = Ontic.TestTmp.dir!("upload-paths")

    Ontic.TestEnv.put(
      Paths,
      Keyword.merge(Ontic.Env.fetch!(Paths),
        state: Path.join(paths_root, "state"),
        lib: Path.join(paths_root, "lib")
      )
    )

    project_dir = Paths.uploads_dir("retention")
    recent = Path.join(project_dir, "recent.txt")
    orphan = Path.join(project_dir, "orphan.txt")
    attachment = Paths.attachments_dir(:work, Ecto.UUID.generate()) |> Path.join("image.png")
    old = System.os_time(:second) - 8 * 24 * 60 * 60

    File.mkdir_p!(project_dir)
    File.mkdir_p!(Path.dirname(attachment))
    File.write!(recent, "still new")
    File.write!(orphan, "orphan")
    File.write!(attachment, "transcript image")
    File.touch!(orphan, old)
    File.touch!(attachment, old)
    File.ln_s!(Path.dirname(attachment), Path.join(Paths.roots().uploads, "linked-attachments"))
    File.ln_s!(attachment, Path.join(project_dir, "image-link.png"))

    {:ok, project} =
      Projects.create(:owner, %{name: "Retention", slug: "retention", domain: :work})

    name = String.normalize("Réunion.txt", :nfd)

    assert {:ok, %{upload: upload}} =
             Uploads.store(:owner, project, Ontic.TestTmp.file!("still new"), name)

    File.touch!(upload.path, old)

    on_exit(fn ->
      File.rm_rf(project_dir)
      File.rm(Path.join(Paths.roots().uploads, "linked-attachments"))
      File.rm_rf(Path.dirname(attachment))
    end)

    pg_dump = Path.join(dir, "pg_dump")
    File.write!(pg_dump, "#!/bin/sh\nprintf PGDMP > \"$4\"\n")
    File.chmod!(pg_dump, 0o755)
    Ontic.TestEnv.put(Backup, pg_dump: pg_dump, dir: dir, password_file: false)

    assert :ok = perform_job(Backup, %{"date" => "2026-12-15"})
    refute File.exists?(orphan)
    assert File.read!(upload.path) == "still new"
    assert File.read!(recent) == "still new"
    assert File.read!(attachment) == "transcript image"
    assert {:ok, %{type: :symlink}} = File.lstat(Path.join(project_dir, "image-link.png"))
  end

  @tag spec: "ontic.web.project.req.uploads"
  test "a store that cannot write answers why and leaves no file and no row" do
    root = Ontic.TestTmp.dir!("upload-refused")
    paths = Ontic.Env.fetch!(Paths)
    Ontic.TestEnv.put(Paths, Keyword.merge(paths, state: root, lib: root))

    {:ok, project} = Projects.create(:owner, %{name: "Refused", slug: "refused", domain: :work})
    dir = Paths.uploads_dir("refused")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o500)
    on_exit(fn -> File.chmod(dir, 0o700) end)

    source = Ontic.TestTmp.file!("WEBVTT")
    assert {:error, :eacces} = Uploads.store(:owner, project, source, "standup.vtt")
    assert File.ls!(dir) == []
    assert Uploads.list(project) == []
    assert File.read!(source) == "WEBVTT"
  end
end
