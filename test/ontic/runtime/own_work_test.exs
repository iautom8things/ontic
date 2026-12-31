defmodule Ontic.Runtime.OwnWorkTest do
  # What each program runs by itself, from real recordings (one run each, a
  # cheap model) through the harness module, the session core and the page's
  # state: workflows, background commands, monitors, timers and loops.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Ontic.Harness.{Antigravity, Claude, Codex}
  alias Ontic.Runtime.Launch
  alias Ontic.Runtime.Session.Core
  alias OnticWeb.OwnWorkComponents
  alias OnticWeb.ThreadLive.{Entries, RemoteActivity}

  @moduletag :runtime

  defmodule AskNobody do
    def evaluate(_request, _ctx), do: :allow
  end

  @fixtures Path.expand("../../fixtures", __DIR__)
  @start ~U[2026-12-27 12:14:14Z]

  setup do: Ontic.TestEnv.mark_async()

  defp harness(module \\ Claude, key \\ :claude) do
    {_lines, state} =
      module.handshake(%Launch{
        session_id: "0193f1c2-7a4e-7b10-9c3d-5e6f7a8b9c0d",
        harness: key,
        executable: "/shims/#{key}",
        argv: [],
        env: [],
        cwd: "/tmp/ontic-work",
        profile: "work",
        profile_home: "/tmp/claude-work",
        permission: :run_free,
        mcpd_mounts: []
      })

    state
  end

  defp recording(program, name) do
    @fixtures
    |> Path.join("#{program}/probe_own_#{name}.jsonl")
    |> File.stream!()
    |> Enum.map(&Jason.decode!/1)
  end

  defp acc(harness) do
    prompt = %{id: "row-1", message_id: "m-1", by: :owner, text: "go"}
    {core, _} = Core.handle(Core.new(id: "s1"), {:started, @start})
    {core, _} = Core.handle(core, {:message, prompt, @start})
    %{harness: harness, core: core, page: Entries.open_turn(Entries.new()), runs: %{}}
  end

  # The recording up to `until` seconds: the core and the page's state, with
  # each finished turn's run.
  defp replay(name, until \\ 1_000) do
    "claude"
    |> recording(name)
    |> Enum.take_while(&(&1["dt"] <= until))
    |> Enum.reduce(acc(harness()), fn
      %{"dir" => "in"} = record, acc -> line(Claude, record, acc)
      %{"msg" => %{"type" => "user"}}, acc -> elem(prompt(Claude, acc), 0)
      _init, acc -> acc
    end)
  end

  # Codex's recording from its prompt on. Its thread is open by then.
  defp replay_codex(name, until \\ 1_000) do
    records = recording("codex", name)
    at = Enum.find_index(records, &match?(%{"msg" => %{"method" => "turn/start"}}, &1))
    thread = Enum.at(records, at)["msg"]["params"]["threadId"]

    state = %{
      harness(Codex, :codex)
      | phase: :ready,
        thread: thread,
        skills_ready?: true,
        requests: %{}
    }

    {acc, _id} = prompt(Codex, acc(state))

    records
    |> Enum.drop(at + 1)
    |> Enum.filter(&(&1["dir"] == "in" and is_map_key(&1["msg"], "method") and &1["dt"] <= until))
    |> Enum.reduce(acc, &line(Codex, &1, &2))
  end

  # agy's recording from its prompt on. The prompt's answer carries the
  # harness's own request id.
  defp replay_agy(name, until \\ 1_000) do
    records = recording("antigravity", name)
    at = Enum.find_index(records, &match?(%{"msg" => %{"method" => "session/prompt"}}, &1))
    %{"msg" => %{"id" => recorded, "params" => %{"sessionId" => acp_id}}} = Enum.at(records, at)

    state = %{
      harness(Antigravity, :antigravity)
      | phase: :ready,
        acp_id: acp_id,
        gate: AskNobody,
        pending: %{}
    }

    {acc, id} = prompt(Antigravity, acc(state))

    records
    |> Enum.drop(at + 1)
    |> Enum.filter(&(&1["dir"] == "in" and &1["dt"] <= until))
    |> Enum.map(fn
      %{"msg" => %{"id" => ^recorded, "result" => _}} = record -> put_in(record["msg"]["id"], id)
      record -> record
    end)
    |> Enum.reduce(acc, &line(Antigravity, &1, &2))
  end

  defp prompt(module, acc) do
    prompt = %{message_id: "m-1", text: "go", context: nil, turn_seq: 1}
    {:write, line, harness} = module.command({:prompt, prompt}, acc.harness)
    {%{acc | harness: harness}, line |> IO.iodata_to_binary() |> Jason.decode!() |> Map.get("id")}
  end

  defp line(module, %{"msg" => msg, "dt" => dt}, acc) do
    {events, _replies, harness} = module.handle_line(Jason.encode!(msg), acc.harness)
    now = DateTime.add(@start, round(dt * 1000), :millisecond)
    Enum.reduce(events, %{acc | harness: harness}, &event(&1, now, &2))
  end

  defp event(event, now, acc) do
    {core, effects} = Core.handle(acc.core, {:event, event, now})

    Enum.reduce(effects, %{acc | core: core}, fn
      {:broadcast, {:event, stamped}}, acc ->
        {page, changed} = Entries.step(acc.page, stamped)
        {settled, page} = Entries.take_settled(page)
        runs = for %{type: :run} = run <- changed, into: acc.runs, do: {run.id, run}

        runs =
          Enum.reduce(settled, runs, fn {id, item}, runs ->
            Map.update!(runs, id, &Entries.settle_run(&1, item))
          end)

        %{acc | page: page, runs: runs}

      _effect, acc ->
        acc
    end)
  end

  defp find(acc, id), do: Entries.find_work(acc.page, acc.runs, id)

  defp show(item, output \\ nil) do
    drawer = %{output: output, workflow: nil, truncated?: false}
    render_component(&OwnWorkComponents.body/1, item: item, drawer: drawer, href: &("?" <> &1))
  end

  @tag spec: "ontic.harness.claude.req.workflow_agents"
  test "a workflow goes on after its turn, and shows its phases, its agents and their answers" do
    running = replay("workflow", 12.8)
    assert running.core.turn == nil

    assert [%{kind: :workflow, status: :running, workflow: workflow}] =
             Entries.live_work(running.page)

    assert workflow.phases == ["Collect", "Judge"]

    assert [%{name: "count-a", status: :completed, answer: "a"}, %{status: :running}] =
             workflow.agents

    html = show(find(running, "wwf0d3fpe"))
    assert html =~ "Not started"
    assert html =~ "count-b"

    # A page that opens now reads the same from the session.
    snapshot =
      Entries.work_snapshot(%{
        work: Core.live_subagents(running.core),
        jobs: Core.live_jobs(running.core)
      })

    stored = [%{message_id: "u", role: :user, text: "go", tools: [], at: nil}]
    {_entries, page} = Entries.reattach(stored, [], nil, [], 0, snapshot)
    assert [%{workflow: ^workflow}] = Entries.live_work(page)

    done = replay("workflow")
    assert Entries.live_work(done.page) == []
    workflow = find(done, "wwf0d3fpe")
    assert workflow.status == :completed
    assert Enum.map(workflow.workflow.agents, & &1.answer) == ["a", "b", "ab"]

    # Each agent opens on its own and knows the way back.
    assert %{name: "judge", phase: "Judge", workflow_id: "wwf0d3fpe"} =
             find(done, "ac1e7e46c052be5d3")

    assert show(workflow) =~ "?ac1e7e46c052be5d3"
  end

  @tag spec: "ontic.web.threads.req.own_work"
  test "a page that opens after a workflow ended still lists it in its turn" do
    done = replay("workflow")

    call =
      for %{"msg" => %{"type" => "assistant", "message" => %{"content" => blocks}}} <-
            recording("claude", "workflow"),
          %{"type" => "tool_use", "name" => "Workflow"} = block <- blocks,
          do: block

    [%{"id" => call_id, "input" => input}] = Enum.uniq_by(call, & &1["id"])

    [output] =
      for %{"msg" => %{"type" => "user", "message" => %{"content" => [_ | _] = blocks}}} <-
            recording("claude", "workflow"),
          %{"tool_use_id" => ^call_id, "content" => content} <- blocks,
          do: if(is_binary(content), do: content, else: hd(content)["text"])

    tool = %{call_id: call_id, name: "Workflow", input: input, output: output}

    stored = [
      %{message_id: "u", role: :user, text: "go", tools: [], at: nil},
      %{message_id: "a", role: :assistant, text: "Started.", tools: [tool], at: nil}
    ]

    snapshot = Entries.work_snapshot(%{finished_work: Core.finished_subagents(done.core)})
    {entries, _page} = Entries.reattach(stored, [], nil, [], 0, snapshot)
    assert [%{subagents: [item]}] = for(%{type: :run} = run <- entries, do: run)
    assert %{kind: :workflow, status: :completed, duration_ms: ms} = item
    assert is_integer(ms)
    assert Enum.map(item.workflow.agents, & &1.answer) == ["a", "b", "ab"]
  end

  @tag spec: "ontic.web.threads.req.remote_activity"
  test "a turn read from a linked machine shows the same work" do
    over = fn run -> run |> RemoteActivity.run_json() |> Jason.encode!() |> Jason.decode!() end

    done = replay("workflow")
    [run | _] = Enum.filter(Map.values(done.runs), &(&1.subagents != []))
    [here] = run.subagents
    assert [there] = RemoteActivity.run(over.(run), "studio").subagents
    assert show(there) == show(here)
    assert OwnWorkComponents.facts(there) == OwnWorkComponents.facts(here)

    for {name, until} <- [{"background", 10}, {"timer", 100}, {"loop", 118}] do
      acc = replay(name, until)
      [run | _] = Map.values(acc.runs)
      run = Entries.with_live(run, acc.page, true)
      assert [%{status: :running} = here] = run.jobs
      assert [there] = RemoteActivity.run(over.(run), "studio").jobs
      assert {there.kind, there.next_at, there.rounds} == {here.kind, here.next_at, here.rounds}
      assert show(there, "tick 1") == show(here, "tick 1")
    end

    # Its strip holds agents and workflows, and it works while anything goes on.
    assert %{"works" => true, "work" => []} = RemoteActivity.beside(replay("background", 10).page)
    assert %{"works" => false} = RemoteActivity.beside(replay("timer", 100).page)

    assert %{"work" => [%{work_id: "wwf0d3fpe"}]} =
             RemoteActivity.beside(replay("workflow", 12.8).page)
  end

  @tag spec: "ontic.harness.claude.req.workflow_agents"
  test "a workflow's progress carries only what is new" do
    sizes =
      for {:work_updated, %{workflow: workflow}} <- events("workflow"),
          do: length(workflow.agents)

    assert sizes != []
    assert Enum.sum(sizes) < 12
  end

  defp events(name) do
    {events, _harness} =
      Enum.flat_map_reduce(recording("claude", name), harness(), fn record, harness ->
        case record do
          %{"dir" => "in", "msg" => msg} ->
            {events, _replies, harness} = Claude.handle_line(Jason.encode!(msg), harness)
            {events, harness}

          _out ->
            {[], harness}
        end
      end)

    events
  end

  @tag spec: "ontic.web.threads.req.own_work"
  test "a background command runs on after its turn and says how it ended" do
    running = replay("background", 10)
    assert running.core.turn == nil

    assert [%{kind: :command, status: :running, name: "Count to four"} = job] =
             Entries.live_jobs(running.page)

    # It lists in its turn, and in no strip.
    assert Entries.live_work(running.page) == []
    [run] = Map.values(running.runs)
    assert [%{work_id: id}] = Entries.with_live(run, running.page, true).jobs
    assert id == job.work_id

    # So it does on a page that opens now, from storage and the session.
    call = %{call_id: job.call_id, name: "Bash", input: %{"command" => "x"}, output: "started"}

    stored = [
      %{message_id: "u", role: :user, text: "go", tools: [], at: nil},
      %{message_id: "a", role: :assistant, text: "Started.", tools: [call], at: nil}
    ]

    snapshot = Entries.work_snapshot(%{jobs: Core.live_jobs(running.core)})
    {entries, page} = Entries.reattach(stored, [], nil, [], 0, snapshot)
    assert [%{jobs: [%{status: :running}]}] = for(%{type: :run} = run <- entries, do: run)
    assert [%{kind: :command}] = Entries.live_jobs(page)

    assert show(job, "tick 1") =~ "tick 1"
    assert show(job, "") =~ "Nothing printed yet."
    assert show(job) =~ "does not show its output to Ontic"

    done = replay("background")
    assert Entries.live_jobs(done.page) == []
    job = find(done, id)
    assert job.status == :completed
    assert job.duration_ms == 20_014
    assert job.summary =~ "exit code 0"
    assert [%{status: :completed}] = Core.finished_jobs(done.core)
  end

  @tag spec: "ontic.web.threads.req.own_work"
  test "a monitor reads as one while it watches, in the latest turn too" do
    running = replay("monitor", 20)

    assert [%{kind: :monitor, name: "Watch the ticks", command: "for i in" <> _}] =
             Entries.live_jobs(running.page)

    later = %{id: "run-later", type: :run, calls: []}
    assert [%{kind: :monitor}] = Entries.with_live(later, running.page, true).jobs
    assert [] = Entries.with_live(later, running.page, false).jobs
    assert Entries.live_jobs(replay("monitor").page) == []
  end

  @tag spec: "ontic.runtime.session.req.own_schedules"
  test "a timer shows when it rings, holds the session, and is done once it rang" do
    set = replay("timer", 100)
    assert [%{kind: :timer, next_at: at} = timer] = Entries.live_jobs(set.page)
    assert DateTime.compare(at, ~U[2026-12-27 12:16:00Z]) == :eq
    assert timer.name == "Say: the timer rang"
    assert Core.idle_hold?(%{set.core | crons: %{once: 0, recurring: 0}})
    assert OwnWorkComponents.state(timer) == {"quiet", "Set"}
    assert show(timer) =~ "What it asks the agent"

    # It only waits, so the thread is idle.
    refute Core.own_work?(set.core)

    rang = replay("timer")
    assert Entries.live_jobs(rang.page) == []
    assert %{status: :completed} = find(rang, timer.work_id)
  end

  @tag spec: "ontic.runtime.session.req.own_schedules"
  test "a loop stays on between its rounds and counts them" do
    loop = replay("loop", 118)

    assert [%{kind: :loop, every: "Every minute", rounds: 2} = item] =
             Entries.live_jobs(loop.page)

    assert DateTime.compare(item.next_at, item.last_at) == :gt
    assert OwnWorkComponents.state(item) == {"live", "On"}
    assert Core.own_work?(loop.core)
    assert "2 rounds" in OwnWorkComponents.facts(item)
  end

  @tag spec: "ontic.runtime.session.req.own_schedules"
  test "a loop the agent paces itself ends with the round that sets no next one" do
    loop = replay("wakeup")
    assert [%{kind: :loop, next_at: %DateTime{}} = item] = Entries.live_jobs(loop.page)

    now = DateTime.add(item.next_at, 2)
    acc = event({:turn_started, %{by: :agent}}, now, loop)
    assert [%{rounds: 1, next_at: nil}] = Entries.live_jobs(acc.page)

    acc = event({:turn_done, %{stop: :end_turn}}, DateTime.add(now, 3), acc)
    assert Entries.live_jobs(acc.page) == []
    assert [%{job_id: "wakeup", status: :completed}] = Core.finished_jobs(acc.core)
  end

  test "a command Claude moves to the background becomes work, and a watcher of its own does not" do
    harness = harness()

    started = %{
      "type" => "system",
      "subtype" => "task_started",
      "task_id" => "b1",
      "task_type" => "local_bash",
      "description" => "Run the tests"
    }

    quiet = Map.put(started, "is_backgrounded", false)
    assert {[], [], harness} = Claude.handle_line(Jason.encode!(quiet), harness)

    moved = %{
      "type" => "system",
      "subtype" => "task_updated",
      "task_id" => "b1",
      "patch" => %{"is_backgrounded" => true}
    }

    assert {[{:job_started, %{job_id: "b1", name: "Run the tests", shows: :command}}], [],
            harness} =
             Claude.handle_line(Jason.encode!(moved), harness)

    ambient = Map.merge(started, %{"task_id" => "b2", "ambient" => true})
    assert {[], [], _harness} = Claude.handle_line(Jason.encode!(ambient), harness)
  end

  describe "Codex" do
    @tag spec: "ontic.harness.codex.req.own_work"
    test "a command that outlives its turn runs on, never reads stopped, and settles in its turn" do
      running = replay_codex("background", 20)
      assert running.core.turn == nil
      assert Core.idle_hold?(running.core)

      assert [%{kind: :command, status: :running, command: command, work_id: id}] =
               Entries.live_jobs(running.page)

      assert command =~ "tick $i"
      [run] = Map.values(running.runs)
      assert [%{status: :running}] = run.calls
      assert {printed, false} = Core.job_output(running.core, id)
      assert printed =~ "tick 3"
      assert %{status: :running} = Core.call_detail(running.core, id)

      # What it prints goes to no page.
      refute inspect(running.page) =~ "tick 3\\n"

      done = replay_codex("background")
      assert Entries.live_jobs(done.page) == []
      [run] = Map.values(done.runs)
      assert [%{status: :completed}] = run.calls
      assert [%{status: :completed, summary: "Exit code 0", duration_ms: 29_857}] = run.jobs
      assert {"tick 1\n" <> _, false} = Core.job_output(done.core, id)
      assert %{status: :completed, output: "tick 1\n" <> _} = Core.call_detail(done.core, id)
    end

    @tag spec: "ontic.harness.codex.req.own_work"
    test "a turn that was stopped takes its command with it" do
      records = recording("codex", "background")
      start = Enum.find(records, &(&1["msg"]["method"] == "turn/started"))
      turn = put_in(start["msg"]["params"]["turn"]["status"], "interrupted")
      stopped = put_in(turn["msg"]["method"], "turn/completed")

      acc = line(Codex, stopped, replay_codex("background", 3))
      assert Entries.live_jobs(acc.page) == []
      [run] = Map.values(acc.runs)
      assert [%{status: :stopped}] = run.calls
    end

    @tag spec: "ontic.harness.codex.req.own_work"
    test "a goal is a loop: its own turns run like any other, count as rounds, and end it when met" do
      working = replay_codex("goal", 10)
      assert working.core.status == :running
      assert working.core.turn.seq == 3

      assert [%{kind: :loop, status: :running, rounds: 2, name: "Write files" <> _}] =
               Entries.live_jobs(working.page)

      done = replay_codex("goal")
      assert done.core.status == :idle
      assert Entries.live_jobs(done.page) == []

      assert [%{job_id: "goal", status: :completed, rounds: 3, tokens: 6417}] =
               Core.finished_jobs(done.core)

      # Each of its turns has its own Activity.
      assert map_size(done.runs) == 4
    end

    @tag spec: "ontic.harness.codex.req.own_work"
    test "its sleep reads as waiting, for how long" do
      asleep = replay_codex("sleep", 10)
      assert Entries.live(asleep.page).text == "Waiting 20s"
      done = replay_codex("sleep")
      assert [%{calls: [%{verb: "Waited 20s", status: :completed}]}] = Map.values(done.runs)
    end
  end

  describe "Antigravity" do
    @tag spec: "ontic.harness.antigravity.req.own_work"
    test "a command is a background one once the agent goes on beside it" do
      assert Entries.live_jobs(replay_agy("background", 10).page) == []

      running = replay_agy("background", 20)
      assert running.core.turn

      assert [%{kind: :command, status: :running, name: "Run ticking loop in background"} = job] =
               Entries.live_jobs(running.page)

      assert job.command =~ "echo tick"

      done = replay_agy("background")
      assert Entries.live_jobs(done.page) == []
      job = find(done, job.work_id)
      assert %{status: :completed, duration_ms: ms} = job
      assert ms > 25_000
      assert {printed, _cut?} = Core.job_output(done.core, job.work_id)
      assert printed =~ "tick 6"
    end

    @tag spec: "ontic.harness.antigravity.req.own_work"
    test "a server goes on after its turn, and never reads stopped" do
      done = replay_agy("server")
      assert done.core.turn == nil
      assert [%{kind: :command, status: :running} = job] = Entries.live_jobs(done.page)
      assert Core.idle_hold?(done.core)
      [run] = Map.values(done.runs)
      assert [%{status: :running}] = run.calls

      # It ends when its call does, whenever that is.
      update = %{
        "sessionUpdate" => "tool_call_update",
        "toolCallId" => job.call_id,
        "status" => "completed"
      }

      msg = %{
        "jsonrpc" => "2.0",
        "method" => "session/update",
        "params" => %{"sessionId" => done.harness.acp_id, "update" => update}
      }

      ended = line(Antigravity, %{"msg" => msg, "dt" => 60}, done)
      assert Entries.live_jobs(ended.page) == []
      [run] = Map.values(ended.runs)
      assert [%{status: :completed}] = run.calls
    end

    @tag spec: "ontic.harness.antigravity.req.own_work"
    test "a timer says when it rings, and is done once it rang" do
      set = replay_agy("timer", 10)
      assert [%{kind: :timer, name: "Say: the timer rang"} = timer] = Entries.live_jobs(set.page)
      assert DateTime.diff(timer.next_at, timer.started_at) == 30
      rang = replay_agy("timer")
      assert Entries.live_jobs(rang.page) == []
      assert %{status: :completed} = find(rang, timer.work_id)
    end

    @tag spec: "ontic.harness.antigravity.req.own_work"
    test "a workflow lists the agents it was seen to run, and says what is not told" do
      running = replay_agy("workflow", 20)

      assert [%{kind: :workflow, status: :running, workflow: %{agents: [one, two]}} = work] =
               Entries.live_work(running.page)

      assert %{name: "Agent 1", last_action: "echo b", tool_uses: 1} = one
      assert %{name: "Agent 2", last_action: "sleep 6; echo a"} = two
      assert show(work) =~ "does not tell Ontic this workflow"

      done = replay_agy("workflow")
      assert Entries.live_work(done.page) == []
      work = find(done, work.work_id)
      assert work.status == :completed
      assert Enum.map(work.workflow.agents, & &1.status) == [:completed, :completed]
      assert show(work) =~ "does not tell Ontic this workflow"
    end

    @tag spec: "ontic.harness.antigravity.req.own_work"
    test "a swarm's workers are agents of the thread" do
      running = replay_agy("swarm", 50)
      names = for work <- Entries.live_work(running.page), do: {work.name, work.agent_type}

      assert Enum.sort(names) ==
               for(name <- ~w(monitor verifier writer-a writer-b), do: {name, "Swarm worker"})

      # One that has already ended opens while its turn still runs.
      assert %{name: "writer-a", status: :failed} = find(running, "call_14910172612683666226")

      done = replay_agy("swarm")
      assert Entries.live_work(done.page) == []
      [run] = Map.values(done.runs)
      assert Enum.frequencies_by(run.subagents, & &1.status) == %{completed: 4, failed: 2}
    end
  end
end
