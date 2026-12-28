defmodule OnticWeb.ThreadGuardTest do
  # Which workers a conversation lists and counts (ontic.web.threads.req.activity_own_workers).
  use Ontic.DataCase, async: true

  @moduletag :web_threads

  alias Ontic.{Projects, Repo, Threads, ToolsHelpers}
  alias Ontic.Holds.Hold
  alias Ontic.Workers.Worker
  alias OnticWeb.ThreadGuard

  setup do
    s = ToolsHelpers.seed!()
    project = Projects.get_by_slug("triage", as: :owner)
    {:ok, one} = Threads.create(project, %{title: "Prices"})
    {:ok, two} = Threads.create(project, %{title: "Invoices"})
    {:ok, s: s, project: project, one: one, two: two}
  end

  defp worker!(s, ref, starter, status \\ :running) do
    session =
      ToolsHelpers.session!(s.worker, %{
        kind: :worker,
        ticket_ref: ref,
        project_id: s.triage.id,
        status: status
      })

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "A worker", fn _change ->
        {:ok,
         Repo.insert!(%Worker{
           ticket_ref: ref,
           title: ref,
           board: "/tmp/b",
           repo: "/tmp/b",
           project_id: s.triage.id,
           status: :started,
           stage: :working,
           started_by_agent_id: starter && starter.agent_id,
           started_by_session_id: starter && starter.id,
           session_id: session.id,
           session_ids: [session.id]
         })}
      end)

    session
  end

  defp chat(c, record \\ nil) do
    key = if record, do: {:thread, record.id}, else: {:chat, c.s.pm.id}
    %{kind: :chat, key: key, agent: c.s.pm, project: c.project, record: record}
  end

  # The list alone, the list as the page loads it, and the count of the header.
  defp seen(thread) do
    refs = fn views -> views |> Enum.map(& &1.worker.ticket_ref) |> Enum.sort() end
    {_guard, loaded, _ledger} = ThreadGuard.load_all(thread, :all)
    listed = refs.(ThreadGuard.delegated_workers(thread))
    assert refs.(loaded) == listed
    assert ThreadGuard.guard_counts(thread).delegated_workers == length(listed)
    assert ThreadGuard.header_summary(thread).delegated_workers == length(listed)
    listed
  end

  @tag spec: "ontic.web.threads.req.activity_own_workers"
  test "a thread lists and counts the workers it started, and an agent's chat its own", c do
    in_one = ToolsHelpers.session!(c.s.pm, %{thread_id: c.one.id})
    in_two = ToolsHelpers.session!(c.s.pm, %{thread_id: c.two.id})
    own = ToolsHelpers.session!(c.s.pm)

    helper = ToolsHelpers.session!(c.s.pm, %{kind: :helper, parent_session_id: in_two.id})

    worker!(c.s, "w-one", in_one)
    worker!(c.s, "w-one-idle", in_one, :idle)
    worker!(c.s, "w-two", in_two)
    worker!(c.s, "w-two-helper", helper)
    worker!(c.s, "w-own", own)
    worker!(c.s, "w-owner", nil)

    assert seen(chat(c, c.one)) == ["w-one", "w-one-idle"]
    assert seen(chat(c, c.two)) == ["w-two", "w-two-helper"]
    assert seen(chat(c)) == ["w-own"]
  end

  @tag spec: "ontic.web.threads.req.activity_own_workers"
  test "the ledger still asks about a worker of another thread of the agent", c do
    in_two = ToolsHelpers.session!(c.s.pm, %{thread_id: c.two.id})
    session = worker!(c.s, "w-two", in_two)

    {:ok, {_change, hold}} =
      Ontic.Ledger.transact({:system, :test}, "A hold", fn _change ->
        {:ok,
         Repo.insert!(%Hold{
           n: 9301,
           ref: "h-9301",
           kind: :tool,
           tool: "Bash",
           target: "mix test",
           payload: %{},
           agent_id: session.agent_id,
           session_id: session.id
         })}
      end)

    {_guard, workers, ledger} = ThreadGuard.load_all(chat(c, c.one), :all)
    assert workers == []
    assert Enum.map(ledger.holds, & &1.id) == [hold.id]
    assert %{holds: [%{id: id}]} = ThreadGuard.thread_ledger(chat(c, c.one), :all)
    assert id == hold.id
  end
end
