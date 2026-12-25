Code.require_file("backfill_helper.exs", __DIR__)

defmodule Ontic.Backfill.DigestTest do
  # A whole run with fake extractors over the archive, a Slack channel and a
  # bw board, through to the one digest item and its Thumbs up.
  # async: false -- contends on shared triage backfill_runs unique index
  use OnticWeb.ConnCase, async: false

  @moduletag :backfill
  use Oban.Testing, repo: Ontic.Repo

  import Ecto.Query
  import Ontic.BackfillHelper
  import Ontic.ToolsHelpers

  alias Ontic.{Pending, Repo}
  alias Ontic.Backfill.{Chunk, Digest, Run}
  alias Ontic.BackfillHelper.{FakeBw, FakeExtractor, FakeMcpd}
  alias Ontic.Ontology.Fact
  alias Ontic.Pending.Item

  setup :clean_secrets

  setup do
    seeded = seed!()
    room!()
    link_kinds!()
    put_env(Ontic.Backfill, extractor: FakeExtractor, limits: %{chunk_tokens: 300})
    put_env(Ontic.Mcpd.Client, impl: FakeMcpd)
    board = Ontic.TestTmp.board!(Path.join(Ontic.TestTmp.dir!("digest"), "triage"))
    put_env(Ontic.Bw, impl: FakeBw, boards: [board])

    messages =
      for i <- 1..40,
          do:
            {"U0#{i}", "17951#{String.pad_leading("#{i}", 5, "0")}.000100",
             "message #{i} about the poller"}

    put_env(FakeMcpd,
      test: self(),
      answer: fn "slack_conversations_history", _ -> {:ok, FakeMcpd.slack(messages)} end
    )

    tickets =
      for i <- 1..12 do
        %{
          "id" => "tri-#{i}",
          "title" => "Ticket #{i}",
          "status" => "open",
          "updated_at" => "2026-11-#{10 + i}T09:00:00Z"
        }
      end

    put_env(FakeBw, tickets: tickets)
    %{seeded: seeded, triage: seeded.triage, board: board}
  end

  defp propose(ctx, chunk, i, predicate, value, opts \\ []) do
    args = %{
      "subject" => "Support triage",
      "subject_kind" => "project",
      "predicate" => predicate,
      "value" => value,
      "from" => Enum.at(chunk.items, i)["id"]
    }

    args = if v = opts[:valid_from], do: Map.put(args, "valid_from", v), else: args
    args = if e = opts[:equivalent_to], do: Map.put(args, "equivalent_to", e), else: args
    FakeExtractor.propose(ctx, args)
  end

  defp started!(triage, sources) do
    archive!(triage, for(n <- 1..6, do: record(n, String.duplicate("poller ", 140) <> "#{n}")))
    questions!(triage)
    approved_sources!(triage, sources)
    started_run!(triage)
  end

  @tag skip: awaits(:search)
  @tag spec: "ontic.backfill.digest_contents"
  @tag spec: "ontic.backfill.scn.digest_counts"
  @tag spec: "ontic.visibility.agent_text_screened"
  test "one digest counts facts per source, replacements, conflicts, merges, equivalences, secrets and coverage",
       %{triage: triage, board: board} do
    secret = "ghp_" <> for(_ <- 1..36, into: "", do: <<Enum.random(?a..?z)>>)

    use_secrets([impl: Ontic.Secrets.CLI],
      env: [
        {"PATH", fake_bin() <> ":/usr/bin:/bin"},
        {"FAKE_SECRET_SCAN", "finding"},
        {"FAKE_SECRET_SCAN_MARKER", secret}
      ],
      timeout: 5_000
    )

    run =
      started!(triage, [
        %{
          "kind" => "slack",
          "name" => "#triage",
          "id" => "C07TRIAGE",
          "reason" => "Named in 31 turns"
        },
        %{"kind" => "bw", "name" => board, "reason" => "The triage board"}
      ])

    put_env(FakeExtractor,
      test: self(),
      script: fn chunk, ctx ->
        case {chunk.source, chunk.n} do
          {:archive, 0} ->
            {:ok, _} =
              propose(ctx, chunk, 0, "poll_interval", "30 seconds",
                valid_from: "2026-10-22T00:00:00Z"
              )

            {:error, _} = propose(ctx, chunk, 0, "note", "the key is " <> secret)
            :ok

          {:archive, 1} ->
            {:ok, _} =
              propose(ctx, chunk, 0, "poll_interval", "60 seconds",
                valid_from: "2026-11-20T00:00:00Z"
              )

            {:error, _} = propose(ctx, chunk, 0, "note", "rotate " <> secret)
            :ok

          {:archive, 2} ->
            {:ok, _} =
              propose(ctx, chunk, 0, "owner", "Zuri Yale", valid_from: "2026-11-25T10:00:00Z")

            :ok

          {:archive, 3} ->
            {:ok, _} =
              propose(ctx, chunk, 0, "blocked_on", "blocked on the Salesforce sandbox refresh")

            :ok

          {:archive, 4} ->
            {:error, :crashed}

          {:archive, 5} ->
            {:ok, _} = propose(ctx, chunk, 0, "depends_on", "SFDC poller")

            {:ok, _} =
              propose(ctx, chunk, 0, "depends_on", "Salesforce poller",
                equivalent_to: ["SFDC poller"]
              )

            :ok

          {:slack, 0} ->
            {:ok, _} =
              propose(ctx, chunk, 0, "poll_interval", "90 seconds",
                valid_from: "2026-12-01T00:00:00Z"
              )

            {:ok, _} =
              propose(ctx, chunk, 1, "blocked_on", "blocked on Salesforce sandbox refresh")

            :ok

          {:bw, 0} ->
            {:ok, _} =
              propose(ctx, chunk, 0, "owner", "Ana Diaz", valid_from: "2026-11-25T10:00:00Z")

            :ok
        end
      end
    )

    drain!()

    slack = Repo.get_by!(Chunk, run_id: run.id, source: :slack)
    assert slack.record_count == 40
    assert Repo.get_by!(Chunk, run_id: run.id, source: :bw).record_count == 12

    run = Repo.reload!(run)
    assert %Run{status: :done} = run
    assert [%Item{kind: :digest} = item] = Repo.all(from i in Item, where: i.kind == :digest)
    assert item.id == run.digest_item_id
    refute item.summary =~ "Zuri"

    digest = Digest.build(run)
    assert digest.per_source == %{archive: 5, slack: 2, bw: 1}
    assert digest.replaced |> Enum.map(& &1.value) |> Enum.sort() == ["30 seconds", "60 seconds"]
    assert [%{a: %{value: _}, b: %{value: _}}] = digest.conflicts
    assert [%{similarity: 0.9}] = digest.near_duplicates
    assert [%{value: "Salesforce poller", folded_into: "SFDC poller"}] = digest.equivalences
    assert digest.secrets == 2
    assert %{done: 5, total: 6, tokens_done: done, tokens_total: total} = digest.coverage
    assert done > 0 and total > done

    assert item.refs["secrets"] == 2
    assert item.refs["coverage"]["done"] == 5
    assert item.summary =~ "left out 2 secrets"
    assert item.summary =~ "It read 5 of 6 archive parts."
  end

  @tag skip: awaits(:search)
  @tag spec: "ontic.backfill.digest_settles_only_itself"
  @tag spec: "ontic.backfill.scn.digest_thumbs_up"
  test "a Thumbs up settles the digest and leaves every fact unreviewed", %{triage: triage} do
    run = started!(triage, nil)

    put_env(FakeExtractor,
      script: fn chunk, ctx ->
        if chunk.source == :archive,
          do: {:ok, _} = propose(ctx, chunk, 0, "note", "fact #{chunk.n}")

        :ok
      end
    )

    drain!()
    run = Repo.reload!(run)
    facts = Repo.all(from f in Fact, where: f.predicate == "note")
    assert length(facts) == 6

    assert {:ok, %Item{status: :settled}} = Pending.settle(:owner, run.digest_item_id)

    assert Enum.all?(
             Repo.all(from f in Fact, where: f.predicate == "note"),
             &(&1.review == :unreviewed)
           )
  end

  @tag skip: awaits(:search)
  @tag spec: "ontic.backfill.digest_contents"
  @tag spec: "ontic.backfill.scn.digest_names_and_merges"
  @tag spec: "ontic.backfill.scn.personal_run_merges_in_domain"
  test "the digest lists folded node names and node merges within the run's own domain only",
       %{triage: triage} do
    {:ok, cedar} = Ontic.Projects.create(:owner, %{name: "Cedar", domain: :work})

    {:ok, _} =
      Ontic.Ontology.create_node(:owner, %{
        kind: :person,
        name: "Zuri Yalee",
        project_id: cedar.id
      })

    {:ok, _} =
      Ontic.Ontology.create_node(:owner, %{kind: :person, name: "Zak York", domain: :personal})

    run = run!(triage)
    at = ~U[2026-11-20 00:00:00Z]
    a = chunk!(run, :archive, 0, Enum.map(1..3, &{uuid(&1), at}))
    candidate!(a, uuid(1), predicate: "blocked_by", value: "Ana Diaz", object_kind: "person")

    candidate!(a, uuid(2),
      predicate: "blocked_by",
      value: "Ana D.",
      object_kind: "person",
      equivalents: ["Ana Diaz"]
    )

    candidate!(a, uuid(3),
      subject: "Zuri Yale",
      subject_kind: "person",
      predicate: "note",
      value: "runs the poller"
    )

    status!(a, :done)
    {:ok, _stats} = Ontic.Backfill.Merge.run(run)
    digest = Digest.build(Repo.reload!(run))

    assert [%{value: "Ana D.", folded_into: "Ana Diaz"}] = digest.equivalences

    people =
      for %{kind: "person", a: a, b: b} <- digest.node_merges, do: Enum.sort([a.name, b.name])

    assert people == [["Zuri Yale", "Zuri Yalee"]]

    # A personal run proposes no node merge with a work node.
    {:ok, home} = Ontic.Projects.create(:owner, %{name: "Home", domain: :personal})

    {:ok, _} =
      Ontic.Ontology.create_node(:owner, %{
        kind: :person,
        name: "Bea Lopeze",
        project_id: triage.id
      })

    {:ok, _} =
      Ontic.Ontology.create_node(:owner, %{
        kind: :person,
        name: "Beaa Lopez",
        domain: :personal
      })

    personal_run = run!(home)
    p = chunk!(personal_run, :archive, 0, [{uuid(4), at}])

    candidate!(p, uuid(4),
      subject: "Bea Lopez",
      subject_kind: "person",
      predicate: "note",
      value: "plays chess"
    )

    status!(p, :done)
    {:ok, _stats} = Ontic.Backfill.Merge.run(personal_run)
    personal_digest = Digest.build(Repo.reload!(personal_run))

    personal_people =
      for %{kind: "person", a: a, b: b} <- personal_digest.node_merges,
          do: Enum.sort([a.name, b.name])

    assert personal_people == [["Bea Lopez", "Beaa Lopez"]]
  end
end
