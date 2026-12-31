Code.require_file("../../ontic/workers/helpers.exs", __DIR__)

defmodule OnticWeb.WorkersFleetTest do
  # /workers acting on another of the owner's machines (FC3b): the setup's
  # Machine choice and its one-tap "Switch to" suggestion, starts sent to
  # the peer, Stop, Start now anyway and Retry on a peer's cards, their
  # off state while it is out of reach, and the duplicate warning. Each
  # test's fleet and Req stub are its own.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest
  import Ontic.WorkersHelpers, only: [insert_worker!: 1, worker_session!: 2]

  alias Ontic.{FleetStub, Instances, Ledger, Repo, ToolsHelpers}
  alias Ontic.Workers.Worker

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    ToolsHelpers.seed!()
    %{local: Instances.name()}
  end

  # annex's snapshot: it runs Claude and Codex, Claude with a personal
  # profile, and has a running, a queued and a quota-ended worker.
  defp snapshot do
    base = FleetStub.snapshot()

    workers =
      base["workers"] ++
        [
          %{
            "ref" => "bw-q1",
            "title" => "Queued work",
            "state" => "queued",
            "at" => "2026-12-09T09:00:00Z"
          },
          %{
            "ref" => "bw-e1",
            "title" => "Quota work",
            "state" => "ended_early",
            "at" => "2026-12-09T08:00:00Z"
          }
        ]

    caps = %{
      "harnesses" => ["claude", "codex"],
      "profiles" => %{"claude" => ["work", "personal"], "codex" => ["work"]},
      "mcpd_cards" => true,
      "worker_cap" => 4
    }

    %{base | "workers" => workers, "capabilities" => caps}
  end

  # annex online: every POST it gets goes to the test, and `routes` answers
  # by path (404 for anything else).
  defp online!(routes, snapshot \\ snapshot()) do
    test = self()

    FleetStub.online!("annex", snapshot, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      if body != "", do: send(test, {:posted, conn.request_path, Jason.decode!(body)})

      if conn.query_string != "",
        do: send(test, {:query, conn.request_path, URI.decode_query(conn.query_string)})

      case routes[conn.request_path] do
        nil ->
          Plug.Conn.send_resp(conn, 404, "")

        :timeout ->
          Req.Test.transport_error(conn, :timeout)

        {status, message} ->
          conn |> Plug.Conn.put_status(status) |> Req.Test.json(%{"error" => message})

        respond when is_function(respond, 0) ->
          Req.Test.json(conn, respond.())

        answer ->
          Req.Test.json(conn, answer)
      end
    end)
  end

  defp open_setup(conn) do
    {:ok, view, _html} = live(conn, "/workers")
    render_async(view)
    view |> element("#start-worker") |> render_click()
    view
  end

  @tag spec: "ontic.workers.setup_machine"
  test "every enabled machine can be picked, however many are linked", %{conn: conn} do
    FleetStub.peer!("birch", %{enabled: false})
    for name <- ~w(cedar harborbox linden willow), do: FleetStub.peer!(name)
    snapshot = %{"capabilities" => %{"harnesses" => ["claude"]}}
    FleetStub.peer!("yarrow", %{status: :online, snapshot: snapshot})

    view = open_setup(conn)
    refute has_element?(view, "#worker-setup-machine-birch")

    for name <- ~w(cedar harborbox linden willow),
        do: assert(has_element?(view, "#worker-setup-machine-#{name}"))

    view |> element("#worker-setup-machine-yarrow") |> render_click()
    assert has_element?(view, "#worker-setup-machine-yarrow[aria-checked=true]")
  end

  @tag spec: "ontic.workers.setup_machine"
  test "an explicit board requires a matching peer key and launches with the peer path", %{
    conn: conn
  } do
    board =
      Ontic.TestTmp.board!(Path.join(Ontic.TestTmp.physical_dir!("peer-selection"), "selected"))

    key = Ontic.Bw.Identity.peer_key(board)
    {:ok, sha} = Ontic.Bw.Boards.head_sha(board)
    ToolsHelpers.put_env(Ontic.Bw, boards: [board])

    Ontic.Bw.Store.put_for_test(%{path: board, sha: sha, domain: :work}, [
      %{"id" => "bw-1", "title" => "Local ticket", "status" => "open"}
    ])

    online!(%{
      "/peer/v1/tickets/bw-1" => %{
        "title" => "Wrong board",
        "board_key" => "other",
        "board" => "/srv/other"
      },
      "/peer/v1/tickets/bw-2" => %{"title" => "Legacy", "board" => "/srv/legacy"},
      "/peer/v1/tickets/bw-3" => %{
        "title" => "Selected board",
        "board_key" => key,
        "board" => "/srv/right"
      },
      "/peer/v1/operator/workers/start" => %{
        "ticket" => "bw-3",
        "status" => "starting",
        "session_id" => Ecto.UUID.generate()
      }
    })

    {:ok, view, _} = live(conn, "/workers?start=worker&board=selected&ticket=bw-1")
    render_async(view)
    assert has_element?(view, "#worker-setup-board", "Board selected")
    view |> element("#worker-setup-machine-annex") |> render_click()

    submit = fn ref ->
      view
      |> form("#worker-setup-form", %{"ticket_ref" => ref, "pair" => "codex:work"})
      |> render_submit()

      render_async(view)
    end

    for ref <- ~w(bw-1 bw-2) do
      view |> form("#worker-setup-form", %{"ticket_ref" => ref}) |> render_change()
      render_async(view)
      assert has_element?(view, "#worker-setup-lookup-failed", "could not confirm")
      submit.(ref)
      refute_received {:posted, _, _}
    end

    view |> form("#worker-setup-form", %{"ticket_ref" => "bw-3"}) |> render_change()
    render_async(view)
    assert_received {:query, "/peer/v1/tickets/bw-3", %{"board_key" => ^key}}
    assert has_element?(view, "#worker-setup-found", "Selected board")
    submit.("bw-1")
    refute_received {:posted, _, _}
    assert has_element?(view, "#worker-setup-lookup-failed", "could not confirm")
    submit.("bw-3")
    refute_received {:posted, _, _}
    assert has_element?(view, "#worker-setup-found", "Selected board")
    submit.("bw-3")

    assert_received {:posted, "/peer/v1/operator/workers/start",
                     %{"ticket_ref" => "bw-3", "board" => "/srv/right", "board_key" => ^key}}
  end

  @tag spec: "ontic.workers.cross_host_duplicate"
  test "a local duplicate override stays with the previewed board and history", %{conn: conn} do
    t =
      Ontic.WorkersHelpers.boards!(%{
        "triage" => [project: "triage", tickets: ["bw-ev4"]],
        "other" => []
      })

    Ontic.WorkersHelpers.cap!(0)
    online!(%{})
    view = open_setup(conn)
    view |> form("#worker-setup-form", %{"ticket_ref" => "bw-ev4"}) |> render_change()
    render_async(view)
    project = Ontic.Projects.get_by_slug("triage", as: :owner)
    assert has_element?(view, "#worker-setup-found", project.name)
    assert has_element?(view, "#worker-setup-duplicate", "bw-ev4 already has a worker on annex")

    submit = fn ->
      view
      |> form("#worker-setup-form", %{"ticket_ref" => "bw-ev4", "pair" => "codex:work"})
      |> render_submit()

      render_async(view)
    end

    board = t.boards["triage"]
    other = t.boards["other"]
    File.rename!(board, board <> "-away")

    File.cp!(
      Path.join(board <> "-away", ".fake-bw/bw-ev4.json"),
      Path.join(other, ".fake-bw/bw-ev4.json")
    )

    submit.()
    assert has_element?(view, "#toast-error", "No matching ticket")
    refute Repo.exists?(Worker)

    File.rm!(Path.join(other, ".fake-bw/bw-ev4.json"))
    File.rename!(board <> "-away", board)
    config = Path.join(board, ".git/config")
    original = File.read!(config)
    File.write!(config, original <> ~s(
[remote "origin"]
url = git@github.com:team/fork.git
))
    submit.()
    assert has_element?(view, "#toast-error", "selected board has changed")
    refute Repo.exists?(Worker)

    File.write!(config, original)
    submit.()
    assert %Worker{status: :queued, board: ^board, project_id: id} = Ontic.Workers.get("bw-ev4")
    assert id == project.id
  end

  @tag spec: "ontic.workers.setup_picker"
  test "a delayed success leaves a newer preview of the same ticket and board open", %{conn: conn} do
    owner = self()
    board = %{"board" => "/srv/work", "board_key" => "work.history"}

    online!(%{
      "/peer/v1/tickets/bw-a" => Map.put(board, "title", "Ticket A"),
      "/peer/v1/tickets/bw-b" => Map.put(board, "title", "Ticket B"),
      "/peer/v1/operator/workers/start" => fn ->
        send(owner, {:pending_start, self()})

        receive do
          :reply ->
            %{"ticket" => "bw-a", "status" => "starting", "session_id" => Ecto.UUID.generate()}
        after
          5000 -> raise "start response was never released"
        end
      end
    })

    view = open_setup(conn)
    view |> element("#worker-setup-machine-annex") |> render_click()

    preview = fn ref, title ->
      view |> form("#worker-setup-form", %{"ticket_ref" => ref}) |> render_change()

      assert Ontic.RuntimeCase.eventually(fn ->
               has_element?(view, "#worker-setup-found", title)
             end)
    end

    preview.("bw-a", "Ticket A")

    view
    |> form("#worker-setup-form", %{"ticket_ref" => "bw-a", "pair" => "codex:work"})
    |> render_submit()

    assert_receive {:pending_start, request}
    preview.("bw-b", "Ticket B")
    preview.("bw-a", "Ticket A")
    send(request, :reply)
    render_async(view)
    assert has_element?(view, "#toast-info", "Started a worker on bw-a")
    assert has_element?(view, "#worker-setup-found", "Ticket A")
  end

  @tag spec: [
         "ontic.workers.setup_machine",
         "ontic.workers.remote_operator",
         "ontic.domains.req.remote_operator_launch"
       ]
  test "a ticket only annex holds offers Switch to annex without switching, and the start goes there",
       %{conn: conn, local: local} do
    online!(%{
      "/peer/v1/tickets/bw-ev9" => %{
        "ref" => "bw-ev9",
        "title" => "Fix the tunnel",
        "board" => "/srv/triage",
        "board_key" => "triage.history",
        "project" => "support-triage"
      },
      "/peer/v1/operator/workers/start" => %{
        "ticket" => "bw-ev9",
        "status" => "starting",
        "session_id" => Ecto.UUID.generate()
      }
    })

    view = open_setup(conn)
    assert has_element?(view, "#worker-setup-machine-#{local}[aria-checked=true]")

    view |> form("#worker-setup-form", %{"ticket_ref" => "bw-ev9"}) |> render_change()
    render_async(view)

    # The lookup offers annex and switches nothing on its own.
    assert has_element?(view, "#worker-setup-found", "Not on #{local}'s boards. Found on annex.")
    assert has_element?(view, "#worker-setup-found-on", "Switch to annex")
    assert has_element?(view, "#worker-setup-machine-#{local}[aria-checked=true]")
    assert has_element?(view, "#worker-setup-machine-annex[aria-checked=false]")

    {:ok, _} = Ontic.Domains.set_profile_disabled(:owner, {:codex, "work"}, true)
    view |> element("#worker-setup-found-on") |> render_click()
    render_async(view)

    assert has_element?(view, "#worker-setup-machine-annex[aria-checked=true]")
    assert has_element?(view, "#worker-setup-found", "Fix the tunnel on support-triage.")

    # annex's harnesses and profiles, every one of them.
    assert has_element?(view, "#worker-setup-codex-work[data-allowed=true]")
    assert has_element?(view, "#worker-setup-claude-personal[data-allowed=true]")
    refute has_element?(view, "#worker-setup-grok")

    view
    |> form("#worker-setup-form", %{"ticket_ref" => "bw-ev9", "pair" => "codex:work"})
    |> render_submit()

    assert_receive {:posted, "/peer/v1/operator/workers/start",
                    %{"ticket_ref" => "bw-ev9", "harness" => "codex", "profile" => "work"} =
                      body}

    assert %{"board" => "/srv/triage", "board_key" => "triage.history"} = body
    refute Map.has_key?(body, "anyway")
    render_async(view)
    assert render(view) =~ "Started a worker on bw-ev9 on annex."
    refute has_element?(view, "#worker-setup")
    refute Repo.get_by(Worker, ticket_ref: "bw-ev9")
  end

  @tag spec: "ontic.workers.remote_operator"
  test "Stop, Start now anyway and Retry on annex's cards go to annex, and a timeout says so in words",
       %{conn: conn} do
    online!(%{
      "/peer/v1/operator/workers/stop" => %{"ticket" => "bw-ev4", "status" => "ended"},
      "/peer/v1/operator/workers/start_now" => :timeout,
      "/peer/v1/operator/workers/retry" => %{
        "ticket" => "bw-e1",
        "status" => "starting",
        "pair" => "Codex, work"
      }
    })

    {:ok, view, _html} = live(conn, "/workers")
    render_async(view)

    view |> element("#worker-annex--bw-ev4-stop") |> render_click()
    assert_receive {:posted, "/peer/v1/operator/workers/stop", %{"ticket_ref" => "bw-ev4"}}
    render_async(view)
    assert render(view) =~ "Stopped bw-ev4 on annex. Its worktree stays as it was."

    view |> element("#worker-annex--bw-q1-start-now", "Start now anyway") |> render_click()
    assert_receive {:posted, "/peer/v1/operator/workers/start_now", %{"ticket_ref" => "bw-q1"}}
    render_async(view)
    assert render(view) =~ "annex did not answer within 5 seconds."

    # The turn that ended early carries Diagnose beside Retry, and the
    # toast names the pair annex took.
    assert has_element?(view, "#worker-annex--bw-e1-diagnose", "Ask Operator")
    view |> element("#worker-annex--bw-e1-retry") |> render_click()
    assert_receive {:posted, "/peer/v1/operator/workers/retry", %{"ticket_ref" => "bw-e1"}}
    render_async(view)
    assert render(view) =~ "Running bw-e1 again on annex, on Codex, work."
  end

  @tag spec: ["ontic.workers.page_lists_workers", "ontic.workers.federated_list"]
  test "stuck workers of both machines stand before a running one and twenty newer finished ones",
       %{
         conn: conn
       } do
    at = &DateTime.add(DateTime.utc_now(), &1, :hour)

    worker = fn ref, attrs, session ->
      session = worker_session!(ref, session)

      insert_worker!(
        Map.merge(
          %{
            ticket_ref: ref,
            repo: "/tmp/triage",
            status: :started,
            session_id: session.id,
            domain: :work
          },
          attrs
        )
      )
    end

    ended = &%{status: :ended, end_reason: &1, ended_at: at.(&2)}
    worker.("bw-run", %{}, %{})
    worker.("bw-crash", %{}, ended.(:crashed, -48))
    for n <- 1..20, do: worker.("bw-over#{n}", %{}, ended.(:finished, -n))

    insert_worker!(%{
      ticket_ref: "bw-fail",
      repo: "/tmp/triage",
      status: :failed,
      error: "No such branch.",
      domain: :work
    })

    crash = %{"ref" => "bw-c1", "title" => "Crashed there", "state" => "ended", "crashed" => true}
    online!(%{}, Map.update!(snapshot(), "workers", &(&1 ++ [crash])))

    # The newest three of both machines, and the older one behind a button.
    {:ok, view, _html} = live(conn, "/workers")
    render_async(view)
    assert has_element?(view, "#workers-stuck #worker-bw-crash")
    refute has_element?(view, "#worker-annex--bw-c1")
    view |> element("#workers-more-stuck", "Show 1 more stuck") |> render_click()

    order =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#workers-page section[data-state][id^=worker-]")
      |> LazyHTML.attribute("id")

    {stuck, rest} = Enum.split(order, 4)

    assert Enum.sort(stuck) ==
             ~w(worker-annex--bw-c1 worker-annex--bw-e1 worker-bw-crash worker-bw-fail)

    assert hd(rest) == "worker-bw-run"
    assert List.last(rest) =~ "annex--"
    refute has_element?(view, "#workers-more-finished")
    refute has_element?(view, "#workers-more-stuck")

    {:ok, view, _html} = live(conn, "/workers?status=stuck")
    render_async(view)
    assert has_element?(view, "#workers-remote-stuck #worker-annex--bw-c1")
  end

  @tag spec: ["ontic.workers.federated_list", "ontic.attention.worker_card_updates"]
  test "20 finished workers of a machine show at first, and Show 20 more brings the others", %{
    conn: conn
  } do
    over =
      for n <- 10..34 do
        %{
          "ref" => "bw-o#{n}",
          "title" => "Finished work",
          "state" => if(rem(n, 2) == 0, do: "merged", else: "stopped"),
          "at" => "2026-12-09T08:00:#{n}Z"
        }
      end

    online!(%{}, Map.update!(snapshot(), "workers", &(&1 ++ over)))
    {:ok, view, _html} = live(conn, "/workers")
    render_async(view)
    card? = &has_element?(view, "#worker-annex--bw-#{&1}")

    assert Enum.filter(10..34, &card?.("o#{&1}")) == Enum.to_list(15..34)
    assert card?.("ev4") and card?.("q1")

    # The held list grows too.
    render_hook(view, "hold_still", %{"on" => true})
    view |> element("#workers-more-finished", "Show 20 more") |> render_click()
    assert Enum.all?(10..34, &card?.("o#{&1}"))
    refute has_element?(view, "#workers-more-finished")
    refute has_element?(view, "#workers-new")
  end

  @tag spec: ["ontic.workers.remote_operator", "ontic.workers.federated_list"]
  test "a worker that broke there says why, and Dismiss goes to its machine", %{conn: conn} do
    old = %{"at" => "2026-12-09T08:00:00Z"}

    ended = %{"state" => "ended", "ended_at" => "2026-12-09T08:20:00Z"}
    at = Ontic.Stamp.at(~U[2026-12-09 08:20:00Z], DateTime.utc_now())

    broke = [
      {"bw-c1", %{"state" => "ended", "crashed" => true, "last_error" => "out of memory"}},
      {"bw-h1", Map.put(ended, "crashed", true) |> Map.put("end_reason", "hung")},
      {"bw-l1", %{"state" => "ended_early", "end_reason" => "login_expired"}},
      {"bw-s1", Map.put(ended, "end_reason", "host_restarted")},
      {"bw-f1", %{"state" => "failed", "start_error" => "No such branch."}},
      # An older release sends no start_error, and refuses a Dismiss of it.
      {"bw-f2", %{"state" => "failed"}},
      {"bw-d1", %{"state" => "ended"}}
    ]

    workers =
      for {ref, more} <- broke,
          do: old |> Map.merge(%{"ref" => ref, "title" => ref}) |> Map.merge(more)

    snapshot = Map.update!(snapshot(), "workers", &(&1 ++ workers))
    dismissed = %{"ticket" => "bw-c1", "status" => "dismissed"}
    online!(%{"/peer/v1/operator/workers/dismiss" => dismissed}, snapshot)

    {:ok, view, _html} = live(conn, "/workers")
    render_async(view)
    view |> element("#workers-more-stuck") |> render_click()
    card = &"#worker-annex--#{&1}"

    for {ref, words} <- [
          {"bw-c1", "Turn ended early"},
          {"bw-h1", "Turn ended early"},
          {"bw-l1", "Turn ended early"},
          {"bw-s1", "Turn ended early"},
          {"bw-f1", "Did not start"},
          {"bw-f2", "Did not start"},
          {"bw-d1", "Ended"},
          # An older release says no more than this.
          {"bw-e1", "Turn ended early"}
        ] do
      assert has_element?(view, card.(ref) <> "-state", words)
      stuck? = ref not in ~w(bw-f2 bw-d1)
      assert has_element?(view, card.(ref) <> "-dismiss") == stuck?
    end

    # Why and when, as a card of this machine says it. An older release does not send when.
    assert has_element?(view, card.("bw-c1") <> "-error", "Its session crashed. out of memory")
    assert has_element?(view, card.("bw-l1") <> "-error", "Its session's login expired.")

    assert has_element?(
             view,
             card.("bw-s1") <> "-error",
             "Ontic restarted #{at} and ended its session."
           )

    assert has_element?(view, card.("bw-f1") <> "-error", "No such branch.")
    assert has_element?(view, card.("bw-h1") <> "-error", "#{at}.")
    refute has_element?(view, card.("bw-d1") <> "-error")

    view |> element(card.("bw-c1") <> "-dismiss") |> render_click()
    assert_receive {:posted, "/peer/v1/operator/workers/dismiss", %{"ticket_ref" => "bw-c1"}}
    render_async(view)
    assert render(view) =~ "Dismissed bw-c1 on annex. Its worktree stays as it was."

    never = %{"ticket" => "bw-f1", "status" => "dismissed", "never_started" => true}
    view |> element(card.("bw-f1") <> "-dismiss") |> render_click()
    assert_receive {:posted, "/peer/v1/operator/workers/dismiss", %{"ticket_ref" => "bw-f1"}}

    assert OnticWeb.WorkerCards.outcome(
             {:remote, :dismiss, "annex", "bw-f1"},
             {:ok, {:ok, never}}
           ) ==
             {:info, "Dismissed bw-f1 on annex."}
  end

  @tag spec: "ontic.workers.federated_list"
  test "a worker that crashed there stands in the sidebar as stuck, with why" do
    crashed = %{"ref" => "bw-c1", "title" => "Fix it", "state" => "ended", "crashed" => true}
    row = %{"slug" => "bw-c1", "name" => "bw-c1", "presence" => "off", "open" => false}

    agent = fn worker ->
      FleetStub.peer!("annex", %{
        status: :online,
        snapshot: %{"workers" => [worker], "agents" => [row]}
      })

      [agent] = Ontic.Fleet.Remote.agents()
      agent
    end

    assert %{presence: :stuck, why: "crashed", open: true} = agent.(crashed)
    assert OnticWeb.RailTriage.for_row(agent.(crashed)) == [:dismiss, :retry]
    failed = %{"ref" => "bw-c1", "title" => "Fix it", "state" => "failed"}
    assert OnticWeb.RailTriage.for_row(agent.(failed)) == [:retry]
    failed = Map.put(failed, "start_error", "No such branch.")
    assert OnticWeb.RailTriage.for_row(agent.(failed)) == [:dismiss, :retry]
    assert %{presence: :off, why: nil} = agent.(%{crashed | "crashed" => nil})
    assert %{presence: :off, why: nil} = agent.(%{crashed | "state" => "stopped"})
  end

  @tag spec: ["ontic.workers.remote_operator", "ontic.workers.setup_machine"]
  test "a machine out of reach keeps its cards' actions and its Machine option off", %{
    conn: conn
  } do
    FleetStub.peer!("annex", %{status: :offline, snapshot: snapshot()})

    {:ok, view, _html} = live(conn, "/workers")
    render_async(view)

    for id <- ~w(bw-ev4-stop bw-q1-start-now bw-e1-retry) do
      assert has_element?(view, "#worker-annex--#{id}[disabled][aria-describedby]")
    end

    assert has_element?(view, "#worker-annex--bw-e1-diagnose:not([disabled])")

    view |> element("#start-worker") |> render_click()
    assert has_element?(view, "#worker-setup-machine-annex[disabled]")
    assert has_element?(view, "#worker-setup-machine-annex-reason", "annex is out of reach.")
  end

  @tag spec: "ontic.workers.cross_host_duplicate"
  test "a remote pick checks qualified local and third-machine workers by board", %{
    conn: conn,
    local: local
  } do
    board = Ontic.TestTmp.board!(Path.join(Ontic.TestTmp.physical_dir!("peer-board"), "repo"))
    key = Ontic.Bw.Identity.peer_key(board)
    other = Ontic.Bw.Identity.peer_key(Ontic.TestTmp.board!(board <> "-other"))

    for ref <- ~w(peer-1 peer-2) do
      claim = Ontic.Bw.TicketKey.claim!(board, ref, true)
      refute claim.worker_ref == ref

      assert {:ok, _} =
               Ledger.transact(:owner, "Queue a qualified ticket", fn _ ->
                 Repo.insert(%Worker{
                   ticket_ref: claim.worker_ref,
                   ticket_id: ref,
                   ticket_key_id: claim.id,
                   title: "Review",
                   board: board,
                   repo: board,
                   status: :queued,
                   queued_at: DateTime.utc_now()
                 })
               end)
    end

    online!(%{
      "/peer/v1/tickets/peer-1" => %{
        "title" => "Local match",
        "board" => "/srv/local",
        "board_key" => key
      },
      "/peer/v1/tickets/peer-2" => %{
        "title" => "No match",
        "board" => "/srv/other",
        "board_key" => other
      },
      "/peer/v1/tickets/peer-3" => %{
        "title" => "Third match",
        "board" => "/srv/third",
        "board_key" => key
      }
    })

    workers =
      for ref <- ~w(peer-2 peer-3) do
        %{
          "ref" => ref <> "-" <> Ecto.UUID.generate(),
          "ticket_id" => ref,
          "board_key" => key,
          "state" => "queued",
          "at" => "2026-12-09T09:00:00Z"
        }
      end

    FleetStub.peer!("third", %{status: :online, snapshot: %{snapshot() | "workers" => workers}})
    view = open_setup(conn)
    view |> element("#worker-setup-machine-annex") |> render_click()

    lookup = fn ref ->
      view |> form("#worker-setup-form", %{"ticket_ref" => ref}) |> render_change()
      render_async(view)
    end

    lookup.("peer-1")
    assert has_element?(view, "#worker-setup-duplicate", "already has a worker on #{local}")
    lookup.("peer-2")
    refute has_element?(view, "#worker-setup-duplicate")
    refute has_element?(view, "#worker-setup-start", "Start another")
    lookup.("peer-3")
    assert has_element?(view, "#worker-setup-duplicate", "already has a worker on third")
    assert has_element?(view, "#worker-setup-start", "Start another")

    view |> element("#worker-setup-mode-prompt") |> render_click()
    assert has_element?(view, "#worker-setup-brief-fields")
    assert has_element?(view, "#worker-setup-start", "Start worker")
    view |> element("#worker-setup-mode-ticket") |> render_click()
    assert has_element?(view, "#worker-setup-start", "Start another")

    lookup.("")
    refute has_element?(view, "#worker-setup-found")
    assert has_element?(view, "#worker-setup-start", "Start worker")
  end

  @tag spec: "ontic.workers.cross_host_duplicate"
  test "a ticket another machine runs warns, and the start reads Start another and says anyway",
       %{conn: conn, local: local} do
    board = Ontic.TestTmp.board!(Path.join(Ontic.TestTmp.physical_dir!("peer-retry"), "repo"))
    key = Ontic.Bw.Identity.peer_key(board)

    {:ok, _} =
      Ledger.transact(:owner, "Queue a worker for the test", fn _change ->
        {:ok,
         Repo.insert!(%Worker{
           ticket_ref: "bw-ev9",
           title: "Fix the tunnel",
           board: board,
           repo: "owner/repo",
           status: :queued,
           queued_at: DateTime.utc_now()
         })}
      end)

    online!(%{
      "/peer/v1/tickets/bw-ev9" => %{
        "ref" => "bw-ev9",
        "title" => "Fix the tunnel",
        "board" => "/srv/triage",
        "board_key" => key
      },
      "/peer/v1/operator/workers/start" => %{
        "ticket" => "bw-ev9",
        "status" => "starting",
        "session_id" => Ecto.UUID.generate()
      }
    })

    view = open_setup(conn)
    view |> element("#worker-setup-machine-annex") |> render_click()
    view |> form("#worker-setup-form", %{"ticket_ref" => "bw-ev9"}) |> render_change()
    render_async(view)

    assert has_element?(
             view,
             "#worker-setup-duplicate",
             "bw-ev9 already has a worker on #{local}."
           )

    assert has_element?(view, "#worker-setup-start", "Start another on annex")

    view
    |> form("#worker-setup-form", %{"ticket_ref" => "bw-ev9", "pair" => "codex:work"})
    |> render_submit()

    assert_receive {:posted, "/peer/v1/operator/workers/start", %{"anyway" => true}}
    render_async(view)
    refute has_element?(view, "#worker-setup")
  end
end
