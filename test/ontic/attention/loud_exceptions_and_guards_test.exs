defmodule Ontic.Attention.LoudExceptionsAndGuardsTest do
  use Ontic.DataCase, async: true

  @moduletag :attention

  alias Ontic.{Agents, Attention, Projects, Repo, Schedules, Tools}
  alias Ontic.Agents.Presence
  alias Ontic.Fleet.{RemoteNotify, Store}
  alias Ontic.PrWatcher.Watch, as: PrWatch
  alias Ontic.Schedules.Run
  alias Ontic.ToolsHelpers
  alias Ontic.Watches.Watch
  alias Ontic.Workers.{Commitment, Proposal, Worker}

  defp fresh_pm! do
    u = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(:owner, %{
        name: "Guard #{u}",
        slug: "guard-#{u}",
        domain: :work
      })

    {:ok, pm} = Ontic.Projects.Lead.ensure(:owner, project)
    {Repo.reload!(project), pm}
  end

  @tag spec: "ontic.attention.quota_per_thread"
  test "a turn that ended early goes by its thread, and by its agent in the agent's own chat" do
    {project, pm} = fresh_pm!()

    ended = fn reason, title ->
      thread_id =
        if title do
          {:ok, thread} = Ontic.Threads.create(project, %{title: title}, by: :owner)
          thread.id
        end

      ToolsHelpers.session!(pm, %{
        thread_id: thread_id,
        status: :ended,
        end_reason: reason,
        ended_at: DateTime.utc_now()
      }).id
    end

    quota = ended.(:quota, "Late parcels")
    crashed = ended.(:crashed, "Refund mails")
    own = ended.(:crashed, nil)

    rows = Attention.state(cards: [], agents: false, fleet: false).rows
    row = fn id -> Enum.find(rows, &(&1.data[:session] && &1.data.session.id == id)) end

    assert %{title: "Late parcels: quota ran out", data: %{path: "/chat/" <> _}} = row.(quota)
    assert row.(crashed).title == "Refund mails: crashed"
    assert row.(own).title == pm.name <> " crashed"
  end

  @tag spec: "ontic.attention.held_up_first"
  test "a decision comes first once its agent stopped for it, and not while the agent goes on" do
    {project, pm} = fresh_pm!()
    long_ago = DateTime.add(DateTime.utc_now(), -3600)

    # Each asked in the first turn of a thread of its own.
    ask = fn title, attrs, ended_at ->
      {:ok, thread} = Ontic.Threads.create(project, %{title: title}, by: :owner)
      session = ToolsHelpers.session!(pm, Map.merge(%{thread_id: thread.id, turn: 0}, attrs))
      turn!(session, 1, long_ago, ended_at)

      {:ok, hold} =
        Ontic.Holds.open_decision_ask(
          %{agent_id: pm.id, session_id: session.id, project_id: project.id, turn: 1},
          %{topic: title, question: title <> "?", options: [%{"label" => "Yes"}]}
        )

      {session, hold.ref}
    end

    now = DateTime.utc_now()
    {_, busy} = ask.("Still at work", %{status: :running}, nil)
    {_, stopped} = ask.("Stopped for it", %{status: :ended, end_reason: :idle}, now)
    {_, broken} = ask.("Broke off", %{status: :ended, end_reason: :crashed}, now)
    {later, moved} = ask.("Went on", %{status: :idle}, now)
    turn!(later, 2, DateTime.add(DateTime.utc_now(), 5), nil)

    rows = Attention.state(cards: [], agents: false, fleet: false).rows
    shelf = fn ref -> Enum.find(rows, &(&1.data[:hold] && &1.data.hold.ref == ref)).shelf end

    assert shelf.(stopped) == :agents
    assert Enum.map([busy, broken, moved], shelf) == [nil, nil, nil]
    assert hd(rows).data.hold.ref == stopped

    # Four days on it is a forgotten one, and an ask that holds a turn still stands first.
    limit = %{"setting" => "helper_cap", "label" => "helpers", "running" => 0}
    limit = Map.merge(limit, %{"needed" => 2, "limit" => 1})
    {:ok, %{hold: held}} = Ontic.Holds.open_limit(later, "helpers.council", limit, "digest")

    later_rows =
      Attention.state(
        cards: [],
        agents: false,
        fleet: false,
        now: DateTime.add(DateTime.utc_now(), 4, :day)
      ).rows

    assert [%{shelf: :agents, data: %{hold: %{ref: ^held}}} | rest] = later_rows
    assert Enum.all?(rest, &(&1.shelf == nil))
  end

  defp turn!(session, seq, started_at, ended_at) do
    Repo.insert!(%Ontic.Sessions.Turn{
      session_id: session.id,
      seq: seq,
      by: :owner,
      project_id: session.project_id,
      started_at: started_at,
      ended_at: ended_at
    })
  end

  test "Attention.state/1 surfaces all loud exceptions and ack handles stuck_session" do
    {project, pm} = fresh_pm!()
    now = DateTime.utc_now()

    # 1. Non-quota stuck chat session (crashed)
    crashed =
      ToolsHelpers.session!(pm, %{
        status: :ended,
        end_reason: :crashed,
        ended_at: now
      })

    # 2. A watch held by the daily limit
    held_watch =
      Repo.insert!(%Watch{
        project_id: project.id,
        domain: :work,
        kind: :interval,
        status: :active,
        held: :budget,
        target_type: :agent,
        target_id: pm.id,
        created_by_agent_id: pm.id,
        label: "Check Jira queue",
        interval_seconds: 300,
        next_run_at: DateTime.add(now, 300)
      })

    # 3. Failed routine (enabled schedule whose latest run failed)
    {:ok, schedule} =
      Schedules.create(%{
        "name" => "Morning Cedar sweep",
        "prompt" => "Check Jira",
        "agent_id" => pm.id,
        "cron" => "0 9 * * *"
      })

    Repo.insert!(%Run{
      schedule_id: schedule.id,
      scheduled_for: now,
      trigger: :scheduled,
      status: :failed,
      message_id: "sched-run-fail-1",
      started_at: now,
      finished_at: now,
      error: "Profile rate limited"
    })

    # 4. Errored PR watch
    errored_pr =
      Repo.insert!(%PrWatch{
        repo_slug: "northwind/cedar",
        pr_number: 512,
        domain: :work,
        target_kind: :agent,
        target_ref: pm.id,
        status: :errored,
        error: "SSO authorization required",
        expires_at: DateTime.add(now, 3600)
      })

    # 5. Open PM proposal
    proposal =
      Repo.insert!(%Proposal{
        project_id: project.id,
        lead_id: pm.id,
        session_id: crashed.id,
        turn: 1,
        source: "/chat/#{pm.slug}",
        board: "/tmp/board",
        ticket: "atl-99",
        fingerprint: <<1, 2, 3>>,
        revision: 0,
        title: "Repair webhook retry",
        outcome: "Ship webhook retry fix"
      })

    # 6. Failed ticket commitment
    failed_commit =
      Repo.insert!(%Commitment{
        project_id: project.id,
        owner_id: pm.id,
        board: "/tmp/board",
        ticket: "atl-88",
        revision: 1,
        instruction: "accept",
        outcome: "Fix flaky spec",
        source: "/chat/#{pm.slug}",
        request_id: "req-#{System.unique_integer([:positive])}",
        quote: "Start atl-88",
        approved: true,
        failure: "PM delivery failed"
      })

    state = Attention.state(cards: [], agents: false, fleet: false)

    assert Enum.any?(state.stuck_sessions, &(&1.data.session.id == crashed.id))

    assert Enum.any?(
             state.paused_watches,
             &(&1.data.watch.id == held_watch.id)
           )

    assert Enum.any?(state.failed_routines, &(&1.data.schedule.id == schedule.id))
    assert Enum.any?(state.errored_pr_watches, &(&1.data.pr_watch.id == errored_pr.id))
    assert Enum.any?(state.pm_proposals, &(&1.data.proposal.id == proposal.id))
    assert Enum.any?(state.failed_commitments, &(&1.data.commitment.id == failed_commit.id))

    # Each also appears in unified state.rows.
    row_kinds = MapSet.new(state.rows, & &1.kind)

    for kind <- [
          :stuck_session,
          :paused_watch,
          :failed_routine,
          :pm_proposal,
          :failed_commitment
        ] do
      assert MapSet.member?(row_kinds, kind), "expected #{kind} in state.rows"
    end

    # Nothing on Home repairs a watch, so it only tells of it.
    assert Enum.any?(state.notes, &(&1.kind == :errored_pr_watch))

    # Ack settles stuck_session cleanly.
    stuck_row = Enum.find(state.stuck_sessions, &(&1.data.session.id == crashed.id))
    assert {:ok, _} = Attention.ack(stuck_row)
    after_state = Attention.state(cards: [], agents: false, fleet: false)
    refute Enum.any?(after_state.stuck_sessions, &(&1.data.session.id == crashed.id))
  end

  @tag spec: "ontic.attention.quota_per_thread"
  test "a stuck chat the owner dismissed leaves Home until a later end" do
    {project, pm} = fresh_pm!()
    {:ok, thread} = Ontic.Threads.create(project, %{title: "Night import"})
    ended = DateTime.add(DateTime.utc_now(), -60)
    stuck = %{status: :ended, end_reason: :crashed, ended_at: ended}
    own = ToolsHelpers.session!(pm, stuck)
    quota = Map.merge(stuck, %{end_reason: :quota, thread_id: thread.id})
    in_thread = ToolsHelpers.session!(pm, quota)

    waiting = fn ->
      state = Attention.state(cards: [], agents: false, fleet: false)
      for %{data: %{session: %{id: id}}} <- state.rows, id in [own.id, in_thread.id], do: id
    end

    assert Enum.sort(waiting.()) == Enum.sort([own.id, in_thread.id])

    {:ok, thread} = Ontic.Threads.settle(thread)
    assert waiting.() == [own.id]
    {:ok, pm} = Agents.settle(pm)
    assert waiting.() == []

    {:ok, _pm} = Agents.unsettle(pm)
    assert waiting.() == [own.id]

    # A settle that is not the owner's hides no crash.
    {:ok, thread} = Ontic.Threads.unsettle(thread)
    {:ok, _thread} = Ontic.Threads.settle_quietly(thread)
    assert Enum.sort(waiting.()) == Enum.sort([own.id, in_thread.id])
  end

  test "Presence keeps idle PM working with delegation metadata when notify: true local or remote workers are active" do
    {project, pm} = fresh_pm!()
    pm_session = ToolsHelpers.session!(pm, %{status: :idle})
    worker_agent = Agents.get("worker")

    ws =
      ToolsHelpers.session!(worker_agent, %{
        kind: :worker,
        ticket_ref: "atl-77",
        project_id: project.id,
        parent_session_id: pm_session.id,
        status: :running
      })

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Insert delegated worker", fn _ ->
        {:ok,
         Repo.insert!(%Worker{
           ticket_ref: "atl-77",
           title: "Fix GraphQL timeout",
           board: "/tmp/board",
           repo: "/tmp/board",
           project_id: project.id,
           status: :started,
           stage: :working,
           session_id: ws.id,
           started_by_agent_id: pm.id,
           started_by_session_id: pm_session.id,
           notify_starter: true
         })}
      end)

    {:ok, _} = RemoteNotify.register("annex", "work-11", pm_session, "running")

    threads = Presence.threads(Agents.list())
    pm_row = Enum.find(threads, &(&1.key == {:chat, pm.id}))
    assert pm_row.presence == :working
    assert pm_row.awaiting_workers? == true
    assert pm_row.delegated_count == 2

    assert Enum.any?(
             pm_row.delegated_workers,
             &(&1.ticket_ref == "atl-77" and is_nil(&1.remote_peer))
           )

    assert Enum.any?(
             pm_row.delegated_workers,
             &(&1.ticket_ref == "work-11" and &1.remote_peer == "annex")
           )

    # Home presence_rows carries delegation counts too.
    home_row = Attention.presence_rows(threads) |> Enum.find(&(&1.slug == pm.slug))
    assert home_row.delegated_count == 2
    assert home_row.awaiting_workers? == true
  end

  test "status.instances returns domain-filtered Fleet peers without exposing personal machines or ssh targets to work sessions" do
    {_project, work_pm} = fresh_pm!()
    work_session = ToolsHelpers.session!(work_pm, %{status: :idle, domain: :work})
    chief = Agents.get("chief-of-staff")
    personal_session = ToolsHelpers.session!(chief, %{status: :idle, domain: :personal})

    now = DateTime.utc_now()

    Store.replace([
      %{
        name: "annex",
        ssh_target: "me@annex",
        remote_port: 4849,
        ssh_key_path: "/secret/key",
        allowed_domains: [:work],
        enabled: true,
        status: :online,
        last_seen_at: now
      },
      %{
        name: "sparebox",
        ssh_target: "me@sparebox",
        remote_port: 4849,
        ssh_key_path: nil,
        allowed_domains: [:personal],
        enabled: true,
        status: :online,
        last_seen_at: now
      },
      %{
        name: "minibox",
        ssh_target: "me@mini",
        remote_port: 4849,
        ssh_key_path: nil,
        allowed_domains: [:work, :personal],
        enabled: true,
        status: :offline,
        last_seen_at: nil
      },
      %{
        name: "disabled-box",
        ssh_target: "me@disabled",
        remote_port: 4849,
        ssh_key_path: nil,
        allowed_domains: [:work],
        enabled: false,
        status: :offline,
        last_seen_at: nil
      }
    ])

    # Work PM sees self (work only), annex (online), minibox (masked to ["work"]), NEVER sparebox or disabled-box.
    assert {:ok, %{self: self_name, instances: work_rows}} =
             Tools.call(ToolsHelpers.ctx(work_session), "status.instances", %{})

    work_names = Enum.map(work_rows, & &1.name)
    assert self_name in work_names
    assert "annex" in work_names
    assert "minibox" in work_names
    refute "sparebox" in work_names
    refute "disabled-box" in work_names

    annex = Enum.find(work_rows, &(&1.name == "annex"))
    assert annex.online == true
    assert annex.status == "online"
    assert annex.allowed_domains == ["work"]
    refute Map.has_key?(annex, :ssh_target)
    refute Map.has_key?(annex, :ssh_key_path)

    mini = Enum.find(work_rows, &(&1.name == "minibox"))
    assert mini.online == false
    assert mini.allowed_domains == ["work"]

    # Personal caller sees sparebox and full allowed_domains on minibox.
    assert {:ok, %{instances: personal_rows}} =
             Tools.call(ToolsHelpers.ctx(personal_session), "status.instances", %{})

    personal_names = Enum.map(personal_rows, & &1.name)
    assert "annex" in personal_names
    assert "sparebox" in personal_names
    assert "minibox" in personal_names
    refute "disabled-box" in personal_names

    mini_personal = Enum.find(personal_rows, &(&1.name == "minibox"))
    assert Enum.sort(mini_personal.allowed_domains) == ["personal", "work"]
  end
end
