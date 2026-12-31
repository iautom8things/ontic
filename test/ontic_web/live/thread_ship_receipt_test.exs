defmodule OnticWeb.ThreadShipReceiptTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Ecto.Query
  import Phoenix.LiveViewTest
  require Ontic.RuntimeCase

  alias Ontic.{Agents, FakeHarness, Repo, Runtime, Threads}
  alias Ontic.Runtime.Records
  alias Ontic.Sessions.{Session, Turn}

  # The message sent below. Its row is `you-resume` when the page draws it as it is sent and
  # `you-s-resume` when the page reads it from the session's store, and either can come first.
  @resumed "#entries > [id^=entry-you-][id$=-resume]"

  setup :register_and_log_in_owner

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    seeded = Ontic.ToolsHelpers.seed!()
    fake = FakeHarness.setup()

    dir = Ontic.TestTmp.dir!("thread-ship-receipt")
    state_dir = Path.join(dir, "state")
    ship_dir = Path.join(state_dir, "ship")
    File.mkdir_p!(Path.join(ship_dir, "attempts"))
    Ontic.TestEnv.put(Ontic.Paths, Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :state, state_dir))

    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)

    %{s: seeded, log: fake.log, ship_dir: ship_dir}
  end

  defp write_attempt!(ship_dir, deploy_id, attrs) do
    dir = Path.join([ship_dir, "attempts", deploy_id])
    File.mkdir_p!(dir)

    payload =
      Map.merge(
        %{
          "version" => 1,
          "deploy_id" => deploy_id,
          "mode" => "ship",
          "phase" => "finished",
          "instance_id" => Ontic.Instances.Config.get(:id),
          "source_boot_id" => "boot-prev",
          "caller_session" => nil,
          "caller_turn_seq" => 1,
          "release" => "8b41d2f",
          "target_sha" => "8b41d2f000000000000000000000000000000000",
          "target_short_sha" => "8b41d2f",
          "prev_release" => "3c9e1a7",
          "prev_sha" => "3c9e1a7",
          "running_sha" => "8b41d2f",
          "verified_pid" => 41_877,
          "code" => 0,
          "outcome" => "verified",
          "rolled_back_to" => nil,
          "rollback_attempted_to" => nil,
          "protocol_canary" => "ok",
          "tailnet_smoke" => "passed",
          "promotion" => "pending",
          "message" => "verified 8b41d2f",
          "started_at" => "2026-12-12T08:55:00Z",
          "deadline_at" => "2026-12-12T09:05:00Z",
          "finished_at" => "2026-12-12T08:58:00Z"
        },
        attrs
      )

    path = Path.join(dir, "state.json")
    File.write!(path, Jason.encode!(payload))
    File.chmod!(path, 0o600)
    path
  end

  @tag spec: ["ontic.web.threads.req.turn_end_lines", "ontic.web.threads.req.earlier_history"]
  test "resuming an idle thread leaves older deploys on their original page while keeping live verification",
       %{conn: conn, s: s, ship_dir: dir} do
    first = %{at: ~U[2026-12-12 10:00:00Z]}
    last = %{at: ~U[2026-12-12 11:00:00Z]}
    restart = %{at: ~U[2026-12-12 10:30:00Z]}
    older = %{at: ~U[2026-12-11 10:30:00Z]}
    verifying = Map.put(older, :verifying?, true)
    inline = %{type: :sent, id: "sent-ship-current", sender: %{via: "deploy"}, at: first.at}
    missing = %{inline | id: "sent-ship-missing"}

    assert {[^first, ^missing, ^restart, ^last], [^older], [^verifying]} =
             OnticWeb.ThreadLive.Entries.place_deploys(
               [first, inline, missing, last],
               [older, restart, verifying],
               false,
               MapSet.new(["sys-ship-current"])
             )

    {view, id, history, receipt} =
      open_idle_thread(conn, s, 11, fn id ->
        receipt!(dir, id, ~U[2026-12-10 12:02:00Z])
      end)

    assert has_element?(view, "#show-earlier")
    refute has_element?(view, receipt)
    late = receipt!(dir, id, ~U[2026-12-10 12:01:00Z])

    resume(view, id)
    refute has_element?(view, receipt)
    refute has_element?(view, late)

    FakeHarness.put_env(FakeHarness, history: history)
    view |> element("#show-earlier") |> render_click()
    render_async(view, 5000)

    assert has_element?(
             view,
             "#entry-you-s-u-1 + #{late} + #{receipt} ~ #entry-you-s-u-2 ~ [id^=entry-you-][id$=-resume]"
           )
  end

  defp receipt!(dir, id, at) do
    deploy = Ecto.UUID.generate()

    write_attempt!(dir, deploy, %{
      "caller_session" => id,
      "finished_at" => DateTime.to_iso8601(at)
    })

    "#entry-sys-ship-#{deploy}"
  end

  defp open_idle_thread(conn, s, count, before_mount) do
    history =
      for n <- 1..count do
        at =
          if n == 1, do: ~U[2026-12-10 12:00:00Z], else: DateTime.add(~U[2026-12-11 12:00:00Z], n)

        %{message_id: "u-#{n}", role: :user, text: "Prompt #{n}", tools: [], at: at}
      end

    FakeHarness.put_env(FakeHarness, history: history)
    {:ok, thread} = Threads.create(s.triage, %{title: "Resume deploy history"})
    {:ok, id} = Runtime.start_session(s.pm, thread_id: thread.id)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    Ontic.RuntimeCase.await_event(id, {:session_started, _})
    assert :ok = Runtime.end_session(id, :idle)
    Ontic.RuntimeCase.await_status(id, :ended)

    receipt = before_mount.(id)
    {:ok, view, _} = live(conn, ~p"/chat/#{thread.id}")
    render_async(view, 5000)
    assert has_element?(view, "#entry-you-s-u-#{count}")
    {view, id, history, receipt}
  end

  defp resume(view, id) do
    FakeHarness.put_env(FakeHarness, history: [])

    view
    |> element("#composer")
    |> render_hook("send", %{"text" => "Continue", "message_id" => "resume"})

    assert Ontic.RuntimeCase.eventually(fn ->
             assigns = :sys.get_state(view.pid).socket.assigns

             match?(%Session{parent_session_id: ^id}, assigns.session) and
               assigns.loading_history == nil and assigns.history_failure == nil and
               assigns.session.id in assigns.resume_chain
           end)

    assert Ontic.RuntimeCase.eventually(fn -> has_element?(view, @resumed, "Continue") end)
    render_async(view, 5000)
    assert has_element?(view, @resumed, "Continue")
    refute has_element?(view, @resumed <> " ~ [id^=entry-sys-ship-]")
    refute has_element?(view, @resumed <> " ~ [id^=entry-day-]")
  end

  @tag spec: ["ontic.web.threads.req.turn_end_lines", "ontic.deploy.req.ship_receipt"]
  test "thread renders deploy receipt on an ended session and suppresses generic restart line on a live session",
       %{conn: conn, s: s, ship_dir: ship_dir} do
    {:ok, thread} = Threads.create(s.triage, %{title: "Self-host deploy test"})
    version = Agents.current_version(s.pm)
    now = DateTime.utc_now()

    ended =
      Records.create!(%{
        agent_id: s.pm.id,
        agent_version_id: version.id,
        thread_id: thread.id,
        kind: :chat,
        harness: :claude,
        model: version.model,
        profile: version.profile,
        domain: :work,
        project_id: s.pm.project_id,
        started_at: DateTime.add(now, -120, :second)
      })

    Repo.update_all(from(x in Session, where: x.id == ^ended.id),
      set: [
        status: :ended,
        end_reason: :host_restarted,
        ended_at: now,
        harness_session_id: "h-ended-ship",
        pointer: %{"harness" => "claude", "id" => "h-ended-ship"}
      ]
    )

    Repo.insert!(%Turn{
      session_id: ended.id,
      seq: 1,
      by: :owner,
      started_at: DateTime.add(now, -60, :second),
      ended_at: now,
      stop_reason: "host_restarted"
    })

    deploy_id = Ecto.UUID.generate()

    write_attempt!(ship_dir, deploy_id, %{
      "caller_session" => ended.id,
      "caller_turn_seq" => 1,
      "outcome" => "rolled_back",
      "code" => 3,
      "rolled_back_to" => "3c9e1a7",
      "message" => "healthz 503"
    })

    {:ok, view, _html} = live(conn, ~p"/chat/#{thread.id}")
    html = render_async(view)

    assert html =~ "Deploy #{String.slice(deploy_id, 0, 8)} failed verification"
    assert html =~ "rolled back to 3c9e1a7"
    refute html =~ "Ontic restarted mid-turn"

    # Now open a second thread with a live session whose host_restarted turn is covered by a receipt
    {:ok, live_thread} = Threads.create(s.triage, %{title: "Live resumed deploy"})
    {:ok, live_id} = Runtime.start_session(s.pm, thread_id: live_thread.id)

    Repo.insert!(%Turn{
      session_id: live_id,
      seq: 1,
      by: :owner,
      started_at: DateTime.add(now, -60, :second),
      ended_at: now,
      stop_reason: "host_restarted"
    })

    live_deploy = Ecto.UUID.generate()

    write_attempt!(ship_dir, live_deploy, %{
      "caller_session" => live_id,
      "caller_turn_seq" => 1,
      "outcome" => "verified",
      "code" => 0,
      "running_sha" => "8b41d2f",
      "verified_pid" => 41_877
    })

    {:ok, live_view, _html} = live(conn, ~p"/chat/#{live_thread.id}")
    live_html = render_async(live_view)

    assert live_html =~ "Deploy #{String.slice(live_deploy, 0, 8)} verified"
    assert live_html =~ "serving 8b41d2f (PID 41877)"
    refute live_html =~ "and resumed this session."
  end

  @tag spec: ["ontic.web.threads.req.turn_end_lines", "ontic.deploy.req.ship_receipt"]
  test "a message that waits for a deploy stands under the deploy's line, live as after a reload",
       %{conn: conn, s: s, ship_dir: ship_dir} do
    {:ok, thread} = Threads.create(s.triage, %{title: "Held deploy thread"})
    version = Agents.current_version(s.pm)
    now = DateTime.utc_now()

    held_session =
      Records.create!(%{
        agent_id: s.pm.id,
        agent_version_id: version.id,
        thread_id: thread.id,
        kind: :chat,
        harness: :claude,
        model: version.model,
        profile: version.profile,
        domain: :work,
        project_id: s.pm.project_id,
        started_at: DateTime.add(now, -30, :second)
      })

    Repo.update_all(from(x in Session, where: x.id == ^held_session.id),
      set: [status: :running]
    )

    key = {:thread, thread.id}
    deploy_id = Ecto.UUID.generate()
    yesterday = DateTime.add(now, -1, :day)

    write_attempt!(ship_dir, Ecto.UUID.generate(), %{
      "caller_session" => held_session.id,
      "finished_at" => yesterday |> DateTime.add(-60) |> DateTime.to_iso8601()
    })

    :ets.insert(
      :ontic_ship_receipt_holds,
      {key,
       %{
         deploy_id: deploy_id,
         session_id: held_session.id,
         turn_seq: 1,
         release: "8b41d2f",
         target_sha: "8b41d2f",
         started_at: yesterday,
         deadline_mono: System.monotonic_time(:millisecond) + 60_000
       }}
    )

    on_exit(fn ->
      case :ets.whereis(:ontic_ship_receipt_holds) do
        :undefined -> :ok
        tid -> :ets.delete(tid, key)
      end
    end)

    assert {:error, :deploy_verifying} = Runtime.start_session(s.pm, thread_id: thread.id)

    {:ok, view, _html} = live(conn, ~p"/chat/#{thread.id}")
    html = render_async(view)
    assert html =~ "Deploy #{String.slice(deploy_id, 0, 8)} for 8b41d2f is verifying."

    view
    |> element("#composer")
    |> render_hook("send", %{"text" => "hello?", "message_id" => "m-held-1"})

    assert render_async(view) =~ "Sends after the update"

    # Verification began yesterday. The kept message starts today.
    today = now |> Ontic.Stamp.local() |> DateTime.to_date()
    assert has_element?(view, "#entry-day-#{today} + #entry-you-m-held-1")

    receipt = "#entry-sys-ship-#{deploy_id}"
    assert has_element?(view, "#{receipt} ~ #entry-you-m-held-1")
    assert has_element?(reload(conn, thread), "#{receipt} ~ #entry-you-m-held-1")

    verified = %{
      deploy_id: deploy_id,
      version: 1,
      mode: "ship",
      phase: "finished",
      outcome: "verified",
      code: 0,
      release: "8b41d2f",
      target_short_sha: "8b41d2f",
      running_sha: "8b41d2f",
      verified_pid: 41_877,
      caller_session: held_session.id,
      caller_turn_seq: 1,
      started_at: yesterday,
      finished_at: now
    }

    Phoenix.PubSub.broadcast(
      Ontic.PubSub,
      Ontic.Ops.ShipReceipt.topic(held_session.id),
      {:ship_receipt, held_session.id, verified, :host_restarted}
    )

    updated = render(view)
    assert updated =~ "Deploy #{String.slice(deploy_id, 0, 8)} verified"
    assert updated =~ "serving 8b41d2f (PID 41877)"
    refute updated =~ "is verifying."

    write_attempt!(ship_dir, deploy_id, %{
      "caller_session" => held_session.id,
      "started_at" => DateTime.to_iso8601(yesterday),
      "finished_at" => DateTime.to_iso8601(now)
    })

    reloaded = reload(conn, thread)
    refute render(reloaded) =~ "is verifying."

    # The deploy ended today and the message still waits, so both stand under today.
    for page <- [view, reloaded] do
      assert has_element?(page, "#entry-day-#{today} + #{receipt}")
      assert has_element?(page, "#{receipt} + #entry-you-m-held-1")
    end
  end

  defp reload(conn, thread) do
    {:ok, view, _html} = live(conn, ~p"/chat/#{thread.id}")
    render_async(view)
    view
  end
end
