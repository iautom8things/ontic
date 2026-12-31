Code.require_file("backfill_helper.exs", __DIR__)
Code.require_file("harness_sessions_helper.exs", __DIR__)

defmodule Ontic.Backfill.RepoBackfillTest.Headroom do
  @moduledoc "A headroom check that tells the test which profile it was asked about."
  @behaviour Ontic.Backfill.Headroom

  @impl Ontic.Backfill.Headroom
  def check(harness, profile) do
    if pid = Keyword.get(Ontic.Env.get(__MODULE__, []), :test),
      do: send(pid, {:headroom, harness, profile})

    :ok
  end
end

defmodule Ontic.Backfill.RepoBackfillTest do
  # A repo backfill: Claude sessions appended to a project's one archive,
  # one file per change, by a job that pulls peers' files; chunks that
  # stay inside one session; and a start that needs no questions.
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :backfill

  import Ontic.BackfillHelper

  import Ontic.HarnessSessionsHelper,
    only: [codex_rollout!: 3, agy_transcript!: 3, agy_turn: 0, grok!: 2]

  import Ontic.ToolsHelpers, only: [clean_secrets: 1, put_env: 2]

  alias Ontic.{
    Archive,
    Backfill,
    Domains,
    FleetStub,
    Instances,
    Ontology,
    Pending,
    Projects,
    Repo
  }

  alias Ontic.{Sources}
  alias Ontic.Archive.{ArchiveFile, Import}
  alias Ontic.Backfill.{Chunk, Digest, Reader, Run}
  alias Ontic.BackfillHelper.FakeExtractor
  alias Ontic.Ontology.{Fact, FactSource}
  alias Ontic.Fleet.SessionPull
  alias Ontic.Jobs.Backfill.{ImportSessions, Start}

  setup :clean_secrets

  setup do
    seeded = fresh_project!()
    room!()
    put_env(Ontic.Backfill, extractor: Ontic.BackfillHelper.FakeExtractor)
    put_env(Ontic.BackfillHelper.FakeExtractor, test: self())
    # No test scans the disk for repos, so nothing would come of the wait for a first scan.
    put_env(Ontic.Backfill.SessionDiscovery, catalog_wait_ms: 0)
    %{project: seeded.triage}
  end

  # A session file in `dir`, its records from `n` on, the first at `at`.
  defp jsonl!(dir, name, n, count, at, cwd \\ "/tmp/x") do
    File.mkdir_p!(dir)
    path = Path.join(dir, name)

    lines =
      for i <- n..(n + count - 1)//1,
          do:
            record(i, "turn #{i} about the poller",
              at: DateTime.add(at, (i - n) * 60),
              extra: %{"cwd" => cwd}
            )

    File.write!(path, Enum.map_join(lines, "", &(Jason.encode!(&1) <> "\n")))
    path
  end

  defp session(id, host \\ Instances.name(), profile \\ "work"),
    do: %{host: host, profile: profile, session_id: id}

  defp downloads, do: Ontic.Paths.downloads_dir()

  @tag spec: "ontic.repo_backfill.archive_append"
  @tag spec: "ontic.repo_backfill.orphan_sweep"
  test "sessions append to the one archive in time order by name, and a crash's leftover copy is swept",
       %{project: project} do
    late = jsonl!(downloads(), "b.jsonl", 1, 3, ~U[2026-11-02 09:00:00Z])
    early = jsonl!(downloads(), "a.jsonl", 10, 2, ~U[2026-10-01 09:00:00Z])

    assert {:ok, %Import{id: id}} =
             Archive.import(project, [late], append: true, sessions: [session("s-late")])

    assert {:ok, %Import{id: ^id} = archive} =
             Archive.import(project, [early], append: true, sessions: [session("s-early")])

    assert archive.record_count == 5
    assert archive.first_at == ~U[2026-10-01 09:00:00.000000Z]
    assert archive.last_at == ~U[2026-11-02 09:02:00.000000Z]
    assert Repo.aggregate(from(a in Import, where: a.project_id == ^project.id), :count) == 1

    host = Instances.name()

    assert Enum.map(archive.files, & &1.name) == [
             "20261001T090000Z__#{host}__work__s-early.jsonl",
             "20261102T090000Z__#{host}__work__s-late.jsonl"
           ]

    assert [_, _] = Reader.paths(archive)
    assert Archive.parse_session_name(hd(archive.files).name) == {host, "work", "s-early"}

    # The file's digest is over its bytes, read in one streaming pass.
    file = hd(archive.files)

    assert file.sha256 ==
             :sha256 |> :crypto.hash(File.read!(early)) |> Base.encode16(case: :lower)

    # A bad session name is refused before any copy.
    assert {:error, {:bad_name, _}} =
             Archive.import(project, [late], append: true, sessions: [session("../x")])

    # A copy a crash left with no record is swept; recorded files stay.
    dir = Ontic.Paths.archive_dir(project.slug)
    stray = Path.join(dir, "20261201T000000Z__#{host}__work__stray.jsonl")
    File.write!(stray, "{}\n")
    File.write!(Path.join(dir, ".import-9.part"), "{}\n")

    # The boot sweep passes :before, so a copy written since stays.
    assert Archive.sweep_orphans(
             slug: project.slug,
             before: DateTime.add(DateTime.utc_now(), -60)
           ) ==
             []

    old = Path.join(dir, "20261101T000000Z__#{host}__work__old.jsonl")
    File.write!(old, "{}\n")
    File.touch!(old, System.os_time(:second) - 3600)

    assert Archive.sweep_orphans(
             slug: project.slug,
             before: DateTime.add(DateTime.utc_now(), -60)
           ) ==
             [old]

    assert Enum.sort(Archive.sweep_orphans(slug: project.slug)) ==
             Enum.sort([stray, Path.join(dir, ".import-9.part")])

    assert Enum.sort(File.ls!(dir)) == Enum.map(archive.files, & &1.name)
  end

  @tag spec: "ontic.repo_backfill.import_job"
  @tag spec: "ontic.repo_backfill.peer_pull"
  test "the import job pulls a peer's file, imports one file per change, skips duplicates and picks up after a failure",
       %{project: project} do
    {:ok, project} = Projects.update(:owner, project, %{repo_key: "acme/rb-#{project.slug}"})
    FleetStub.use_stub!()

    ok_bytes =
      File.read!(jsonl!(Ontic.TestTmp.dir!("peer"), "p.jsonl", 1, 2, ~U[2026-11-03 09:00:00Z]))

    flaky = :counters.new(1, [])

    # Another project already holds one session's bytes.
    {:ok, other} =
      Projects.create(:owner, %{
        name: "Other",
        slug: "other-#{System.unique_integer([:positive])}",
        domain: :work
      })

    dup_path = jsonl!(downloads(), "dup.jsonl", 50, 1, ~U[2026-11-04 09:00:00Z])
    {:ok, _} = Archive.import(other, [dup_path])
    dup_bytes = File.read!(dup_path)

    serve = fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      params = Jason.decode!(body)

      bytes =
        case params["session_id"] do
          nil ->
            nil

          "s-dup" ->
            dup_bytes

          "s-flaky" ->
            :counters.add(flaky, 1, 1)
            if :counters.get(flaky, 1) == 1, do: :fail, else: ok_bytes
        end

      case {conn.request_path, bytes} do
        {"/peer/v1/operator/backfill/sessions", _} ->
          Req.Test.json(conn, %{
            "host" => "annex",
            "status" => "ok",
            "skipped_ontic_sessions" => 2,
            "truncated" => false,
            "sessions" => [
              %{
                "host" => "annex",
                "profile" => "work",
                "profile_domain" => "work",
                "session_id" => "s-flaky",
                "cwd" => "/Users/example/dev/harbor",
                "worktree" => "harbor",
                "first_at" => "2026-11-03T09:00:00Z",
                "last_at" => "2026-11-03T09:01:00Z",
                "modified_at" => "2026-11-03T10:00:00Z",
                "size" => byte_size(ok_bytes),
                "live" => false,
                "over_cap" => false,
                "recent" => true,
                "checked" => true
              },
              %{"host" => "annex", "profile" => "x", "session_id" => "../../etc"}
            ]
          })

        {"/peer/v1/operator/backfill/sessions/fetch", :fail} ->
          Plug.Conn.send_resp(conn, 500, ~s({"error":"disk busy"}))

        {"/peer/v1/operator/backfill/sessions/fetch", bytes} ->
          sha = :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

          conn
          |> Plug.Conn.put_resp_header("x-ontic-sha256", sha)
          |> Plug.Conn.send_resp(200, bytes)
      end
    end

    FleetStub.online!("annex", FleetStub.snapshot(), serve)

    # Scan lists each machine with its status; a bad session name is dropped.
    FleetStub.peer!("old-mac", %{status: :online})
    FleetStub.peer!("home-mac", %{status: :online, allowed_domains: [:personal]})
    FleetStub.peer!("asleep", %{status: :offline})
    hosts = Map.new(SessionPull.scan(project), &{&1.host, &1})

    assert %{status: :ok, skipped_ontic_sessions: 2, sessions: [%{session_id: "s-flaky"}]} =
             hosts["annex"]

    assert hosts["old-mac"].status == :needs_update
    assert hosts["home-mac"].status == :domain_excluded
    assert hosts["asleep"].status == :offline
    assert hosts[Instances.name()].status in [:ok, :repo_not_on_host, :no_remote_key]

    # A machine that may not call here gives a backfill nothing to read.
    File.write!(
      Instances.peers_path(),
      ~s([{"name":"annex","ssh_target":"me@annex","allowed_domains":["work"],"may_call_here":false}])
    )

    File.chmod!(Instances.peers_path(), 0o600)

    assert %{status: :one_way, sessions: []} =
             Enum.find(SessionPull.scan(project), &(&1.host == "annex"))

    dest = Path.join(Ontic.TestTmp.dir!("one-way"), "s.jsonl")
    pick = %{host: "annex", harness: :claude, profile: "work", session_id: "s-dup"}

    assert {:error, "This machine takes no sessions from annex."} =
             SessionPull.fetch(project, pick, dest)

    refute File.exists?(dest)
    File.rm!(Instances.peers_path())

    args = %{
      "project_id" => project.id,
      "sessions" => [
        %{"host" => "annex", "profile" => "work", "session_id" => "s-flaky"},
        %{"host" => "annex", "profile" => "work", "session_id" => "s-dup"}
      ]
    }

    Phoenix.PubSub.subscribe(Ontic.PubSub, Backfill.topic(project))
    assert :ok = perform_job(ImportSessions, args)

    assert_receive {:backfill_tab, {:import, _, %{done: true} = report}}
    assert [%{session_id: "s-flaky", why: why}] = report.failed
    assert why =~ "disk busy"
    assert [%{session_id: "s-dup", why: "Other already holds this session."}] = report.skipped
    assert Archive.for_project(project) == nil

    # The retry imports what failed and skips what is already in. It runs
    # as the same job, as a requeue after a crash does, so it finds the
    # pull the crash left in its staging dir and starts clean.
    job = build_job(ImportSessions, args)

    staging =
      Path.join([Ontic.Paths.state_dir(), "backfill-staging", "#{project.slug}-#{job.id}"])

    File.mkdir_p!(staging)
    File.write!(Path.join(staging, "annex__work__s-flaky.jsonl"), "half")
    assert :ok = perform_job(job)

    assert_receive {:backfill_tab,
                    {:import, _, %{done: true, imported: [%{session_id: "s-flaky"}]}}}

    assert %Import{files: [file]} = Archive.for_project(project)
    assert file.name == "20261103T090000Z__annex__work__s-flaky.jsonl"

    assert :ok = perform_job(ImportSessions, args)
    assert_receive {:backfill_tab, {:import, _, %{done: true, skipped: skipped}}}
    assert %{why: "Already imported."} = Enum.find(skipped, &(&1.session_id == "s-flaky"))

    # Every file went in under a change of its own, and staging is gone.
    assert File.ls(Path.join(Ontic.Paths.state_dir(), "backfill-staging")) in [
             {:ok, []},
             {:error, :enoent}
           ]
  end

  @tag spec: "ontic.repo_backfill.chunks_per_file"
  test "chunks never cross two sessions, and a chunk's records come from its one file",
       %{project: project} do
    limits = %{chunk_tokens: 100_000}
    put_env(Ontic.Backfill, extractor: Ontic.BackfillHelper.FakeExtractor, limits: limits)
    a = jsonl!(downloads(), "a.jsonl", 1, 3, ~U[2026-10-01 09:00:00Z])
    b = jsonl!(downloads(), "b.jsonl", 4, 3, ~U[2026-10-02 09:00:00Z])
    {:ok, _} = Archive.import(project, [a], append: true, sessions: [session("sa")])
    {:ok, archive} = Archive.import(project, [b], append: true, sessions: [session("sb")])

    assert Backfill.missing(project) == []
    run = started_run!(project)
    assert run.status == :running
    assert run.source_list_id == nil

    chunks = Repo.all(from c in Chunk, where: c.run_id == ^run.id, order_by: c.n)
    assert [first, second] = chunks
    [file_a, file_b] = archive.files
    assert Enum.all?(first.items, &(&1["file_id"] == file_a.id))
    assert Enum.all?(second.items, &(&1["file_id"] == file_b.id))

    # The other file can be gone: a chunk reads only its own.
    File.chmod!(file_a.path, 0o644)
    File.rm!(file_a.path)
    assert {:ok, records} = Reader.chunk_records(second, Archive.for_project(project))
    assert Enum.map(records, & &1.uuid) == Enum.map(4..6, &uuid/1)

    # Weeks later it knows its file and its first and last record alone.
    short = %{second | items: [hd(second.items)]}
    assert Reader.chunk_records(short, Archive.for_project(project)) == {:ok, records}
  end

  @tag spec: "ontic.repo_backfill.start_without_questions"
  @tag spec: "ontic.repo_backfill.empty_file_marker"
  test "missing inputs refuse start, empty sessions fail start with a reason, and approved sources join retry",
       %{project: project} do
    assert Backfill.missing(project) == [:inputs]
    assert {:error, {:missing, [:inputs]}} = Backfill.start(project)
    assert Backfill.message(:inputs) =~ "Import sessions or add a source"

    # The owner's own tap starts it anyway, and the run says what it needs.
    assert {:ok, %Run{} = early} = Backfill.start(project, now: true)
    assert %{cancelled: 1} = Oban.drain_queue(queue: :default)
    assert %Run{status: :start_failed, reason: "Nothing to read yet." <> _} = Repo.reload!(early)

    empty = Path.join(downloads(), "empty.jsonl")
    File.mkdir_p!(downloads())
    File.write!(empty, "\n")
    {:ok, _} = Archive.import(project, [empty], append: true, sessions: [session("se")])

    {:ok, run} = Backfill.start(project)
    assert %{cancelled: 1} = Oban.drain_queue(queue: :default)
    assert %Run{status: :start_failed, reason: reason} = Repo.reload!(run)
    assert reason == "Nothing to read: the imported sessions hold no records."
    assert all_enqueued(queue: :backfill) == []
    refute_enqueued(worker: Start, args: %{"run_id" => run.id})

    # A source approved after the failed start joins the retry.
    list = approved_sources!(project)
    assert {:ok, %Run{status: :starting, source_list_id: list_id}} = Backfill.start(project)
    assert list_id == list.id
    assert %{failure: 0} = Oban.drain_queue(queue: :default)
    assert %Run{status: :running} = Repo.reload!(run)

    # The empty file is read once, as a done marker that no count shows.
    assert [%Chunk{source: :archive, status: :done, record_count: 0}, %Chunk{source: :artifacts}] =
             Repo.all(from c in Chunk, where: c.run_id == ^run.id, order_by: c.source)

    assert [%{source: :artifacts, chunks: 1}] = Backfill.status(project).sources
  end

  @tag spec: "ontic.repo_backfill.domain_runtime"
  test "a personal project's backfill checks headroom on, and runs extractors on, a personal profile" do
    put_env(Ontic.Backfill,
      extractor: Ontic.BackfillHelper.FakeExtractor,
      headroom: __MODULE__.Headroom
    )

    put_env(__MODULE__.Headroom, test: self())

    {:ok, personal} =
      Projects.create(:owner, %{
        name: "Diary",
        slug: "diary-#{System.unique_integer([:positive])}",
        domain: :personal
      })

    {:ok, work} =
      Projects.create(:owner, %{
        name: "Ops",
        slug: "ops-#{System.unique_integer([:positive])}",
        domain: :work
      })

    runtime = Backfill.extractor_runtime(personal)
    assert Domains.domain_of({runtime.harness, runtime.profile}) == :personal
    assert %{harness: :claude, profile: "work"} = Backfill.extractor_runtime(work)

    archive!(personal, [record(1, "a personal turn")])
    _run = started_run!(personal)
    assert_received {:headroom, harness, profile}
    assert {harness, profile} == {runtime.harness, runtime.profile}
    assert Backfill.profile_label(personal) == "Claude #{runtime.profile}"
  end

  defp note!(ctx, chunk) do
    {:ok, _} =
      FakeExtractor.propose(ctx, %{
        "subject" => "Support triage",
        "subject_kind" => "project",
        "predicate" => "note",
        "value" => "#{chunk.source} part #{chunk.n}",
        "from" => hd(chunk.items)["id"]
      })

    :ok
  end

  @tag spec: "ontic.repo_backfill.import_job"
  test "an import waits for the one that started first, even a younger one", %{project: project} do
    now = DateTime.utc_now()

    [older, younger] =
      for {id, started} <- [{"sa", now}, {"sb", DateTime.add(now, -1)}] do
        {:ok, job} = ImportSessions.enqueue(project, [session(id)])
        job |> Ecto.Changeset.change(state: "executing", attempted_at: started) |> Repo.update!()
      end

    assert {:snooze, _} = ImportSessions.perform(older)
    assert :ok = ImportSessions.perform(younger)
  end

  @tag spec: "ontic.repo_backfill.one_shot"
  @tag spec: "ontic.repo_backfill.incremental"
  @tag spec: "ontic.repo_backfill.harness_records"
  test "an import and a source list wait for the next pass, and a done run reads only what is new",
       %{project: project} do
    put_env(FakeExtractor, test: self(), script: fn chunk, ctx -> note!(ctx, chunk) end)
    first_notes = notes!()

    a = jsonl!(downloads(), "a.jsonl", 1, 2, ~U[2026-10-01 09:00:00Z])
    b = jsonl!(downloads(), "b.jsonl", 3, 2, ~U[2026-10-02 09:00:00Z])
    {:ok, _} = Archive.import(project, [a], append: true, sessions: [session("sa")])

    first_list =
      approved_sources!(project, [
        %{"kind" => "artifacts", "name" => first_notes, "reason" => "Notes"}
      ])

    run = started_run!(project)
    assert Backfill.active_run?(project)

    assert {:error, :run_exists} =
             Archive.import(project, [b], append: true, sessions: [session("sb")])

    # An import waits for the pass, and a new list leaves the pass its own.
    assert {:ok, import} = ImportSessions.enqueue(project, [session("sb")])
    assert {:snooze, _} = perform_job(ImportSessions, import.args)
    Oban.cancel_job(import)

    assert {:ok, _} =
             Sources.propose_list(:owner, project, [
               %{"kind" => "artifacts", "name" => first_notes, "reason" => "Notes"}
             ])

    assert Repo.reload!(run).source_list_id == first_list.id
    assert {:error, :running} = Backfill.continue(project)

    drain!()
    refute Backfill.active_run?(project)

    run = Repo.reload!(run)
    assert %Run{status: :done, digest_item_id: first_digest} = run
    first_consolidated = run.consolidated_at
    [archive_fact] = Repo.all(from f in Fact, where: f.value_text == "archive part 0")
    {:ok, _} = Ontology.confirm(:owner, archive_fact.id)
    [source_fact] = Repo.all(from f in Fact, where: f.value_text == "artifacts part 0")
    {:ok, _} = Ontology.retract(:owner, source_fact.id, "Wrong folder")
    assert {:error, :nothing_new} = Backfill.continue(project)

    # Sessions of the other three harnesses join the done run's archive.
    root = Ontic.TestTmp.dir!("bf3-pass")
    {codex_id, codex} = codex_rollout!(Path.join(root, "codex"), "/repo", [])
    agy_id = Ecto.UUID.generate()
    agy = agy_transcript!(Path.join(root, "gemini"), agy_id, agy_turn())
    {grok_id, grok} = grok!(Path.join(root, "grok"), "/repo")

    for {path, harness, id} <- [
          {codex, :codex, codex_id},
          {agy, :antigravity, agy_id},
          {grok, :grok, grok_id}
        ] do
      s = %{host: Instances.name(), harness: harness, profile: "p1", session_id: id}
      {:ok, _} = Archive.import(project, [path], append: true, sessions: [s])
    end

    # A newer list may drop the source the run read, and its approval
    # replaces the older approved list.
    second_notes = notes!()
    new_source = %{"kind" => "artifacts", "name" => second_notes, "reason" => "More notes"}

    assert {:ok, %{sources: [%{"name" => ^second_notes}]}} =
             Sources.propose_list(:owner, project, [new_source])

    old_source = %{"kind" => "artifacts", "name" => first_notes, "reason" => "Notes"}
    {:ok, list} = Sources.propose_list(:owner, project, [old_source, new_source])

    assert %{files: [_, _, _], sources: [%{"name" => ^second_notes}]} =
             Backfill.pending_inputs(project)

    {:ok, _} = Sources.approve_list(:owner, list.id)
    assert Repo.reload!(first_list).status == :replaced
    assert Sources.approved_list(project).id == list.id

    # A refresh moved the first folder's mark past what any chunk read.
    key = Sources.mark_key(%{"kind" => "artifacts", "name" => second_notes})
    Sources.put_marks!(project, %{key => "2099-01-01T00:00:00Z"})

    {:ok, run} = Backfill.continue(project)
    assert %Run{status: :starting, finished_at: nil, digest_item_id: ^first_digest} = run
    assert run.source_list_id == list.id

    # Stale jobs of the last pass leave the start alone.
    old = Repo.get_by!(Chunk, run_id: run.id, source: :archive, n: 0)
    status!(old, :failed)
    assert {:error, :starting} = Backfill.retry(old.id)
    status!(Repo.reload!(old), :done)
    assert :ok = perform_job(Ontic.Jobs.Backfill.Merge, %{"run_id" => run.id})
    assert {:ok, :open} = Digest.consolidate(Repo.reload!(run))
    assert %Run{status: :starting} = Repo.reload!(run)

    drain!()

    run = Repo.reload!(run)
    assert %Run{status: :done, consolidated_at: ^first_consolidated} = run

    chunks = Repo.all(from c in Chunk, where: c.run_id == ^run.id, order_by: [c.source, c.n])

    assert Enum.map(chunks, &{&1.source, &1.n}) ==
             [archive: 0, archive: 1, archive: 2, archive: 3, artifacts: 0, artifacts: 1]

    # The first pass's chunks ran once; the new pass read only new inputs.
    assert Enum.all?(chunks, &(&1.attempts == 1 and &1.status == :done))
    assert Repo.get_by!(Chunk, run_id: run.id, source: :artifacts, n: 1).target == second_notes

    harnesses =
      for c <- chunks, c.source == :archive do
        file = Repo.get!(ArchiveFile, hd(c.items)["file_id"])
        Archive.file_harness(file.name)
      end

    assert harnesses == [:claude, :codex, :antigravity, :grok]

    # No fact twice, and the owner's review of the first pass stands.
    values = Repo.all(from f in Fact, where: f.predicate == "note", select: f.value_text)
    assert Enum.sort(values) == Enum.sort(Enum.uniq(values))
    assert length(values) == 6
    assert Repo.reload!(archive_fact).review == :confirmed

    assert %Fact{end_reason: :retracted, retired_at: %DateTime{}} = Repo.reload!(source_fact)

    refute Repo.exists?(
             from f in Fact, where: f.value_text == "artifacts part 0" and is_nil(f.retired_at)
           )

    for fact <- Repo.all(from f in Fact, where: f.predicate == "note") do
      assert Repo.aggregate(from(fs in FactSource, where: fs.fact_id == ^fact.id), :count) == 1
    end

    # The old digest gives way to one that counts both passes.
    assert %{status: :settled} = Pending.get(first_digest)
    assert [item] = Pending.open_for(:digest, "backfill_run_id", run.id)
    assert item.id == run.digest_item_id

    # The refresh's newer mark stays.
    assert Sources.marks(project)[key] == "2099-01-01T00:00:00Z"
    assert {:error, :nothing_new} = Backfill.continue(project)
  end
end
