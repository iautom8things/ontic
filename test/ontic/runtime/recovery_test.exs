defmodule Ontic.Runtime.RecoveryTest do
  # Recovery.run/2 over session rows that were live when the app stopped,
  # with a recording launcher, and once through start_session/2 on the fake.
  # async: false -- scans and recovers all sessions across the global SessionSupervisor
  use Ontic.RuntimeCase, async: false

  @moduletag :runtime

  alias Ontic.{Agents, Domains, FakeHarness, Helpers, Repo, Runtime}
  alias Ontic.Mcpd.Poller
  alias Ontic.Runtime.{Asks, Inbox, Launch, Recovery, Records}
  alias Ontic.Runtime.Recovery.Report
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Tools.Tokens

  @now ~U[2026-12-04 09:10:00.000000Z]

  defp row!(agent, attrs) do
    version = Agents.current_version(agent)

    Records.create!(
      Map.merge(
        %{
          agent_id: agent.id,
          agent_version_id: version.id,
          kind: :chat,
          harness: :claude,
          model: version.model,
          profile: version.profile,
          domain: :work,
          project_id: agent.project_id,
          started_at: ~U[2026-12-04 08:00:00.000000Z]
        },
        attrs
      )
    )
  end

  defp mid_turn!(row, hsid \\ nil) do
    pointer = if hsid, do: %{"harness" => "claude", "id" => hsid}, else: %{"harness" => "claude"}

    Repo.update_all(from(s in Session, where: s.id == ^row.id),
      set: [status: :running, harness_session_id: hsid, pointer: pointer]
    )

    Repo.insert!(%Turn{
      session_id: row.id,
      seq: 1,
      by: :owner,
      started_at: ~U[2026-12-04 09:00:00.000000Z]
    })

    Repo.reload!(row)
  end

  defp idle_since!(row, at) do
    Repo.update_all(from(s in Session, where: s.id == ^row.id), set: [status: :idle])

    Repo.insert!(%Turn{
      session_id: row.id,
      seq: 1,
      by: :owner,
      started_at: DateTime.add(at, -60, :second),
      ended_at: at,
      stop_reason: "end_turn"
    })

    Repo.reload!(row)
  end

  defp recorder do
    test = self()

    fn row ->
      send(test, {:launched, row.id, row.harness_session_id})
      {:ok, row.id}
    end
  end

  defp ended(id), do: Repo.get!(Session, id) |> then(&{&1.status, &1.end_reason})

  @tag spec: "ontic.runtime.session.req.cut_turn_usage"
  test "a Claude turn that a restart cut keeps the usage its transcript holds", %{seeded: s} do
    home = Ontic.TestTmp.dir!("cut-usage")
    path = Path.join(home, "projects/cwd/cut.jsonl")
    File.mkdir_p!(Path.dirname(path))

    call = fn id, at, model, output ->
      usage = %{
        input_tokens: 2,
        output_tokens: output,
        cache_read_input_tokens: 100,
        cache_creation_input_tokens: 30,
        cache_creation: %{ephemeral_5m_input_tokens: 10, ephemeral_1h_input_tokens: 20}
      }

      message = %{id: id, model: model, content: [], usage: usage}
      [Jason.encode!(%{type: "assistant", timestamp: at, message: message}), "\n"]
    end

    # The turn began at 09:00. One call before it, two in it, and the first wrote two records.
    File.write!(path, [
      call.("m0", "2026-12-04T08:59:00.000Z", "claude-opus-5-5", 999),
      call.("m1", "2026-12-04T09:01:00.000Z", "claude-opus-5-5", 40),
      call.("m1", "2026-12-04T09:01:01.000Z", "claude-opus-5-5", 40),
      call.("m2", "2026-12-04T09:02:00.000Z", "claude-haiku-5-5", 5),
      ~s({"type":"assistant","timest)
    ])

    # What its subagent used is in a file beside it.
    subagent = Path.join(home, "projects/cwd/cut/subagents/agent-1.jsonl")
    File.mkdir_p!(Path.dirname(subagent))
    File.write!(subagent, call.("s1", "2026-12-04T09:02:30.000Z", "claude-haiku-5-5", 7))

    row = s.pm |> row!(%{}) |> mid_turn!("cut")
    pointer = %{"harness" => "claude", "id" => "cut", "home" => home, "store" => path}
    Repo.update_all(from(s in Session, where: s.id == ^row.id), set: [pointer: pointer])

    assert [{_id, :resumed}] = Recovery.run([Repo.reload!(row)], recorder(), now: @now)

    numbers = %{
      "input" => 6,
      "output" => 52,
      "cache_read" => 300,
      "cache_write" => 90,
      "cache_write_5m" => 30,
      "cache_write_1h" => 60
    }

    turn = Repo.get_by!(Turn, session_id: row.id, seq: 1)
    assert turn.stop_reason == "host_restarted"

    {parts, usage} = Map.pop!(turn.usage, "parts")

    assert [
             %{"model" => "claude-haiku-5-5", "band" => "short", "output" => 12},
             %{"model" => "claude-opus-5-5", "output" => 40}
           ] = parts

    assert usage ==
             Map.merge(numbers, %{
               "model" => "claude-opus-5-5",
               "models" => ["claude-opus-5-5", "claude-haiku-5-5"],
               "model_confirmed" => true
             })

    assert Repo.reload!(row).usage == numbers

    # It counts in the quarter it was cut in, and only once.
    entries = Repo.all(from e in Ontic.Usage.Entry, where: e.session_id == ^row.id)
    assert entries |> Enum.map(& &1.output) |> Enum.sort() == [12, 40]
    assert Enum.all?(entries, &(&1.bucket_at == ~U[2026-12-04 09:00:00.000000Z]))
    assert Enum.sum_by(entries, & &1.turns) == 1
    assert turn.usage_counted == "live"
  end

  @tag spec: "ontic.helpers.restart_ends_helper"
  @tag spec: "ontic.runtime.session.req.recovery"
  test "boot delivers a single helper answer after turn completion but before idle", ctx do
    recover_single_answer(ctx, :running)
  end

  @tag spec: "ontic.helpers.settle"
  @tag spec: "ontic.runtime.session.req.recovery"
  test "boot completes an offline settlement interrupted just after commit", ctx do
    interrupted_settlement(ctx, :boot)
  end

  defp interrupted_settlement(%{seeded: s}, first, finish \\ :offline) do
    now = DateTime.utc_now()
    parent = row!(s.pm, %{status: :idle, profile: "work", started_at: now})
    ctx = Ontic.ToolsHelpers.ctx(parent)
    {:ok, _} = Registry.register(Runtime.Registry, {:session, parent.id}, parent.id)

    attrs = %{
      kind: :helper,
      parent_session_id: parent.id,
      project_id: parent.project_id,
      profile: "work",
      harness_session_id: "single",
      pointer: %{"id" => "single"}
    }

    helper = row!(Agents.get("helper"), attrs) |> idle_since!(now)

    historical =
      row!(Agents.get("helper"), %{attrs | harness_session_id: "old"}) |> idle_since!(now)

    Records.end_row!(historical, :finished, now)
    hold = ask_hold!(helper, 581)
    {:ok, side} = Inbox.put(helper.id, %{by: :owner, message_id: "side", text: "/btw Question"})
    put_env(FakeHarness, history: [%{role: :assistant, text: "Saved answer."}])
    count = Repo.aggregate(Ontic.Ledger.Change, :count)

    # Stop at the real commit boundary, before any cleanup or delivery.
    assert {:ok, {change, ended}} =
             Helpers.commit_settlement(parent, ctx.actor, helper.id, finish)

    assert ended.status == :ended
    assert Repo.reload!(hold).status == :withdrawn
    assert Helpers.owed?(ended)
    assert [] = Inbox.waiting(helper.id)
    refused = Repo.reload!(side)
    assert is_nil(refused.text)
    assert refused.delivered_at == refused.inserted_at
    assert Repo.aggregate(Ontic.Ledger.Change, :count) == count + 1

    boot = fn -> Recovery.boot(launcher: fn _ -> flunk("reopened ended helper") end) end
    retry = fn -> Helpers.settle(ctx, helper.id) end
    recovery = Task.async(if first == :boot, do: boot, else: retry)
    assert_receive {:"$gen_call", from, {:message, message}}, 5_000
    assert message.text =~ "Saved answer."
    assert message.message_id == Helpers.answer_id(helper.id)
    {:ok, _} = Inbox.put(parent.id, message)
    GenServer.reply(from, :ok)
    assert_receive {:"$gen_call", work, {:command, {:work, {:work_done, item}}}}, 5_000
    assert item.work_id == Helpers.work_id(helper.id)
    GenServer.reply(work, :ok)

    case first do
      :boot -> assert {helper.id, :settled} in Task.await(recovery)
      :retry -> assert {:ok, %{change_id: nil}} = Task.await(recovery)
    end

    assert Repo.reload!(side) == refused
    refute Helpers.owed?(ended)
    assert {:ok, %{change_id: nil}} = retry.()
    refute {helper.id, :settled} in boot.()
    refute_received {:"$gen_call", _, {:message, _}}
    assert Helpers.owed?(historical)
    assert Repo.reload!(ended) == ended

    assert Repo.get_by!(Ontic.Ledger.Change, reason: "helpers.settle " <> helper.id).id ==
             change.id
  end

  defp recover_single_answer(%{seeded: s}, status) do
    now = DateTime.utc_now()
    parent = row!(s.pm, %{status: :idle, started_at: DateTime.utc_now()})
    {:ok, _} = Registry.register(Runtime.Registry, {:session, parent.id}, parent.id)

    helper =
      row!(Agents.get("helper"), %{
        kind: :helper,
        parent_session_id: parent.id,
        status: status,
        harness_session_id: "single",
        pointer: %{"id" => "single"}
      })

    Repo.insert!(%Turn{
      session_id: helper.id,
      seq: 1,
      by: :peer,
      started_at: DateTime.add(now, -60),
      ended_at: now,
      stop_reason: "end_turn"
    })

    put_env(FakeHarness, history: [%{role: :assistant, text: "Saved answer."}])
    boot = Task.async(fn -> Recovery.boot(launcher: fn _ -> flunk("empty relaunch") end) end)
    assert_receive {:"$gen_call", from, {:message, message}}, 5_000
    assert message.text =~ "Saved answer."
    assert message.message_id == Helpers.answer_id(helper.id)
    {:ok, _} = Inbox.put(parent.id, message)
    GenServer.reply(from, :ok)
    assert_receive {:"$gen_call", work, {:command, {:work, {:work_done, item}}}}, 5_000
    assert item.work_id == Helpers.work_id(helper.id)
    GenServer.reply(work, :ok)
    assert {helper.id, :finished} in Task.await(boot)
    assert ended(helper.id) == {:ended, :finished}
    refute Helpers.owed?(helper)
    refute Helpers.answering?(helper.id)
    assert Ontic.Ops.Quiet.report().quiet
  end

  @tag spec: "ontic.helpers.restart_ends_helper"
  @tag spec: "ontic.deploy.req.ship_waits_for_quiet"
  @tag spec: "ontic.runtime.session.req.helper_kind_and_effort"
  test "boot delivers a crashed last seat once and quiet waits for the parent inbox", %{seeded: s} do
    parent = row!(s.pm, %{status: :idle, started_at: DateTime.utc_now()})
    cid = Ecto.UUID.generate()

    seat = %{
      kind: :helper,
      parent_session_id: parent.id,
      council_id: cid,
      council_topic: "the plan",
      status: :ended,
      ended_at: DateTime.utc_now(),
      end_reason: :crashed
    }

    helper = Agents.get("helper")
    row!(helper, Map.merge(seat, %{council_position: 0, council_outcome: :ended}))
    last = row!(helper, Map.merge(seat, %{council_position: 1, council_outcome: :running}))
    refute Runtime.whereis(last.id)
    assert %{quiet: false, waiting_on: ["1 helper running"]} = Ontic.Ops.Quiet.report()

    {:ok, _} = Registry.register(Runtime.Registry, {:session, parent.id}, parent.id)
    launcher = fn _ -> flunk("nothing to resume") end
    boot = Task.async(fn -> Recovery.boot(launcher: launcher) end)
    assert_receive {:"$gen_call", from, {:message, message}}, 5_000
    assert message.text =~ "0 of 2 answered."
    assert message.text =~ "it crashed"
    refute Ontic.Ops.Quiet.report().quiet
    {:ok, _} = Inbox.put(parent.id, message)
    GenServer.reply(from, :ok)
    assert {last.id, :settled} in Task.await(boot)
    assert %{council_outcome: :ended, end_reason: :crashed} = Repo.reload!(last)
    assert Ontic.Ops.Quiet.report().quiet
    assert Recovery.boot(launcher: launcher) == [{parent.id, :live}]
    assert Inbox.message_ids(parent.id) == [Ontic.Helpers.council_message_id(cid)]
  end

  @tag spec: "ontic.runtime.session.req.facts_before_agents"
  test "boot reads the facts of a project once, before its first agent goes on", %{seeded: s} do
    for name <- ~w(first second), do: s.pm |> row!(%{}) |> mid_turn!(name)
    test = self()
    handler = "facts-#{inspect(test)}"

    told = fn _event, _times, %{source: source}, _config ->
      if self() == test and source == "facts", do: send(test, :facts)
    end

    :ok = :telemetry.attach(handler, [:ontic, :repo, :query], told, nil)
    on_exit(fn -> :telemetry.detach(handler) end)

    launcher = fn row ->
      send(test, :launch)
      {:ok, row.id}
    end

    Recovery.boot(launcher: launcher)
    {:messages, seen} = Process.info(self(), :messages)
    assert [:facts, :launch, :launch] = Enum.filter(seen, &(&1 in [:facts, :launch]))
  end

  @tag spec: "ontic.outbox.session_reconcile"
  test "boot reconciles before the first relaunch and reconciles again after Recovery", %{
    seeded: s
  } do
    row = s.pm |> row!(%{}) |> mid_turn!("old-harness-session")
    client = Ontic.ScratchMcpd.stub!()
    pid = start_supervised!({Poller, client: client, schedule: fn _delay -> :manual end})
    :ok = Ontic.ScratchMcpd.allow(pid)

    launcher = fn recovered ->
      assert recovered.id == row.id

      assert_receive {:mcpd, :ontic,
                      %{path: "/ontic/sessions/reconcile", body: %{"active" => []}}}

      {:ok, recovered.id}
    end

    assert Recovery.boot(launcher: launcher) == [{row.id, :resumed}]
    assert :ok = Poller.poll()
    assert_receive {:mcpd, :ontic, %{path: "/ontic/sessions/reconcile"}}
  end

  @tag spec: "ontic.runtime.session.req.recovery"
  @tag spec: "ontic.runtime.session.scenario.recovery_by_kind"
  test "each row recovers by its kind and state", %{seeded: s} do
    put_env(Ontic.Runtime.Session, idle_ms: 1_800_000)

    c1 = s.pm |> row!(%{}) |> mid_turn!("h-1")
    w1 = s.worker |> row!(%{kind: :worker, ticket_ref: "TRI-42"}) |> mid_turn!()
    x1 = s.extractor |> row!(%{kind: :extractor}) |> mid_turn!("h-x")
    v1 = s.pm |> row!(%{kind: :eval}) |> mid_turn!("h-v")

    c2 =
      s.chief
      |> row!(%{profile: "personal", domain: :personal, project_id: nil})
      |> idle_since!(~U[2026-12-04 08:50:00.000000Z])

    c3 = s.pm |> row!(%{}) |> idle_since!(~U[2026-12-04 08:20:00.000000Z])

    outcomes = Recovery.run([c1, w1, x1, v1, c2, c3], recorder(), now: @now) |> Map.new()

    assert outcomes == %{
             c1.id => :resumed,
             w1.id => :resumed,
             x1.id => :host_restarted,
             v1.id => :host_restarted,
             c2.id => :live,
             c3.id => :idle
           }

    assert_received {:launched, id, "h-1"}
    assert id == c1.id
    assert_received {:launched, id, nil}
    assert id == w1.id
    refute_received {:launched, _, _}

    assert [%{text: text, by: :system}] = Inbox.waiting(c1.id)

    assert text ==
             "[Ontic: recovery]\n\nOntic restarted during your last turn. Continue where you left off."

    for row <- [w1, x1, v1], do: assert(ended(row.id) == {:ended, :host_restarted})
    assert ended(c3.id) == {:ended, :idle}
    assert Repo.get!(Session, c2.id).status == :idle
    assert Repo.get_by!(Turn, session_id: c1.id, seq: 1).stop_reason == "host_restarted"
  end

  @tag spec: "ontic.runtime.session.req.recovery"
  @tag spec: "ontic.runtime.session.scenario.recovery_settles_asks"
  @tag spec: "ontic.runtime.floor.ask_settles_on_end"
  @tag spec: "ontic.runtime.floor.scenario.boot_settles_open_asks"
  test "every open ask settles with the receipt and none of the held calls runs", %{seeded: s} do
    c1 = s.pm |> row!(%{}) |> mid_turn!("h-1")
    w1 = s.worker |> row!(%{kind: :worker, ticket_ref: "TRI-42"}) |> mid_turn!()
    h50 = ask_hold!(c1, 50)
    h51 = ask_hold!(w1, 51)

    Recovery.run([c1, w1], recorder(), now: @now)

    for hold <- [h50, h51] do
      hold = Repo.reload!(hold)
      assert {hold.status, hold.result} == {:withdrawn, Asks.receipt()}
      item = hold_item(hold)
      assert {item.status, item.receipt, item.offers} == {:settled, Asks.receipt(), []}
    end
  end

  @tag spec: "ontic.runtime.session.req.beam_kill_leaves_nothing"
  @tag spec: "ontic.visibility.claude_mcp_config_private"
  test "every row is revoked, reaped and loses its MCP config before any row relaunches", %{
    seeded: s
  } do
    cwd = Ontic.TestTmp.dir!("shared")
    c1 = s.pm |> row!(%{cwd: cwd}) |> mid_turn!("h-1")
    x1 = s.extractor |> row!(%{kind: :extractor, cwd: cwd}) |> mid_turn!("h-x")

    c2 =
      s.chief
      |> row!(%{profile: "personal", domain: :personal, project_id: nil, cwd: cwd})
      |> idle_since!(~U[2026-12-04 08:50:00.000000Z])

    rows = [c1, x1, c2]
    bearers = for row <- rows, do: row.id |> Tokens.issue() |> elem(1)
    configs = for row <- rows, do: Launch.mcp_config_path(row.id)
    File.mkdir_p!(Path.dirname(hd(configs)))
    Enum.each(configs, &File.write!(&1, ~s({"Authorization": "Bearer ontic_test"})))
    test = self()

    launcher = fn row ->
      bearers = Enum.map(bearers, &Tokens.session_for/1)
      send(test, {:at_launch, row.id, bearers, Enum.map(configs, &File.exists?/1)})
      {:ok, row.id}
    end

    assert Recovery.run(rows, launcher, now: @now) |> Map.new() ==
             %{c1.id => :resumed, x1.id => :host_restarted, c2.id => :live}

    assert_received {:at_launch, id, [:error, :error, :error], [false, false, false]}
    assert id == c1.id
    refute Enum.any?(configs, &File.exists?/1)

    # A row ended with no process, as on a harness switch, loses its file too.
    c3 = s.pm |> row!(%{cwd: cwd}) |> idle_since!(@now)
    File.write!(Launch.mcp_config_path(c3.id), "{}")
    :ok = Records.end_row!(c3, :harness_switched, @now)
    refute File.exists?(Launch.mcp_config_path(c3.id))
  end

  @tag spec: "ontic.runtime.session.req.recovery"
  test "sessions and Recovery start after the agent endpoint and stop before it" do
    children = Ontic.Application.children(true)
    at = fn match -> Enum.find_index(children, match) end

    endpoint = at.(&(&1 == OnticWeb.AgentEndpoint))

    sessions =
      at.(&match?({DynamicSupervisor, [{:name, Ontic.Runtime.SessionSupervisor} | _]}, &1))

    recovery = at.(&(&1 == Recovery))

    assert endpoint < sessions
    assert sessions < recovery
  end

  @tag spec: "ontic.domains.req.one_launch_path"
  @tag spec: "ontic.domains.scn.disabled_profile_refused"
  test "a relaunch checks that its login is still on", %{log: log} do
    %{agent: env_pm} = env_pm!()

    row =
      env_pm
      |> row!(%{harness: :codex, profile: "team", domain: :personal})
      |> mid_turn!("thr-1")

    {:ok, _} = Domains.set_profile_disabled(:owner, {:codex, "team"}, true)

    assert [{_, :host_restarted}] =
             Recovery.run([row], &Runtime.start_session(&1.agent_id, resume: &1), now: @now)

    assert ended(row.id) == {:ended, :host_restarted}
    assert FakeHarness.starts(log) == []
    assert DynamicSupervisor.count_children(Ontic.Runtime.SessionSupervisor).active == 0
  end

  @tag spec: "ontic.runtime.session.req.recovery_report"
  test "an agent that a restart stopped stands on Home until it goes on, and nobody else does", %{
    seeded: s,
    log: log
  } do
    put_env(Recovery, ready: true)

    {:ok, thread} =
      Ontic.Threads.create(Repo.reload!(s.triage), %{title: "Late parcels"}, by: :owner)

    chat = s.pm |> row!(%{thread_id: thread.id}) |> mid_turn!("h-chat")
    worker = "worker" |> Agents.get() |> row!(%{kind: :worker, ticket_ref: "adhoc-crane-1"})
    worker = mid_turn!(worker, "h-worker")

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "A worker", fn _change ->
        {:ok,
         Repo.insert!(%Ontic.Workers.Worker{
           ticket_ref: "adhoc-crane-1",
           title: "Oil the crane",
           repo: "/srv/crane",
           status: :started,
           domain: :work,
           project_id: s.triage.id,
           session_id: worker.id
         })}
      end)

    for profile <- Enum.uniq([chat.profile, worker.profile]),
        do: {:ok, _} = Domains.set_profile_disabled(:owner, {:claude, profile}, true)

    # An older Ontic left a report, which only Thumbs up took away.
    {:ok, old} =
      Ontic.Ledger.transact({:system, :runtime}, "Agents stopped at a restart", fn _change ->
        refs = %{"stopped_sessions" => [chat.id]}
        report = %{kind: :report, summary: "1 of 1 agents did not go on.", refs: refs}
        {:ok, Ontic.Pending.open!({:system, :runtime}, report)}
      end)

    Recovery.boot()
    assert %{worked: 2, going: 0, stopped: 2} = Report.status()
    assert Report.why(chat.id) =~ "is disabled. Enable it in Settings"
    Report.watch(settle_ms: 0, limit_ms: 0)
    assert FakeHarness.starts(log) == []

    here = fn ->
      for %{kind: kind} = row when kind in [:stuck_session, :report] <-
            Ontic.Attention.state(cards: [], fleet: false).rows,
          do: row
    end

    # What a linked machine draws.
    there = fn ->
      for %{"kind" => :stuck_session} = row <-
            OnticWeb.Peer.ReadController.build_snapshot()["waiting"],
          do: {row["title"], row["detail"]["chat_slug"]}
    end

    parcels = "Late parcels: did not go on after a restart"
    crane = "Oil the crane: did not go on after a restart"
    assert here.() |> Enum.map(& &1.title) |> Enum.sort() == [parcels, crane]
    assert Enum.sort(there.()) == [{parcels, thread.id}, {crane, "adhoc-crane-1"}]
    assert Enum.all?(here.(), &(&1.data.error =~ "is disabled" and &1.data.start?))
    assert %{status: :settled} = Repo.get!(Ontic.Pending.Item, elem(old, 1).id)

    # The next restart forgets neither.
    Report.begin([])
    :ok = Report.tell()
    assert length(here.()) == 2
    assert Report.why(chat.id) =~ "is disabled"

    # One that goes on in a new session leaves, and so does one that goes on in its own.
    row!(s.pm, %{thread_id: thread.id})
    assert [%{title: ^crane}] = here.()
    assert there.() == [{crane, "adhoc-crane-1"}]

    worker = Repo.reload!(worker)
    worker |> Ecto.Changeset.change(status: :running, end_reason: nil) |> Repo.update!()
    assert here.() == []
    assert there.() == []
  end

  @tag spec: "ontic.runtime.session.req.recovery_report"
  @tag spec: "ontic.attention.notes_line"
  test "a session that could not start is told to the agent that started it, else Home has Try again",
       %{seeded: s, log: log} do
    put_env(Recovery, ready: true)
    starter = row!(s.pm, %{thread_id: thread!(s, "Harbor plan").id})
    from = %{started_by: :agent, parent_thread_id: starter.thread_id}

    [theirs, own] =
      for {title, by} <- [{"Oil the crane", from}, {"Late parcels", %{started_by: :owner}}] do
        thread = s |> thread!(title) |> Ecto.Changeset.change(by) |> Repo.update!()
        ended = %{status: :ended, end_reason: :error, ended_at: DateTime.utc_now()}
        row!(s.pm, Map.put(ended, :thread_id, thread.id))
      end

    Report.begin([theirs, own])
    :ok = Report.tell()
    :ok = Report.tell()

    told = Repo.all(from r in Inbox.Row, where: like(r.message_id, "stands-still-%"))
    assert [%{session_id: session}] = told
    assert Repo.get!(Session, session).thread_id == starter.thread_id
    words = "did not go on after Ontic started again"
    assert eventually(fn -> Enum.any?(FakeHarness.prompts(log), &(&1["text"] =~ words)) end)

    rows = Ontic.Attention.state(cards: [], fleet: false).rows

    assert [%{data: %{session: %{id: id}, again?: true}}] =
             for(%{kind: :stuck_session} = r <- rows, do: r)

    assert id == own.id

    # It went on, and a later restart stopped it again.
    theirs
    |> Ecto.Changeset.change(ended_at: DateTime.add(DateTime.utc_now(), 60))
    |> Repo.update!()

    :ok = Report.tell()
    :ok = Report.tell()

    assert Repo.aggregate(
             from(r in Inbox.Row, where: like(r.message_id, "stands-still-%")),
             :count
           ) == 2
  end

  defp thread!(s, title) do
    {:ok, thread} = Ontic.Threads.create(Repo.reload!(s.triage), %{title: title}, by: :owner)
    thread
  end

  @tag spec: "ontic.platform.restart_storm"
  test "the owner hears once of a restart storm, and a recovery notice counts the restarts" do
    dir = Ontic.TestTmp.dir!("storm-told")
    base = 1_700_000_000
    alias Ontic.Ops.Health

    reports = fn ->
      Repo.all(
        from i in Ontic.Pending.Item,
          where: i.kind == :report and like(i.summary, "Ontic started%"),
          select: i.summary
      )
    end

    boot = fn at ->
      opts = [state_dir: dir, now: base + at]

      ExUnit.CaptureLog.capture_log(fn ->
        Health.record_boot([boot_id: "b#{at}", build: "a"] ++ opts)
      end)

      Report.tell_storm(opts)
      reports.()
    end

    assert boot.(-86_400) == []
    assert boot.(0) == []
    assert boot.(60) == []
    assert [text] = boot.(120)
    assert text =~ "Ontic started 3 times in 10 minutes, and no update did it: "

    # It goes on for longer than an hour and stays one report.
    for at <- 180..5_400//300, do: boot.(at)
    for at <- 5_460..5_520//30, do: assert(length(boot.(at)) == 1)

    # A new one after a quiet hour is a second report.
    assert length(boot.(12_720)) == 1
    assert length(boot.(12_780)) == 1
    assert length(boot.(12_840)) == 2

    put_env(Ontic.Paths, Keyword.put(Ontic.Env.get(Ontic.Paths, []), :state, dir))
    assert Recovery.with_restarts("Go on.") == "Go on."
    for i <- 1..2, do: Health.record_boot(boot_id: "now-#{i}", build: "#{i}")
    text = Recovery.with_restarts("Go on.")
    assert text == "Go on. Ontic restarted 2 times in the last hour."
    Health.record_boot(boot_id: "now-3", build: "3")
    assert Recovery.with_restarts(text) == "Go on. Ontic restarted 3 times in the last hour."
  end

  @tag spec: "ontic.runtime.session.req.recovery_report"
  test "a session whose harness fails right after the restart gets one fresh start", %{
    seeded: s,
    log: log
  } do
    put_env(Recovery, ready: true)
    row = s.pm |> row!(%{}) |> mid_turn!("h-lost")
    Report.begin([row])
    Records.end_row!(row, :crashed, DateTime.utc_now())

    Report.watch(settle_ms: 0, limit_ms: 5_000)

    assert [%{"resume" => nil}] = FakeHarness.starts(log)
    assert [%{"text" => text}] = FakeHarness.prompts(log)
    assert text =~ "<ontic-context>"
    assert text =~ Recovery.continue_line()
    assert %{worked: 1, going: 1, stopped: 0} = Report.status()
  end

  @tag spec: "ontic.runtime.session.req.recovery"
  @tag spec: "ontic.runtime.session.req.inbox_survives_restart"
  test "a login marked anew keeps the session, and a new one takes the waiting messages", %{
    log: log
  } do
    %{agent: env_pm} = env_pm!()
    login = {:claude, "personal"}
    row = env_pm |> row!(%{domain: :personal}) |> mid_turn!("h-marked")
    {:ok, _} = Inbox.put(row.id, %{message_id: "m-1", by: :owner, text: "And the hedge"})
    {:ok, _} = Domains.set_profile_domain(:owner, login, :work)

    assert [{_, :resumed}] = Recovery.boot()
    assert eventually(fn -> length(FakeHarness.prompts(log)) == 2 end)
    assert [%{"resume" => "h-marked"}] = FakeHarness.starts(log)
    await_idle(row.id)

    put_env(FakeHarness, resumable: false)
    :ok = Runtime.end_session(row.id, :host_restarted)
    assert eventually(fn -> ended(row.id) == {:ended, :host_restarted} end)
    {:ok, _} = Inbox.put(row.id, %{message_id: "m-2", by: :owner, text: "And the pond"})

    {:ok, id} = Runtime.start_session(env_pm)
    assert id != row.id
    assert eventually(fn -> List.last(FakeHarness.prompts(log))["text"] =~ "And the pond" end)
  end

  for {from, to} <- [personal: :work, work: :personal], state <- [:mid_turn, :idle] do
    @tag spec: "ontic.runtime.session.req.recovery"
    test "a login marked #{to} after #{from} keeps the conversation of a session that was #{state}",
         %{log: log} do
      %{agent: env_pm} = env_pm!()
      login = {:claude, "personal"}
      {:ok, _} = Domains.set_profile_domain(:owner, login, unquote(from))
      row = row!(env_pm, %{domain: unquote(from)})

      row =
        if unquote(state) == :mid_turn do
          mid_turn!(row, "h-kept")
        else
          Repo.update_all(from(s in Session, where: s.id == ^row.id),
            set: [harness_session_id: "h-kept", pointer: %{"id" => "h-kept"}]
          )

          idle_since!(row, DateTime.utc_now())
        end

      {:ok, _} = Domains.set_profile_domain(:owner, login, unquote(to))
      Recovery.boot()

      # An idle session starts nothing at boot. The owner's next message opens it.
      if unquote(state) == :idle do
        assert FakeHarness.starts(log) == []
        assert {:ok, id} = Runtime.start_session(env_pm)
        assert id == row.id
        :ok = Runtime.send_message(id, "m-next", "Go on")
      end

      assert eventually(fn -> length(FakeHarness.prompts(log)) == 1 end)
      assert [%{"resume" => "h-kept"}] = FakeHarness.starts(log)
      await_idle(row.id)
    end
  end

  defp await_idle(id),
    do: assert(eventually(fn -> Repo.get!(Session, id).status == :idle end))

  @tag spec: "ontic.runtime.session.req.inbox_survives_restart"
  @tag spec: "ontic.runtime.session.scenario.inbox_survives_restart"
  @tag spec: "ontic.runtime.session.req.seq_strictly_increases"
  @tag spec: "ontic.runtime.session.scenario.seq_continues_after_resume"
  test "a resumed session gets its waiting rows once, in order, and its seqs go on", %{
    seeded: s,
    log: log
  } do
    s1 = s.pm |> row!(%{cwd: Ontic.Paths.workdir("triage")}) |> mid_turn!("h-9")
    Repo.update_all(from(x in Session, where: x.id == ^s1.id), set: [last_seq: 212])

    {:ok, delivered} = Inbox.put(s1.id, %{message_id: "m-12", by: :owner, text: "done already"})
    :ok = Inbox.delivered!(delivered.id)
    {:ok, _} = Inbox.system(s1.id, "Hold h-31 approved. Run it now.", "hold decision")

    assert [%{by: :system, text: "[Ontic: hold decision]\n\nHold h-31 approved. Run it now."}] =
             s1.id |> Inbox.waiting() |> Enum.map(&Inbox.Row.message/1)

    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(s1.id))

    assert [{_, :resumed}] =
             Recovery.run([Repo.reload!(s1)], &Runtime.start_session(&1.agent_id, resume: &1))

    seqs =
      for _ <- 1..3 do
        assert_receive {:session, _, {:event, %{seq: seq}}}, 5_000
        seq
      end

    assert seqs == [213, 214, 215]
    assert eventually(fn -> length(FakeHarness.prompts(log)) == 2 end)

    assert Enum.map(FakeHarness.prompts(log), & &1["text"]) == [
             "[Ontic: hold decision]\n\nHold h-31 approved. Run it now.",
             "[Ontic: recovery]\n\n" <> Recovery.continue_line()
           ]

    assert [%{"resume" => "h-9"}] = FakeHarness.starts(log)
    await_status(s1.id, :idle)
    assert Inbox.waiting(s1.id) == []

    assert Repo.all(from r in Inbox.Row, where: r.session_id == ^s1.id and not is_nil(r.text)) ==
             []
  end

  @tag spec: "ontic.deploy.req.ship_receipt"
  @tag spec: "ontic.runtime.session.req.recovery"
  test "Recovery holds a deploying chat session until its attempt finishes, blocks early starts, queues peer messages, and delivers one deploy receipt",
       %{seeded: s} do
    dir = Ontic.TestTmp.dir!("recovery-ship-hold")
    state_dir = Path.join(dir, "state")
    ship_dir = Path.join(state_dir, "ship")
    File.mkdir_p!(Path.join(ship_dir, "attempts"))
    put_env(Ontic.Paths, Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :state, state_dir))

    on_exit(fn -> Ontic.Ops.ShipReceipt.reset_for_test() end)

    row = s.pm |> row!(%{}) |> mid_turn!("h-deploy-1")
    deploy_id = Ecto.UUID.generate()
    attempt_dir = Path.join([ship_dir, "attempts", deploy_id])
    File.mkdir_p!(attempt_dir)
    state_path = Path.join(attempt_dir, "state.json")

    pending = %{
      "version" => 1,
      "deploy_id" => deploy_id,
      "mode" => "ship",
      "phase" => "verifying",
      "controller_managed" => true,
      "instance_id" => Ontic.Instances.Config.get(:id),
      "source_boot_id" => "boot-old",
      "caller_session" => row.id,
      "caller_turn_seq" => 1,
      "release" => "8b41d2f",
      "target_sha" => "8b41d2f000000000000000000000000000000000",
      "target_short_sha" => "8b41d2f",
      "prev_release" => "3c9e1a7",
      "prev_sha" => "3c9e1a7",
      "started_at" => "2026-12-04T09:05:00Z",
      "deadline_at" => "2026-12-04T09:25:00Z"
    }

    File.write!(state_path, Jason.encode!(pending))
    File.chmod!(state_path, 0o600)

    test_pid = self()

    ship_opts = [
      ship_dir: ship_dir,
      poll_ms: 25,
      job_alive?: fn _ -> false end,
      serving_sha: "8b41d2f",
      resumable?: fn _ -> true end,
      on_resolved: fn sid, outcome -> send(test_pid, {:ship_resolved, sid, outcome}) end
    ]

    assert [{row_id, :awaiting_deploy}] =
             Recovery.run([row], recorder(), now: @now, ship_opts: ship_opts)

    assert row_id == row.id

    # The watchdog may need longer than the old three-poll grace period.
    for _ <- 1..4, do: send(Ontic.Ops.ShipReceipt, {:poll, {:chat, s.pm.id}})
    _ = :sys.get_state(Ontic.Ops.ShipReceipt)
    assert Ontic.Ops.ShipReceipt.held?({:chat, s.pm.id})
    refute_receive {:launched, _, _}, 50

    # Competing start_session is refused calmly while held
    assert {:error, :deploy_verifying} = Runtime.start_session(s.pm)

    # Peer/system message while held queues into the held session row instead of failing or starting another
    # and brings a settled chat back
    {:ok, _settled} = Ontic.Agents.settle(s.pm)
    assert :ok = Runtime.send_system(row.id, "Queued while verifying", "hold decision")
    assert Repo.reload!(s.pm).settled_at == nil

    # Transition state.json to finished/verified
    verified =
      Map.merge(pending, %{
        "phase" => "finished",
        "outcome" => "verified",
        "code" => 0,
        "running_sha" => "8b41d2f",
        "verified_pid" => 41_877,
        "protocol_canary" => "ok",
        "tailnet_smoke" => "passed",
        "finished_at" => "2026-12-04T09:10:05Z"
      })

    File.write!(state_path, Jason.encode!(verified))

    assert_receive {:ship_resolved, ^row_id, :resumed}, 2_000
    assert_receive {:launched, ^row_id, "h-deploy-1"}, 2_000
    refute Ontic.Ops.ShipReceipt.held?({:chat, s.pm.id})

    waiting = Inbox.waiting(row.id)
    assert Enum.any?(waiting, &(&1.via == "hold decision"))
    assert Enum.any?(waiting, &(&1.message_id == "ship-" <> deploy_id and &1.via == "deploy"))
  end

  # The app stops: each session gets the supervisor's shutdown, and the next
  # boot recovers the rows that stayed live.
  defp restart!(ids) do
    for id <- ids do
      pid = Runtime.whereis(id)
      ref = Process.monitor(pid)
      :ok = DynamicSupervisor.terminate_child(Ontic.Runtime.SessionSupervisor, pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000
    end

    Recovery.boot()
  end

  @tag spec: "ontic.platform.stop_in_seconds"
  test "a stop lets an agent save its last turn, and the next start resumes that conversation", %{
    seeded: s,
    log: log
  } do
    id = start!(s.pm)
    :ok = Runtime.send_system(id, "!slow_term 2000\n!hang", "test")
    assert eventually(fn -> length(FakeHarness.prompts(log)) == 1 end)
    assert eventually(fn -> Repo.get!(Session, id).harness_session_id != nil end)
    conversation = Repo.get!(Session, id).harness_session_id

    pid = Runtime.whereis(id)
    :ok = DynamicSupervisor.terminate_child(Ontic.Runtime.SessionSupervisor, pid)
    assert FakeHarness.entries(log, "saved") == []
    :ok = Ontic.Ops.LastChildren.stop()

    assert [%{"turn" => 1, "script" => "!slow_term 2000\n!hang"}] =
             FakeHarness.entries(log, "saved")

    assert [{^id, :resumed}] = Recovery.boot()
    assert eventually(fn -> length(FakeHarness.starts(log)) == 2 end)
    assert List.last(FakeHarness.starts(log))["resume"] == conversation
  end

  defp told(log, id),
    do:
      for(
        p <- FakeHarness.prompts(log),
        p["session"] == id,
        p["text"] =~ "[Ontic: recovery]",
        do: p["text"]
      )

  @tag spec: "ontic.runtime.session.req.recovery"
  test "an agent hears once which background work a restart cut after its turn had ended", %{
    seeded: s,
    log: log
  } do
    state = Ontic.TestTmp.dir!("background")
    put_env(Ontic.Paths, Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :state, state))

    busy = start!(s.pm)

    done =
      start!(s.worker, kind: :worker, ticket_ref: "REC-BG-1", worktree: Ontic.TestTmp.dir!("bg"))

    :ok =
      Runtime.send_system(busy, "!job_started j1 local_bash\n!job_started j2 local_bash", "test")

    :ok = Runtime.send_system(done, "!job_started j3 local_bash\n!job_done j3", "test")
    assert eventually(fn -> Enum.all?([busy, done], &(Runtime.info(&1).turn_seq == 1)) end)
    assert eventually(fn -> Enum.all?([busy, done], &(Runtime.info(&1).status == :idle)) end)

    restart!([busy, done])
    assert eventually(fn -> length(told(log, busy)) == 1 end)
    assert [text] = told(log, busy)
    assert text =~ "still ran in the background"
    assert text =~ "2 background commands"
    assert told(log, done) == []

    # The next restart has nothing to tell.
    assert eventually(fn -> Runtime.info(busy).status == :idle end)
    restart!([busy])
    assert length(told(log, busy)) == 1
  end

  @tag spec: "ontic.runtime.session.req.recovery"
  test "a cut turn's continue line also names the background work that was cut", %{
    seeded: s,
    log: log
  } do
    state = Ontic.TestTmp.dir!("background-turn")
    put_env(Ontic.Paths, Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :state, state))
    id = start!(s.pm)
    :ok = Runtime.send_system(id, "!job_started j1 local_bash\n!hang", "test")
    assert eventually(fn -> Runtime.info(id).status == :running end)
    assert eventually(fn -> map_size(:sys.get_state(Runtime.whereis(id)).core.jobs) == 1 end)

    restart!([id])
    assert eventually(fn -> length(told(log, id)) == 1 end)
    assert [text] = told(log, id)
    assert text =~ Recovery.continue_line()
    assert text =~ "a background command"
  end

  test "#7.2 idle or starting chat/worker with waiting inbox rows relaunches instead of idling out",
       %{seeded: s} do
    put_env(Ontic.Runtime.Session, idle_ms: 1_800_000)

    stale_chat =
      s.pm
      |> row!(%{harness_session_id: "h-idle-wait", pointer: %{"id" => "h-idle-wait"}})
      |> idle_since!(~U[2026-12-04 08:00:00.000000Z])

    {:ok, _} = Inbox.put(stale_chat.id, %{by: :owner, message_id: "wait-1", text: "Deliver me"})

    starting_worker =
      s.worker
      |> row!(%{
        kind: :worker,
        ticket_ref: "REC-WAIT-1",
        status: :starting,
        harness_session_id: "h-w-wait",
        pointer: %{"id" => "h-w-wait"}
      })

    {:ok, _} =
      Inbox.put(starting_worker.id, %{
        by: :system,
        from: %{via: "kickoff"},
        message_id: "wait-w1",
        text: "Start work"
      })

    outcomes = Recovery.run([stale_chat, starting_worker], recorder(), now: @now) |> Map.new()
    assert outcomes == %{stale_chat.id => :resumed, starting_worker.id => :resumed}
    assert_received {:launched, chat_id, "h-idle-wait"}
    assert chat_id == stale_chat.id
    assert_received {:launched, worker_id, "h-w-wait"}
    assert worker_id == starting_worker.id
  end

  test "#7.2 / F4 continue_turn deduplicates recovery notices and preserves watch metadata", %{
    seeded: s
  } do
    row = s.pm |> row!(%{}) |> mid_turn!("h-watch-rec")

    {:ok, watch} =
      Ontic.Watches.create(row, %{
        "kind" => "timer",
        "label" => "Check deploy",
        "delay_seconds" => 600
      })

    watch_id = watch.id

    Repo.update_all(
      from(t in Turn, where: t.session_id == ^row.id and t.seq == 1),
      set: [watch_id: watch_id, watch_run: 3, via: "watches"]
    )

    # First restart queues one recovery notice with watch metadata.
    assert [{row_id, :resumed}] = Recovery.run([row], recorder(), now: @now)
    assert row_id == row.id

    assert [%{via: "recovery", attachments: %{"watch_id" => ^watch_id, "watch_run" => 3}}] =
             Inbox.waiting(row.id)

    # Simulate a second rapid restart mid-turn before the recovery prompt was delivered.
    Repo.insert!(%Turn{
      session_id: row.id,
      seq: 2,
      by: :system,
      via: "recovery",
      started_at: @now
    })

    assert [{^row_id, :resumed}] = Recovery.run([Repo.reload!(row)], recorder(), now: @now)
    # Still only ONE undelivered recovery row — never stacked duplicates.
    assert [%{via: "recovery"}] = Inbox.waiting(row.id)
  end

  test "#7.5 Recovery child_spec is :transient and isolate?: true isolates per-session failures",
       %{
         seeded: s
       } do
    assert %{restart: :transient} = Recovery.child_spec([])

    good = s.pm |> row!(%{}) |> mid_turn!("h-good")

    bad =
      s.chief
      |> row!(%{profile: "personal", domain: :personal, project_id: nil})
      |> mid_turn!("h-bad")

    launcher = fn row ->
      if row.id == bad.id, do: raise("boom"), else: {:ok, row.id}
    end

    outcomes = Recovery.run([bad, good], launcher, now: @now, isolate?: true) |> Map.new()
    assert outcomes[bad.id] == :error
    assert ended(bad.id) == {:ended, :host_restarted}
    assert Report.why(bad.id) == "Ontic failed while it started the agent again."
    assert outcomes[good.id] == :resumed
  end
end
