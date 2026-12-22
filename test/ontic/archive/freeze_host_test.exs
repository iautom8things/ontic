defmodule Ontic.Archive.FreezeHostTest do
  # The real Freeze (chflags uchg) on this Mac, run by make gates-host. The
  # archive root is the run's tmp root; on_exit clears the flag so the
  # suite can remove it.
  use Ontic.DataCase, async: false

  alias Ontic.{Archive, Ontology, Paths, Projects}
  alias Ontic.Archive.Freeze.Chflags

  @moduletag :host
  if :os.type() != {:unix, :darwin}, do: @moduletag(skip: "macOS chflags")

  setup do
    Ontology.Seeds.run!()
    triage = Projects.get_by_slug("triage", as: :owner)
    archive = Paths.archive_dir("triage")

    on_exit(fn ->
      for path <- Path.wildcard(Path.join(archive, "*")), do: Chflags.thaw(path)
      File.rm_rf(archive)
    end)

    %{triage: triage, archive: archive}
  end

  @tag spec: "ontic.backfill.archive_import_frozen"
  test "an imported copy is r--r--r-- with uchg, and an append to it fails", ctx do
    downloads = Ontic.TestTmp.dir!("host-downloads")
    s1 = Path.join(downloads, "s1.jsonl")

    lines =
      for i <- 1..24,
          do:
            Jason.encode!(%{
              uuid: Ecto.UUID.generate(),
              timestamp: "2026-11-#{10 + i}T09:00:00Z",
              text: "record #{i}"
            })

    File.write!(s1, Enum.join(lines, "\n") <> "\n")

    assert {:ok, archive} = Archive.import(ctx.triage, [s1], freeze: Chflags)
    assert archive.record_count == 24
    copy = Path.join(ctx.archive, "s1.jsonl")

    {listing, 0} = System.cmd("ls", ["-lO", copy])
    assert listing =~ ~r/^-r--r--r--/
    assert listing =~ "uchg"

    assert {:error, reason} = File.open(copy, [:append])
    assert reason in [:eperm, :eacces]
  end

  @tag spec: "ontic.backfill.archive_import_frozen"
  test "freeze and rollback leave a replacement inode's flags alone", ctx do
    File.mkdir_p!(ctx.archive)
    path = Path.join(ctx.archive, "swap.jsonl")
    File.write!(path, "original")
    id = Ontic.Archive.Storage.identity(File.stat!(path))
    File.rename!(path, path <> ".old")
    File.write!(path, "replacement")
    assert {:error, :changed} = Chflags.freeze(path, id)
    assert :ok = File.write(path, "still writable")
    assert :ok = Chflags.freeze(path)
    assert {:error, :changed} = Chflags.thaw(path, id)
    assert {:error, :eperm} = File.write(path, "must fail")
    assert :ok = Chflags.thaw(path)
    assert :ok = File.write(path, "thawed")
  end

  @tag spec: "ontic.backfill.archive_import_frozen"
  test "a rejected database insert clears the flag and removes the staged copy", ctx do
    path = Path.join(Ontic.TestTmp.dir!("host-downloads"), "rollback.jsonl")
    File.write!(path, "{}\n")
    missing = %{ctx.triage | id: Ecto.UUID.generate(version: 7)}

    assert {:error, {:copy_failed, "the archive record", _}} =
             Archive.import(missing, [path], freeze: Chflags)

    assert File.ls!(ctx.archive) == []
  end
end
