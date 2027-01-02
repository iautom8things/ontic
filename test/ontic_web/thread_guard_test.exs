defmodule OnticWeb.ThreadGuardTest do
  # Which workers a conversation lists and counts (ontic.web.threads.req.activity_own_workers),
  # and what its Ledger holds (req.ledger_own_rows).
  use Ontic.DataCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Ontic.{Agents, Ontology, Projects, Repo, Schedules, Threads, ToolsHelpers}
  alias Ontic.Holds.Hold
  alias Ontic.Workers.{Commitment, Proposal, Worker}
  alias OnticWeb.Components.ThreadTrustComponents
  alias OnticWeb.ThreadGuard
  alias OnticWeb.ThreadLive.{RemoteTabs, Thread}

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

  defp hold!(session) do
    n = System.unique_integer([:positive])

    {:ok, {_change, hold}} =
      Ontic.Ledger.transact({:system, :test}, "A hold", fn _change ->
        {:ok,
         Repo.insert!(%Hold{
           n: n,
           ref: "h-#{n}",
           kind: :tool,
           tool: "Bash",
           target: "mix test",
           payload: %{},
           agent_id: session.agent_id,
           session_id: session.id,
           project_id: session.project_id
         })}
      end)

    hold.id
  end

  defp promise!(session, project, attrs \\ %{}) do
    attrs = Map.merge(%{summary: "Call the printer", project_id: project.id}, attrs)
    {:ok, promise} = Commitment.track_promise(session, attrs)
    promise.id
  end

  defp routine!(c, thread \\ nil) do
    {:ok, routine} =
      Schedules.create(%{
        "name" => "Look at the orders",
        "prompt" => "Look",
        "agent_id" => c.s.pm.id,
        "project_id" => c.project.id,
        "cron" => "0 9 * * *"
      })

    # A routine gets its thread on its first run.
    Repo.update!(Ecto.Changeset.change(routine, thread_id: thread && thread.id)).id
  end

  # What waits across the project: a proposal, a ticket commitment and a decision in doubt.
  defp project_rows!(c, session) do
    terms = %{project_id: c.project.id, board: "/tmp/board", revision: 1, source: "/chat/lead"}

    proposal =
      %Proposal{
        lead_id: c.s.pm.id,
        session_id: session.id,
        turn: 1,
        ticket: "shop-1",
        fingerprint: <<1>>,
        title: "New price tags",
        outcome: "New price tags"
      }
      |> struct!(terms)
      |> Repo.insert!()

    ticket =
      %Commitment{
        owner_id: c.s.pm.id,
        ticket: "shop-2",
        instruction: "accept",
        outcome: "Sort the invoices",
        request_id: "m-shop-2",
        quote: "Start shop-2",
        approved: true,
        failure: "No worker could start"
      }
      |> struct!(terms)
      |> Repo.insert!()

    [doubt, _sound] =
      for name <- ["Round prices", "Close on Sundays"] do
        attrs = %{kind: :decision, name: name, project_id: c.project.id}
        {:ok, node} = Ontology.create_node(:owner, attrs)

        {:ok, %{fact: fact}} =
          Ontology.assert(:owner, %{
            subject_id: node.id,
            predicate: "status",
            value: "agreed",
            project_id: c.project.id
          })

        fact
      end

    {:ok, _fact} =
      Ontic.Ledger.transact({:system, :test}, "In doubt", fn _change ->
        doubt |> Ecto.Changeset.change(status: :conflict) |> Repo.update()
      end)

    %{proposal: proposal.id, ticket: ticket.id, decision: doubt.id}
  end

  # The ids in the Ledger, and that the header counts the same rows before it loads.
  defp ledger(thread) do
    {guard, _workers, ledger} = ThreadGuard.load_all(thread, :all)
    ledger = ledger || %{holds: [], commitments: [], proposals: [], decisions: []}
    ids = fn rows -> rows |> Enum.map(& &1.id) |> Enum.sort() end

    header = ThreadGuard.header_summary(thread)
    assert header.waiting_holds == length(ledger.holds)
    assert header.open_commitments == length(ledger.commitments)
    assert header.open_proposals == length(ledger.proposals)

    assert header.failed_commitments ==
             Enum.count(ledger.commitments, &ThreadGuard.commitment_failed?/1)

    %{
      holds: ids.(ledger.holds),
      commitments: ids.(ledger.commitments),
      proposals: ids.(ledger.proposals),
      decisions: ids.(ledger.decisions),
      routines:
        ids.(for entry <- (guard || %{routines_list: []}).routines_list, do: entry.schedule)
    }
  end

  @nothing %{holds: [], commitments: [], proposals: [], decisions: [], routines: []}

  @tag spec: "ontic.web.threads.req.ledger_own_rows"
  test "a thread's Ledger has nothing of the lead's chat, another agent or another thread", c do
    main = ToolsHelpers.session!(c.s.pm)
    in_two = ToolsHelpers.session!(c.s.pm, %{thread_id: c.two.id})
    chief = ToolsHelpers.session!(Agents.get("chief-of-staff"))

    for session <- [main, in_two, chief] do
      promise!(session, c.project, %{status: :blocked})
      hold!(session)
    end

    hold!(worker!(c.s, "w-two", in_two))
    routine!(c)
    routine!(c, c.two)
    project_rows!(c, main)

    assert ledger(chat(c, c.one)) == @nothing

    # A linked machine reads the same.
    thread = Thread.load(c.one.id)
    assert %{"ledger" => nil, "guard" => nil} = RemoteTabs.json(thread, "ledger", :all)
    assert %{"waiting" => 0, "failed" => 0} = RemoteTabs.counts(thread, :all)
  end

  @tag spec: "ontic.web.threads.req.ledger_own_rows"
  test "a thread's Ledger has its own rows and those of its workers and helpers", c do
    session = ToolsHelpers.session!(c.s.pm, %{thread_id: c.one.id})
    worker = worker!(c.s, "w-one", session)
    asked = %{kind: :helper, parent_session_id: session.id}
    helper = ToolsHelpers.session!(c.s.pm, asked)
    below = ToolsHelpers.session!(c.s.pm, %{asked | parent_session_id: worker.id})

    promise = promise!(session, c.project)
    routine = routine!(c, c.one)
    holds = Enum.sort(for one <- [session, worker, helper, below], do: hold!(one))

    own = %{@nothing | holds: holds, commitments: [promise], routines: [routine]}
    assert ledger(chat(c, c.one)) == own
    assert ledger(chat(c, c.two)) == @nothing

    {:ok, _promise} = Commitment.resolve_promise(promise, :done)
    assert ledger(chat(c, c.one)) == %{own | commitments: []}
  end

  @tag spec: "ontic.web.threads.req.ledger_own_rows"
  test "the lead's own chat has its own rows and the project's, and no other agent's promise",
       c do
    main = ToolsHelpers.session!(c.s.pm)
    in_one = ToolsHelpers.session!(c.s.pm, %{thread_id: c.one.id})
    chief = ToolsHelpers.session!(Agents.get("chief-of-staff"))

    for session <- [in_one, chief] do
      promise!(session, c.project)
      hold!(session)
    end

    hold!(worker!(c.s, "w-one", in_one))
    promise = promise!(main, c.project)
    hold = hold!(main)
    rows = project_rows!(c, main)

    assert ledger(chat(c)) == %{
             @nothing
             | holds: [hold],
               commitments: Enum.sort([promise, rows.ticket]),
               proposals: [rows.proposal],
               decisions: [rows.decision]
           }
  end

  @tag spec: "ontic.web.threads.req.ledger_own_rows"
  test "a worker's Ledger has its own rows alone", c do
    session = worker!(c.s, "w-one", nil)
    other = worker!(c.s, "w-two", nil)
    for one <- [other, ToolsHelpers.session!(c.s.pm)], do: promise!(one, c.project)
    hold!(other)
    promise = promise!(session, c.project)
    hold = hold!(session)

    worker = %{
      kind: :worker,
      key: {:worker, "w-one"},
      ref: "w-one",
      agent: c.s.worker,
      project: c.project,
      record: nil
    }

    assert ledger(worker) == %{@nothing | holds: [hold], commitments: [promise]}
  end

  @tag spec: "ontic.web.threads.req.ledger_own_rows"
  test "each project-wide section names the project", c do
    project_rows!(c, ToolsHelpers.session!(c.s.pm))
    thread = Thread.load(c.s.pm.slug)
    {guard, _workers, ledger} = ThreadGuard.load_all(thread, :all)

    html =
      render_component(&ThreadTrustComponents.inspector_ledger/1,
        ledger: ledger,
        guard: guard,
        thread: thread,
        now: DateTime.utc_now()
      )

    for {id, label} <- [
          proposals: "Proposals",
          tickets: "Tickets",
          decisions: "Decisions to review"
        ] do
      heading = html |> LazyHTML.from_fragment() |> LazyHTML.query("#ledger-#{id} h3")
      assert LazyHTML.text(heading) =~ "#{label} in #{c.project.name}"
    end
  end
end
