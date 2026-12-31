defmodule Ontic.Threads.LineageTest do
  # Who started a conversation, what of it is over, and which domain hears of it.
  use Ontic.DataCase, async: true

  @moduletag :runtime
  @moduletag spec: "ontic.web.threads.req.lineage"

  alias Ontic.Flows.{Run, Step}
  alias Ontic.Helpers.{Away, Guest}
  alias Ontic.{Ledger, Projects, Repo, Threads, ToolsHelpers}
  alias Ontic.Threads.{Lineage, Starter}
  alias Ontic.Workers.Worker

  setup do
    ToolsHelpers.clean_secrets(%{})
    s = ToolsHelpers.seed!()
    {:ok, work} = Projects.create(:owner, %{name: "Harbor", domain: :work})
    {:ok, home} = Projects.create(:owner, %{name: "Garden", domain: :personal})
    top = thread!(work, "Top")
    asker = ToolsHelpers.session!(s.pm, %{thread_id: top.id, domain: :work})
    %{pm: s.pm, work: work, home: home, top: top, key: "thread:" <> top.id, asker: asker}
  end

  defp thread!(project, title, bind \\ %{}) do
    {:ok, thread} = Threads.create(project, %{title: title}, by: :owner, bind: bind)
    thread
  end

  defp put!(row, changes), do: row |> Ecto.Changeset.change(changes) |> Repo.update!()
  defp ago(minutes), do: DateTime.add(DateTime.utc_now(), -minutes, :minute)

  defp worker!(ref, fields) do
    base = %{ticket_ref: ref, title: ref, repo: "/tmp/x", status: :started, domain: :work}

    {:ok, {_change, worker}} =
      Ledger.transact({:system, :test}, "A worker for the test", fn _change ->
        {:ok, Worker |> struct!(Map.merge(base, Map.new(fields))) |> Repo.insert!()}
      end)

    worker
  end

  defp names(members), do: Enum.map(members, & &1.name)

  test "the record has what is over, the newest first, whatever a helper of it started", c do
    ended = %{kind: :helper, parent_session_id: c.asker.id, status: :ended, domain: :work}
    helper = ToolsHelpers.session!(c.pm, Map.merge(ended, %{title: "Reads it", ended_at: ago(3)}))
    ToolsHelpers.session!(c.pm, %{ended | status: :running})
    worker!("app-1", started_by_session_id: c.asker.id, stopped_at: ago(1))

    worker!("app-2", started_by_session_id: helper.id, status: :failed, updated_at: ago(2))

    worker!("app-3", started_by_session_id: c.asker.id, status: :queued, queued_at: ago(1))
    thread!(c.work, "Settled", Starter.agent("PM", c.key)) |> put!(settled_at: ago(4))
    thread!(c.work, "Still open", Starter.agent("PM", c.key))

    record = Lineage.record(c.key)
    assert names(record.completed) == ["app-1", "app-2", "Reads it", "Settled"]

    assert Enum.map(record.completed, & &1.outcome) ==
             ["Stopped", "Did not start", "Finished", "Settled"]

    assert [%{name: "app-3", presence: :queued}] = record.waiting
    assert %{total: 4, completed: [%{name: "app-1"}]} = Lineage.record(c.key, limit: 1)
  end

  test "a helper on another machine stands with that machine and opens there", c do
    away! = fn fields ->
      base = %{
        id: Ecto.UUID.generate(),
        instance: "annex",
        session_id: Ecto.UUID.generate(),
        parent_session_id: c.asker.id,
        domain: :work,
        status: :over,
        label: "Claude Opus",
        harness: "claude"
      }

      Repo.insert!(struct!(Away, Map.merge(base, fields)))
    end

    runs = away!.(%{status: :running, title: "Reads it"})
    away!.(%{ended_at: ago(2)})
    away!.(%{status: :unsure, title: "Silent", ended_at: ago(3)})
    away!.(%{title: "Beds", domain: :personal, ended_at: ago(1)})

    record = Lineage.record(c.key)
    path = "/instances/annex/chat/" <> runs.session_id

    assert [%{name: "Reads it", host: "annex", presence: :working, model: "Claude Opus"} = row] =
             record.waiting

    assert row.path == path

    assert Enum.map(record.completed, &{&1.name, &1.outcome}) ==
             [{"Beds", "Answered"}, {"Claude Opus", "Answered"}, {"Silent", "No answer"}]

    # A link hears of its own domain, and neither of a third machine nor of a way to it.
    linked = Lineage.record(c.key, only: :work, linked: true)
    assert [%{name: "Reads it", host: nil, path: nil}] = linked.waiting
    assert names(linked.completed) == ["Claude Opus", "Silent"]
    assert linked.total == 2
  end

  test "each kind names what it came from", c do
    child = thread!(c.work, "Child", Starter.agent("PM", c.key))
    worker!("app-1", started_by_session_id: c.asker.id)
    helper = ToolsHelpers.session!(c.pm, %{kind: :helper, parent_session_id: c.asker.id})
    session = ToolsHelpers.session!(c.pm, %{kind: :worker, ticket_ref: "app-1"})
    worker!("app-2", started_by_session_id: session.id)
    away = %{"peer" => "annex", "agent" => "Restore PM", "conversation" => "chat:x"}
    worker!("app-3", started_by_remote: away)

    parent = fn key -> Lineage.record(key).parent end
    assert %{name: "Top", path: "/chat/" <> _, outcome: nil} = parent.("thread:" <> child.id)
    assert %{name: "Top"} = parent.("worker:app-1")
    assert %{name: "Top"} = parent.("helper:" <> helper.id)
    assert %{name: "app-1", path: "/chat/app-1"} = parent.("worker:app-2")
    assert %{path: nil} = parent.("worker:app-3")
    assert parent.(c.key) == nil

    # One that an agent of a linked machine asked. A link does not hear of that machine.
    guest = ToolsHelpers.session!(c.pm, %{kind: :helper, domain: :work})

    Repo.insert!(%Guest{
      id: guest.id,
      request: Ecto.UUID.generate(),
      instance: "shed",
      domain: :work,
      asker_session_id: Ecto.UUID.generate(),
      asker: "Ada"
    })

    assert %{name: "Ada on shed", path: nil} = parent.("helper:" <> guest.id)
    assert Lineage.record("helper:" <> guest.id, only: :work, linked: true).parent == nil
  end

  test "a flow has its stages with the threads of their steps", c do
    drafts = for _n <- 1..2, do: ToolsHelpers.session!(c.pm, %{kind: :helper, status: :running})
    [one, two] = drafts

    run =
      Repo.insert!(%Run{
        title: "Weigh it",
        mode: :fan_out_join,
        domain: :work,
        status: :running,
        parent_session_id: c.asker.id
      })

    step = &Repo.insert!(struct!(Step, Map.put(Map.new(&1), :flow_run_id, run.id)))

    step.(
      prompt: "Do it.",
      name: "Reads A",
      stage_index: 0,
      status: :completed,
      session_id: one.id
    )

    step.(prompt: "Do it.", name: "Reads B", stage_index: 0, status: :running, session_id: two.id)
    step.(prompt: "Do it.", name: "Joins", stage_index: 1)

    assert [%{kind: :flow, name: "Weigh it", mode: :fan_out_join, phases: [first, last]}] =
             Lineage.record(c.key).waiting

    assert %{name: "Stage 1", state: :running, members: [a, b]} = first
    assert %{name: "Reads A", outcome: "Completed", path: "/chat/" <> path} = a
    assert path == one.id
    assert %{name: "Reads B", presence: :working, outcome: nil} = b
    assert %{state: :pending, members: [%{name: "Joins", presence: :queued, path: nil}]} = last
    assert Lineage.record(c.key, only: :personal, linked: true).waiting == []
  end

  test "what the running ones do, over a link only those of its domain", c do
    busy = &ToolsHelpers.session!(c.pm, Map.merge(%{status: :running, domain: :work}, &1))
    beds = thread!(c.home, "Beds")
    crane = thread!(c.work, "Crane")
    idle = thread!(c.work, "Idle")
    busy.(%{thread_id: beds.id, domain: :personal})
    busy.(%{thread_id: crane.id})
    busy.(%{thread_id: idle.id, status: :idle})
    helper = busy.(%{kind: :helper, thread_id: nil})

    keys = for t <- [beds, crane, idle], do: "thread:" <> t.id
    keys = ["helper:" <> helper.id, "worker:app-1", "thread:no-id" | keys]

    all = Lineage.doing(keys)

    assert Enum.sort(Map.keys(all)) ==
             Enum.sort(["helper:" <> helper.id, "thread:" <> beds.id, "thread:" <> crane.id])

    assert all["thread:" <> crane.id] == "Thinking"
    refute Map.has_key?(Lineage.doing(keys, :work), "thread:" <> beds.id)
    assert Map.has_key?(Lineage.doing(keys, :work), "thread:" <> crane.id)
  end

  test "a link for one domain hears of nothing of the other, not even a count", c do
    worker!("app-1", started_by_session_id: c.asker.id, stopped_at: ago(1), domain: :personal)
    worker!("app-2", started_by_session_id: c.asker.id, stopped_at: ago(1))
    worker!("app-3", started_by_session_id: c.asker.id, stopped_at: ago(1), domain: nil)
    thread!(c.home, "Beds", Starter.agent("PM", c.key)) |> put!(settled_at: ago(1))
    grown = thread!(c.home, "Roses")
    under = thread!(c.work, "Crane", Starter.agent("PM", "thread:" <> grown.id))
    own = ToolsHelpers.session!(c.pm, %{thread_id: c.top.id, project_id: c.home.id})
    worker!("app-4", started_by_session_id: own.id, stopped_at: ago(1))

    link = [only: :work, linked: true]
    assert %{total: 1, completed: [%{name: "app-2"}]} = Lineage.record(c.key, link)
    assert Lineage.record("thread:" <> under.id, link).parent == nil
    assert Lineage.record("thread:" <> under.id).parent.name == "Roses"

    # The owner's own focus keeps what has no domain, as every list does.
    assert Enum.sort(names(Lineage.record(c.key, only: :work).completed)) ==
             ["app-2", "app-3", "app-4"]

    assert Lineage.record(c.key).total == 5
  end
end
