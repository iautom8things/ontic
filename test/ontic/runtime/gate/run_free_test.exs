defmodule Ontic.Runtime.Gate.RunFreeTest do
  # Run free has no shell or tool floor (ontic.runtime.floor.run_free_no_floor,
  # the owner, 2026-12-11). The gate allows what ask-me holds, keeps the mount
  # boundary, the outbox and the domain wall, and ask-me still asks.
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  alias Ontic.Holds.Hold
  alias Ontic.Mcpd.Policy
  alias Ontic.Repo
  alias Ontic.Runtime.Gate
  alias Ontic.Runtime.Gate.Normalize
  alias Ontic.Sessions.Session

  @w "/Users/example/dev/home/triage/.worktrees/bw-9k1"
  @manifest Path.expand("../../../fixtures/mcpd-policy/tools.json", __DIR__)
  @outbox "Use outbox.draft so your draft survives and lists its cited facts."
  @use_watches "Ontic does not keep harness schedules. Call watches_create to be woken later, once or on an interval."

  defp worker(mode, opts \\ []) do
    Gate.context(
      [
        cwd: @w,
        worktree: @w,
        tmpdir: "/private/var/folders/q1/T",
        home: "/Users/example",
        ticket: "bw-9k1",
        mounts: ~w(slack jira exoterm-artifacts rival-mcp mcpwtr-cedar relay),
        mcpd_tools: Policy.snapshot(@manifest),
        domain: :work,
        mode: mode
      ] ++ opts
    )
  end

  defp classify(raw, context),
    do: raw |> Map.put_new(:cwd, context.cwd) |> Normalize.call(context) |> Gate.classify(context)

  defp bash(command), do: %{tool: "Bash", command: command}
  defp mcp_call(server, tool, input \\ %{}), do: %{tool: "mcp__#{server}__#{tool}", input: input}

  @tag spec: "ontic.runtime.floor.run_free_no_floor"
  @tag spec: "ontic.runtime.floor.scenario.run_free_corpus"
  test "Run free allows every kind the ask-me floor holds or denies, in run_free and gate_answered alike" do
    corpus = [
      {bash("rm -rf /Users/example/dev/home/other"), {:hold, :delete}},
      {bash("git push origin --delete bw-7q2"), {:hold, :remote_delete}},
      {bash("kubectl delete pod triage-0"), {:hold, :remote_delete}},
      {bash("psql -d triage_prod -c 'DELETE FROM cases'"), {:hold, :sql_delete}},
      {bash("terraform apply -auto-approve"), {:hold, :spending}},
      {bash("curl -X POST https://hooks.slack.com/services/T0/B0/x -d 'text=hi'"),
       {:hold, :external_message}},
      {bash(~s[python3 -c "import os; os.remove('/Users/example/Documents/q3.json')"]),
       {:hold, :unreadable}},
      {bash("mybox destroy"), {:hold, :remote_delete}},
      {mcp_call("exoterm-artifacts", "artifact_delete", %{"id" => "a-7"}),
       {:hold, :remote_delete}},
      {mcp_call("mcpwtr-cedar", "eval"), {:hold, :remote_delete}}
    ]

    for {call, ask_verdict} <- corpus do
      assert classify(call, worker(:ask)) == ask_verdict, inspect(call)
      assert classify(call, worker(:run_free)) == :allow, inspect(call)
      assert classify(call, worker(:gate_answered)) == :allow, inspect(call)
    end

    # Outside-agent spawning stays held in :ask (unless autonomy.outside_agents is granted),
    # and is always allowed in :run_free and :gate_answered.
    for command <- [
          "claude -p 'review this'",
          "codex exec 'fix the build'",
          "hc run claude"
        ] do
      assert classify(bash(command), worker(:ask)) == {:hold, :outside_agent}, "ask #{command}"
      assert classify(bash(command), worker(:run_free)) == :allow, "run_free #{command}"
      assert classify(bash(command), worker(:gate_answered)) == :allow, "gate_answered #{command}"
    end

    for mode <- [:run_free, :gate_answered] do
      assert classify(
               bash("rm -rf /Users/example/dev/home/other && claude -p 'review this'"),
               worker(mode)
             ) == :allow
    end

    # Ask me points a harness schedule to a watch. Run free lets it run.
    for tool <- ~w(CronCreate ScheduleWakeup schedule scheduler_create) do
      call = %{tool: tool, input: %{}}
      assert classify(call, worker(:ask)) == {:deny, @use_watches}, tool
      for mode <- [:run_free, :gate_answered], do: assert(classify(call, worker(mode)) == :allow)
      assert Gate.schedule_hint(tool) =~ "watches_create"
    end

    refute Gate.schedule_hint("Bash")

    assert Gate.run_free?(worker(:run_free)) and Gate.run_free?(worker(:gate_answered))
    refute Gate.run_free?(worker(:ask)) or Gate.run_free?(worker(nil))
  end

  @tag spec: "ontic.runtime.floor.run_free_no_floor"
  @tag spec: "ontic.runtime.floor.mcpd_writes_to_outbox"
  test "Run free keeps the walls: an unmounted server, Slack and Jira writes and a work session's rival call" do
    free = worker(:run_free)

    assert classify(mcp_call("slack", "slack_post_message"), free) == {:deny, @outbox}
    assert classify(mcp_call("jira", "jira_create_issue"), free) == {:deny, @outbox}
    assert classify(mcp_call("slack", "slack_message_get"), free) == :allow

    assert classify(mcp_call("gmail", "send_message"), free) ==
             {:deny, "gmail is not mounted for this agent."}

    assert classify(mcp_call("relay", "ask"), free) ==
             {:deny, "relay is reserved for Ontic hold relays."}

    assert classify(mcp_call("rival-mcp", "chat"), free) == :allow
    assert classify(mcp_call("rival-mcp", "chat"), %{free | domain: :personal}) == :allow
  end

  @tag spec: "ontic.runtime.floor.run_free_no_floor"
  @tag spec: "ontic.runtime.floor.ask_once_only"
  test "ask-me still asks: a safe call offers Allow for this session, a delete outside its roots only Allow once and Deny" do
    %{agent: env_pm} = env_pm!()
    id = start!(env_pm)
    await_event(id, {:session_started, _})
    context = %{session_id: id, cwd: Repo.get!(Session, id).cwd}
    call = &%{tool: "Bash", input: %{"command" => &1}, tool_use_id: &2, request_id: &2}

    assert {:ask, %Hold{kind: :ask} = safe} = Gate.ask(call.("mix test", "req-1"), context)
    assert {safe.class, safe.payload["offers"]} == {nil, ~w(deny allow_once allow_session)}

    assert {:ask, %Hold{kind: :ask} = rm} =
             Gate.ask(call.("rm -rf /Users/example/dev/home/other", "req-2"), context)

    assert {rm.class, rm.payload["offers"]} == {:delete, ~w(allow_once deny)}
  end
end
