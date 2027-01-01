defmodule Ontic.RetentionTest do
  # What a night deletes for good, and what stays, on both sides of each limit.
  use Ontic.DataCase, async: true

  import Ecto.Query, only: [from: 2]

  alias Ontic.Backfill.{Chunk, Run}
  alias Ontic.Fleet.{Once, Outbox, RemoteNotify}
  alias Ontic.Ontology.Sync.Refused
  alias Ontic.PrWatcher.Watch
  alias Ontic.Sessions.Turn
  alias Ontic.Tools.ServedRef
  alias Ontic.Turns.Evidence
  alias Ontic.{Ledger, Repo, Retention, ToolsHelpers}

  @moduletag :ops
  @moduletag spec: "ontic.platform.finished_rows"
  @now ~U[2026-12-30 03:30:00.000000Z]

  defp ago(days), do: DateTime.add(@now, -days, :day)

  defp names(schema, field),
    do: Repo.all(from r in schema, select: field(r, ^field)) |> Enum.sort()

  test "a pull request's watch goes 60 days after it ended, and only then" do
    watch = fn name, status, days, more ->
      Repo.insert!(
        struct!(
          %Watch{
            repo_slug: "acme/shop",
            pr_number: 7,
            domain: :work,
            target_kind: :worker,
            target_ref: name,
            status: status,
            expires_at: ago(days),
            inserted_at: ago(90),
            updated_at: ago(days)
          },
          more
        )
      )
    end

    for status <- [:merged, :closed, :stopped], do: watch.("old #{status}", status, 61, [])
    kept = for status <- [:active, :paused, :errored], do: watch.("#{status}", status, 61, [])
    young = watch.("young", :merged, 59, [])
    owed = watch.("owed", :merged, 61, merge_reconcile_pending: true)
    untold = watch.("untold", :merged, 61, pending_delivery: %{"id" => "msg-1"})

    assert Retention.clean(@now) == :ok

    assert names(Watch, :target_ref) ==
             Enum.sort(for w <- kept ++ [young, owed, untold], do: w.target_ref)
  end

  test "a linked worker's watch goes after 30 days, but the last one that names its machine stays" do
    s = ToolsHelpers.seed!()
    session = ToolsHelpers.session!(s.pm)

    watch = fn ref, state, made, changed, more ->
      Repo.insert!(
        struct!(
          %RemoteNotify{
            peer: "annex",
            ticket_ref: ref,
            starter_session_id: session.id,
            starter_agent_id: session.agent_id,
            starter_thread_id: session.thread_id,
            status: :notified,
            last_state: state,
            inserted_at: ago(made),
            updated_at: ago(changed)
          },
          more
        )
      )
    end

    watch.("shop-1", "gone", 50, 40, [])
    watch.("shop-1", "last", 45, 40, [])
    watch.("shop-2", "active", 50, 40, status: :active)
    watch.("shop-2", "unanswered", 50, 40, status: :cancelled, start_id: Ecto.UUID.generate())
    watch.("shop-2", "stop waits", 50, 40, stop_asked_at: ago(40))
    watch.("shop-2", "young", 50, 29, [])
    watch.("shop-2", "newest", 10, 5, [])
    watch.("shop-2", "elsewhere", 50, 40, peer: "attic")
    # A later start that never ran there is no reason to forget the one that did.
    watch.("shop-3", "ran", 50, 40, [])
    watch.("shop-3", "lost", 45, 40, [])

    assert Retention.clean(@now) == :ok

    assert names(RemoteNotify, :last_state) ==
             ~w(active elsewhere last lost newest ran) ++ ["stop waits", "unanswered", "young"]
  end

  test "of the messages to other machines only Ontic's own wakes go" do
    row = fn id, via, status, days ->
      Repo.insert!(%Outbox{
        message_id: id,
        via: via,
        status: status,
        target_instance: "annex",
        target_ref: "shop",
        sender_session_id: Ecto.UUID.generate(),
        sender_name: "Robin",
        sender_domain: :work,
        expires_at: ago(days),
        inserted_at: ago(days),
        updated_at: ago(days)
      })
    end

    for status <- [:delivered, :failed, :expired],
        do: row.("msg-wake-#{status}", "watches", status, 31)

    row.("msg-wake-queued", "watches", :queued, 31)
    row.("msg-wake-young", "watches", :delivered, 29)
    row.("msg-1", "messages.send", :delivered, 400)
    row.("msg-2", "messages.reply", :failed, 400)
    row.("msg-swarm-1-start", "swarm", :failed, 400)

    assert Retention.clean(@now) == :ok

    assert names(Outbox, :message_id) ==
             ["msg-1", "msg-2", "msg-swarm-1-start", "msg-wake-queued", "msg-wake-young"]
  end

  test "a refused fact is forgotten after a day" do
    project = ToolsHelpers.seed!().triage

    for {machine, at} <- [{"old", ago(2)}, {"young", DateTime.add(@now, -1, :hour)}] do
      Repo.insert!(%Refused{
        fact_id: Ecto.UUID.generate(),
        machine: machine,
        project_id: project.id,
        mark: "a",
        reason: "secret",
        at: at
      })
    end

    assert Retention.clean(@now) == :ok
    assert names(Refused, :machine) == ["young"]
  end

  test "what a turn was given goes after 14 days, and what it cited stays" do
    session = ToolsHelpers.session!(ToolsHelpers.seed!().pm)

    turn = from t in Turn, where: t.session_id == ^session.id and t.seq == 1
    {1, _} = Repo.update_all(turn, set: [cited_refs: ["f-cited"]])

    for {ref, seq, days} <- [
          {"f-cited", 1, 15},
          {"f-context", 1, 15},
          {"f-young", 1, 13},
          {"f-no-turn", 2, 15}
        ] do
      Repo.insert!(%Evidence{
        id: made(ago(days)),
        session_id: session.id,
        turn_seq: seq,
        channel: :brief,
        ref: ref,
        digest: "d",
        decision: false
      })
    end

    assert Retention.clean(@now) == :ok
    assert names(Evidence, :ref) == ["f-cited", "f-young"]
  end

  # A version 7 id of that time, and no two the same.
  defp made(at) do
    <<time::binary-size(6), _rest::binary>> = at |> Ontic.UUID.floor() |> Ecto.UUID.dump!()
    <<_now::binary-size(6), rest::binary>> = Ecto.UUID.bingenerate(version: 7)
    Ecto.UUID.load!(time <> rest)
  end

  test "of the refs that tools handed out one for each fact stays, unless only a reader got it" do
    s = ToolsHelpers.seed!()
    chat = ToolsHelpers.session!(s.pm)
    reader = ToolsHelpers.session!(s.pm, kind: :extractor)

    for {ref, session, turn, days} <- [
          {"f-asked", chat, 1, 40},
          {"f-asked", chat, 2, 30},
          {"f-asked", reader, 1, 50},
          {"f-read", reader, 1, 40},
          {"f-read-young", reader, 1, 13},
          {"f-both-young", chat, 1, 13},
          {"f-both-young", chat, 2, 12}
        ] do
      Repo.insert!(%ServedRef{
        session_id: session.id,
        turn_seq: turn,
        ref: ref,
        inserted_at: ago(days)
      })
    end

    assert Retention.clean(@now) == :ok
    left = Repo.all(from r in ServedRef, select: {r.ref, r.turn_seq}) |> Enum.sort()

    assert left == [
             {"f-asked", 1},
             {"f-both-young", 1},
             {"f-both-young", 2},
             {"f-read-young", 1}
           ]

    assert Repo.one!(from r in ServedRef, where: r.ref == "f-asked").session_id == chat.id
  end

  test "a request of a linked machine is known for a week" do
    for {request, days} <- [{"old", 8}, {"young", 6}],
        do: Repo.insert!(%Once{instance: "annex", request: request, inserted_at: ago(days)})

    assert Retention.clean(@now) == :ok
    assert names(Once, :request) == ["young"]
  end

  test "two weeks after a backfill its archive chunks name their file alone" do
    s = ToolsHelpers.seed!()
    old = run!(s.triage, :done, 15)
    young = run!(ToolsHelpers.env_project!(), :done, 13)
    items = for n <- 1..3, do: %{"id" => "r#{n}", "at" => nil, "file_id" => "file"}
    first = [hd(items)]

    chunks = [
      {old, %{source: :archive, n: 0}, first},
      {old, %{source: :archive, n: 1, status: :failed}, items},
      {old, %{source: :slack, n: 0, target: "C1"}, items},
      {old, %{source: :archive, n: 2, items: Enum.map(items, &Map.delete(&1, "file_id"))}, nil},
      {young, %{source: :archive, n: 0}, items}
    ]

    made =
      for {run, fields, left} <- chunks do
        base = %{items: items, record_count: 3, status: :done}
        ids = %{run_id: run.id, project_id: run.project_id}
        chunk = write!(struct!(Chunk, base |> Map.merge(ids) |> Map.merge(fields)))
        {chunk, left || chunk.items}
      end

    for _night <- 1..2 do
      assert Retention.clean(@now) == :ok
      for {chunk, left} <- made, do: assert(Repo.reload!(chunk).items == left)
    end

    shortened =
      from c in Ledger.Change, where: c.reason == "Shortened the lists of a finished backfill"

    assert Repo.aggregate(shortened, :count) == 1
  end

  defp run!(project, status, days),
    do:
      write!(%Run{
        project_id: project.id,
        status: status,
        started_at: ago(days + 1),
        finished_at: ago(days)
      })

  defp write!(row) do
    {:ok, {_change, row}} =
      Ledger.transact({:system, :test}, "Made up", fn _ -> Repo.insert(row) end)

    row
  end

  test "more rows than one batch all go" do
    rows = for n <- 1..501, do: ended(n)

    Repo.insert_all(Watch, rows)
    assert Retention.clean(@now) == :ok
    refute Repo.exists?(Watch)
  end

  defp ended(n) do
    %{
      id: Ecto.UUID.generate(),
      repo_slug: "acme/shop",
      pr_number: n,
      domain: :work,
      target_kind: :worker,
      target_ref: "shop-#{n}",
      status: :merged,
      expires_at: ago(61),
      inserted_at: ago(90),
      updated_at: ago(61)
    }
  end
end
