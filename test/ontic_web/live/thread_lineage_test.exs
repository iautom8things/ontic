defmodule OnticWeb.ThreadLineageTest do
  # The Lineage section of the workbench: up to who started a thread, down to what it started.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.lineage"

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.Flows.{Run, Step}
  alias Ontic.{Agents, FleetStub, Projects, Repo, Threads, ToolsHelpers}
  alias Ontic.Threads.Starter
  alias Ontic.Workers.Worker
  alias OnticWeb.DomainFocus
  alias OnticWeb.ThreadLive.Lineage

  @section "#thread-workbench[data-state=open] #workbench-lineage"

  setup :register_and_log_in_owner

  setup do
    ToolsHelpers.clean_secrets(%{})
    ToolsHelpers.seed!()
    pm = Agents.get("triage-pm")
    {:ok, work} = Projects.create(:owner, %{name: "Harbor", domain: :work})
    {:ok, home} = Projects.create(:owner, %{name: "Garden", domain: :personal})
    for project <- [work, home], do: {:ok, _} = Projects.Lead.ensure(:owner, project)
    [work, home] = for project <- [work, home], do: Projects.get(project.id, as: :owner)
    top = thread!(work, "Quay plan")
    %{pm: pm, work: work, home: home, top: top}
  end

  defp thread!(project, title, from \\ nil) do
    bind = if from, do: Starter.agent("PM", "thread:" <> from.id), else: %{}
    {:ok, thread} = Threads.create(project, %{title: title}, by: :owner, bind: bind)
    thread
  end

  # An older Ontic has the thread and its stream, and answers 404 to what it does not know.
  defp older(call),
    do: Plug.Conn.send_resp(call, if(call.request_path =~ ~r{/stream\z}, do: 503, else: 404), "")

  defp open!(conn, path) do
    {:ok, view, _html} = live(conn, path)
    view |> element("#workbench-toggle") |> render_click()
    view
  end

  defp wait_for(view, selector, text \\ nil),
    do: assert(eventually(fn -> has_element?(view, selector, text) end, 5_000), selector)

  defp drain_limits do
    receive do
      {:limit, limit} -> [limit | drain_limits()]
    after
      0 -> []
    end
  end

  defp row(thread), do: "[data-lineage='thread:#{thread.id}']"

  test "a running thread says its tool, and a flow shows its stages in place",
       %{conn: conn} = c do
    child = thread!(c.work, "Crane slots", c.top)
    ToolsHelpers.session!(c.pm, %{thread_id: child.id, status: :running})
    asker = ToolsHelpers.session!(c.pm, %{thread_id: c.top.id})

    base = %{parent_session_id: asker.id, status: :running}
    step = ToolsHelpers.session!(c.pm, Map.put(base, :kind, :helper))
    flow = Repo.insert!(struct!(Run, Map.merge(base, %{title: "Weigh it", mode: :parallel})))

    fields = %{
      flow_run_id: flow.id,
      prompt: "Do it.",
      name: "Reads the tides",
      session_id: step.id
    }

    Repo.insert!(struct!(Step, Map.put(fields, :status, :running)))

    view = open!(conn, "/chat/#{c.top.id}")
    wait_for(view, "#lineage-running #{row(child)}", "Thinking")
    member = "#lineage-flow-#{flow.id}-phases a[data-lineage='helper:#{step.id}']"
    wait_for(view, member, "Reads the tides")
    # The step is a helper of this thread too, and stands there once.
    view |> element("#lineage-flow-#{flow.id}", "0 of 1 stages done") |> render_click()
    refute has_element?(view, "[data-lineage='helper:#{step.id}']")
    view |> element("#lineage-flow-#{flow.id}") |> render_click()
    view |> element(member) |> render_click()
    assert_patch(view, "/chat/#{step.id}?workbench=all")
  end

  test "Stop ends a worker and a flow it started, and only those rows have it",
       %{conn: conn} = c do
    child = thread!(c.work, "Crane slots", c.top)
    ToolsHelpers.session!(c.pm, %{thread_id: child.id, status: :running})
    asker = ToolsHelpers.session!(c.pm, %{thread_id: c.top.id})
    base = %{parent_session_id: asker.id, status: :running}
    flow = Repo.insert!(struct!(Run, Map.merge(base, %{title: "Weigh it", mode: :parallel})))
    Repo.insert!(%Step{flow_run_id: flow.id, prompt: "Do it.", name: "Reads", status: :running})
    ref = "quay-#{System.unique_integer([:positive])}"

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Insert queued worker", fn _ ->
        {:ok,
         Repo.insert!(%Worker{
           ticket_ref: ref,
           title: "Paint the crane",
           repo: "/tmp/quay",
           domain: :work,
           mode: :prompt,
           harness: :claude,
           status: :queued,
           stage: :working,
           project_id: c.work.id,
           started_by_agent_id: c.pm.id,
           started_by_session_id: asker.id
         })}
      end)

    view = open!(conn, "/chat/#{c.top.id}")
    wait_for(view, "#lineage-running [data-lineage='worker:#{ref}']", "Queued")
    wait_for(view, "#lineage-running #{row(child)}")
    refute has_element?(view, "#lineage-thread-#{child.id}-stop")

    view
    |> element("#lineage-worker-#{ref}-stop[aria-label='Stop Paint the crane']")
    |> render_click()

    assert render(view) =~ "#{ref} left the queue."
    assert Repo.get_by!(Worker, ticket_ref: ref).stopped_at

    view |> element("#lineage-flow-#{flow.id}-stop[title=Cancel]") |> render_click()
    assert render(view) =~ "Flow cancelled."
    assert Repo.get!(Run, flow.id).status == :cancelled
  end

  test "who leads a project sees each flow that runs in it, and a flow opens its full card",
       %{conn: conn} = c do
    other = thread!(c.work, "Tide table")
    asker = ToolsHelpers.session!(c.pm, %{thread_id: other.id})
    base = %{parent_session_id: asker.id, project_id: c.work.id, mode: :parallel, domain: :work}
    flow! = fn fields -> Repo.insert!(struct!(Run, Map.merge(base, fields))) end
    runs = flow!.(%{title: "Weigh it", status: :running})
    over = flow!.(%{title: "Weighed", status: :completed})
    Repo.insert!(%Step{flow_run_id: runs.id, prompt: "Do it.", name: "Reads", status: :running})

    record = &Ontic.Threads.Lineage.record(&1, only: :all).waiting
    lead = "chat:" <> c.work.lead_agent_id
    id = "flow:" <> runs.id
    assert [%{key: ^id}] = record.(lead)
    assert record.("thread:" <> c.top.id) == []

    # A thread the owner made the lead has them in place of the agent's own chat.
    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Name a lead thread", fn _ ->
        {:ok, c.work |> Ecto.Changeset.change(lead_thread_id: c.top.id) |> Repo.update!()}
      end)

    assert [%{key: ^id}] = record.("thread:" <> c.top.id)
    assert record.(lead) == []

    view = open!(conn, "/chat/#{c.top.id}")
    card = "#lineage-flow-#{runs.id}-phases #lineage-flow-#{runs.id}-card"
    wait_for(view, card, "Open the full card")
    refute has_element?(view, "[data-lineage='flow:#{over.id}']")
    assert {:error, {:live_redirect, %{to: to}}} = view |> element(card) |> render_click()
    assert to == "/workers?flow=" <> runs.id
  end

  test "a flow has Stop only on the page of the machine it runs on" do
    flow = fn host, key ->
      %{key: key, kind: :flow, host: host, outcome: nil, presence: :working}
    end

    here = flow.(nil, "flow:f-1")
    there = flow.("annex", "annex:flow:f-1")
    assert Lineage.stop(here, "thread:t-1") == {:flow, "f-1"}
    assert Lineage.stop(there, {"annex", "t-1"}) == {:flow, "f-1"}
    refute Lineage.stop(there, "thread:t-1")
    refute Lineage.stop(there, {"cedar", "t-1"})
    refute Lineage.stop(here, {"annex", "t-1"})

    # A stuck worker is dismissed, as everywhere.
    worker = %{here | key: "worker:app-1", kind: :worker}
    assert Lineage.stop(worker, "thread:t-1") == {"stop", nil, "app-1"}
    assert Lineage.stop(%{worker | presence: :stuck}, "thread:t-1") == {"dismiss", nil, "app-1"}
  end

  test "it leads up and down with one tap each, in the place every thread has",
       %{conn: conn} = c do
    child = thread!(c.work, "Crane slots", c.top)
    ToolsHelpers.session!(c.pm, %{thread_id: child.id, domain: :work})
    idle = thread!(c.work, "Tide table", c.top)
    ToolsHelpers.session!(c.pm, %{thread_id: idle.id, status: :idle, domain: :work})
    over = thread!(c.work, "Old map", c.top)
    over |> Ecto.Changeset.change(settled_at: DateTime.utc_now()) |> Repo.update!()

    {:ok, view, _html} = live(conn, "/chat/" <> c.top.id)
    assert has_element?(view, "#workbench-toggle[aria-label=Workbench][aria-expanded=false]")
    view |> element("#workbench-toggle") |> render_click()

    wait_for(view, "#{@section} #lineage-running #{row(child)}", "Crane slots")
    assert has_element?(view, "#lineage-idle #{row(idle)}", "Tide table")
    refute has_element?(view, "#lineage-parent")
    refute has_element?(view, "#workbench-empty")
    wait_for(view, "#lineage-completed-toggle[aria-expanded=false]", "Show 1 completed")
    refute has_element?(view, "#lineage-completed")
    view |> element("#lineage-completed-toggle") |> render_click()
    assert has_element?(view, "#lineage-completed #{row(over)}", "Settled")

    view |> element("#lineage-running #{row(child)}") |> render_click()
    assert_patch(view, "/chat/#{child.id}?workbench=all")
    wait_for(view, "#{@section} #lineage-parent #{row(c.top)}", "Quay plan")
    refute has_element?(view, "#lineage-running")
  end

  test "under a focus nothing of the other domain is there", %{conn: conn} = c do
    ours = thread!(c.work, "Crane slots", c.top)
    theirs = thread!(c.home, "Rose beds", c.top)
    for t <- [ours, theirs], do: ToolsHelpers.session!(c.pm, %{thread_id: t.id})

    view = open!(conn, "/chat/" <> c.top.id)
    wait_for(view, row(theirs))
    :ok = DomainFocus.set(:work)

    wait_for(view, row(ours))
    assert eventually(fn -> not has_element?(view, row(theirs)) end, 5_000)
  end

  test "a thread with none of it has its machine alone", %{conn: conn} = c do
    view = open!(conn, "/chat/" <> c.top.id)
    wait_for(view, "#workbench-list #thread-meters", Ontic.Instances.name())
    render_async(view)
    refute has_element?(view, "#workbench-lineage")
    refute has_element?(view, "#workbench-empty")
  end

  test "in a window nobody looks at it reads nothing", %{conn: conn} = c do
    child = thread!(c.work, "Crane slots", c.top)
    ToolsHelpers.session!(c.pm, %{thread_id: child.id, status: :running})
    {:ok, view, _html} = live(conn, "/chat/" <> c.top.id)
    seen = &(view |> element("#workbench-body") |> render_hook("seen", %{"on" => &1}))
    seen.(false)
    view |> element("#workbench-toggle") |> render_click()
    refute eventually(fn -> has_element?(view, row(child)) end, 700)
    seen.(true)
    wait_for(view, row(child), "Crane slots")
  end

  describe "a linked thread" do
    setup do
      FleetStub.use_stub!(thread_backoff: [5_000])
      on = %{"presence" => "working", "open" => true, "harness" => "claude", "domain" => "work"}
      id = "0193a0a0-0000-7000-8000-00000000000"

      agents = [
        Map.merge(on, %{
          "key" => "thread:#{id}1",
          "slug" => id <> "1",
          "name" => "Restore test",
          "started_by" => "agent",
          "parent_thread_slug" => id <> "2",
          "starter_name" => "Night watch"
        }),
        Map.merge(on, %{"key" => "thread:#{id}2", "slug" => id <> "2", "name" => "Night watch"}),
        Map.merge(on, %{
          "key" => "thread:#{id}3",
          "slug" => id <> "3",
          "name" => "Checks the copy",
          "runs" => "Claude Opus 5.5 · High",
          "started_by" => "agent",
          "parent_thread_slug" => id <> "1",
          "starter_name" => "Restore test"
        })
      ]

      caps = Map.merge(FleetStub.snapshot()["capabilities"] || %{}, %{"thread_tree" => true})
      snapshot = Map.merge(FleetStub.snapshot(), %{"agents" => agents, "capabilities" => caps})
      %{snapshot: snapshot, id: id}
    end

    test "has a child whose starter got another title since, and none that only stands under it",
         %{conn: conn, id: id} = c do
      [first, second, child] = c.snapshot["agents"]
      child = Map.merge(child, %{"starter_name" => "Untitled", "parent_started" => true})
      under = Map.merge(child, %{"key" => "thread:#{id}4", "slug" => id <> "4"})
      under = Map.merge(under, %{"name" => "Sweeps the yard", "parent_started" => false})
      snapshot = %{c.snapshot | "agents" => [first, second, child, under]}
      FleetStub.online!("annex", snapshot, &Plug.Conn.send_resp(&1, 503, ""))

      view = open!(conn, "/instances/annex/chat/#{id}1")
      wait_for(view, "#lineage-running [data-lineage='annex:thread:#{id}3']", "Checks the copy")
      refute has_element?(view, "[data-lineage='annex:thread:#{id}4']")
    end

    test "has what its machine says", %{conn: conn, id: id} = c do
      gone = %{
        "key" => "worker:app-1",
        "slug" => "app-1",
        "name" => "Old copy",
        "kind" => "worker"
      }

      gone = Map.merge(gone, %{"outcome" => "Merged", "at" => DateTime.utc_now()})
      native = %{"work_id" => "w1", "name" => "Counts rows", "status" => "completed"}

      native =
        Map.merge(native, %{"kind" => "subagent", "summary" => "Nine rows.", "tool_uses" => 4})

      json = %{"completed" => [gone], "total" => 1, "waiting" => [], "native" => [native]}
      helper = %{"id" => id <> "4", "label" => "Reads the log", "harness" => "codex"}
      helper = Map.merge(helper, %{"runs" => "GPT-6.3 Astra", "presence" => "working"})

      snapshot =
        update_in(c.snapshot, ["agents", Access.at(0)], &Map.put(&1, "helpers", [helper]))

      FleetStub.online!("annex", snapshot, fn call ->
        cond do
          call.request_path =~ ~r{/lineage\z} ->
            Req.Test.json(call, json)

          call.request_path =~ ~r{/operator/doing\z} ->
            %{"keys" => keys} = Plug.Conn.fetch_query_params(call).query_params
            doing = for key <- String.split(keys, ","), into: %{}, do: {key, "Reading notes.md"}
            Req.Test.json(call, %{"doing" => doing})

          true ->
            Plug.Conn.send_resp(call, 503, "")
        end
      end)

      view = open!(conn, "/instances/annex/chat/#{id}1")
      wait_for(view, "#{@section} #lineage-parent [data-lineage]", "Night watch")
      child = "#lineage-running [data-lineage='annex:thread:#{id}3']"
      wait_for(view, child, "Opus 5.5 · High")
      wait_for(view, child, "Reading notes.md")
      # The header names the machine, so a row of the same one does not.
      refute has_element?(view, "#{child} [data-instance]")
      helper = "#lineage-running [data-lineage='annex:helper:#{id}4']"
      wait_for(view, helper, "Reading notes.md")
      wait_for(view, "#lineage-completed-toggle", "Show 1 completed")

      refute has_element?(view, "#lineage-native", "Nine rows.")
      view |> element("#lineage-native-w1", "4 tools") |> render_click()
      assert has_element?(view, "#lineage-native-w1-more", "Nine rows.")
      # A machine that does not answer transcripts yet has no link to one.
      refute has_element?(view, "#lineage-native-w1-open")

      view |> element(child) |> render_click()
      assert_patch(view, "/instances/annex/chat/#{id}3?workbench=all")
    end

    test "has Stop for its workers and flows, which goes to its machine",
         %{conn: conn, id: id} = c do
      test = self()
      worker = %{"key" => "worker:app-1", "slug" => "app-1", "name" => "New copy"}
      worker = Map.merge(worker, %{"kind" => "worker", "presence" => "queued"})
      stage = %{"name" => "Stage 1", "state" => "running", "members" => []}

      flows =
        for {key, name} <- [{"f-1", "Read the gauges"}, {"f-2", "Not in its list"}] do
          %{"key" => "flow:" <> key, "name" => name, "kind" => "flow", "phases" => [stage]}
          |> Map.merge(%{"presence" => "working", "mode" => "parallel"})
        end

      json = %{"waiting" => [worker | flows], "completed" => [], "total" => 0}

      snapshot =
        c.snapshot
        |> put_in(["capabilities", "owner_edits"], true)
        |> Map.put("flows", [%{"id" => "f-1", "title" => "Read", "status" => "running"}])

      FleetStub.online!("annex", snapshot, fn call ->
        cond do
          call.request_path =~ ~r{/lineage\z} ->
            Req.Test.json(call, json)

          call.method == "POST" ->
            {:ok, body, call} = Plug.Conn.read_body(call)
            send(test, {:posted, call.request_path, Jason.decode!(body)})
            Req.Test.json(call, %{"status" => "stopped"})

          true ->
            Plug.Conn.send_resp(call, 503, "")
        end
      end)

      view = open!(conn, "/instances/annex/chat/#{id}1")
      wait_for(view, "#lineage-annex-flow-f-1-stop")
      refute has_element?(view, "#lineage-annex-flow-f-2-stop")
      # The full card is here only for a flow that machine's list names.
      card = "#lineage-annex-flow-f-1-card[href='/workers?instance=annex&flow=f-1']"
      assert has_element?(view, card)
      refute has_element?(view, "#lineage-annex-flow-f-2-card")
      view |> element("#lineage-annex-flow-f-1-stop") |> render_click()
      assert_receive {:posted, "/peer/v1/operator/flows/cancel", %{"flow_id" => "f-1"}}
      view |> element("#lineage-annex-worker-app-1-stop") |> render_click()
      assert_receive {:posted, "/peer/v1/operator/workers/stop", %{"ticket_ref" => "app-1"}}

      # A row it does not offer sends nothing.
      view
      |> element("#lineage-annex-flow-f-1-stop")
      |> render_click(%{"id" => "annex:flow:f-2"})

      refute_receive {:posted, _path, _body}, 100
    end

    test "has all that is over, a page at a time, and no More at the end", %{id: id} = c do
      now = DateTime.utc_now()

      for n <- 1..125 do
        c.work
        |> thread!("Task #{n}", c.top)
        |> Ecto.Changeset.change(settled_at: DateTime.add(now, -n, :minute))
        |> Repo.update!()
      end

      knows_skip? = :counters.new(1, [])
      test = self()

      FleetStub.online!("annex", c.snapshot, fn call ->
        if call.request_path =~ ~r{/lineage\z} do
          params = Plug.Conn.fetch_query_params(call).query_params
          limit = String.to_integer(params["limit"])
          send(test, {:limit, limit})
          # An older Ontic answers with the newest again.
          skip = if :counters.get(knows_skip?, 1) == 0, do: params["skip"] || "0", else: "0"
          key = "thread:" <> c.top.id
          Req.Test.json(call, Lineage.to_json(key, limit, nil, [], String.to_integer(skip)))
        else
          older(call)
        end
      end)

      rows = fn ->
        view = open!(c.conn, "/instances/annex/chat/#{id}1")
        wait_for(view, "#lineage-completed-toggle", "Show 125 completed")
        view |> element("#lineage-completed-toggle") |> render_click()

        for _page <- 1..20, has_element?(view, "#lineage-more") do
          view |> element("#lineage-more") |> render_click()
          render_async(view, 5_000)
        end

        refute has_element?(view, "#lineage-more")

        view
        |> render()
        |> LazyHTML.from_document()
        |> LazyHTML.query("#lineage-completed [data-lineage]")
        |> LazyHTML.attribute("data-lineage")
      end

      all = rows.()
      assert length(all) == 125
      # The first hundred come from the newest on, as an older Ontic needs it.
      limits = drain_limits()
      assert Enum.max(limits) == 100
      assert Enum.count(limits, &(&1 > 20)) == 4
      assert Enum.uniq(all) == all

      :counters.add(knows_skip?, 1, 1)
      assert length(rows.()) == 100
    end

    test "a new look reads one page, and the rows below it stay" do
      at = ~U[2026-12-09 09:00:00Z]
      row = &%{key: "annex:thread:#{&1}", at: DateTime.add(at, -&1, :minute)}
      part = &%{parent: nil, waiting: [], native: [], completed: &1, total: &2, end?: false}
      here = part.([], 0)
      page = &{&1, %{here: here, there: &2 && part.(Enum.map(&2, row), &3)}}
      keys = fn record -> Enum.map(record.completed, & &1.key) end

      first = Lineage.put(nil, page.(:newest, 1..20, 50))
      all = Lineage.put(first, page.(:further, 21..50, 50))
      assert {length(all.completed), all.more?} == {50, false}

      # One more ended, and 5 was opened again.
      now = Lineage.put(all, page.(:newest, [0, 1, 2, 3, 4] ++ Enum.to_list(6..20), 50))
      assert length(now.completed) == 50
      assert "annex:thread:50" in keys.(now)
      refute "annex:thread:5" in keys.(now)

      # A machine that gave no answer keeps what it said, and a hole is never drawn.
      assert keys.(Lineage.put(now, page.(:newest, nil, nil))) == keys.(now)
      far = Lineage.put(now, page.(:newest, Enum.to_list(-40..-21), 91))
      assert {length(far.completed), far.more?} == {20, true}
    end

    test "on an older Ontic still has what runs", %{conn: conn, id: id} = c do
      FleetStub.online!("annex", c.snapshot, &older/1)
      FleetStub.older!("annex")
      view = open!(conn, "/instances/annex/chat/#{id}1")
      wait_for(view, "#lineage-running [data-lineage='annex:thread:#{id}3']", "Checks the copy")
      refute has_element?(view, "#lineage-completed-toggle")
      refute has_element?(view, "#thread-meters-line")
    end

    test "on an older Ontic says that nothing waits, with no machine",
         %{conn: conn, id: id} = c do
      snapshot =
        Map.put(c.snapshot, "agents", [
          %{
            hd(c.snapshot["agents"])
            | "starter_name" => nil,
              "parent_thread_slug" => nil,
              "started_by" => nil
          }
        ])

      FleetStub.online!("annex", snapshot, &older/1)
      FleetStub.older!("annex")
      view = open!(conn, "/instances/annex/chat/#{id}1")
      wait_for(view, "#workbench-empty", "Nothing waits")
      refute has_element?(view, "#thread-meters-line")
    end

    test "names the machine it runs on, not this one", %{conn: conn, id: id} = c do
      figures = Ontic.Ops.HostTelemetry.unknown() |> Map.put(:cpu, 0.31)
      snapshot = Map.put(c.snapshot, "telemetry", Ontic.Ops.HostTelemetry.to_json(figures))
      FleetStub.online!("annex", snapshot, &older/1)
      view = open!(conn, "/instances/annex/chat/#{id}1")
      wait_for(view, "#thread-meters [data-instance=annex]")
      wait_for(view, "#thread-meters", "31%")
    end
  end
end
