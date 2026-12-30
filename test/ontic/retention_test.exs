defmodule Ontic.RetentionTest do
  # What a night deletes for good, and what stays, on both sides of each limit.
  use Ontic.DataCase, async: true

  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.{Outbox, RemoteNotify}
  alias Ontic.Ontology.Sync.Refused
  alias Ontic.PrWatcher.Watch
  alias Ontic.{Repo, Retention, ToolsHelpers}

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

    assert Retention.clean(@now) == :ok

    assert names(RemoteNotify, :last_state) ==
             ["active", "elsewhere", "last", "newest", "stop waits", "unanswered", "young"]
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
