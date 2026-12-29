defmodule Ontic.ArchiveTest do
  # Ontic.Archive.import/3 with the Recording freeze from config/test.exs.
  use Ontic.DataCase, async: true

  @moduletag :backfill

  alias Ontic.{Archive, Handover, Ontology, Paths, Projects, Repo}
  alias Ontic.Archive.Import

  defmodule FailingFreeze do
    @behaviour Ontic.Archive.Freeze
    @impl Ontic.Archive.Freeze
    def freeze(_path), do: {:error, :eperm}
    @impl Ontic.Archive.Freeze
    def thaw(path) do
      send(self(), {:thawed, path})
      :ok
    end
  end

  setup do
    Ontology.Seeds.run!()
    root = Ontic.TestTmp.dir!("archive-state")
    Ontic.TestEnv.put(Ontic.Paths, Keyword.put(Ontic.Env.get(Ontic.Paths), :state, root))
    triage = Projects.get_by_slug("triage", as: :owner)
    archive = Paths.archive_dir("triage")
    File.rm_rf!(archive)
    %{triage: triage, downloads: Ontic.TestTmp.dir!("downloads"), archive: archive}
  end

  # A .jsonl file of exactly `bytes` bytes, in 1,024-byte records.
  defp jsonl!(dir, name, bytes) do
    record = fn i ->
      head =
        ~s({"uuid":"#{Ecto.UUID.generate()}","timestamp":"2026-11-#{10 + rem(i, 18)}T09:00:00.000Z","text":")

      head <> String.duplicate("x", 1024 - byte_size(head) - 3) <> ~s("}\n)
    end

    content = Enum.map_join(1..div(bytes, 1024), record)
    path = Path.join(dir, name)
    File.write!(path, content)
    path
  end

  defp sha(path), do: :crypto.hash(:sha256, File.read!(path)) |> Base.encode16(case: :lower)

  defp archives, do: Repo.aggregate(Import, :count)

  @tag spec: "ontic.backfill.archive_import_frozen"
  test "two files land 0444 and frozen under the archive root, and Downloads stays as it was",
       ctx do
    s1 = jsonl!(ctx.downloads, "s1.jsonl", 3_145_728)
    resumed = jsonl!(ctx.downloads, "s1-resumed.jsonl", 1_048_576)
    before = for p <- [s1, resumed], into: %{}, do: {p, {sha(p), File.stat!(p)}}

    # The test config's Freeze records each path instead of setting a flag.
    assert Ontic.Archive.Freeze.impl() == Ontic.Archive.Freeze.Recording
    assert {:ok, archive} = Archive.import(ctx.triage, [s1, resumed])

    assert archive.files |> Enum.map(&{&1.name, &1.size, &1.sha256}) |> Enum.sort() ==
             Enum.sort([
               {"s1.jsonl", 3_145_728, sha(s1)},
               {"s1-resumed.jsonl", 1_048_576, sha(resumed)}
             ])

    assert archive.record_count == 4096
    assert archive.handover_from == "triage-chief"

    for name <- ["s1.jsonl", "s1-resumed.jsonl"] do
      copy = Path.join(ctx.archive, name)
      assert File.stat!(copy).mode |> Bitwise.band(0o777) == 0o444
      assert_received {:frozen, ^copy}
    end

    for {path, {digest, stat}} <- before do
      assert sha(path) == digest
      assert File.stat!(path) == stat
    end

    assert Handover.items(ctx.triage, :archive) == []
  end

  @tag spec: "ontic.backfill.archive_import_frozen"
  test "a failed freeze names the freeze, removes the copy and records nothing", ctx do
    s1 = jsonl!(ctx.downloads, "s1.jsonl", 4096)

    assert {:error, {:freeze_failed, "s1.jsonl", :eperm} = error} =
             Archive.import(ctx.triage, [s1], freeze: FailingFreeze)

    assert Archive.message(error) =~ "Could not make s1.jsonl read-only"
    assert archives() == 0
    assert Archive.for_project(ctx.triage) == nil
    refute File.exists?(Path.join(ctx.archive, "s1.jsonl"))
    assert File.exists?(s1)
    assert [_import] = Handover.items(ctx.triage, :archive)
  end

  @tag spec: "ontic.backfill.archive_reimport_refused"
  test "the same bytes under a new name are refused and nothing is copied", ctx do
    s1 = jsonl!(ctx.downloads, "s1.jsonl", 4096)
    {:ok, _archive} = Archive.import(ctx.triage, [s1])
    copy = Path.join(ctx.downloads, "s1-copy.jsonl")
    File.cp!(s1, copy)
    s2 = jsonl!(ctx.downloads, "s2.jsonl", 2048)

    assert {:error, {:already_imported, "s1-copy.jsonl", %DateTime{}} = error} =
             Archive.import(ctx.triage, [copy, s2])

    assert Archive.message(error) =~ "You imported a file with the same content on"
    assert archives() == 1
    assert File.ls!(ctx.archive) == ["s1.jsonl"]

    # Two picks with the same bytes in one call are refused too.
    s3 = Path.join(ctx.downloads, "s3.jsonl")
    File.cp!(s2, s3)
    assert {:error, {:already_imported, "s3.jsonl", nil}} = Archive.import(ctx.triage, [s2, s3])
    assert archives() == 1
  end

  @tag spec: "ontic.platform.refused_read_shown"
  test "a file in a folder macOS refuses is named with why, and a missing one is not on this Mac",
       ctx do
    shut = Path.join(ctx.downloads, "shut")
    File.mkdir_p!(shut)
    s1 = jsonl!(shut, "s1.jsonl", 1_024)
    File.chmod!(shut, 0o000)
    on_exit(fn -> File.chmod(shut, 0o755) end)
    gone = Path.join(ctx.downloads, "gone.jsonl")
    before = archives()

    assert {:error, {:read_failed, "s1.jsonl", :eacces} = refused} =
             Archive.import(ctx.triage, [s1])

    assert Archive.message(refused) =~
             "Could not read s1.jsonl: permission denied. macOS may be keeping Ontic out of that folder"

    assert {:error, {:not_local, ^gone} = missing} = Archive.import(ctx.triage, [gone])
    assert Archive.message(missing) =~ "is not a file on this machine"
    assert archives() == before
  end

  @tag spec: "ontic.backfill.archive_local_only"
  test "no archive, backfill or sources code spawns ssh, scp or rsync" do
    files =
      [
        "lib/ontic/archive.ex",
        "lib/ontic/archive/**/*.ex",
        "lib/ontic/backfill*",
        "lib/ontic/backfill/**/*.ex",
        "lib/ontic/sources*",
        "lib/ontic/sources/**/*.ex"
      ]
      |> Enum.flat_map(&Path.wildcard/1)
      |> Enum.filter(&File.regular?/1)

    assert "lib/ontic/archive.ex" in files

    spawns =
      for file <- files,
          {line, n} <- file |> File.read!() |> String.split("\n") |> Enum.with_index(1),
          line =~ ~r/System\.cmd|Port\.open|:exec\.|erlexec|System\.shell/,
          line =~ ~r/\b(ssh|scp|rsync)\b/,
          do: "#{file}:#{n}"

    assert spawns == []
  end

  @tag spec: "ontic.platform.linux_host"
  test "verified storage keeps names, refuses mandatory immutability and checks even a warm index",
       ctx do
    alias Ontic.Archive.{ArchiveFile, Freeze, IndexCache}
    src = jsonl!(ctx.downloads, "session.jsonl", 1024)
    assert Freeze.label(Freeze.default({:unix, :darwin})) == "immutable"

    assert {:error, :immutability_unavailable} =
             Archive.import(ctx.triage, [src], freeze: Freeze.Verified, require_immutable: true)

    assert archives() == 0
    refute File.exists?(ctx.archive)

    assert {:ok, %{files: [file]} = archive} =
             Archive.import(ctx.triage, [src], freeze: Freeze.Verified)

    assert file.name == "session.jsonl"
    assert file.sha256 == sha(src)
    assert Path.basename(file.path) == file.sha256
    assert ArchiveFile.protection(file) == "tamper-evident"
    assert {:ok, _} = Ontic.Backfill.Reader.records(archive)
    assert {:ok, _} = IndexCache.open(archive.id, archive.files, fn _ -> [] end)
    File.chmod!(file.path, 0o600)
    File.write!(file.path, String.duplicate("x", file.size))
    assert {:error, :changed} = Freeze.Verified.snapshot(file, fn _ -> flunk() end)
    assert {:error, :changed} = IndexCache.open(archive.id, archive.files, fn _ -> flunk() end)

    assert {:error, "session.jsonl: archive digest mismatch"} =
             Ontic.Backfill.Reader.records(archive)
  end

  @tag spec: "ontic.repo_backfill.orphan_sweep"
  test "sweeps only stale private entries with the recorded identity", ctx do
    alias Ontic.Archive.Storage
    File.mkdir_p!(ctx.archive)
    now = System.os_time(:second)

    claim = fn age, kind ->
      part = jsonl!(ctx.archive, "stranded.jsonl", 1024)
      id = Storage.identity(File.stat!(part))
      dir = Path.join(ctx.archive, Storage.claim_name(id))
      File.mkdir!(dir)
      File.chmod!(dir, 0o700)
      held = Path.join(dir, "entry")
      File.rename!(part, held)

      if kind == :manual do
        File.rename!(held, Path.join(ctx.downloads, "previous"))
        File.write!(held, "keep")
      end

      File.touch!(held, now - age)
      File.touch!(dir, now - age)
      dir
    end

    old = claim.(3600, :abandoned)
    manual = claim.(3600, :manual)
    fresh = claim.(0, :abandoned)
    link = Path.join(ctx.archive, Storage.claim_name({1, 0, 42}))
    File.ln_s!(ctx.downloads, link)
    assert [] == Archive.sweep_orphans(slug: "triage", before: DateTime.from_unix!(now - 7200))
    assert [^old] = Archive.sweep_orphans()
    refute File.exists?(old)

    assert Enum.sort(File.ls!(ctx.archive)) ==
             Enum.sort(Enum.map([manual, fresh, link], &Path.basename/1))

    assert File.regular?(Path.join(fresh, "entry"))
    assert File.read!(Path.join(manual, "entry")) == "keep"
    assert File.read_link!(link) == ctx.downloads
    assert [] == Archive.sweep_orphans(slug: "triage")
  end
end
