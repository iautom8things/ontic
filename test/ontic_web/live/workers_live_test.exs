Code.require_file("../../ontic/workers/helpers.exs", __DIR__)

defmodule OnticWeb.WorkersLiveTest do
  # /workers on the fake harness with temp boards (ontic.workers). async:
  # false: the fake harness, the boards and the cap are app env, and session
  # processes share the sandbox.
  # async: false -- drives the global Workers.Server and Bw.Store singletons
  use OnticWeb.ConnCase, async: false

  @moduletag :web_pages

  import Ecto.Query
  import Phoenix.LiveViewTest
  import Ontic.WorkersHelpers

  import Ontic.RuntimeCase,
    only: [await_status: 2, eventually: 1, ask_hold!: 2, env_pm!: 0]

  alias Ontic.{FakeHarness, Ledger, Repo, Runtime, Workers}
  alias Ontic.Holds.Hold
  alias Ontic.Ledger.Change
  alias Ontic.Sessions.Session
  alias Ontic.Stamp
  alias OnticWeb.Nav

  @tickets ~w(bw-7q2 bw-9k1 bw-3m8 bw-2x8 bw-5t1 bw-6h3)

  setup :register_and_log_in_owner

  setup do
    Ontic.ToolsHelpers.clean_secrets(%{})
    s = Ontic.ToolsHelpers.seed!()
    fake = FakeHarness.setup()
    t = boards!(%{"triage" => [project: "triage", tickets: @tickets]})
    %{bearer: bearer} = caller!(s.pm)

    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(Ontic.Runtime.SessionSupervisor),
          do: DynamicSupervisor.terminate_child(Ontic.Runtime.SessionSupervisor, pid)
    end)

    %{s: s, t: t, bearer: bearer, log: fake.log}
  end

  defp ids(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute("id")
  end

  @tag spec: [
         "ontic.web.threads.req.worker_card",
         "ontic.workers.worker_object",
         "ontic.web.threads.req.follow_on_intent"
       ]
  test "a worker thread follows one card and stops only that worker", ctx do
    workers_supervisor!()
    ref = "bw-7q2"
    id = started!(ctx.bearer, ref)
    started!(ctx.bearer, "bw-9k1")
    path = ctx.t.boards["triage"]
    on_exit(&Ontic.Bw.Store.reset!/0)
    {:ok, sha} = Ontic.Bw.Boards.head_sha(path)
    row = %{"id" => ref, "title" => "Review", "status" => "open", "priority" => 2}

    Ontic.Bw.Store.put_for_test(%{path: path, sha: sha, domain: :work, slug: "work-triage"}, [row])

    {:ok, view, _} = live(ctx.conn, ~p"/chat/bw-7q2")
    assert has_element?(view, "#thread-top #thread-worker details[open]")
    refute has_element?(view, "#worker-bw-7q2-track")
    refute has_element?(view, "#thread-body[data-top]")
    assert has_element?(view, "#worker-bw-7q2-ticket")
    assert has_element?(view, "#worker-bw-7q2-ticket-status", "Ticket open, P2")
    refute has_element?(view, "#worker-bw-7q2-open")
    refute has_element?(view, "#worker-bw-9k1")
    render_click(view, "worker_stop", %{"ticket" => "bw-9k1"})
    refute Workers.get("bw-9k1").stopped_at

    Ontic.Bw.Store.apply_write(path, {:ok, sha}, {:ok, sha}, [%{row | "priority" => 0}], [])

    assert eventually(fn ->
             has_element?(view, "#worker-bw-7q2-ticket-status", "Ticket open, P0")
           end)

    :ok = Runtime.send_system(id, "!tool Edit lib/triage/router.ex\n!hang", "test")
    await_status(id, :running)
    assert eventually(fn -> has_element?(view, "#worker-bw-7q2-last", "lib/triage/router.ex") end)
    refute has_element?(view, "#worker-bw-7q2-track[data-stage=working]")
    view |> element("#worker-bw-7q2-stop:not([data-confirm])") |> render_click()
    await_status(id, :ended)
    assert has_element?(view, "#worker-bw-7q2[data-state=stopped]")
    render_patch(view, "/chat/bw-9k1")
    assert has_element?(view, "#thread-worker #worker-bw-9k1")
    refute has_element?(view, "#worker-bw-7q2")
    render_patch(view, "/chat/triage-pm")
    refute has_element?(view, "#thread-worker")
  end

  @tag spec: ["ontic.workers.worker_object", "ontic.web.threads.req.kept_plan"]
  test "an idle worker's card has its last turn's list until the next turn starts", ctx do
    workers_supervisor!()
    id = started!(ctx.bearer, "bw-7q2")
    card = "#worker-bw-7q2-plan"
    keep = &from(t in Ontic.Sessions.Turn, where: t.session_id == ^id and t.seq == ^&1)
    seq = Repo.one!(from t in Ontic.Sessions.Turn, where: t.session_id == ^id, select: max(t.seq))
    steps = for s <- ~w(done pending), do: %{"content" => "It is #{s}", "status" => s}
    Repo.update_all(keep.(seq), set: [plan: steps])

    for path <- ["/workers", "/chat/bw-7q2"] do
      {:ok, view, _html} = live(ctx.conn, path)
      assert has_element?(view, card <> " summary", ~r/Turn #{seq} ·\s+Stopped at step 2 of 2/)
      assert has_element?(view, card <> " li[data-status=pending]", "It is pending")
    end

    {:ok, view, _html} = live(ctx.conn, "/workers")
    :ok = Runtime.send_system(id, "!hang", "test")
    await_status(id, :running)
    assert eventually(fn -> has_element?(view, "#worker-bw-7q2[data-state=running]") end)
    refute has_element?(view, card)

    # The newest turn kept none, so the one before it does not come back.
    :ok = Runtime.stop_turn(id)
    await_status(id, :idle)
    {:ok, view, _html} = live(ctx.conn, "/workers")
    assert has_element?(view, "#worker-bw-7q2[data-state=idle]")
    refute has_element?(view, card)
  end

  defp started!(bearer, ref, args \\ %{}) do
    id = start_worker!(bearer, ref, args)["session_id"]
    follow_idle!(id)
    id
  end

  defp text(view, selector), do: view |> element(selector) |> render()

  @tag spec: [
         "ontic.workers.page_lists_workers",
         "ontic.workers.scenario.need_first_and_filter",
         "ontic.workers.scenario.empty_page"
       ]
  test "the worker that needs the owner comes first, and ?project= keeps one project's", %{
    conn: conn,
    s: s,
    t: t
  } do
    %{project: env} = env_pm!()
    base = %{board: t.boards["triage"], repo: t.boards["triage"], project_id: s.triage.id}
    live = fn ref, project -> worker_session!(ref, %{project_id: project.id}) end

    for {ref, attrs} <- [
          {"bw-3m8",
           %{
             status: :started,
             session_id:
               worker_session!("bw-3m8", %{
                 status: :ended,
                 end_reason: :finished,
                 ended_at: DateTime.utc_now(),
                 project_id: s.triage.id
               }).id,
             stage: :merged,
             merged_at: DateTime.utc_now()
           }},
          {"bw-9k1",
           %{status: :started, session_id: live.("bw-9k1", s.triage).id, stage: :working}},
          {"bw-5t1", %{status: :queued, queued_at: DateTime.utc_now()}}
        ],
        do: insert_worker!(Map.merge(base, Map.put(attrs, :ticket_ref, ref)))

    waiting = live.("bw-7q2", s.triage)
    ask_hold!(waiting, 31)

    insert_worker!(
      Map.merge(base, %{
        ticket_ref: "bw-7q2",
        status: :started,
        session_id: waiting.id,
        stage: :working
      })
    )

    insert_worker!(%{
      ticket_ref: "ae-4k2",
      board: "/tmp/agent-env",
      repo: "/tmp/agent-env",
      project_id: env.id,
      status: :started,
      session_id: live.("ae-4k2", env).id
    })

    {:ok, view, _html} = live(conn, ~p"/workers?project=triage")
    render_async(view)
    order = ids(view, "#workers > section")

    assert hd(order) == "worker-bw-7q2"

    assert Enum.find_index(order, &(&1 == "worker-bw-9k1")) <
             Enum.find_index(order, &(&1 == "worker-bw-3m8"))

    assert Enum.find_index(order, &(&1 == "worker-bw-5t1")) <
             Enum.find_index(order, &(&1 == "worker-bw-3m8"))

    refute "worker-ae-4k2" in order

    sorted =
      s.triage.id
      |> Workers.list(DateTime.utc_now())
      |> Enum.sort_by(&OnticWeb.WorkersLive.need/1)

    assert hd(sorted).worker.ticket_ref == "bw-7q2"

    for ref <- ~w(bw-7q2 bw-9k1 bw-5t1 bw-3m8),
        do: assert(has_element?(view, "#worker-#{ref}-title[href='/chat/#{ref}']"))

    assert has_element?(view, "#workers-stats-running", "1")
    assert has_element?(view, "#workers-stats-waiting", "1")
    refute has_element?(view, "#workers-stats-stuck")
    assert has_element?(view, "#workers-stats-over", "1")

    view |> element("#workers-stats-waiting") |> render_click()
    assert_patch(view, "/workers?project=triage&status=waiting")
    render_async(view)
    assert ids(view, "#workers > section") == ["worker-bw-7q2"]
    assert has_element?(view, "#workers-stats-waiting[aria-pressed=true]")
    view |> element("#workers-stats-waiting") |> render_click()
    assert_patch(view, "/workers?project=triage")
    render_async(view)
    assert ids(view, "#workers > section") == order
  end

  @tag spec: [
         "ontic.attention.worker_card_updates",
         "ontic.attention.scn.worker_stream_and_cap",
         "ontic.workers.page_lists_workers"
       ]
  test "the stream keeps the newest twenty finished cards and sends just the changed card", %{
    conn: conn,
    s: s
  } do
    at = ~U[2026-12-07 14:00:00.000000Z]
    ref = "app-q02.815"
    base = %{board: "/tmp/board", repo: "/tmp/repo", project_id: s.triage.id}

    for n <- 1..22 do
      insert_worker!(
        Map.merge(base, %{
          ticket_ref: "bw-f#{n}",
          status: :dequeued,
          stopped_at: DateTime.add(at, n, :minute)
        })
      )
    end

    report_ref = "bw-report"

    report_session =
      worker_session!(report_ref, %{
        status: :ended,
        end_reason: :finished,
        ended_at: at,
        project_id: s.triage.id
      })

    insert_worker!(
      Map.merge(base, %{ticket_ref: report_ref, status: :started, session_id: report_session.id})
    )

    assert {:ok, _} =
             Ledger.transact({:system, :test}, "Raise a worker report", fn _ ->
               {:ok,
                Ontic.Pending.open!({:system, :test}, %{
                  kind: :report,
                  summary: "Check the rollout report",
                  refs: %{"session_id" => report_session.id},
                  project_id: s.triage.id
                })}
             end)

    session =
      worker_session!(ref, %{status: :running, started_at: at, project_id: s.triage.id})

    worker =
      insert_worker!(
        Map.merge(base, %{
          ticket_ref: ref,
          title: "Check the rollout",
          status: :started,
          session_id: session.id
        })
      )

    {:ok, view, _html} = live(conn, ~p"/workers")
    render_async(view)
    shown = ids(view, "#workers > section")

    assert shown ==
             ["worker-#{report_ref}", "worker-#{ref}" | Enum.map(22..3//-1, &"worker-bw-f#{&1}")]

    assert has_element?(view, "#workers-more-finished", "Show 20 more")
    assert has_element?(view, "#workers-clocks[data-clock-targets*='2026-12-07T14:00:00']")

    assert has_element?(
             view,
             ~s(#workers-clocks[data-clock-targets*='"id":"worker-#{ref}-state"'])
           )

    assert :erlang.trace(view.pid, true, [:send]) == 1

    session |> Ecto.Changeset.change(last_seq: 10) |> Repo.update!()
    send(view.pid, :reload)
    render_async(view)
    assert_delivery(view.pid)
    refute_received {:trace, _, :send, %Phoenix.Socket.Message{event: "diff"}, _}

    Ledger.transact({:system, :test}, "Rename the worker", fn _ ->
      {:ok, worker |> Ecto.Changeset.change(title: "Check the retry logs") |> Repo.update!()}
    end)

    send(view.pid, :reload)
    render_async(view)
    assert_delivery(view.pid)
    assert_received {:trace, _, :send, %Phoenix.Socket.Message{event: "diff", payload: diff}, _}
    patch = Jason.encode!(diff)
    assert patch =~ "Check the retry logs"
    refute patch =~ "worker-bw-f3"
    # With what the card's ask button tells the agent, which changes with its title.
    assert byte_size(patch) < 11_500
    assert ids(view, "#workers > section") == shown

    view |> element("#workers-more-finished") |> render_click()
    assert length(ids(view, "#workers > section")) == 24
    refute has_element?(view, "#workers-more-finished")
  end

  defp assert_delivery(pid) do
    _ = :sys.get_state(pid)
    ref = :erlang.trace_delivered(pid)
    assert_receive {:trace_delivered, ^pid, ^ref}
  end

  @tag spec: [
         "ontic.workers.worker_object",
         "ontic.workers.scenario.running_object",
         "ontic.web.shell.req.worker_pick"
       ]
  test "a running worker shows its state, its run in one sentence, its last action and Open thread first",
       %{conn: conn, bearer: bearer} do
    workers_supervisor!()

    id =
      started!(bearer, "bw-9k1", %{
        "harness" => "codex",
        "model" => "gpt-5.5-codex",
        "profile" => "work"
      })

    :ok = Runtime.send_system(id, "!tool Edit lib/triage/router.ex\n!hang", "test")
    await_status(id, :running)
    _ = :sys.get_state(Ontic.Workers.Server)
    at = Stamp.at(Repo.get!(Session, id).started_at)

    {:ok, view, _html} = live(conn, ~p"/workers")
    render_async(view)
    assert has_element?(view, "#worker-bw-9k1-state[data-lamp=live]", "Running for")

    # The worker wears the pick it stored as it started, with its ring.
    shape =
      Enum.at(Ontic.Agents.Icon.shape_ids(), Ontic.Agents.Icon.mark_for(worker!("bw-9k1")).shape)

    assert has_element?(
             view,
             "#worker-bw-9k1-mark[data-mark=pick][data-presence=working] svg[data-shape=#{shape}]"
           )

    assert has_element?(
             view,
             "#worker-bw-9k1-run",
             "Codex, GPT-5.5 Codex on work. Started by Triage PM #{at}."
           )

    refute has_element?(view, "#worker-bw-9k1-run", "work .")
    assert has_element?(view, "#worker-bw-9k1-run [data-profile=work]", "work")
    refute has_element?(view, "#worker-bw-9k1-run [data-profile=work]", "work.")
    refute has_element?(view, "#worker-bw-9k1-track[data-stage=working]")
    assert has_element?(view, "#worker-bw-9k1-last", "lib/triage/router.ex")

    # Open thread is the one way into the thread: a Message that opened the
    # same page is gone.
    assert ids(view, "#worker-bw-9k1 [data-kind]") == [
             "worker-bw-9k1-open",
             "worker-bw-9k1-stop"
           ]

    assert has_element?(view, "#worker-bw-9k1-open[href='/chat/bw-9k1']")
    refute has_element?(view, "#worker-bw-9k1-message")
  end

  @tag spec: [
         "ontic.workers.worker_object",
         "ontic.workers.scenario.stuck_object",
         "ontic.web.shell.req.one_orange",
         "ontic.web.shell.req.waiting_count"
       ]
  test "a worker waiting on a hold reads waiting on you in the turn tone, never stuck red", %{
    conn: conn,
    s: s,
    t: t
  } do
    session = worker_session!("bw-7q2", %{project_id: s.triage.id})
    hold = ask_hold!(session, 31)
    six_ago = DateTime.add(DateTime.utc_now(), -6 * 60 - 5, :second)

    {:ok, _} =
      Ledger.transact({:system, :test}, "Backdated the hold", fn _change ->
        {:ok,
         Repo.update_all(from(h in Hold, where: h.id == ^hold.id), set: [inserted_at: six_ago])}
      end)

    insert_worker!(%{
      ticket_ref: "bw-7q2",
      board: t.boards["triage"],
      repo: t.boards["triage"],
      project_id: s.triage.id,
      status: :started,
      session_id: session.id,
      stage: :working
    })

    {:ok, view, _html} = live(conn, ~p"/workers")
    render_async(view)

    assert has_element?(
             view,
             "#worker-bw-7q2-state[data-lamp=turn].text-turn-ink",
             "Waiting on you for 6 min"
           )

    worker = view |> element("#worker-bw-7q2") |> render()
    refute worker =~ ~r/text-stuck-ink|bg-stuck|border-stuck/
    refute has_element?(view, "#worker-bw-7q2-track span i.border-turn-ink")

    assert has_element?(view, "#workers-stats-waiting", "1")
    refute has_element?(view, "#workers-stats-stuck")
  end

  @tag spec: ["ontic.workers.turns_ended_early", "ontic.workers.scenario.quota_ended_worker"]
  test "a worker that hit its quota sits under Turns that ended early, and Retry starts it again with the handoff",
       %{conn: conn, t: t, bearer: bearer} do
    id = started!(bearer, "bw-2x8", %{"harness" => "grok", "profile" => "personal"})
    :ok = Runtime.send_system(id, "!quota 2026-12-08T09:00:00Z", "test")
    await_status(id, :ended)
    assert Repo.get!(Session, id).end_reason == :quota

    {:ok, view, _html} = live(conn, ~p"/workers")
    render_async(view)
    assert has_element?(view, "#workers-early h2", "Turns that ended early")
    assert has_element?(view, "#workers-early #worker-bw-2x8")
    refute has_element?(view, "#workers #worker-bw-2x8")
    refute text(view, "#worker-bw-2x8") =~ "Running"

    render_async(view, 5_000)

    # The offered pairs follow each profile's headroom, which differs by
    # machine, so the test takes the last one that is not the pair that ended.
    pair =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#worker-bw-2x8-retry-form input[name=pair]")
      |> LazyHTML.attribute("value")
      |> List.delete("grok:personal")
      |> List.last()

    [harness, profile] = String.split(pair, ":")
    selector = "#worker-bw-2x8-retry-form input[value='#{pair}']"

    for disabled <- [true, false] do
      {:ok, _} =
        Ontic.Domains.set_profile_disabled(
          :owner,
          {String.to_existing_atom(harness), profile},
          disabled
        )

      send(view.pid, {:ledger_changed, %{tables: ["profile_domains"]}})
      render(view)
      render_async(view, 5_000)
      assert has_element?(view, selector) == not disabled
    end

    view
    |> form("#worker-bw-2x8-retry-form", %{"ticket" => "bw-2x8", "pair" => pair})
    |> render_change()

    view |> element("#worker-bw-2x8-retry") |> render_click()
    render_async(view, 5_000)

    retried =
      Repo.one!(
        from x in Session,
          where: x.ticket_ref == "bw-2x8" and x.id != ^id
      )

    assert {Atom.to_string(retried.harness), retried.profile} == {harness, profile}
    assert retried.cwd == Path.join(t.root, "triage-bw-2x8")
    assert retried.handoff_from_id == id
  end

  @tag spec: ["ontic.web.shell.req.hold_still", "ontic.workers.turns_ended_early"]
  test "while the owner uses the lists a worker keeps its place, and a new one waits last", %{
    conn: conn,
    s: s
  } do
    add = fn ref, ended ->
      session = worker_session!(ref, Map.put(ended, :project_id, s.triage.id))

      insert_worker!(%{
        ticket_ref: ref,
        repo: "/tmp/triage",
        domain: :work,
        project_id: s.triage.id,
        status: :started,
        session_id: session.id
      })

      session
    end

    quota = %{status: :ended, end_reason: :quota, ended_at: DateTime.utc_now()}
    add.("bw-2x8", quota)
    [first, _second] = for ref <- ["bw-7q2", "bw-9k1"], do: add.(ref, %{status: :idle})

    {:ok, view, _html} = live(conn, ~p"/workers")
    render_async(view, 5_000)
    still = &render_hook(element(view, "#workers-hold"), "hold_still", %{"on" => &1})
    cards = fn -> ids(view, "#workers-lists section[id^=worker-]") end
    before = cards.()
    assert ["worker-bw-2x8", _, _] = before

    still.(true)
    first |> Ecto.Changeset.change(quota) |> Repo.update!()
    add.("bw-3m8", quota)
    send(view.pid, :reload)
    render_async(view, 5_000)
    assert cards.() == before ++ ["worker-bw-3m8"]
    assert has_element?(view, "#workers-new #worker-bw-3m8")

    # What they act on moves at once.
    view |> element("#worker-bw-2x8-dismiss") |> render_click()
    refute has_element?(view, "#workers-early")
    assert has_element?(view, "#workers #worker-bw-7q2")

    still.(false)
    render_async(view, 5_000)
    refute has_element?(view, "#workers-new")
    assert has_element?(view, "#workers-early #worker-bw-3m8")
    assert has_element?(view, "#workers-early #worker-bw-7q2")
    refute has_element?(view, "#workers #worker-bw-7q2")
  end

  @tag spec: ["ontic.workers.turns_ended_early", "ontic.workers.stop"]
  test "Dismiss moves a quota-ended worker out of Turns that ended early, and its thread reads off",
       %{conn: conn, s: s} do
    session =
      worker_session!("bw-2x8", %{
        status: :ended,
        end_reason: :quota,
        ended_at: DateTime.utc_now(),
        project_id: s.triage.id
      })

    insert_worker!(%{
      ticket_ref: "bw-2x8",
      repo: "/tmp/triage",
      domain: :work,
      project_id: s.triage.id,
      status: :started,
      session_id: session.id
    })

    {:ok, thread, _html} = live(conn, ~p"/chat/bw-2x8")
    render_async(thread, 5_000)
    assert has_element?(thread, "#worker-bw-2x8-dismiss", "Dismiss")
    assert has_element?(thread, "#thread-header [data-presence=stuck]")

    {:ok, view, _html} = live(conn, ~p"/workers")
    render_async(view, 5_000)
    render_async(view, 5_000)
    view |> element("#workers-early #worker-bw-2x8-dismiss", "Dismiss") |> render_click()

    refute has_element?(view, "#workers-early")
    assert has_element?(view, "#workers #worker-bw-2x8-state", "Stopped by you")
    assert has_element?(view, "#toast-info", "Dismissed bw-2x8.")

    # The thread already open follows, with no reload. The sandbox never
    # commits, so the ledger's notice is sent here.
    send(thread.pid, {:ledger_changed, %{tables: ["workers"]}})
    assert eventually(fn -> not has_element?(thread, "#worker-bw-2x8-dismiss") end)
    refute has_element?(thread, "#thread-header [data-presence=stuck]")
  end

  # A worker on bw-2x8 whose session ended as `reason`.
  defp ended_worker!(s, reason, attrs \\ %{}) do
    session =
      worker_session!("bw-2x8", %{
        status: :ended,
        end_reason: reason,
        ended_at: DateTime.utc_now(),
        project_id: s.triage.id
      })

    insert_worker!(
      Map.merge(
        %{
          ticket_ref: "bw-2x8",
          repo: "/tmp/triage",
          domain: :work,
          project_id: s.triage.id,
          status: :started,
          session_id: session.id
        },
        attrs
      )
    )
  end

  @tag spec: ["ontic.workers.worker_object", "ontic.web.threads.req.turn_end_lines"]
  test "a crashed worker offers Retry and one Diagnose, and Retry in its thread runs it where it ran",
       %{conn: conn, bearer: bearer} do
    id = started!(bearer, "bw-2x8", %{"harness" => "grok", "profile" => "personal"})
    :ok = Runtime.send_system(id, "!quota 2026-12-08T09:00:00Z", "test")
    await_status(id, :ended)

    Session
    |> Repo.get!(id)
    |> Ecto.Changeset.change(end_reason: :crashed)
    |> Repo.update!()

    {:ok, view, _html} = live(conn, ~p"/workers")
    render_async(view, 5_000)
    assert has_element?(view, "#worker-bw-2x8-retry[phx-click=ctx_retry]", "Retry")
    assert has_element?(view, "#worker-bw-2x8-error-diagnose")

    {:ok, thread, _html} = live(conn, ~p"/chat/bw-2x8")
    render_async(thread, 5_000)
    assert has_element?(thread, "#ended-#{id}", "Turn ended")
    assert ids(thread, "main [phx-click=diagnose]") == ["worker-bw-2x8-error-diagnose"]

    thread |> element("#worker-bw-2x8-retry", "Retry") |> render_click()
    render_async(thread, 5_000)
    assert has_element?(thread, "#toast-info", "Running bw-2x8 again")

    again = Repo.one!(from x in Session, where: x.ticket_ref == "bw-2x8" and x.id != ^id)
    assert {again.harness, again.profile} == {:grok, "personal"}

    # On the same login it goes on with its own conversation, so it needs no handoff.
    ran = Repo.get!(Session, id).harness_session_id
    assert eventually(fn -> Repo.reload!(again).harness_session_id == ran end)
    refute has_element?(thread, "#worker-bw-2x8-retry")
  end

  @tag spec: "ontic.workers.stop"
  test "Dismiss in a worker's own thread turns its open header off", %{conn: conn, s: s} do
    ended_worker!(s, :crashed)
    {:ok, thread, _html} = live(conn, ~p"/chat/bw-2x8")
    render_async(thread, 5_000)
    assert has_element?(thread, "#thread-header [data-presence=stuck]")

    thread |> element("#thread-worker #worker-bw-2x8-dismiss", "Dismiss") |> render_click()
    assert has_element?(thread, "#toast-info", "Dismissed bw-2x8.")
    refute has_element?(thread, "#worker-bw-2x8-dismiss")
    refute has_element?(thread, "#thread-header [data-presence=stuck]")
    assert Workers.get("bw-2x8").stopped_at
  end

  @tag spec: ["ontic.workers.stop", "ontic.workers.scenario.stale_dismiss"]
  test "a Dismiss clicked after the worker ran again leaves its new session running", %{
    conn: conn,
    s: s
  } do
    ended_worker!(s, :crashed)
    {:ok, view, _html} = live(conn, ~p"/workers")
    render_async(view, 5_000)
    again = worker_session!("bw-2x8", %{project_id: s.triage.id})

    # What the button on the old page sends.
    render_click(view, "dismiss", %{"ticket" => "bw-2x8"})
    assert has_element?(view, "#toast-error", "bw-2x8 is running or queued again")
    refute Workers.get("bw-2x8").stopped_at
    assert Repo.reload!(again) == again
  end

  @tag spec: ["ontic.workers.stop", "ontic.web.shell.req.presence_words"]
  @tag spec: "ontic.workers.broke_after_merge"
  test "a merged worker that broke before its merge reads off in its thread, one that broke after it reads stuck",
       %{conn: conn, s: s} do
    # Fixed times, both after the moment since which a break after a merge counts.
    merged_at = DateTime.add(Workers.Worker.goes_on_since(), 2, :hour)
    worker = ended_worker!(s, :crashed, %{stage: :merged, merged_at: merged_at})

    for reason <- [:crashed, :quota], {hours, presence} <- [{-1, "off"}, {1, "stuck"}] do
      Session
      |> Repo.get!(worker.session_id)
      |> Ecto.Changeset.change(
        end_reason: reason,
        ended_at: DateTime.add(merged_at, hours, :hour)
      )
      |> Repo.update!()

      {:ok, thread, _html} = live(conn, ~p"/chat/bw-2x8")
      render_async(thread, 5_000)
      assert has_element?(thread, "#thread-header [data-presence=#{presence}]")

      assert has_element?(thread, "#rail-needs-you #thread-row-bw-2x8") == (presence == "stuck")
    end
  end

  @tag spec: [
         "ontic.workers.setup_picker",
         "ontic.workers.scenario.picker_for_triage",
         "ontic.attention.worker_setup_lookup"
       ]
  test "Start a worker opens the setup object, and Start worker runs it with the owner as actor",
       %{
         conn: conn
       } do
    {:ok, view, _html} = live(conn, ~p"/workers?project=triage")
    view |> element("#start-worker") |> render_click()
    assert has_element?(view, "#worker-setup")

    for harness <- ~w(claude codex antigravity grok),
        do: assert(has_element?(view, "#worker-setup-#{harness}"))

    view |> form("#worker-setup-form", %{"ticket_ref" => "bw-5t1"}) |> render_change()
    refute has_element?(view, "#worker-setup [data-allowed=false]")
    refute render(view) =~ "asks you for every tool"

    view
    |> form("#worker-setup-form", %{"ticket_ref" => "bw-5t1", "pair" => "codex:work"})
    |> render_submit()

    render_async(view, 5_000)

    row = Repo.one!(from x in Session, where: x.ticket_ref == "bw-5t1")
    assert {row.harness, row.profile} == {:codex, "work"}

    assert Repo.one!(from c in Change, where: c.reason == "Started a worker on bw-5t1").actor_kind ==
             :owner

    refute has_element?(view, "#worker-setup")
  end

  defp listed_api_repo(t) do
    api = Path.join(t.root, "api")
    File.mkdir_p!(Path.join(api, ".git"))
    on_exit(&Ontic.Repos.Catalog.reset!/0)

    :ok =
      Ontic.Repos.Catalog.put_for_test(%{
        repo_key: "octocat/api",
        basename: "api",
        display_name: "api",
        path: api,
        alternate_paths: [],
        domain: :personal,
        domain_source: :domain_rule,
        bw_listed?: false,
        last_activity_at: DateTime.utc_now()
      })

    api
  end

  @tag spec: ["ontic.workers.scenario.brief_from_setup", "ontic.workers.prompt_workers"]
  test "Ad-hoc brief starts a worker on a listed repo, whose card carries a quiet Ad-hoc tag", %{
    conn: conn,
    t: t
  } do
    api = listed_api_repo(t)
    {:ok, view, _html} = live(conn, ~p"/workers")
    view |> element("#start-worker") |> render_click()
    assert has_element?(view, "#worker-setup-mode-ticket[aria-checked=true]")
    refute has_element?(view, "#worker-setup-brief")

    view |> element("#worker-setup-mode-prompt") |> render_click()
    assert has_element?(view, "#worker-setup-mode-prompt[aria-checked=true]")
    refute has_element?(view, "#worker-setup-ticket")

    # A personal repo starts on a personal login, and every login can be picked.
    view |> form("#worker-setup-form", %{"repo" => "octocat/api"}) |> render_change()
    assert has_element?(view, "#worker-setup-claude-work[data-allowed=true]")

    view
    |> form("#worker-setup-form", %{
      "repo" => "octocat/api",
      "title" => "Check the upload limits",
      "brief" => "Read the upload code and say what limits it sets.",
      "pair" => "claude:personal"
    })
    |> render_submit()

    render_async(view, 5_000)
    refute has_element?(view, "#worker-setup")

    [worker] = Repo.all(Ontic.Workers.Worker)
    ref = worker.ticket_ref
    assert {worker.mode, worker.board, worker.title} == {:prompt, nil, "Check the upload limits"}
    assert has_element?(view, "#worker-#{ref}-adhoc", "Ad-hoc")
    refute has_element?(view, "#worker-#{ref}-ticket")
    refute has_element?(view, "#worker-#{ref}-details", "Board")
    assert has_element?(view, "#worker-#{ref}-details", api)
  end

  @tag spec: [
         "ontic.workers.setup_picker",
         "ontic.workers.scenario.picker_for_personal_project"
       ]
  test "for a personal project's ticket the picker offers every login and starts on a personal one",
       %{
         conn: conn
       } do
    %{project: env} = env_pm!()

    boards!(%{
      "triage" => [project: "triage"],
      "agent-env" => [project: env.slug, tickets: ["ae-4k2"]]
    })

    {:ok, view, _html} = live(conn, ~p"/workers")
    view |> element("#start-worker") |> render_click()
    view |> form("#worker-setup-form", %{"ticket_ref" => "ae-4k2"}) |> render_change()
    render_async(view)

    for id <- ~w(claude-work claude-k3 codex-work),
        do: assert(has_element?(view, "#worker-setup-#{id}[data-allowed=true]"))

    for id <- ~w(claude-personal codex-team),
        do: assert(has_element?(view, "#worker-setup-#{id}[data-allowed=true]"))

    assert has_element?(view, "#worker-setup-claude-personal input[checked]")
    refute has_element?(view, "#worker-setup-claude-work input[checked]")
    assert has_element?(view, "#worker-setup-claude svg[data-harness=claude]")

    assert has_element?(
             view,
             "#worker-setup-claude-work [data-profile=work][data-domain=work]"
           )

    refute has_element?(view, "#worker-setup label[title]")
    refute render(view) =~ "asks you for every tool"
  end

  @tag spec: [
         "ontic.workers.nav_place",
         "ontic.workers.scenario.nav_and_rail",
         "ontic.workers.page_lists_workers"
       ]
  test "Workers counts the running worker in both places and sorts it before an older idle worker",
       %{
         conn: conn,
         s: s,
         t: t
       } do
    now = DateTime.utc_now()

    for {ref, state, started_at} <- [
          {"bw-7q2", :idle, DateTime.add(now, -60, :second)},
          {"bw-9k1", :running, now}
        ] do
      session = worker_session!(ref, %{status: state, project_id: s.triage.id})

      insert_worker!(%{
        ticket_ref: ref,
        board: t.boards["triage"],
        repo: t.boards["triage"],
        project_id: s.triage.id,
        status: :started,
        session_id: session.id,
        started_at: started_at
      })
    end

    {:ok, home, _html} = live(conn, ~p"/")
    assert has_element?(home, "#rail-places #nav-workers[href='/workers']", "1 running")
    assert has_element?(home, "#thread-row-bw-9k1[href='/chat/bw-9k1']")

    {:ok, view, _html} = live(conn, ~p"/workers")
    render_async(view)
    assert ids(view, "#workers > section") == ~w(worker-bw-9k1 worker-bw-7q2)
    assert has_element?(view, "#workers-stats-running", "1 running")
    assert has_element?(view, "#workers-stats-idle", "1 idle")
    assert has_element?(view, "#nav-workers", "1 running")
    assert has_element?(view, "#nav-workers[aria-current=page]")
    assert has_element?(view, "#tabbar #tab-workers[aria-current=page]")
    assert Nav.parent("/chat/bw-9k1").place == :home
    assert Nav.active(OnticWeb.WorkersLive, :index, %{}) == :workers
  end

  @tag spec: [
         "ontic.workers.stop",
         "ontic.workers.scenario.owner_stops_from_object",
         "ontic.workers.scenario.pm_stops_running_worker"
       ]
  test "Stop on the object ends the session with a toast and no Undo, and names who stopped it",
       %{
         conn: conn,
         bearer: bearer
       } do
    a = started!(bearer, "bw-7q2")
    b = started!(bearer, "bw-9k1")

    {:ok, view, _html} = live(conn, ~p"/workers")
    render_async(view)
    view |> element("#worker-bw-7q2-stop") |> render_click()
    await_status(a, :ended)

    at = Stamp.at(Workers.get("bw-7q2").stopped_at)
    assert has_element?(view, "#worker-bw-7q2-state", "Stopped by you #{at}")
    assert has_element?(view, "#toast-info", "Stopped bw-7q2")
    refute render(view) =~ "Undo"

    {:ok, _} = call!(bearer, "workers.stop", %{"ticket_ref" => "bw-9k1"})
    await_status(b, :ended)
    at = Stamp.at(Workers.get("bw-9k1").stopped_at)

    {:ok, view, _html} = live(conn, ~p"/workers")
    render_async(view)
    assert has_element?(view, "#worker-bw-9k1-state", "Stopped by Triage PM #{at}")
  end

  @tag spec: [
         "ontic.workers.merged_reads_merged",
         "ontic.web.shell.req.stamps",
         "ontic.workers.own_cleanup_reported",
         "ontic.workers.scenario.merged_words",
         "ontic.workers.scenario.own_cleanup_after_merge"
       ]
  test "a merged worker reads Merged at its time, with its cleanup in More details", %{
    conn: conn,
    s: s,
    t: t
  } do
    merged = ~U[2026-12-04 07:58:00.000000Z]

    session =
      worker_session!("bw-3m8", %{
        status: :ended,
        end_reason: :finished,
        ended_at: merged,
        project_id: s.triage.id
      })

    insert_worker!(%{
      ticket_ref: "bw-3m8",
      board: t.boards["triage"],
      repo: t.boards["triage"],
      project_id: s.triage.id,
      status: :started,
      session_id: session.id,
      session_ids: [session.id],
      stage: :merged,
      pr_number: 2141,
      merged_at: merged,
      worktree_removed_at: ~U[2026-12-04 08:02:00.000000Z],
      branch_deleted_at: ~U[2026-12-04 08:03:00.000000Z]
    })

    {:ok, view, _html} = live(conn, ~p"/workers")
    render_async(view)

    # Days old, it names its day (ontic.web.shell.req.stamps).
    assert Stamp.stamp(merged) =~ ~r/^\w{3} /
    assert has_element?(view, "#worker-bw-3m8-state", "Merged #{Stamp.stamp(merged)}")
    assert has_element?(view, "#worker-bw-3m8-track[aria-label='Track: Merged']")

    track = render_component(&OnticWeb.WorkerComponents.track/1, id: "t", stage: :merged)
    assert track =~ ~s(aria-label="Track: Merged")
    refute track =~ ~r/Done|Finished/

    assert has_element?(
             view,
             "#worker-bw-3m8-details",
             "Worktree removed #{Stamp.at(~U[2026-12-04 08:02:00.000000Z])}"
           )

    assert has_element?(
             view,
             "#worker-bw-3m8-details",
             "Branch bw-3m8 deleted #{Stamp.at(~U[2026-12-04 08:03:00.000000Z])}"
           )

    for selector <- ["#worker-bw-3m8", "#workers-stats", "#rail"],
        do: refute(text(view, selector) =~ ~r/Done|Finished/)
  end

  @tag spec: [
         "ontic.workers.cap_queues_extra",
         "ontic.workers.scenario.fifth_queues",
         "ontic.web.shell.req.worker_pick",
         "ontic.workers.scenario.start_now_anyway"
       ]
  test "a queued worker reads the queue's words, and Start now anyway runs it above the cap", %{
    conn: conn,
    bearer: bearer
  } do
    cap!(4)

    for ref <- ~w(bw-7q2 bw-9k1 bw-3m8 bw-2x8) do
      id = started!(bearer, ref)
      :ok = Runtime.send_system(id, "!hang", "test")
      await_status(id, :running)
    end

    start_worker!(bearer, "bw-5t1")
    start_worker!(bearer, "bw-6h3")

    {:ok, view, _html} = live(conn, ~p"/workers")
    render_async(view)
    assert has_element?(view, "#worker-bw-5t1-state", "Queued, all 4 slots busy")
    assert has_element?(view, "#worker-bw-6h3-state", "Queued, all 4 slots busy")

    view |> element("#worker-bw-6h3-start-now") |> render_click()
    render_async(view, 5_000)

    assert Workers.live_session("bw-6h3")

    assert Ontic.Agents.Icon.mark_for(worker!("bw-6h3")) ==
             Ontic.Agents.Icon.mark_for(Ontic.Agents.get("triage-pm"))

    assert live_workers() == 5
    assert Workers.get("bw-5t1").status == :queued
    assert [%{position: 1}] = Workers.status("bw-5t1", DateTime.utc_now())

    assert eventually(fn ->
             has_element?(view, "#worker-bw-6h3-state", "Running for") or
               has_element?(view, "#worker-bw-6h3-state", "Idle") or
               has_element?(view, "#worker-bw-6h3-state", "Starting")
           end)
  end

  @tag spec: [
         "ontic.workers.setup_never_blocks",
         "ontic.workers.scenario.failed_setup_on_object"
       ]
  @tag :capture_log
  test "a worktree that could not be made reads in words on its object, with Try again", %{
    conn: conn,
    bearer: bearer
  } do
    boards!(%{"triage" => [project: "triage", tickets: ["bw-c1"]]})

    fake_env!([
      {"FAKE_GIT_EXIT", "128"},
      {"FAKE_GIT_SAYS", "fatal: No space left on device"}
    ])

    cap!(0)
    start_worker!(bearer, "bw-c1")
    cap!(4)

    {:ok, view, _html} = live(conn, ~p"/workers")
    render_async(view)
    view |> element("#worker-bw-c1-start-now") |> render_click()
    render_async(view, 5_000)

    assert has_element?(
             view,
             "#worker-bw-c1-error-message",
             "Ontic could not make the worktree. It failed with “fatal: No space left on device”."
           )

    assert has_element?(view, "#worker-bw-c1-start-now", "Retry")
    refute has_element?(view, "#worker-bw-c1-setup-problem")
  end

  @tag spec: "ontic.workers.worker_object"
  test "a waiting worker on /workers unblocks holds in place with Approve and Deny", %{
    conn: conn,
    s: s,
    t: t
  } do
    s1 = worker_session!("bw-7q2", %{project_id: s.triage.id})
    s2 = worker_session!("bw-9k1", %{project_id: s.triage.id})

    {:ok, {_change, {tool_hold, deny_hold}}} =
      Ledger.transact({:system, :test}, "Insert worker holds for /workers unblock", fn _ ->
        base_n = Repo.one(from h in Hold, select: coalesce(max(h.n), 0))

        h1 =
          Repo.insert!(%Hold{
            n: base_n + 1,
            ref: Hold.ref(base_n + 1),
            kind: :tool,
            class: :outside_agent,
            status: :pending,
            agent_id: s1.agent_id,
            session_id: s1.id,
            project_id: s.triage.id,
            target: "codex exec fix",
            tool: "Bash",
            digest: "workers-unblock-1-#{base_n + 1}",
            payload: %{
              "command" => "codex exec fix",
              "cwd" => "/Users/example/dev/home/triage-bw-7q2"
            }
          })

        h2 =
          Repo.insert!(%Hold{
            n: base_n + 2,
            ref: Hold.ref(base_n + 2),
            kind: :tool,
            class: :remote_delete,
            status: :pending,
            agent_id: s2.agent_id,
            session_id: s2.id,
            project_id: s.triage.id,
            target: "gh release delete v1",
            tool: "Bash",
            digest: "workers-unblock-2-#{base_n + 2}",
            payload: %{
              "command" => "gh release delete v1",
              "cwd" => "/Users/example/dev/home/triage-bw-9k1"
            }
          })

        {:ok, {h1, h2}}
      end)

    insert_worker!(%{
      ticket_ref: "bw-7q2",
      title: "Fix worker queue",
      board: t.boards["triage"],
      repo: t.boards["triage"],
      project_id: s.triage.id,
      status: :started,
      session_id: s1.id,
      stage: :working
    })

    insert_worker!(%{
      ticket_ref: "bw-9k1",
      title: "Clean release drafts",
      board: t.boards["triage"],
      repo: t.boards["triage"],
      project_id: s.triage.id,
      status: :started,
      session_id: s2.id,
      stage: :working
    })

    {:ok, view, _html} = live(conn, ~p"/workers")
    render_async(view)

    assert has_element?(view, "#worker-bw-7q2-holds", "Hold: an agent started outside Ontic")
    assert has_element?(view, "#worker-bw-7q2-holds", "codex exec fix")

    assert has_element?(
             view,
             "#worker-bw-7q2-holds-approve-#{tool_hold.id}[data-kind=turn]",
             "Approve"
           )

    assert has_element?(view, "#worker-bw-7q2-holds-deny-#{tool_hold.id}", "Deny")

    view |> element("#worker-bw-7q2-holds-approve-#{tool_hold.id}") |> render_click()
    assert Repo.get!(Hold, tool_hold.id).status == :approved
    refute has_element?(view, "#worker-bw-7q2-holds")

    assert has_element?(view, "#worker-bw-9k1-holds-deny-#{deny_hold.id}", "Deny")
    view |> element("#worker-bw-9k1-holds-deny-#{deny_hold.id}") |> render_click()
    assert Repo.get!(Hold, deny_hold.id).status == :denied
    refute has_element?(view, "#worker-bw-9k1-holds")
  end
end
