defmodule Ontic.NewestRowTest do
  # The reads that keep one row per key: which row a tie or a null key
  # leaves, and what a second match of one key counts as. Where the order
  # leaves a tie open, a test asks only for one of the tied rows.
  use Ontic.DataCase, async: true

  @moduletag :runtime

  alias Ontic.{Agents, Attention, Evals, Ledger, Look, Ontology, Pending}
  alias Ontic.{Projects, Schedules, Threads, Tools, ToolsHelpers, Workers}
  alias Ontic.Agents.Presence
  alias Ontic.Domains.Parity
  alias Ontic.PrWatcher.Watch, as: PrWatch
  alias OnticWeb.{Entities, PrWatchView, ThreadGuard}

  import Ontic.ToolsHelpers, only: [clean_secrets: 1, session!: 1, session!: 2, ctx: 1]

  @at ~U[2026-02-01 09:00:00.000000Z]
  @before DateTime.add(@at, -60)

  setup :clean_secrets

  setup do
    ToolsHelpers.seed!()
  end

  defp ledger!(fun) do
    {:ok, {_change, result}} =
      Ledger.transact({:system, :test}, "Newest row test", fn change -> {:ok, fun.(change)} end)

    result
  end

  # An older session and two that share the newest time.
  defp tied!(agent, attrs) do
    session!(agent, Map.put(attrs, :inserted_at, @before))
    for _ <- 1..2, do: session!(agent, Map.put(attrs, :inserted_at, @at)).id
  end

  defp worker!(pm, ref) do
    tied =
      tied!(Agents.get("worker"), %{kind: :worker, ticket_ref: ref, project_id: pm.project_id})

    ledger!(fn _ ->
      Repo.insert!(%Workers.Worker{
        ticket_ref: ref,
        title: ref,
        board: "/tmp/demo",
        repo: "/tmp/demo",
        project_id: pm.project_id,
        status: :started,
        pr_number: 7,
        started_by_agent_id: pm.id
      })
    end)

    tied
  end

  defp pr_watch!(attrs) do
    Repo.insert!(
      struct!(
        %PrWatch{
          pr_number: 7,
          domain: :work,
          status: :active,
          inserted_at: @at,
          expires_at: DateTime.add(@at, 3600)
        },
        attrs
      )
    )
  end

  defp routine!(pm) do
    {:ok, schedule} =
      Schedules.create(%{
        "name" => "Demo #{System.unique_integer([:positive])}",
        "prompt" => "Check",
        "agent_id" => pm.id,
        "project_id" => pm.project_id,
        "cron" => "0 9 * * *"
      })

    schedule
  end

  defp run!(schedule, status, at) do
    Repo.insert!(%Schedules.Run{
      schedule_id: schedule.id,
      trigger: :manual,
      status: status,
      scheduled_for: at,
      message_id: Ecto.UUID.generate(),
      started_at: at,
      inserted_at: at
    }).id
  end

  @tag spec: "ontic.web.shell.req.presence_words"
  test "tied chat sessions leave one per thread, and no thread is a key of its own",
       %{triage: triage, pm: pm, chief: chief} do
    {:ok, thread} = Threads.create(triage, %{title: "Demo"}, by: :owner)
    chat = tied!(pm, %{status: :idle})
    in_thread = tied!(pm, %{status: :idle, thread_id: thread.id})

    rows = Presence.threads([Agents.get("triage-pm")])
    assert [row] = Enum.filter(rows, &(&1.key == {:chat, pm.id}))
    assert row.session.id in chat
    assert [row] = Enum.filter(rows, &(&1.key == {:thread, thread.id}))
    assert row.session.id in in_thread

    {:ok, %{threads: listed}} =
      Tools.call(ctx(session!(chief)), "status.threads", %{})

    assert [%{session_id: id}] = Enum.filter(listed, &(&1.to == pm.slug))
    assert id in chat
    assert [%{session_id: id}] = Enum.filter(listed, &(&1.to == thread.id))
    assert id in in_thread

    key = {:chat, thread.id}

    assert %{presence: :idle} =
             Entities.load() |> Entities.resolve([key]) |> Entities.lookup(:chat, thread.id, :all)

    ledger!(fn _ ->
      Repo.update!(Ecto.Changeset.change(thread, settled_at: DateTime.utc_now()))
    end)

    assert [row] = Enum.filter(Presence.tucked(), &(&1.thread_id == thread.id))
    assert row.session.id in in_thread
  end

  @tag spec: "ontic.web.shell.req.presence_words"
  test "tied worker sessions leave one row, one view and one count, and no ticket is no worker",
       %{pm: pm} do
    worker = Agents.get("worker")
    counted = fn -> Map.get(ThreadGuard.delegated_worker_counts().by_agent, pm.id, 0) end
    active = fn -> Enum.sum_by(Attention.live_operations(peers: []).hosts, & &1.workers) end
    before = {counted.(), active.()}

    tied = worker!(pm, "demo-1")
    session!(worker, %{kind: :worker, ticket_ref: nil})
    assert {counted.(), active.()} == {elem(before, 0) + 1, elem(before, 1) + 1}

    for {repo, checks, at} <- [
          {"demo/b", :success, @at},
          {"demo/a", :failure, @at},
          {"demo/0", :pending, @before}
        ] do
      pr_watch!(%{
        repo_slug: repo,
        checks_state: checks,
        inserted_at: at,
        target_kind: :worker,
        target_ref: "demo-1"
      })
    end

    assert [row] = Enum.filter(Presence.threads([]), &(&1.kind == :worker))
    assert row.session.id in tied
    assert %{ref: "demo-1", pr: 7, checks: :failure} = row

    {:ok, %{threads: listed}} = Tools.call(ctx(session!(pm, %{})), "status.threads", %{})
    assert [%{to: "demo-1", session_id: id}] = Enum.filter(listed, &(&1.kind == :worker))
    assert id in tied

    assert [%{session: %{id: id}}] = Workers.list(pm.project_id)
    assert id in tied
    assert [%{session: %{id: id}}] = Workers.index(pm.project_id, nil, 25, :initial, :all, nil)
    assert id in tied
    assert [{_, "running", _, 1}] = Workers.index_counts(pm.project_id)

    thread = %{kind: :chat, key: {:chat, pm.id}, agent: pm, project: nil, record: nil}
    assert [%{session: %{id: id}}] = ThreadGuard.delegated_workers(thread)
    assert id in tied
  end

  test "tied runs leave one per routine", %{pm: pm} do
    schedule = routine!(pm)
    other = routine!(pm)
    run!(schedule, :sent, @before)
    tied = for _ <- 1..2, do: run!(schedule, :failed, @at)
    run!(other, :failed, @before)
    sent = run!(other, :sent, @at)

    assert %{} = runs = Schedules.latest_runs([schedule.id, other.id, Ecto.UUID.generate()])
    assert map_size(runs) == 2
    assert runs[schedule.id].id in tied
    assert runs[other.id].id == sent

    failed = Attention.state(cards: [], agents: false, fleet: false).failed_routines

    assert [%{data: %{run: %{id: id}}}] =
             Enum.filter(failed, &(&1.data.schedule.agent_id == pm.id))

    assert id in tied

    thread = %{kind: :chat, key: {:chat, pm.id}, agent: pm, project: nil, record: nil}
    assert ThreadGuard.guard_counts(thread).failed_routines == 1

    routines =
      Map.new(
        for %{kind: :routine} = r <- Ontic.Context.Snapshot.build(agent: pm).watches,
            do: {r.id, r.last_finding}
      )

    assert routines[schedule.id] == "last run failed"
    assert routines[other.id] == "last run sent"
  end

  test "eval runs that start together go by when they were written", %{triage: triage} do
    run! = fn harness, inserted_at ->
      ledger!(fn _ ->
        Repo.insert!(%Evals.Run{
          project_id: triage.id,
          harness: harness,
          profile: "demo",
          status: :done,
          started_at: @at,
          inserted_at: inserted_at
        }).id
      end)
    end

    newest = run!.(:claude, @at)
    run!.(:claude, @before)
    tied = for _ <- 1..2, do: run!.(:codex, @at)

    assert %{claude: %{id: ^newest}, codex: %{id: id}} =
             latest = Evals.latest(triage, :acceptance)

    assert map_size(latest) == 2
    assert id in tied
  end

  test "a pull request two targets watch counts once", %{pm: pm} do
    home = ThreadGuard.home_guard_summary(:all).pr_watches

    for {repo, number} <- [{"demo/app", 1}, {"Demo/App", 1}, {"demo/app", 2}],
        {kind, ref} <- [agent: pm.id, worker: "demo-1"] do
      pr_watch!(%{
        repo_slug: repo,
        pr_number: number,
        target_kind: kind,
        target_ref: ref
      })
    end

    pr_watch!(%{
      repo_slug: "demo/app",
      target_kind: :agent,
      target_ref: pm.id,
      status: :paused,
      pr_number: 1
    })

    # An agent's count keeps the slug's case. Home folds it.
    assert PrWatchView.count_for_agent(pm.id) == 3
    assert ThreadGuard.home_guard_summary(:all).pr_watches == home + 2
  end

  test "a look version reads as its highest revision, once" do
    insert! = fn table, revision, what ->
      ledger!(fn change ->
        %Look.Version{
          n: 900,
          revision: revision,
          change_id: change.id,
          who: "owner",
          what: what,
          via: "test"
        }
        |> Ecto.put_meta(source: table)
        |> Repo.insert!()
      end)
    end

    insert!.("look_versions", 0, "Set")
    insert!.("look_preset_revisions", 2, "Second")
    insert!.("look_preset_revisions", 1, "First")

    assert %{revision: 2, what: "Second"} = Look.get_version(900)
    assert [%{revision: 2}] = Enum.filter(Look.history(), &(&1.n == 900))
    assert Enum.any?(Look.history(), &(&1.revision == 0))
  end

  @tag spec: "ontic.ontology.req.as_of_transaction_time"
  test "ledger rows of one instant leave a fact one past and one retraction", %{triage: triage} do
    fact = %{subject_id: triage.node_id, predicate: "note", value: "Demo value"}
    {:ok, %{fact: note}} = Ontology.assert(:owner, fact)
    held = DateTime.utc_now()
    {:ok, _} = Ontology.confirm(:owner, note.id)
    {:ok, _} = Ontology.retract(:owner, note.id, nil)

    # Each update written twice at one instant.
    Repo.query!(
      """
      INSERT INTO change_rows (change_id, table_name, row_id, op, old, project_id, at)
      SELECT change_id, table_name, row_id, op, old, project_id, at FROM change_rows
      WHERE table_name = 'facts' AND op = 'UPDATE' AND row_id = $1
      """,
      [note.id]
    )

    past = Ontology.facts_for(triage.node_id, as: :owner, as_of: held)
    assert [%{status: :current, retired_at: nil}] = Enum.filter(past, &(&1.id == note.id))
    assert Ontology.retracted?(triage.node_id, "note", %{value: "Demo value"}, [])
  end

  @tag spec: "ontic.tools.reads_scoped"
  test "status.since reads every fact id an item names and passes over what is no id",
       %{triage: triage, pm: pm} do
    {:ok, private} = Projects.create(:owner, %{name: "Demo private", domain: :personal})

    {:ok, %{fact: link}} =
      Ontology.assert(:owner, %{
        subject_id: triage.node_id,
        predicate: "relates_to",
        object_id: private.node_id
      })

    total = fn ->
      {:ok, %{total: total}} = Tools.call(ctx(session!(pm, %{})), "status.since", %{})
      total
    end

    open! = fn refs ->
      ledger!(fn _ ->
        Pending.open!(:owner, %{kind: :report, summary: "Demo", refs: refs, project_id: triage.id})
      end)
    end

    before = total.()
    open!.(%{"fact_ids" => ["no id", nil], "fact_id" => 3, "other" => link.id})
    assert total.() == before + 1

    open!.(%{"fact_id" => link.id})
    open!.(%{"fact_ids" => ["no id", link.id]})
    assert total.() == before + 1
  end

  @tag spec: "ontic.domains.req.grant_parity"
  test "each queued peer message is checked against the three domain lists", %{pm: pm} do
    before = Parity.comparisons()["peer_routes"] || %{checked: 0, allowed: 0, mismatches: 0}

    sender = session!(pm)

    for domain <- [:work, :personal] do
      Repo.insert!(%Ontic.Fleet.Outbox{
        message_id: Ecto.UUID.generate(),
        sender_name: "Demo",
        sender_session_id: sender.id,
        sender_agent_id: pm.id,
        sender_domain: domain,
        target_instance: "demo",
        target_ref: "demo",
        via: "messages.send",
        body: "Hello",
        expires_at: DateTime.add(@at, 3600)
      })
    end

    assert Parity.comparisons()["peer_routes"] == %{
             checked: before.checked + 6,
             allowed: before.allowed + 4,
             mismatches: before.mismatches
           }
  end
end
