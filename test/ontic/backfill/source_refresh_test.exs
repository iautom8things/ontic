Code.require_file("backfill_helper.exs", __DIR__)

defmodule Ontic.Backfill.SourceRefreshTest do
  # Check sources for updates: a done run reads its sources again from
  # where their last done chunk stopped, runs no extractor when nothing is
  # new, and leaves the digest as it was when the pass adds nothing.
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :backfill

  import Ontic.BackfillHelper
  import Ontic.ToolsHelpers, only: [clean_secrets: 1, put_env: 2]

  alias Ontic.{Backfill, Pending, Repo}
  alias Ontic.Backfill.{Chunk, Run, Work}
  alias Ontic.BackfillHelper.{FakeBw, FakeExtractor}
  alias Ontic.Sources.Fetch

  setup :clean_secrets

  setup do
    %{triage: project} = fresh_project!()
    room!()
    put_env(Ontic.Backfill, extractor: FakeExtractor)

    put_env(FakeExtractor,
      test: self(),
      script: fn chunk, ctx ->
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
    )

    %{project: project}
  end

  defp aged!(path, days), do: File.touch!(path, System.os_time(:second) - days * 86_400)

  @tag skip: awaits(:search)
  @tag spec: "ontic.repo_backfill.source_refresh"
  test "a refresh pass reads only what each source added since, and one that finds nothing keeps the digest",
       %{project: project} do
    dir = notes!()
    first = Path.join(dir, "triage.md")
    aged!(first, 2)
    approved_sources!(project, [%{"kind" => "artifacts", "name" => dir, "reason" => "Notes"}])
    run = started_run!(project)
    drain!()
    %Run{status: :done, digest_item_id: digest} = Repo.reload!(run)
    assert {:error, :nothing_new} = Backfill.continue(project)

    # The refresh chunk is in place before the start job runs, and the
    # start job enqueues it ahead of any archive chunk.
    assert {:ok, %Run{status: :starting}} = Backfill.continue(project, refresh_sources: true)
    refresh = Repo.get_by!(Chunk, run_id: run.id, source: :artifacts, n: 1)
    assert %Chunk{status: :pending, target: ^dir} = refresh
    assert %{success: 1} = Oban.drain_queue(queue: :default)

    assert_enqueued(
      worker: Ontic.Jobs.Backfill.Artifacts,
      args: %{"chunk_id" => refresh.id},
      priority: 1
    )

    # Nothing changed since the first read: no extractor runs, and the
    # run finishes with the old digest still open.
    assert DateTime.compare(Work.since(refresh), Ontic.Backfill.Records.usec(mtime(first))) == :eq
    drain!()
    refresh_id = refresh.id
    refute_received {:extractor_started, ^refresh_id, _}
    assert %Chunk{status: :done, items: []} = Repo.reload!(refresh)

    assert %Run{status: :done, digest_item_id: ^digest, reason: reason} = Repo.reload!(run)
    assert reason =~ "found nothing new"
    assert %{status: :open} = Pending.get(digest)
    assert [_one] = Pending.open_for(:digest, "backfill_run_id", run.id)

    # A file changed since: only it is read, and the pass writes a digest.
    later = Path.join(dir, "later.md")
    File.write!(later, "The poller moved to every 5 minutes.")
    {:ok, _} = Backfill.continue(project, refresh_sources: true)
    drain!()

    assert %Chunk{status: :done, items: [%{"id" => ^later}]} =
             Repo.get_by!(Chunk, run_id: run.id, source: :artifacts, n: 2)

    assert %Run{status: :done, digest_item_id: newer} = Repo.reload!(run)
    assert newer != digest
    assert %{status: :settled} = Pending.get(digest)
  end

  defp mtime(path),
    do: path |> File.stat!(time: :posix) |> Map.fetch!(:mtime) |> DateTime.from_unix!()

  @tag spec: "ontic.repo_backfill.source_refresh"
  test "a bw ticket with no time is read once, and a folder's newest file survives the file cap" do
    board = Ontic.TestTmp.board!(Path.join(Ontic.TestTmp.dir!("refresh-bw"), "triage"))
    put_env(Ontic.Bw, impl: FakeBw, boards: [board])

    put_env(FakeBw,
      tickets: [
        %{
          "id" => "tri-1",
          "title" => "Old",
          "status" => "open",
          "updated_at" => "2026-11-01T09:00:00Z"
        },
        %{"id" => "tri-2", "title" => "No time", "status" => "open"},
        %{
          "id" => "tri-3",
          "title" => "New",
          "status" => "open",
          "updated_at" => "2026-11-30T09:00:00Z"
        }
      ]
    )

    assert {:ok, all} = Fetch.bw(board)
    other = Ontic.TestTmp.board!(Path.join(Path.dirname(board), "other"))
    put_env(Ontic.Bw, impl: FakeBw, boards: [board, other])
    assert {:ok, other_items} = Fetch.bw(other)
    first = hd(all).locator
    second = hd(other_items).locator
    assert first["id"] == second["id"]
    assert first["instance_id"] == Ontic.Instances.local!().id
    assert first["board_uuid"] != second["board_uuid"]
    wrong = Map.merge(first, %{"kind" => "bw", "board" => other})

    assert {:error, "The citation belongs to another board or instance."} =
             Ontic.Sources.read(wrong, scope: :all)

    assert Enum.map(all, & &1.id) |> Enum.sort() == ~w(tri-1 tri-2 tri-3)
    assert {:ok, [%{id: "tri-3"}]} = Fetch.bw(board, since: ~U[2026-11-15 00:00:00Z])

    # 201 files, and the one changed since sorts last by name.
    dir = Ontic.TestTmp.dir!("refresh-cap")

    for i <- 0..199 do
      path = Path.join(dir, "a#{String.pad_leading("#{i}", 3, "0")}.md")
      File.write!(path, "note #{i}")
      aged!(path, 3)
    end

    newest = Path.join(dir, "z-newest.md")
    File.write!(newest, "the newest note")

    since = DateTime.add(DateTime.utc_now(), -1, :day)
    assert {:ok, [%{id: ^newest}]} = Fetch.artifacts(dir, since: since)
  end
end
