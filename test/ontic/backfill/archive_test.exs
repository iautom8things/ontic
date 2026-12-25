Code.require_file("backfill_helper.exs", __DIR__)

defmodule Ontic.Backfill.ArchiveTest do
  # Reading the frozen archive: the chunker over the reader's records, and
  # the archive tools an extractor pages and searches with. The reader opens
  # the archive's own files, so what an agent reads is what they store.
  use OnticWeb.ConnCase, async: true

  @moduletag :backfill

  import Ecto.Query
  import Ontic.BackfillHelper
  import Ontic.ToolsHelpers

  alias Ontic.{Projects, Repo, Tools}
  alias Ontic.Backfill.{Chunk, Chunker, Merge, Reader, Records}
  alias Ontic.Ontology.{Fact, FactSource, Source}

  setup :clean_secrets

  setup do
    seeded = fresh_project!()
    room!()
    put_env(Ontic.Backfill, extractor: Ontic.BackfillHelper.FakeExtractor)
    put_env(Ontic.BackfillHelper.FakeExtractor, test: self())
    %{seeded: seeded, triage: seeded.triage}
  end

  defp limits!(limits),
    do: put_env(Ontic.Backfill, extractor: Ontic.BackfillHelper.FakeExtractor, limits: limits)

  defp start!(triage) do
    questions!(triage)
    approved_sources!(triage)
    started_run!(triage)
  end

  defp archive_chunks(run),
    do:
      Repo.all(
        from c in Chunk, where: c.run_id == ^run.id and c.source == :archive, order_by: c.n
      )

  defp ids(chunk), do: Enum.map(chunk.items, & &1["id"])

  defp text(chars, label), do: String.pad_trailing(label <> " ", chars, "x")

  @tag spec: "ontic.backfill.chunks_by_token_budget"
  @tag spec: "ontic.backfill.scn.budget_and_compaction_skip"
  @tag spec: "ontic.backfill.chunks_keep_no_text"
  @tag spec: "ontic.backfill.scn.chunks_hold_no_text"
  test "chunks follow a token budget, skip compaction summaries, and keep no record text",
       %{triage: triage} do
    limits!(%{chunk_tokens: 1_000, excerpt_tokens: 200, page_tokens: 1_000})

    records =
      for n <- 1..24 do
        cond do
          n == 5 ->
            record(n, "Zuri moved the poller to 15 minutes CHUNK-TEXT-7731")

          n == 9 ->
            record(n, "This session is being continued from a previous conversation.",
              extra: %{"isCompactSummary" => true}
            )

          n == 14 ->
            record(
              n,
              [
                %{
                  "type" => "tool_result",
                  "tool_use_id" => "t1",
                  "content" => String.duplicate("y", 40_000)
                }
              ],
              role: "user"
            )

          rem(n, 3) == 0 ->
            record(
              n,
              [
                %{"type" => "text", "text" => text(500, "reply #{n}")},
                %{
                  "type" => "tool_use",
                  "name" => "Bash",
                  "input" => %{"command" => String.duplicate("ls ", 200)}
                }
              ],
              role: "assistant"
            )

          true ->
            record(n, text(700, "turn #{n}"))
        end
      end

    archive = archive!(triage, records)
    run = start!(triage)
    chunks = archive_chunks(run)

    assert chunks |> Enum.flat_map(&ids/1) == for(n <- 1..24, n != 9, do: uuid(n))

    for chunk <- chunks do
      assert chunk.token_count <= 1_000 or chunk.record_count == 1
      assert chunk.first_uuid == hd(ids(chunk))
      assert chunk.last_uuid == List.last(ids(chunk))
      assert chunk.archive_id == archive.id
    end

    {:ok, read} = Reader.records(archive)

    assert Enum.map(chunks, &ids/1) ==
             for(chunk <- Chunker.chunk(read, 1_000), do: Enum.map(chunk.records, & &1.uuid))

    fourteen = Enum.find(read, &(&1.uuid == uuid(14)))
    assert fourteen.tokens <= 200
    call = Enum.find(read, &(&1.uuid == uuid(3)))
    assert call.text =~ "[tool Bash]"
    assert call.tokens < Records.tokens(text(500, "") <> String.duplicate("ls ", 200))

    drain!()

    for table <- ["backfill_chunks", "backfill_runs"] do
      %{rows: [_ | _] = rows} = Repo.query!("SELECT * FROM #{table}")
      text = inspect(rows, limit: :infinity, printable_limit: :infinity)
      refute text =~ "CHUNK-TEXT-7731", "#{table} holds record text"
    end

    for chunk <- archive_chunks(run) do
      assert %Chunk{status: :done, attempts: 1} = chunk
    end
  end

  @tag spec: "ontic.backfill.locators_by_record_uuid"
  @tag spec: "ontic.backfill.scn.locator_survives_skipped_record"
  test "a fact's archive source names the archive and the record's uuid, which still resolves",
       %{triage: triage} do
    target = "4c1e9a02-77b3-4f0e-9d4b-0a8f5e2d6c11"

    records =
      for n <- 1..10 do
        if n == 7,
          do: record(n, "Zuri Yale owns the poller now", uuid: target),
          else: record(n, text(200, "turn #{n}"))
      end

    archive = archive!(triage, records)
    run = start!(triage)

    put_env(Ontic.BackfillHelper.FakeExtractor,
      script: fn chunk, ctx ->
        if target in ids(chunk) do
          {:ok, _} =
            Ontic.BackfillHelper.FakeExtractor.propose(ctx, %{
              "subject" => "Support triage",
              "subject_kind" => "project",
              "predicate" => "note",
              "value" => "Zuri Yale owns the poller",
              "from" => target
            })
        end

        :ok
      end
    )

    drain!()
    {:ok, _} = Merge.run(Repo.reload!(run))

    [source] =
      Repo.all(
        from s in Source,
          join: fs in FactSource,
          on: fs.source_id == s.id,
          join: f in Fact,
          on: f.id == fs.fact_id,
          where: s.kind == :archive_turn and f.value_text == "Zuri Yale owns the poller"
      )

    assert source.locator == %{"archive_id" => archive.id, "uuid" => target}

    # A later read of the archive without record 2.
    later =
      records |> Enum.reject(&(&1["uuid"] == uuid(2))) |> Enum.map_join("\n", &Jason.encode!/1)

    assert %{text: "Zuri Yale owns the poller now"} =
             Enum.find(Records.parse(later), &(&1.uuid == source.locator["uuid"]))
  end

  # 24 records: 1 to 6 at 300 tokens, 7 onward at 225, so with a budget of
  # 1,800 chunk 1 holds records 7 to 14.
  defp paged_archive!(triage, mark \\ "") do
    records =
      for n <- 1..24 do
        record(n, text(if(n <= 6, do: 1_200, else: 900), "turn #{n} poller #{mark}"))
      end

    archive!(triage, records)
  end

  @tag spec: "ontic.backfill.archive_tools_one_archive"
  @tag spec: "ontic.backfill.scn.read_chunk_pages"
  test "read_chunk pages a chunk within the page budget, every record once",
       %{triage: triage, seeded: seeded} do
    limits!(%{chunk_tokens: 1_800, page_tokens: 1_000})
    paged_archive!(triage)
    run = start!(triage)

    assert Enum.map(archive_chunks(run), & &1.n) == [0, 1, 2, 3]
    one = Enum.find(archive_chunks(run), &(&1.n == 1))
    assert {one.first_uuid, one.last_uuid, one.token_count} == {uuid(7), uuid(14), 1_800}

    ctx = ctx(session!(seeded.extractor, %{kind: :extractor}))

    pages =
      Stream.unfold(:first, fn
        nil ->
          nil

        cursor ->
          args =
            if cursor == :first, do: %{"chunk" => 1}, else: %{"chunk" => 1, "cursor" => cursor}

          {:ok, page} = Tools.call(ctx, "archive.read_chunk", args)
          {page, page.next_cursor}
      end)
      |> Enum.to_list()

    assert length(pages) == 2

    for page <- pages do
      assert page.records |> Enum.map(&Records.tokens(&1.text)) |> Enum.sum() <= 1_000
    end

    assert pages |> Enum.flat_map(& &1.records) |> Enum.map(& &1.uuid) == Enum.map(7..14, &uuid/1)
  end

  @tag spec: "ontic.backfill.archive_tools_one_archive"
  @tag spec: "ontic.backfill.scn.search_capped_to_one_archive"
  @tag spec: "ontic.visibility.transcripts_as_stored"
  @tag spec: "ontic.visibility.scn.archive_reads_as_stored"
  test "search and read_chunk cap to this project's archive and return text as stored",
       %{triage: triage, seeded: seeded} do
    limits!(%{search_cap: 5})
    key = "ghp_" <> for(_ <- 1..36, into: "", do: <<Enum.random(?a..?z)>>)
    quoted = ~s(Zuri said "move the poller to 15 minutes")

    records =
      for n <- 1..20 do
        cond do
          n == 1 -> record(1, "the poller deploy key is #{key}")
          n == 2 -> record(2, quoted)
          n <= 12 -> record(n, "turn #{n}: the poller moved")
          true -> record(n, "turn #{n}: lunch")
        end
      end

    archive!(triage, records)
    start!(triage)
    {:ok, ops} = Projects.create(:owner, %{name: "Ops", slug: "ops", domain: :work})
    archive!(ops, [record(1, "OTHER-ARCHIVE the poller too")], "other.jsonl")

    ctx = ctx(session!(seeded.extractor, %{kind: :extractor}))
    assert {:ok, found} = Tools.call(ctx, "archive.search", %{"q" => "poller"})
    assert length(found.matches) == 5
    assert found.left_out == 7
    refute inspect(found) =~ "OTHER-ARCHIVE"

    assert {:ok, page} = Tools.call(ctx, "archive.read_chunk", %{"chunk" => 0})

    assert Enum.take(Enum.map(page.records, & &1.text), 2) == [
             "the poller deploy key is #{key}",
             quoted
           ]

    assert {:ok, %{matches: [hit]}} = Tools.call(ctx, "archive.search", %{"q" => "Deploy KEY"})
    assert hit.text == "the poller deploy key is #{key}"

    assert {:ok, %{matches: [said]}} =
             Tools.call(ctx, "archive.search", %{"q" => ~s(SAID "move)})

    assert said.uuid == uuid(2)
  end
end
