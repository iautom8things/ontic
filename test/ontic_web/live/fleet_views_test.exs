defmodule OnticWeb.FleetViewsTest do
  # The owner's other machines on this machine's pages, from their snapshots:
  # Home's rows and decisions, the offline toggle, the rail and /threads,
  # /workers with its Machine filter, the palette, and the read-only
  # project and session pages. Each test's fleet, topic and Req stub are
  # its own.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{Attention, FleetStub, Ledger, Repo, ToolsHelpers}
  alias Ontic.Fleet.Peer
  alias Ontic.Holds.Hold
  alias Ontic.Workers.Worker

  setup [:register_and_log_in_owner, :rail_by_attention]

  setup do
    FleetStub.use_stub!()
    %{s: ToolsHelpers.seed!()}
  end

  # A peer whose snapshot this machine holds, with no process behind it.
  defp cached!(status, opts \\ []) do
    FleetStub.peer!("annex", %{
      status: status,
      snapshot: FleetStub.snapshot(opts),
      last_seen_at: ~U[2026-12-09 08:00:00Z]
    })
  end

  # A local pending tool hold from the Triage PM.
  defp local_hold!(s, n \\ System.unique_integer([:positive]) + 800_000) do
    session = ToolsHelpers.session!(s.pm)

    {:ok, {_change, hold}} =
      Ledger.transact({:system, :test}, "A held call", fn _change ->
        {:ok,
         Repo.insert!(%Hold{
           n: n,
           ref: Hold.ref(n),
           kind: :tool,
           tool: "Bash",
           target: "rm -rf tmp/cache",
           payload: %{"command" => "rm -rf tmp/cache"},
           status: :pending,
           agent_id: session.agent_id,
           session_id: session.id
         })}
      end)

    hold
  end

  defp local_worker!(ref) do
    {:ok, {_change, worker}} =
      Ledger.transact(:owner, "Queue a worker for the test", fn _change ->
        {:ok,
         Repo.insert!(%Worker{
           ticket_ref: ref,
           title: "Ticket #{ref}",
           board: "triage",
           repo: "owner/repo",
           status: :queued,
           queued_at: DateTime.utc_now()
         })}
      end)

    worker
  end

  # Every id on the page appears once.
  defp duplicate_ids(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[id]")
    |> LazyHTML.attribute("id")
    |> Enum.frequencies()
    |> Enum.filter(fn {_id, n} -> n > 1 end)
  end

  @tag spec: "ontic.attention.title_count"
  test "what waits on a machine that is away counts again when it is back", %{conn: conn, s: s} do
    local_hold!(s)
    cached!(:online)
    all = Attention.state()
    assert all.count == length(all.rows)

    cached!(:offline)
    away = Attention.state()
    assert length(away.rows) == length(all.rows)
    assert away.count == Enum.count(away.rows, &(&1.source != :peer))
    assert %{everywhere: _} = by = OnticWeb.Live.Shell.waiting_by(away)
    assert Enum.max(Map.values(by)) <= away.count

    {:ok, view, _html} = live(conn, "/")
    assert has_element?(view, "#home-count", ~r/^\s*#{away.count}\s*$/)
    assert has_element?(view, "#waiting-row-peer-annex--item-r1")
  end

  @tag spec: "ontic.web.shell.req.alerts"
  test "an alert says whether an agent waits for the answer" do
    row = fn id, shelf ->
      %Attention.Row{id: id, group: :decide, kind: :note, source: :ontic, title: id, shelf: shelf}
    end

    state = %Attention{rows: [row.("ask", :agents), row.("note", nil)]}

    assert [
             %{title: "ask", holds_up: true, body: "An agent waits for you"},
             %{title: "note", holds_up: false, body: waiting}
           ] = OnticWeb.Live.Shell.alert_items(state, [])

    assert waiting == Ontic.Agents.Presence.word(:waiting)
  end

  @tag spec: "ontic.attention.federated_home"
  test "an offline peer's cached rows show down, with one calm toggle, while local rows stay enabled",
       %{conn: conn, s: s} do
    hold = local_hold!(s)
    cached!(:offline)

    {:ok, view, _html} = live(conn, "/")

    assert has_element?(view, "#object-hold-#{hold.ref}-approve:not([disabled])")
    assert has_element?(view, "#object-peer-annex--hold-h-8 [data-instance=annex]")
    assert has_element?(view, "#object-peer-annex--hold-h-8-approve[disabled]")
    assert has_element?(view, "#object-peer-annex--ask-h-7-allow-once[disabled]")
    assert has_element?(view, "#waiting-row-peer-annex--item-r1-thumbs[disabled]")
    assert has_element?(view, "#object-peer-annex--hold-h-8-note", "once annex answers")

    assert has_element?(view, "#lamp-peer-annex[aria-expanded=false]", "annex offline")

    # The same machine, once it says that it runs without its database.
    Ontic.Fleet.Store.update(
      "annex",
      &Map.merge(&1, %{status: :degraded, database_gone: DateTime.utc_now()})
    )

    {:ok, gone, _html} = live(conn, "/")
    # Home reads its machines in a task.
    render_async(gone, 5_000)
    assert has_element?(gone, "#lamp-peer-annex", "annex database down")
    assert has_element?(gone, "[data-host=annex]", "Database down")
    Ontic.Fleet.Store.update("annex", &Map.merge(&1, %{status: :offline, database_gone: nil}))
    view |> element("#lamp-peer-annex") |> render_click()
    assert has_element?(view, "#peer-sheet[data-peer=annex] #peer-sheet-retry", "Retry annex")
    assert has_element?(view, "#peer-sheet #peer-sheet-diagnose")
    assert duplicate_ids(view) == []
  end

  @tag spec: "ontic.web.shell.req.alerts"
  test "an alert opens its own request when another machine has one with the same number",
       %{conn: conn, s: s} do
    assert %{ref: "h-8"} = local_hold!(s, 8)
    cached!(:online)
    {:ok, view, _html} = live(conn, "/instances")

    view
    |> element("#alerts")
    |> render_hook("alerts_load", %{"settings" => %{"on" => true}, "permission" => "granted"})

    assert_push_event(view, "alerts_attention", %{items: items})
    paths = for %{path: path} <- items, path =~ "h-8", do: path
    assert Enum.sort(paths) == ["/#object-peer-annex--hold-h-8", "/?item=h-8"]
  end

  @tag spec: "ontic.attention.remote_home_actions"
  test "Restore on a peer acts on the first tap, also on an older release", %{conn: conn} do
    test = self()
    detail = %{"restore" => true}
    digest = Ontic.Fleet.Remote.digest(detail)

    item = %{
      "id" => "item-change",
      "group" => "decide",
      "kind" => "agent_changed",
      "source" => "ontic",
      "title" => "Chief changed the agent's permission",
      "at" => "2026-12-09T09:05:00Z",
      "detail" => detail,
      "digest" => digest
    }

    snapshot =
      FleetStub.snapshot()
      |> Map.put("waiting", [item])
      |> Map.put("capabilities", %{"home_actions" => true})

    FleetStub.online!("annex", snapshot, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      params = Jason.decode!(body)
      send(test, {:restore, params})

      # An older release answers 422 without it.
      if params["confirm_run_free"] do
        Req.Test.json(conn, %{"outcome" => "decided"})
      else
        conn |> Plug.Conn.put_status(422) |> Req.Test.json(%{"error" => "confirm_run_free"})
      end
    end)

    {:ok, view, _} = live(conn, "/")
    id = "peer-annex--item-change"
    object = "#object-" <> id
    view |> element(object <> "-restore") |> render_click()
    render_async(view)

    assert_received {:restore,
                     %{
                       "decision" => "restore",
                       "digest" => ^digest,
                       "confirm_run_free" => true
                     }}

    assert has_element?(view, "#toast-info", "Restored on annex.")
  end

  @tag spec: "ontic.attention.remote_undo"
  test "Keep the change on a peer shows Undo when that machine names the change", %{conn: conn} do
    test = self()
    detail = %{"restore" => true}

    item = %{
      "id" => "item-change",
      "group" => "decide",
      "kind" => "agent_changed",
      "source" => "ontic",
      "title" => "Chief changed the agent's permission",
      "at" => "2026-12-09T09:05:00Z",
      "detail" => detail,
      "digest" => Ontic.Fleet.Remote.digest(detail)
    }

    snapshot =
      FleetStub.snapshot()
      |> Map.put("waiting", [item])
      |> Map.put("capabilities", %{"home_actions" => true})

    settle = "#object-peer-annex--item-change-settle"

    change = Ecto.UUID.generate()
    # An older release names no change.
    names = start_supervised!({Agent, fn -> %{} end})

    FleetStub.online!("annex", snapshot, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      params = Jason.decode!(body)
      send(test, {:sent, params["decision"], params["change"]})
      Req.Test.json(conn, Map.put(Agent.get(names, & &1), "outcome", "decided"))
    end)

    {:ok, view, _} = live(conn, "/")
    view |> element(settle) |> render_click()
    render_async(view)
    assert has_element?(view, "#toast-info", "Kept the change on annex.")
    refute has_element?(view, "#att-toast")
    assert_received {:sent, "settle", nil}

    Agent.update(names, fn _none -> %{"change" => change} end)
    {:ok, view, _} = live(conn, "/")
    view |> element(settle) |> render_click()
    render_async(view)
    assert_received {:sent, "settle", nil}
    assert has_element?(view, "#att-toast", "Kept the change on annex.")

    view |> element("#att-toast-undo", "Undo") |> render_click()
    render_async(view)
    assert_received {:sent, "undo", ^change}
    refute has_element?(view, "#att-toast")
    assert has_element?(view, "#toast-info", "Undone. It's back under Waiting on you.")
    assert has_element?(view, settle <> ":not([disabled])")
  end

  @tag spec: "ontic.attention.remote_stopped"
  test "a routine that ran again and failed again can be answered again", %{conn: conn} do
    snapshot = fn error, run ->
      detail = %{"error" => error, "run" => run}

      item = %{
        "id" => "routine-fail-1",
        "group" => "retry",
        "kind" => "failed_routine",
        "source" => "ontic",
        "action" => "retry",
        "title" => "Routine Night import failed",
        "at" => "2026-12-09T09:05:00Z",
        "detail" => detail,
        "digest" => Ontic.Fleet.Remote.digest(detail)
      }

      Map.put(FleetStub.snapshot(), "waiting", [item])
    end

    FleetStub.online!("annex", snapshot.("The login ran out.", "r-1"), fn conn ->
      Req.Test.json(conn, %{"outcome" => "decided"})
    end)

    {:ok, view, _} = live(conn, "/")
    id = "peer-annex--routine-fail-1"
    view |> element("#waiting-row-#{id}-retry", "Run now") |> render_click()
    render_async(view)
    assert has_element?(view, "#toast-info", "Running it now on annex.")
    assert has_element?(view, "#object-#{id}-run[disabled]")

    snapshot = snapshot.("The folder is gone.", "r-2")
    Ontic.Fleet.Store.update("annex", &Map.put(&1, :snapshot, snapshot))
    :ok = Ontic.Attention.broadcast()
    gone? = fn -> has_element?(view, "#object-#{id}-error", "The folder is gone.") end
    assert Ontic.RuntimeCase.eventually(gone?)
    assert has_element?(view, "#object-#{id}-run:not([disabled])")
  end

  @tag spec: "ontic.attention.shared_once"
  @tag spec: "ontic.attention.scn.unread_slack_stays_in_slack"
  test "a ticket two peers see stands once in the quiet list, their Slack rows count nowhere, and clearing it brings no copy up",
       %{conn: conn} do
    detail = %{
      "ref" => "tri-7",
      "board" => "triage",
      "marker" => "2026-12-11T09:00:00Z aa"
    }

    id = Ontic.Attention.Bw.row_id("/srv/b/triage", "tri-7")

    item = %{
      "id" => id,
      "group" => "decide",
      "kind" => "bw",
      "title" => "Breaker thresholds",
      "at" => "2025-12-08T09:00:00Z",
      "detail" => detail,
      "digest" => Ontic.Fleet.Remote.digest(detail)
    }

    # What a release before this one still sends.
    talks =
      for n <- 1..2 do
        %{
          "id" => "slack-D#{n}",
          "group" => "slack",
          "kind" => "slack",
          "title" => "DM: Ping",
          "at" => "2025-12-08T09:00:00Z"
        }
      end

    snapshot =
      FleetStub.snapshot()
      |> Map.put("waiting", [item | talks])
      |> Map.put("capabilities", %{"home_actions" => true})

    FleetStub.peer!("airbox", %{status: :offline, snapshot: snapshot})
    FleetStub.online!("annex", snapshot, &Req.Test.json(&1, %{"outcome" => "decided"}))

    from_peers = fn -> for r <- Ontic.Attention.state().flagged, r.source == :peer, do: r.id end
    row = "peer-annex--" <> id
    assert from_peers.() == [row]
    refute Enum.any?(Ontic.Attention.state().rows, &(&1.source == :peer))

    {:ok, view, _html} = live(conn, "/")
    refute has_element?(view, "[id^='waiting-row-'][id*='slack']")

    view |> element("#flagged-#{row}-mark_handled") |> render_click()
    render_async(view)

    assert from_peers.() == []
    refute has_element?(view, "#flagged-peer-airbox--" <> id)
  end

  @tag spec: "ontic.attention.remote_home_actions"
  test "a peer's handover steps open its Handover tab here, when it takes them",
       %{conn: conn} do
    detail = %{"project_slug" => "harbour", "skip" => true}

    waiting =
      for {id, group} <- [{"q", "write"}, {"a", "import"}, {"g", "grade"}] do
        %{
          "id" => "item-" <> id,
          "group" => group,
          "kind" => "handover",
          "source" => "ontic",
          "title" => "Handover step " <> id,
          "action" => nil,
          "at" => "2026-12-09T09:05:00Z",
          "detail" => detail,
          "digest" => Ontic.Fleet.Remote.digest(detail)
        }
      end

    snapshot =
      FleetStub.snapshot()
      |> Map.put("waiting", waiting)
      |> Map.update(
        "capabilities",
        %{},
        &Map.merge(&1, %{"handover" => true, "home_actions" => true})
      )

    FleetStub.peer!("annex", %{status: :online, snapshot: snapshot})
    {:ok, view, _html} = live(conn, "/")

    for {id, step, label} <- [{"q", "questions", "Write them"}, {"a", "archive", "Import it"}] do
      card = "#object-peer-annex--item-" <> id
      href = "/instances/annex/projects/harbour?tab=handover&step=" <> step
      unless has_element?(view, card), do: open_row(view, id)
      assert has_element?(view, "#{card}-open[href='#{href}']", label)
      assert has_element?(view, "#{card}-settle", "Skip")
      refute has_element?(view, "#{card}-where")
    end

    unless has_element?(view, "#object-peer-annex--item-g"), do: open_row(view, "g")
    refute has_element?(view, "#object-peer-annex--item-g-open")
    assert has_element?(view, "#object-peer-annex--item-g-where", "Grade it on this project's")

    snapshot = put_in(snapshot, ["capabilities", "handover_grade"], true)
    FleetStub.peer!("annex", %{status: :online, snapshot: snapshot})
    {:ok, view, _html} = live(conn, "/")
    unless has_element?(view, "#object-peer-annex--item-g"), do: open_row(view, "g")
    href = "/instances/annex/projects/harbour?tab=handover&step=acceptance"
    assert has_element?(view, "#object-peer-annex--item-g-open[href='#{href}']", "Grade it")
  end

  @tag spec: "ontic.attention.remote_home_actions"
  test "a peer's digest opens on its Handover tab here, when it sends it", %{conn: conn} do
    detail = %{"project_slug" => "harbour"}

    digest = %{
      "id" => "item-d",
      "group" => "thumbs_up",
      "kind" => "digest",
      "source" => "ontic",
      "title" => "The backfill wrote 41 facts",
      "action" => "thumbs_up",
      "at" => "2026-12-09T09:05:00Z",
      "detail" => detail,
      "digest" => Ontic.Fleet.Remote.digest(detail)
    }

    snapshot = Map.put(FleetStub.snapshot(), "waiting", [digest])
    FleetStub.peer!("annex", %{status: :online, snapshot: snapshot})
    {:ok, view, _html} = live(conn, "/")
    unless has_element?(view, "#object-peer-annex--item-d"), do: open_row(view, "d")
    refute has_element?(view, "#object-peer-annex--item-d-open")

    capabilities = Map.put(snapshot["capabilities"] || %{}, "handover_digest", true)
    snapshot = Map.put(snapshot, "capabilities", capabilities)
    FleetStub.peer!("annex", %{status: :online, snapshot: snapshot})
    {:ok, view, _html} = live(conn, "/")
    unless has_element?(view, "#object-peer-annex--item-d"), do: open_row(view, "d")
    href = "/instances/annex/projects/harbour?tab=handover&step=digest"

    assert has_element?(
             view,
             "#object-peer-annex--item-d-open[href='#{href}']",
             "Open the digest"
           )
  end

  defp open_row(view, id),
    do: view |> element("#waiting-row-peer-annex--item-#{id}-open") |> render_click()

  @tag spec: ["ontic.attention.remote_home_actions", "ontic.attention.index_primary_actions"]
  test "a peer's handover row opens its object in place, and says where its step is done",
       %{conn: conn} do
    handover = %{
      "id" => "item-hv1",
      "group" => "decide",
      "kind" => "handover",
      "source" => "ontic",
      "title" => "Grade the handover",
      "action" => nil,
      "at" => "2026-12-09T09:05:00Z",
      "detail" => %{"project_slug" => "support-triage"},
      "digest" => Ontic.Fleet.Remote.digest(%{"project_slug" => "support-triage"})
    }

    FleetStub.peer!("annex", %{
      status: :online,
      snapshot: Map.update!(FleetStub.snapshot(), "waiting", &(&1 ++ [handover])),
      last_seen_at: ~U[2026-12-09 08:00:00Z]
    })

    {:ok, view, _html} = live(conn, "/")

    row = "#waiting-row-peer-annex--item-hv1"
    object = "#object-peer-annex--item-hv1"
    refute has_element?(view, "#{object}-open")

    assert has_element?(
             view,
             "#{row}[data-open=true] #{object}-where",
             "on this project's Handover tab on annex."
           )

    # Folded, its title opens it again in its row.
    view |> element("#{row} [data-row-toggle]") |> render_click()
    assert has_element?(view, "#{row}[data-open=false] button#{row}-open")
    refute has_element?(view, object)

    view |> element("#{row}-open") |> render_click()
    assert has_element?(view, "#{row}[data-open=true] #{object}-where")
  end

  @tag spec: ["ontic.attention.remote_approvals", "ontic.attention.cross_domain_object"]
  test "Home explains and offers session approval only when the peer permits it", %{conn: conn} do
    items = [
      FleetStub.crossing("h-1", %{"crosses_project" => true}),
      FleetStub.crossing("h-2", %{"crosses_project" => false})
    ]

    FleetStub.peer!("annex", %{
      status: :online,
      snapshot: Map.put(FleetStub.snapshot(), "waiting", items)
    })

    {:ok, view, _} = live(conn, "/")
    restricted = "#object-peer-annex--cross-h-1"
    assert has_element?(view, "#{restricted}-allow-once:not([disabled])")
    assert has_element?(view, "#{restricted}-deny:not([disabled])")
    refute has_element?(view, "#{restricted}-allow-session")
    refute has_element?(view, "#{restricted}-if-allow", "Allow for this session")
    assert has_element?(view, "#object-peer-annex--cross-h-2-allow-session:not([disabled])")
    assert has_element?(view, "#object-peer-annex--cross-h-2-if-allow", "Allow for this session")
  end

  @tag spec: "ontic.attention.remote_approvals"
  test "Allow once on a peer's ask goes to that machine, and a timeout allows retry",
       %{conn: conn} do
    test = self()

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:posted, conn.request_path, Jason.decode!(body)})

      case conn.request_path do
        "/peer/v1/operator/approvals/ask/" <> _ -> Req.Test.json(conn, %{"outcome" => "decided"})
        _other -> Req.Test.transport_error(conn, :timeout)
      end
    end)

    {:ok, view, _html} = live(conn, "/")
    assert has_element?(view, "#waiting-row-peer-annex--ask-h-7 [data-instance=annex]")
    refute has_element?(view, "#lamp-peer-annex")

    view |> element("#object-peer-annex--ask-h-7-allow-once") |> render_click()

    digest = digest_of("ask-h-7")

    assert_receive {:posted, "/peer/v1/operator/approvals/ask/ask-h-7",
                    %{"decision" => "allow_once", "digest" => ^digest}}

    assert render_async(view) =~ "Allowed once on annex."

    view |> element("#object-peer-annex--hold-h-8-approve") |> render_click()
    render_async(view)

    assert has_element?(
             view,
             "#object-peer-annex--hold-h-8 [role=status]",
             "annex did not answer"
           )

    assert has_element?(view, "#object-peer-annex--hold-h-8-approve:not([disabled])")
  end

  @tag spec: "ontic.attention.remote_approvals"
  test "a pending decision blocks a second event on the same row until refusal", %{conn: conn} do
    pending_peer!()
    {:ok, view, _} = live(conn, "/")
    id = "peer-annex--hold-h-8"
    object = "#object-" <> id
    view |> element(object <> "-approve") |> render_click()
    assert_receive {:request, request, "approve"}
    assert has_element?(view, object <> "-deny[disabled]")
    assert has_element?(view, object <> "-approve[disabled]")
    assert has_element?(view, object <> " [role=status]", "Sending to annex")
    render_click(view, "att_remote", %{"row" => id, "decision" => "deny"})
    send(request, :refuse)
    render_async(view)
    refute_received {:request, _, _}
    assert has_element?(view, object <> " [role=status]", "Review again.")
    assert has_element?(view, object <> "-approve:not([disabled])")
    assert has_element?(view, object <> "-deny:not([disabled])")
  end

  defp pending_peer! do
    owner = self()

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(owner, {:request, self(), Jason.decode!(body)["decision"]})

      receive do
        :refuse ->
          conn |> Plug.Conn.put_status(409) |> Req.Test.json(%{"error" => "Review again."})
      after
        3_000 -> Plug.Conn.send_resp(conn, 500, "")
      end
    end)
  end

  defp digest_of(id),
    do: Enum.find_value(FleetStub.snapshot()["waiting"], &(&1["id"] == id && &1["digest"]))

  @tag spec: "ontic.web.shell.req.federated_views"
  test "the rail and /threads list a peer's live agent and project beside the same local slug",
       %{conn: conn} do
    cached!(:online)
    {:ok, view, _html} = live(conn, "/workers")

    assert has_element?(view, "#rail #peer-thread-annex--triage-pm [data-instance=annex]")

    # The Triage PM has items waiting there, so it waits, whatever its session
    # says; bw-ev4's agent takes its running worker's state and its title.
    assert has_element?(view, "#rail-needs-you #peer-thread-annex--triage-pm-count", "3")
    assert has_element?(view, "#rail-needs-you #peer-thread-annex--triage-pm", "Waiting on you")
    # It names what the newest one asks, as a row of this machine does.
    assert has_element?(view, "#peer-thread-annex--triage-pm [data-ask]", "Draft to Zuri")
    assert has_element?(view, "#rail-quiet #peer-thread-annex--bw-ev4", "Fix the tunnel")
    assert has_element?(view, "#rail-quiet #peer-thread-annex--bw-ev4", "bw-ev4")

    assert has_element?(
             view,
             "#rail #peer-project-annex--support-triage[href='/instances/annex/projects/support-triage']"
           )

    assert duplicate_ids(view) == []

    {:ok, threads, _html} = live(conn, "/threads")
    render_async(threads)
    assert has_element?(threads, "#threads-needs-you #peer-thread-annex--triage-pm")
    assert has_element?(threads, "#threads-quiet #peer-thread-annex--bw-ev4")
    assert duplicate_ids(threads) == []
  end

  @tag spec: "ontic.web.shell.req.left_out"
  test "each list says what a linked machine has more, and whether it needs an update", %{
    conn: conn
  } do
    counts = %{"workers" => 0, "agents" => 7, "pr_watches" => 1, "flows" => 2}
    snapshot = Map.put(FleetStub.snapshot(), "truncated", counts)
    FleetStub.peer!("annex", %{status: :online, snapshot: snapshot})

    lines = %{
      "/threads" => {"#threads-left-out-annex", "7 more threads on annex aren't shown here."},
      "/prs" => {"#prs-left-out-annex", "1 more pull request on annex isn't shown here."},
      "/workers" => {"#workers-more-annex", "2 more flows on annex aren't shown here."}
    }

    for {path, {line, words}} <- lines do
      {:ok, view, _html} = live(conn, path)
      render_async(view)
      assert has_element?(view, line, words)
      assert has_element?(view, line, "It needs a newer Ontic. Update it there.")
      assert has_element?(view, line <> "-open", "Open annex")
      assert has_element?(view, "#rail #rail-left-out-annex", "7 more threads on annex")
    end

    # A new enough one sends the rest with its next answer.
    FleetStub.peer!("annex", %{status: :online, snapshot: Map.put(snapshot, "rest", ["a-page"])})

    for {path, {line, words}} <- lines do
      {:ok, view, _html} = live(conn, path)
      render_async(view)
      assert has_element?(view, line, words)
      refute has_element?(view, line, "newer Ontic")
    end
  end

  @tag spec: "ontic.workers.federated_list"
  test "/workers shows a peer's worker beside a local one with the same ref, and the Machine filter narrows it",
       %{conn: conn} do
    local_worker!("bw-ev4")
    cached!(:online, truncated: 3)

    {:ok, view, _html} = live(conn, "/workers")
    render_async(view)
    assert has_element?(view, "#worker-bw-ev4")
    assert has_element?(view, "#worker-annex--bw-ev4 [data-instance=annex]")
    assert has_element?(view, "#worker-annex--bw-ev4-last", "ran mix test")
    refute has_element?(view, "#worker-annex--bw-ev4-track")

    assert has_element?(
             view,
             "#workers-more-annex",
             "3 more workers on annex aren't shown here. It needs a newer Ontic."
           )

    assert has_element?(view, "#workers-more-annex-open", "Open annex")
    assert has_element?(view, "#workers-stats-running", "1")
    assert duplicate_ids(view) == []

    # The Machine filter is as wide as its options, and both machines'
    # cards start their actions at the left edge.
    assert has_element?(view, "#workers-instance.w-fit.max-w-full")
    refute has_element?(view, "#workers-instance.w-full")

    for card <- ~w(worker-bw-ev4 worker-annex--bw-ev4) do
      assert has_element?(view, "##{card}-actions.flex-wrap:not(.justify-end)")
    end

    # On the phone no spacer splits the local card's buttons, as the
    # peer's card has none.
    refute has_element?(view, "#worker-bw-ev4-actions > span.flex-1")
    assert has_element?(view, "#worker-bw-ev4-actions > span.hidden")

    # The peer's card wears its agent's mark and reads Working.
    assert has_element?(view, "#worker-annex--bw-ev4-mark[data-mark=pick]")
    assert has_element?(view, "#worker-annex--bw-ev4-state", "Working")

    view |> element("#workers-instance-annex") |> render_click()
    assert_patch(view, "/workers?instance=annex")
    render_async(view)
    assert has_element?(view, "#workers.hidden")
    assert has_element?(view, "#worker-annex--bw-ev4")
    assert has_element?(view, "#workers-instance-annex[aria-checked=true]")
    assert has_element?(view, "#workers-stats-running", "1")

    view |> element("#workers-stats-running") |> render_click()
    assert_patch(view, "/workers?instance=annex&status=running")
    render_async(view)
    assert has_element?(view, "#worker-annex--bw-ev4")
    view |> element("#workers-instance-all") |> render_click()
    assert_patch(view, "/workers?status=running")
    render_async(view)
    refute has_element?(view, "#worker-bw-ev4")
    assert has_element?(view, "#worker-annex--bw-ev4")
  end

  @tag spec: "ontic.access.req.peer_snapshot_reads"
  test "only a page that shows what a linked worker does has its steps read at once", %{
    conn: conn
  } do
    cached!(:online)
    FleetStub.serve(&Plug.Conn.send_resp(&1, 503, ""))

    for path <- ["/", "/threads", "/projects"] do
      {:ok, view, _html} = live(conn, path)
      render_async(view)
      refute Peer.looked_at?()
    end

    {:ok, view, _html} = live(conn, "/workers")
    assert Peer.looked_at?()
    GenServer.stop(view.pid)

    {:ok, view, _html} = live(conn, "/instances/annex/chat/bw-ev4")
    assert Peer.looked_at?()
    # The page stays and shows another thread.
    render_patch(view, "/instances/annex/chat/another")
    refute Peer.looked_at?()
  end

  @tag spec: "ontic.web.shell.req.federated_views"
  test "pages with an offline peer send nothing to it and write no sessions, workers or holds",
       %{conn: conn} do
    test = self()

    Req.Test.stub(Ontic.Req, fn conn ->
      send(test, {:req, conn.request_path}) && Req.Test.json(conn, %{})
    end)

    cached!(:offline)

    counts = fn ->
      for table <- ["sessions", "workers", "holds"],
          do: Repo.one(from(r in table, select: count()))
    end

    before = counts.()

    for path <- ["/", "/workers", "/threads", "/projects", "/sessions"] do
      {:ok, view, _html} = live(conn, path)
      _ = render(view)
    end

    refute_received {:req, _path}
    assert counts.() == before
  end

  @tag spec: "ontic.web.shell.req.federated_views"
  test "a peer's project page reads it live, and shows a calm offline state when the peer is out of reach",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, "/instances/annex/projects/support-triage")
    assert has_element?(view, "#remote-project-offline[data-instance=annex]")
    assert has_element?(view, "#remote-project-offline", "Can't load support-triage")
    assert has_element?(view, "#remote-project-offline-retry", "Retry annex")
    assert has_element?(view, "#remote-project-offline-diagnose")

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      Req.Test.json(conn, %{
        "slug" => "support-triage",
        "name" => "Support triage",
        "domain" => "work",
        "workers" => [
          %{
            "ref" => "bw-ev4",
            "project" => "support-triage",
            "title" => "Fix the tunnel",
            "state" => "running",
            "session_id" => "0193a0a0-0000-7000-8000-000000000001"
          }
        ]
      })
    end)

    view |> element("#remote-project-offline-retry") |> render_click()
    _ = render_async(view)
    refute has_element?(view, "#remote-project-offline")
    view |> element("#tab-work") |> render_click()
    assert_patch(view, "/instances/annex/projects/support-triage?tab=work")
    assert has_element?(view, "#remote-project-workers #worker-annex--bw-ev4", "Fix the tunnel")

    # Its title and its button open its thread, as a worker of this machine does.
    for link <- ~w(title open),
        do:
          assert(
            has_element?(
              view,
              "#worker-annex--bw-ev4-#{link}[href='/instances/annex/chat/bw-ev4']"
            )
          )

    assert has_element?(
             view,
             "#peer-session-row-annex--0193a0a0-0000-7000-8000-000000000001[href='/instances/annex/sessions/0193a0a0-0000-7000-8000-000000000001']"
           )
  end

  @tag spec: "ontic.web.shell.req.federated_views"
  test "a peer's project page opens its lead and starts one thread there", %{conn: conn} do
    owner = self()
    id = Ecto.UUID.generate()

    lead = %{
      "slug" => "triage-lead",
      "name" => "Triage lead",
      "presence" => "idle",
      "project_slug" => "support-triage",
      "lead" => true
    }

    other = %{lead | "slug" => "billing-lead", "project_slug" => "billing"}
    snapshot = Map.put(FleetStub.snapshot(), "agents", [other, lead])

    FleetStub.online!("annex", snapshot, fn conn ->
      case conn.method do
        "GET" ->
          Req.Test.json(conn, %{
            "slug" => "support-triage",
            "name" => "Support triage",
            "domain" => "work",
            "workers" => []
          })

        "POST" ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(owner, {:created, self(), Jason.decode!(body)})

          receive do
            :refuse ->
              conn |> Plug.Conn.put_status(422) |> Req.Test.json(%{error: "No room there."})

            :create ->
              Req.Test.json(conn, %{slug: id, path: "/wrong"})
          end
      end
    end)

    {:ok, view, _html} = live(conn, "/instances/annex/projects/support-triage")
    _ = render_async(view)
    assert has_element?(view, "#remote-open-lead[href='/instances/annex/chat/triage-lead']")

    view |> element("#remote-new-thread") |> render_click()
    assert_receive {:created, peer, %{"project" => "support-triage", "domains" => "work"}}
    assert has_element?(view, "#remote-new-thread[disabled]")
    render_click(view, "remote-new-thread")
    refute_receive {:created, _, _}, 50
    send(peer, :refuse)
    assert render_async(view) =~ "No room there."

    view |> element("#remote-new-thread:not([disabled])") |> render_click()
    assert_receive {:created, peer, _}
    send(peer, :create)
    assert_redirect(view, "/instances/annex/chat/#{id}")
  end

  @tag spec: "ontic.web.shell.req.federated_views"
  test "a peer's project page follows its lead and its connection", %{conn: conn} do
    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      Req.Test.json(conn, %{"slug" => "support-triage", "domain" => "work", "workers" => []})
    end)

    {:ok, view, _html} = live(conn, "/instances/annex/projects/support-triage")
    _ = render_async(view)
    assert has_element?(view, "#remote-new-thread")
    refute has_element?(view, "#remote-open-lead")

    cached!(:offline)
    send(view.pid, :fleet_refreshed)
    refute has_element?(view, "#remote-new-thread")
    assert has_element?(view, "#remote-project")
  end

  # annex's snapshot with the project "harbour", which this machine does not have.
  defp harbour(fields \\ %{}) do
    entry = %{
      "slug" => "harbour",
      "name" => "Harbour",
      "domain" => "work",
      "repo" => "northwind/harbour",
      "lead" => %{"slug" => "harbour-pm", "name" => "Harbour PM"}
    }

    thread = fn id, title, fields ->
      Map.merge(
        %{
          "key" => "thread:" <> id,
          "slug" => id,
          "name" => title,
          "domain" => "work",
          "open" => true,
          "presence" => "idle",
          "project_slug" => "harbour",
          "project_name" => "Harbour",
          "repo" => "northwind/harbour"
        },
        fields
      )
    end

    worker = fn ref, state ->
      %{
        "ref" => ref,
        "title" => "Job " <> ref,
        "state" => state,
        "project" => "harbour",
        "domain" => "work",
        "at" => "2026-12-20T10:00:00Z"
      }
    end

    FleetStub.snapshot()
    |> Map.merge(%{
      "leads" => [Map.merge(entry, fields)],
      "agents" => [
        thread.("t-1", "Paint the quay", %{}),
        thread.("t-2", "Another project", %{"project_slug" => "elsewhere"}),
        thread.("harbour-pm", "Harbour PM", %{"key" => "chat:1", "lead" => true})
      ],
      "workers" => [worker.("bw-1", "merged")]
    })
    |> then(
      &{&1, for(n <- 1..8, do: worker.("bw-#{n}", if(n == 8, do: "running", else: "ended")))}
    )
  end

  @tag spec: "ontic.web.project.req.linked_page"
  test "a linked project's page has its lead, threads and workers, and stays while it is away",
       %{conn: conn} do
    owner = self()
    {snapshot, workers} = harbour()

    FleetStub.online!("annex", snapshot, fn conn ->
      case {conn.method, conn.request_path} do
        {"GET", "/peer/v1/projects/harbour"} ->
          Req.Test.json(conn, %{
            "slug" => "harbour",
            "name" => "Harbour",
            "kind" => "unit",
            "domain" => "work",
            "workers" => workers
          })

        {"POST", path} ->
          send(owner, {:asked, path})
          Req.Test.json(conn, %{"ok" => true})
      end
    end)

    {:ok, view, _html} = live(conn, "/instances/annex/projects/harbour")
    html = render_async(view)
    refute html =~ "Read only"
    assert has_element?(view, "#remote-project", "Work unit. PM: Harbour PM.")

    assert has_element?(
             view,
             "#remote-open-lead[href='/instances/annex/chat/harbour-pm']",
             "Chat with Harbour PM"
           )

    assert has_element?(view, "#project-thread-annex--t-1", "Paint the quay")
    refute has_element?(view, "#project-thread-annex--t-2")
    refute has_element?(view, "#project-thread-annex--harbour-pm")

    # The one that runs, then five that ended. What annex sent last wins over the read.
    view |> element("#tab-work") |> render_click()
    assert has_element?(view, "#worker-annex--bw-8[data-state=running]")
    assert has_element?(view, "#remote-project-workers-more", "Show 2 more")
    view |> element("#remote-project-workers-more") |> render_click()
    assert has_element?(view, "#worker-annex--bw-1[data-state=merged]")

    view |> element("#worker-annex--bw-8-stop") |> render_click()
    assert_receive {:asked, "/peer/v1/operator/workers/" <> _}

    Ontic.Fleet.Store.update("annex", &Map.put(&1, :status, :offline))
    send(view.pid, :fleet_refreshed)
    assert has_element?(view, "#worker-annex--bw-8-down", "annex is out of reach")
    refute has_element?(view, "#remote-new-thread")
    view |> element("#tab-overview") |> render_click()
    assert has_element?(view, "#project-thread-annex--t-1")
    assert has_element?(view, "#remote-open-lead")
  end

  @tag spec: "ontic.web.project.req.linked_page"
  test "a project that this machine has too opens its own page here", %{conn: conn} do
    peer! = fn fields ->
      {snapshot, _workers} = harbour(fields)
      FleetStub.peer!("annex", %{status: :offline, snapshot: snapshot})
    end

    # Another short name, the same repository.
    {:ok, _} =
      Ontic.Projects.create(:owner, %{
        slug: "port",
        name: "Port",
        domain: :work,
        repo_key: "northwind/harbour"
      })

    peer!.(%{})
    to = {:error, {:live_redirect, %{to: "/projects/port", flash: %{}}}}
    assert live(conn, "/instances/annex/projects/harbour") == to

    # What a thread there says of its project's decisions is on that machine.
    truth = "/instances/annex/projects/harbour?tab=truth&view=attention"
    assert {:ok, view, _html} = live(conn, truth)
    assert has_element?(view, "#remote-project-offline")

    # The same short name with no repository on either side, only in the same domain.
    {:ok, _} = Ontic.Projects.create(:owner, %{slug: "harbour", name: "H", domain: :personal})
    peer!.(%{"repo" => nil, "no_repo" => true})
    assert {:ok, view, _html} = live(conn, "/instances/annex/projects/harbour")
    assert has_element?(view, "#remote-project-offline")
  end

  @tag spec: "ontic.web.project.req.linked_page"
  test "a project that the machine does not have says so", %{conn: conn} do
    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"error" => "no project gone"})
    end)

    {:ok, view, _html} = live(conn, "/instances/annex/projects/gone")
    render_async(view)
    assert has_element?(view, "#remote-project-missing", "annex has no project gone")
    refute has_element?(view, "#remote-project-offline")
  end
end
