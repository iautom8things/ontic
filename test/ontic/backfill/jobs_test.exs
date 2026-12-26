Code.require_file("backfill_helper.exs", __DIR__)

defmodule Ontic.Backfill.JobsTest do
  # The chunk jobs with a fake extractor that writes candidates through
  # candidates.propose: chunk status as the idempotence key, retries that
  # replace their candidates, the quota wait, Consolidate, and the queue
  # and schedule config.
  use OnticWeb.ConnCase, async: true

  @moduletag :backfill
  use Oban.Testing, repo: Ontic.Repo

  import Ecto.Query
  import Ontic.BackfillHelper
  import Ontic.ToolsHelpers

  alias Ontic.{Backfill, Ontology, Pending, Repo}
  alias Ontic.Backfill.{Candidate, Candidates, Chunk, Work}
  alias Ontic.BackfillHelper.FakeExtractor
  alias Ontic.Jobs.Backfill.{ArchiveChunk, Consolidate}
  alias Ontic.Ontology.{Fact, FactSource, Node}

  setup :clean_secrets

  setup do
    seeded = fresh_project!()
    room!()
    put_env(Ontic.Backfill, extractor: FakeExtractor, limits: %{chunk_tokens: 300})
    put_env(FakeExtractor, test: self())
    %{seeded: seeded, triage: seeded.triage}
  end

  # One chunk per record: each record measures about 250 tokens.
  defp started!(triage, records) do
    archive!(
      triage,
      for(n <- 1..records, do: record(n, String.duplicate("poller ", 140) <> "#{n}"))
    )

    questions!(triage)
    approved_sources!(triage)
    started_run!(triage)
  end

  defp chunk_n(run, n), do: Repo.get_by!(Chunk, run_id: run.id, source: :archive, n: n)

  defp script!(fun), do: put_env(FakeExtractor, test: self(), script: fun)

  defp note!(ctx, chunk, value) do
    {:ok, _} =
      FakeExtractor.propose(ctx, %{
        "subject" => "Support triage",
        "subject_kind" => "project",
        "predicate" => "note",
        "value" => value,
        "from" => hd(chunk.items)["id"]
      })
  end

  @tag spec: "ontic.backfill.kind_definitions_in_prompt"
  test "the source prompt defines kinds and falls back to the approved label" do
    assert {:ok, _} =
             Ontology.propose_kind(:owner, %{
               key: "runbook",
               label: "Runbook",
               family: :artifacts
             })

    prompt = Ontic.Backfill.Prompt.source(%Chunk{source: :slack, target: "#triage"}, [], 1, 1)

    assert prompt =~ "Kinds:\n- agent: software that acts on its own"
    assert prompt =~ "- person: a human being."
    assert prompt =~ "- conversation: one chat or agent session"
    assert prompt =~ "- runbook: Runbook\n"

    assert prompt =~
             "An @ followed by an id, such as @U0123ABCD, is a Slack account. Name a person only when the text gives the name."
  end

  @tag spec: "ontic.backfill.decision_records_extracted"
  test "the prompt asks for a decision's record only as the text states it" do
    prompt = Ontic.Backfill.Prompt.source(%Chunk{source: :slack, target: "#triage"}, [], 1, 1)

    assert prompt =~ "decided_by (node, many)"
    assert prompt =~ "because (value, many)"
    assert prompt =~ "supersedes (node, many)"
    assert prompt =~ "each only when the text states it. Leave out what the text does not state."
    assert prompt =~ "pass sent_by_agent true. It is information only"
  end

  @tag spec: "ontic.backfill.chunk_status_idempotence"
  @tag spec: "ontic.backfill.scn.done_chunk_skipped"
  test "a job for a done chunk finishes without a session or a candidate", %{triage: triage} do
    run = started!(triage, 8)
    seven = chunk_n(run, 7)
    status!(seven, :done)

    assert :ok = perform_job(ArchiveChunk, %{"chunk_id" => seven.id})
    refute_received {:extractor_started, _, _}
    refute Repo.exists?(from c in Candidate, where: c.chunk_id == ^seven.id)
  end

  @tag spec: "ontic.backfill.chunk_status_idempotence"
  test "a job for a failed chunk leaves it for Retry", %{triage: triage} do
    run = started!(triage, 1)
    chunk = chunk_n(run, 0)
    status!(chunk, :failed)

    assert :ok = perform_job(ArchiveChunk, %{"chunk_id" => chunk.id})
    refute_received {:extractor_started, _, _}
    assert Repo.reload!(chunk).status == :failed
  end

  @tag spec: "ontic.backfill.chunk_status_idempotence"
  @tag spec: "ontic.backfill.digest_contents"
  @tag spec: "ontic.backfill.scn.retry_replaces_candidates"
  test "a retried chunk's live candidates are its last attempt's, and only they become facts",
       %{triage: triage} do
    run = started!(triage, 3)
    eight = chunk_n(run, 1)

    script!(fn chunk, ctx ->
      cond do
        chunk.id != eight.id ->
          :ok

        chunk.attempts == 1 ->
          Enum.each(["value A", "value B", "value C"], &note!(ctx, chunk, &1))
          {:error, :crashed}

        true ->
          Enum.each(["value A", "value D"], &note!(ctx, chunk, &1))
          :ok
      end
    end)

    drain!()
    assert %Chunk{status: :failed, reason: "The extractor session crashed."} = Repo.reload!(eight)
    first = Repo.reload!(run)
    assert first.status == :done and first.finished_at != nil

    before = all_enqueued(queue: :backfill)
    assert {:ok, _} = Backfill.retry(eight.id)
    [job] = all_enqueued(queue: :backfill) -- before
    assert job.args == %{"chunk_id" => eight.id}
    assert %{status: :running, finished_at: nil} = Repo.reload!(run)

    drain!()

    # The run is done again, and its one open digest counts the retry.
    run = Repo.reload!(run)
    assert run.status == :done and run.finished_at != nil
    assert Pending.get(first.digest_item_id).status == :settled
    assert [item] = Pending.open_for(:digest, "backfill_run_id", run.id)
    assert item.id == run.digest_item_id
    assert item.refs["facts"] == 2

    eight = Repo.reload!(eight)
    assert eight.status == :done
    assert eight |> Candidates.live() |> Enum.map(& &1.value) == ["value A", "value D"]

    facts = Repo.all(from f in Fact, where: f.predicate == "note", select: f.value_text)
    assert Enum.sort(facts) == ["value A", "value D"]

    for value <- ["value A", "value D"] do
      fact = Repo.get_by!(Fact, value_text: value)
      assert Repo.aggregate(from(fs in FactSource, where: fs.fact_id == ^fact.id), :count) == 1
    end
  end

  @tag spec: "ontic.backfill.quota_retries_one_item"
  @tag spec: "ontic.backfill.scn.quota_one_item"
  test "chunks that meet the quota wait for the reset under one item and run again on their own",
       %{triage: triage} do
    run = started!(triage, 6)
    reset = DateTime.utc_now() |> DateTime.add(5400) |> DateTime.truncate(:second)

    # Chunks 2, 3 and 4 meet the quota on any turn before the reset.
    script!(fn chunk, _ctx ->
      if chunk.n in [2, 3, 4] and not Process.get(:after_reset, false),
        do: {:quota, reset},
        else: :ok
    end)

    drain!()

    for n <- [2, 3, 4] do
      chunk = chunk_n(run, n)
      assert chunk.status == :waiting
      assert DateTime.compare(chunk.retry_at, reset) != :lt
    end

    states =
      for job <- Repo.all(Oban.Job),
          job.args["chunk_id"] in Enum.map([2, 3, 4], &chunk_n(run, &1).id),
          do: job.state

    assert states != [] and "discarded" not in states

    assert [_one] =
             Enum.filter(
               Pending.open_for(:report, "backfill_run_id", run.id),
               &(&1.refs["about"] == "quota")
             )

    assert Pending.list_open(DateTime.utc_now(), kind: :quota_turn) == []

    # After the reset each waiting chunk runs again, with no tap.
    later = DateTime.add(reset, 60)
    Process.put(:after_reset, true)
    for n <- [2, 3, 4, 5], do: Work.perform(chunk_n(run, n).id, now: later)
    assert Enum.map(0..5, &chunk_n(run, &1).status) == List.duplicate(:done, 6)
  end

  @tag spec: "ontic.backfill.consolidate_once_proposes"
  @tag spec: "ontic.backfill.scn.consolidate_proposes_only"
  test "Consolidate lists near-match nodes as a proposed merge, changes nothing and runs once",
       %{triage: triage} do
    run = run!(triage)

    for name <- ["Zuri Jobs", "Zuri Jobse"] do
      {:ok, node} =
        Ontology.create_node(:owner, %{kind: :person, name: name, project_id: triage.id})

      {:ok, _} =
        Ontology.assert(:owner, %{
          subject_id: node.id,
          predicate: "note",
          value: "#{name} on call",
          project_id: triage.id
        })
    end

    snapshot = fn ->
      {Repo.all(from n in Node, order_by: n.id), Repo.all(from f in Fact, order_by: f.id)}
    end

    before = snapshot.()

    # The searches for near duplicates outlast a transaction's time limit on a
    # big run, so they read before the change opens.
    test = self()
    handler = "digest-reads-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:ontic, :repo, :query],
      fn _event, _measure, %{query: sql}, _config ->
        if self() == test and sql =~ "similarity(",
          do: send(test, {:searched, Repo.in_transaction?()})
      end,
      nil
    )

    assert :ok = Consolidate.perform(%Oban.Job{args: %{"run_id" => run.id}})
    :telemetry.detach(handler)
    if Repo.__adapter__() == Ecto.Adapters.Postgres, do: assert_received({:searched, false})
    refute_received {:searched, true}
    run = Repo.reload!(run)
    item = Pending.get(run.digest_item_id)
    assert [[_, _, _]] = item.refs["node_merges"]

    assert [%{kind: "person", a: %{name: a}, b: %{name: b}}] = Backfill.digest(run).node_merges
    assert Enum.sort([a, b]) == ["Zuri Jobs", "Zuri Jobse"]
    assert snapshot.() == before

    assert :ok = Consolidate.perform(%Oban.Job{args: %{"run_id" => run.id}})
    assert Repo.aggregate(from(i in Ontic.Pending.Item, where: i.kind == :digest), :count) == 1
  end
end
