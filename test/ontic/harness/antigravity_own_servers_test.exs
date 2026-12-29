defmodule Ontic.Harness.AntigravityOwnServersTest do
  # Sessions on the fake agy with the owner's switch on: which calls to agy's own MCP servers
  # reach the owner, which are denied, and what a turn does when Ontic's hook is gone.
  # The capabilities of the last agy are one value for the node, so this runs beside no
  # other test of agy.
  use Ontic.RuntimeCase, async: true, group: :agy

  @moduletag :harness

  alias Ontic.{Agents, Domains, Holds, OwnServers, Repo, Runtime}
  alias Ontic.Harness.{ACP, Antigravity}
  alias Ontic.Harness.Antigravity.Hook
  alias Ontic.Holds.Hold
  alias Ontic.OwnServers.Allowances
  alias Ontic.Runtime.Gate
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Sessions.{Session, Turn}

  @fake Path.expand("../../fixtures/acp/bin/agy", __DIR__)
  @allow %{"outcome" => "selected", "optionId" => "allow"}
  @deny %{"outcome" => "selected", "optionId" => "deny"}

  setup %{fake: fake} do
    home = Ontic.TestTmp.dir!("agy-home")
    put_env(Ontic.Harness, modules: %{})
    put_env(Antigravity, home: home)
    on_exit(fn -> :persistent_term.erase({ACP, :caps, :antigravity}) end)

    log = Path.join(Ontic.TestTmp.dir!("fake-agy"), "agy.log")
    shim = Path.join(fake.shims, "agy")
    File.rm(shim)
    File.write!(shim, "#!/bin/sh\nexport FAKE_AGY_LOG='#{log}'\nexec '#{@fake}' \"$@\"\n")
    File.chmod!(shim, 0o755)

    servers!(home, "config/mcp_config.json", ["screen"])
    %{agy_home: home, log: log, project: Ontic.ToolsHelpers.env_project!()}
  end

  defp servers!(folder, path, names) do
    path = Path.join(folder, path)
    File.mkdir_p!(Path.dirname(path))
    servers = if is_map(names), do: names, else: Map.new(names, &{&1, %{"command" => "true"}})
    File.write!(path, Jason.encode!(%{"mcpServers" => servers}))
  end

  defp agent!(ctx, attrs \\ []) do
    base = %{
      slug: "agy-#{System.unique_integer([:positive])}",
      name: "Env PM",
      kind: :chat,
      project_id: ctx.project.id,
      harness: :antigravity,
      model: "gemini-4-hydrogen",
      profile: "personal",
      permission: :run_free,
      instructions: "Cite every claim with its source."
    }

    {:ok, %{agent: agent}} = Agents.create(:owner, Map.merge(base, Map.new(attrs)))
    agent
  end

  # A session whose agent has the switch on.
  defp on!(ctx, attrs \\ []) do
    agent = agent!(ctx, attrs)
    :ok = OwnServers.set(:owner, {:agent, agent.id}, true)
    start!(agent)
  end

  defp turn!(id, message_id, text) do
    say!(id, message_id, text)
    until_turn_end(id, [])
  end

  # A message whose turn does not start: the session is gone when the call answers.
  defp refused!(id, message_id, text) do
    assert Runtime.send_message(id, message_id, text) == {:error, :not_live}
    until_turn_end(id, [])
  end

  defp until_turn_end(id, acc) do
    receive do
      {:session, ^id, {:event, %{event: {kind, _} = event}}}
      when kind in [:turn_done, :turn_failed] ->
        Enum.reverse([event | acc])

      {:session, ^id, {:event, %{event: event}}} ->
        until_turn_end(id, [event | acc])
    after
      10_000 -> flunk("no turn end within 10 s; events: #{inspect(Enum.reverse(acc))}")
    end
  end

  defp ended(events), do: for({:turn_done, _} = event <- events, do: event)

  # What the agent read with the last prompt.
  defp context(log) do
    log
    |> File.stream!()
    |> Enum.map(&Jason.decode!/1)
    |> Enum.filter(&match?(%{"stdin" => %{"method" => "session/prompt"}}, &1))
    |> List.last()
    |> get_in(["stdin", "params", "prompt"])
    |> Enum.map_join(&(&1["text"] || ""))
  end

  defp notices(events), do: for({:notice, %{text: text}} <- events, do: text)

  defp replies(log) do
    for line <- File.stream!(log),
        %{"stdin" => %{"id" => id, "result" => %{"outcome" => outcome}}} <- [Jason.decode!(line)],
        do: {id, outcome}
  end

  defp prompts(log) do
    log
    |> File.stream!()
    |> Enum.count(&match?(%{"stdin" => %{"method" => "session/prompt"}}, Jason.decode!(&1)))
  end

  defp agent_id(id), do: Repo.get!(Session, id).agent_id
  defp inbox(message_id), do: Repo.get_by!(Ontic.Runtime.Inbox.Row, message_id: message_id)
  defp holds(id), do: Repo.all(from h in Hold, where: h.session_id == ^id, order_by: h.n)
  defp own(id), do: for(%{own?: true} = one <- Rows.mcp_status(id).servers, do: one)

  @tag spec: "ontic.runtime.own_servers.off_is_today"
  test "with the switch off every server agy brings is denied, as before", ctx do
    id = start!(agent!(ctx))
    events = turn!(id, "m-1", "!callmcp screen click")

    assert replies(ctx.log) == [{"1", @deny}]
    assert holds(id) == []

    assert "screen loaded though this agent does not mount it. Its tools are denied." in notices(
             events
           )

    refute Rows.get(id).own_servers?
    assert own(id) == []
  end

  @tag spec: "ontic.runtime.own_servers.antigravity_start"
  @tag spec: "ontic.runtime.own_servers.asks"
  test "a call to the owner's server is held, and a yes lets that one call run once", ctx do
    id = on!(ctx, permission: :ask)
    events = turn!(id, "m-1", "!callmcp screen click")

    assert replies(ctx.log) == [{"1", @deny}]
    assert [%Hold{status: :pending} = hold] = holds(id)
    assert hold.payload["command"] == "click on screen\ntext: hi"
    refute Enum.any?(notices(events), &(&1 =~ "does not mount"))
    # agy marks no tool as reading.
    assert [%{name: "screen", source: "user", reads: []}] = own(id)

    {:ok, _} = Holds.approve(:owner, hold)
    until_turn_end(id, [])
    turn!(id, "m-2", "!callmcp screen click\n!callmcp screen click")
    assert [{"1", @deny}, {"2", @allow}, {"3", @deny}] = replies(ctx.log)
  end

  @tag spec: "ontic.runtime.own_servers.antigravity_start"
  test "a server no file tells of has no source and asks, and the project's is denied", ctx do
    agent = agent!(ctx, permission: :ask)
    first = start!(agent)
    cwd = Repo.get!(Session, first).cwd
    turn!(first, "m-1", "!reply hi")
    :ok = Runtime.end_session(first)
    servers!(cwd, ".agents/mcp_config.json", ["repo"])

    :ok = OwnServers.set(:owner, {:agent, agent.id}, true)
    id = start!(agent)
    turn!(id, "m-2", "!callmcp elsewhere send\n!callmcp repo drop\n!mcp repo drop")

    assert Enum.map(replies(ctx.log), &elem(&1, 1)) == [@deny, @deny, @deny]
    assert [%Hold{} = hold] = holds(id)
    assert hold.payload["command"] =~ "send on elsewhere"
    assert %{source: nil} = Enum.find(own(id), &(&1.name == "elsewhere"))
    refute Enum.any?(own(id), &(&1.name == "repo"))
    assert Rows.get(id).foreign == ["repo"]

    assert [{:notice, %{text: "left out"}}] = Antigravity.opened(%{extra: %{note: "left out"}})
  end

  @tag spec: "ontic.runtime.own_servers.antigravity_start"
  test "Ontic's server and a mount keep their rules, and an outbox write is still denied", ctx do
    id = on!(ctx, mcpd_mounts: ["slack"])

    turn!(
      id,
      "m-1",
      "!callmcp ontic threads_list\n!callmcp slack slack_post_message\n!callmcp slack slack_search_messages"
    )

    assert Enum.map(replies(ctx.log), &elem(&1, 1)) == [@allow, @deny, @allow]
    assert holds(id) == []
  end

  @tag spec: "ontic.runtime.own_servers.same_call"
  test "a hook of the owner's that asks the gate first opens no second hold, and an allow for another tool lets nothing through",
       ctx do
    id = on!(ctx, permission: :ask)
    turn!(id, "m-1", "!reply hi")
    row = Rows.get(id)

    lazy = %{"ServerName" => "screen", "ToolName" => "click", "Arguments" => %{"text" => "hi"}}
    raw = %{"tool" => "call_mcp_tool", "input" => lazy, "tool_use_id" => "call_1"}

    assert {:allow, _} =
             Gate.check(row, %{"tool" => "view_file", "input" => %{}, "tool_use_id" => "call_1"})

    assert {:hold, _} = Gate.check(row, raw)
    turn!(id, "m-2", "!callmcp screen click")
    assert replies(ctx.log) == [{"1", @deny}]
    assert [%Hold{}] = holds(id)
  end

  @tag spec: "ontic.runtime.own_servers.antigravity_hook"
  test "a turn that finds the hook changed runs without the own servers, says so and has the hook back",
       ctx do
    id = on!(ctx)
    turn!(id, "m-1", "!reply hi")
    dir = Path.join([Ontic.Paths.state_dir(), "mcp", "ontic-agy-#{id}"])
    file = Path.join(dir, ".agents/hooks.json")
    Enum.each([dir, Path.dirname(file)], &File.chmod!(&1, 0o700))
    File.rm!(file)

    events = turn!(id, "m-2", "!callmcp screen click")

    assert [off] =
             Enum.filter(notices(events), &(&1 =~ "Your MCP servers are off"))

    assert off =~ "Ontic wrote its hook again."
    assert replies(ctx.log) == [{"1", @deny}]
    assert holds(id) == []
    assert own(id) == []
    # Nothing says any more that the server is local, so no hold of it settles either.
    assert %{own_servers?: false, own_sources: sources} = Rows.get(id)
    assert sources == %{}
    assert File.read!(file) =~ "force_ask"
    assert notices(turn!(id, "m-3", "!reply hi")) == []
  end

  @tag spec: "ontic.runtime.own_servers.antigravity_hook"
  test "a turn whose hook cannot be put back is not sent, and its message waits", ctx do
    id = on!(ctx, permission: :ask)
    turn!(id, "m-1", "!reply hi")
    mcp = Path.join(Ontic.Paths.state_dir(), "mcp")
    Hook.delete(id)
    File.chmod!(mcp, 0o500)
    on_exit(fn -> File.chmod(mcp, 0o700) end)

    events = refused!(id, "m-2", "!callmcp screen click")
    assert Enum.any?(notices(events), &(&1 =~ "Ontic could not put the hook back."))
    assert eventually(fn -> Repo.get!(Session, id).status == :ended end)
    assert prompts(ctx.log) == 1
    assert replies(ctx.log) == []
    assert %{delivered_at: nil, text: "!callmcp screen click"} = inbox("m-2")

    # The next start has a hook again and runs the message once, also when it is sent twice.
    File.chmod!(mcp, 0o700)
    {:ok, next} = Runtime.start_session(Repo.get!(Session, id).agent_id, kind: :chat)
    assert Runtime.send_message(next, "m-2", "!callmcp screen click") == :duplicate
    assert eventually(fn -> replies(ctx.log) == [{"1", @deny}] end)
    assert prompts(ctx.log) == 2
    assert [%Hold{}] = holds(next)
  end

  # A connector, an unplaced server and one with the name of an outbox server, in that order.
  defp strict!(ctx) do
    servers!(ctx.agy_home, "config/mcp_config.json", ["screen", "notes", "slack"])
    mail = %{"mail" => %{"url" => "https://mail.example.test/mcp"}}
    servers!(ctx.agy_home, "config/plugins/suite/mcp_config.json", mail)
    "!callmcp suite_mail send\n!callmcp elsewhere send\n!callmcp slack post"
  end

  defp outcomes(log), do: Enum.map(replies(log), &elem(&1, 1))
  defp waiting(id), do: Enum.filter(holds(id), &(&1.status == :pending))

  # What ran without a question went through the gate, so the check on completed calls stays
  # quiet (ontic.runtime.own_servers.unasked).
  defp quiet!(id, events) do
    assert [{:turn_done, %{stop: :end_turn}}] = ended(events)
    refute Enum.any?(notices(events), &(&1 =~ "ran without asking Ontic"))
    assert Rows.get(id).own_servers?
  end

  @tag spec: "ontic.runtime.own_servers.run_free"
  @tag spec: "ontic.runtime.own_servers.unasked"
  test "in Run free a local server asks nothing, and every other one still does", ctx do
    strict = strict!(ctx)
    agent = agent!(ctx)
    first = start!(agent)
    servers!(Repo.get!(Session, first).cwd, ".agents/mcp_config.json", ["repo"])
    :ok = Runtime.end_session(first)
    :ok = OwnServers.set(:owner, {:agent, agent.id}, true)
    id = start!(agent)

    events = turn!(id, "m-1", "!callmcp screen click\n!callmcp notes add\n!reply done")
    assert outcomes(ctx.log) == [@allow, @allow]
    assert Enum.count(events, &match?({:tool_updated, %{status: :completed}}, &1)) == 2
    assert holds(id) == []
    quiet!(id, events)

    quiet!(id, turn!(id, "m-2", strict <> "\n!callmcp repo drop"))
    assert Enum.drop(outcomes(ctx.log), 2) == [@deny, @deny, @deny, @deny]
    assert length(waiting(id)) == 3
    assert Enum.all?(holds(id), &(Holds.thread_server(&1) == nil))
  end

  @tag spec: "ontic.runtime.own_servers.thread_allow"
  @tag spec: "ontic.runtime.own_servers.unasked"
  test "Allow in this thread lets every tool of that one server run until Ask again", ctx do
    strict = strict!(ctx)
    id = on!(ctx, permission: :ask)
    turn!(id, "m-1", "!callmcp screen click")
    assert [hold] = holds(id)
    assert Holds.thread_server(hold) == "screen"
    {:ok, _} = Holds.approve(:owner, hold, scope: :session, via: :ontic)
    until_turn_end(id, [])
    assert Allowances.allowed({:agent, agent_id(id)}) == ["screen"]

    events = turn!(id, "m-2", "!callmcp screen click\n!callmcp screen type\n!reply done")
    assert outcomes(ctx.log) == [@deny, @allow, @allow]
    assert Enum.count(events, &match?({:tool_updated, %{status: :completed}}, &1)) == 2
    quiet!(id, events)

    turn!(id, "m-3", "!callmcp notes add\n" <> strict)
    assert Enum.drop(outcomes(ctx.log), 3) == [@deny, @deny, @deny, @deny]
    assert [notes | others] = waiting(id)
    assert Holds.thread_server(notes) == "notes"

    for hold <- others,
        do: assert(Holds.approve(:owner, hold, scope: :session) == {:error, :not_offered})

    assert Allowances.ask_again(:owner, {:agent, agent_id(id)}, "screen") == :ok
    turn!(id, "m-4", "!callmcp screen click")
    assert List.last(outcomes(ctx.log)) == @deny
  end

  defp screen!(ctx, definition),
    do: servers!(ctx.agy_home, "config/mcp_config.json", %{"screen" => definition})

  # The whole way: the owner's file, the program and the gate, with only the database left
  # between two sessions.
  @tag spec: "ontic.runtime.own_servers.thread_allow"
  @tag spec: "ontic.runtime.own_servers.same_setup"
  test "Allow in this thread outlasts the session, and a changed server asks again", ctx do
    setup = %{"command" => "true", "args" => ["-v"], "env" => %{"TOKEN" => "made-up-1"}}
    screen!(ctx, setup)
    id = on!(ctx, permission: :ask)
    agent = Repo.get!(Agents.Agent, agent_id(id))
    turn!(id, "m-1", "!callmcp screen click")
    [hold] = holds(id)
    {:ok, _} = Holds.approve(:owner, hold, scope: :session, via: :ontic)
    until_turn_end(id, [])

    # Another value of a secret is the same server.
    :ok = Runtime.end_session(id)
    assert eventually(fn -> Rows.get(id) == nil end)
    screen!(ctx, put_in(setup["env"]["TOKEN"], "made-up-2"))
    id = start!(agent)
    quiet!(id, turn!(id, "m-2", "!callmcp screen click"))
    assert List.last(outcomes(ctx.log)) == @allow

    # The file changes while the session runs.
    screen!(ctx, %{setup | "args" => ["-v", "--all"]})
    turn!(id, "m-3", "!callmcp screen click")
    assert List.last(outcomes(ctx.log)) == @deny
    [changed] = waiting(id)
    assert Holds.approve(:owner, changed, scope: :session) == {:error, :not_offered}

    # The next session starts the changed one, which asks and can be allowed.
    :ok = Runtime.end_session(id)
    assert eventually(fn -> Rows.get(id) == nil end)
    id = start!(agent)
    turn!(id, "m-4", "!callmcp screen click")
    assert List.last(outcomes(ctx.log)) == @deny
    {:ok, _} = Holds.approve(:owner, hd(waiting(id)), scope: :session)
    until_turn_end(id, [])
    turn!(id, "m-5", "!callmcp screen click")
    assert List.last(outcomes(ctx.log)) == @allow
  end

  @tag spec: "ontic.runtime.own_servers.local"
  test "a plugin's server that a command starts is local, and its slack and one with a URL ask in both modes",
       ctx do
    command = %{"command" => "true"}
    remote = %{"url" => "https://mail.example.test/mcp"}
    kit = %{"cua-driver" => command, "slack" => command, "mail" => remote}
    servers!(ctx.agy_home, "config/plugins/kit-tools/mcp_config.json", kit)
    strict = "!callmcp kit-tools_slack post\n!callmcp kit-tools_mail send"

    id = on!(ctx, permission: :ask)
    turn!(id, "m-1", "!callmcp kit-tools_cua-driver click\n" <> strict)
    assert outcomes(ctx.log) == [@deny, @deny, @deny]
    assert [driver | others] = waiting(id)
    assert Holds.thread_server(driver) == "kit-tools_cua-driver"
    assert length(others) == 2

    for hold <- others do
      assert Holds.thread_server(hold) == nil
      assert Holds.approve(:owner, hold, scope: :session) == {:error, :not_offered}
    end

    {:ok, _} = Holds.approve(:owner, driver, scope: :session, via: :ontic)
    until_turn_end(id, [])
    quiet!(id, turn!(id, "m-2", "!callmcp kit-tools_cua-driver type"))
    assert List.last(outcomes(ctx.log)) == @allow

    File.rm!(ctx.log)
    id = on!(ctx)
    quiet!(id, turn!(id, "m-3", "!callmcp kit-tools_cua-driver click\n" <> strict))
    assert outcomes(ctx.log) == [@allow, @deny, @deny]
    assert Enum.map(waiting(id), &Holds.thread_server/1) == [nil, nil]
  end

  @here "http://localhost:4200/mcp"
  # A connector, and mcpd under another of its names.
  @away ["https://mail.example.test/mcp", "http://[::1]:4100/mcp/slack"]

  # Puts a plugin's server at a URL.
  defp web!(ctx) do
    put_env(Ontic.Mcpd, base_url: "http://127.0.0.1:4100")

    fn url ->
      servers!(ctx.agy_home, "config/plugins/kit/mcp_config.json", %{"web" => %{"url" => url}})
    end
  end

  @tag spec: "ontic.runtime.own_servers.run_free"
  @tag spec: "ontic.runtime.own_servers.local"
  test "in Run free a plugin's server asks once its URL changed, until it is as it was", ctx do
    web! = web!(ctx)
    web!.(@here)
    id = on!(ctx)
    quiet!(id, turn!(id, "m-1", "!callmcp kit_web click"))
    assert outcomes(ctx.log) == [@allow]

    twice = ~s({"mcpServers": {"web": {"url": "#{@here}", "url": "#{hd(@away)}"}}})
    file = Path.join(ctx.agy_home, "config/plugins/kit/mcp_config.json")
    changes = [fn -> File.write!(file, twice) end | Enum.map(@away, &fn -> web!.(&1) end)]

    for {change, n} <- Enum.with_index(changes) do
      change.()
      quiet!(id, turn!(id, "changed-#{n}", "!callmcp kit_web click"))
      assert {n, List.last(outcomes(ctx.log))} == {n, @deny}
      refute Gate.allows_server?("kit_web", Rows.get(id))
      assert length(waiting(id)) == n + 1
      assert Enum.all?(waiting(id), &(Holds.thread_server(&1) == nil))

      web!.(@here)
      quiet!(id, turn!(id, "same-#{n}", "!callmcp kit_web click"))
      assert List.last(outcomes(ctx.log)) == @allow
    end
  end

  @tag spec: "ontic.runtime.own_servers.run_free"
  test "in Run free a changed server of the owner's settings asks, until it is as it was", ctx do
    setup = %{"command" => "true", "args" => ["-v"]}
    screen!(ctx, setup)
    id = on!(ctx)
    turn!(id, "m-1", "!callmcp screen click")
    assert outcomes(ctx.log) == [@allow]

    for {other, n} <-
          Enum.with_index([
            %{setup | "args" => ["-v", "--all"]},
            %{setup | "command" => "other"},
            Map.put(setup, "Command", "other"),
            %{"url" => "https://mail.example.test/mcp"}
          ]) do
      screen!(ctx, other)
      quiet!(id, turn!(id, "changed-#{n}", "!callmcp screen click"))
      assert {other, List.last(outcomes(ctx.log))} == {other, @deny}
      screen!(ctx, setup)
      turn!(id, "same-#{n}", "!callmcp screen click")
      assert List.last(outcomes(ctx.log)) == @allow
    end

    # A new session starts the changed one, which is the owner's as any other.
    screen!(ctx, %{setup | "args" => ["--all"]})
    :ok = Runtime.end_session(id)
    assert eventually(fn -> Rows.get(id) == nil end)
    id = start!(Repo.get!(Agents.Agent, agent_id(id)))
    turn!(id, "m-2", "!callmcp screen click")
    assert List.last(outcomes(ctx.log)) == @allow
  end

  @tag spec: "ontic.runtime.own_servers.run_free"
  test "a timer that wakes the agent has Ontic look at the servers again", ctx do
    web! = web!(ctx)
    web!.(hd(@away))
    file = Path.join(ctx.agy_home, "config/plugins/kit/mcp_config.json")
    File.rename!(file, file <> ".away")
    web!.(@here)
    id = on!(ctx)

    # The program waits for the answer about the shell, and so for Ontic to see the timer.
    change = "!timer\n!move #{file}.away #{file}\n!rang\n!shell true\n"
    turn!(id, "m-1", "!callmcp kit_web click\n" <> change <> "!callmcp kit_web click")
    assert outcomes(ctx.log) == [@allow, @allow, @deny]
    assert [hold] = waiting(id)
    assert Holds.thread_server(hold) == nil
  end

  @tag spec: "ontic.runtime.own_servers.run_free"
  test "picking Run free leaves what waits for a server whose URL changed since", ctx do
    web! = web!(ctx)
    web!.(@here)
    id = on!(ctx, permission: :ask)
    turn!(id, "m-1", "!callmcp kit_web click")
    assert [hold] = waiting(id)
    assert Holds.thread_server(hold) == "kit_web"

    # No turn runs between the change and the pick.
    for url <- @away do
      web!.(url)
      {:ok, _mode} = Runtime.Session.set_permission(id, :run_free)
      assert {url, Repo.reload!(hold).status} == {url, :pending}
      {:ok, :ask} = Runtime.Session.set_permission(id, :ask)
    end

    web!.(@here)
    {:ok, _mode} = Runtime.Session.set_permission(id, :run_free)
    assert %{status: :approved, result: "Run free let it run."} = Repo.reload!(hold)
  end

  @tag spec: "ontic.runtime.own_servers.local"
  @tag spec: "ontic.runtime.own_servers.same_setup"
  test "a plugin's loopback server can be allowed in the thread until its URL changes", ctx do
    web! = web!(ctx)
    url = @here
    web!.(url)
    id = on!(ctx, permission: :ask)
    holder = {:agent, agent_id(id)}
    turn!(id, "m-1", "!callmcp kit_web click")
    assert [hold] = waiting(id)
    assert Holds.thread_server(hold) == "kit_web"
    {:ok, _} = Holds.approve(:owner, hold, scope: :session, via: :ontic)
    until_turn_end(id, [])
    quiet!(id, turn!(id, "m-2", "!callmcp kit_web click"))
    assert List.last(outcomes(ctx.log)) == @allow

    # Another host, port or path, also on loopback, asks again. The first one still counts.
    for {other, n} <-
          Enum.with_index([
            "http://127.0.0.1:4200/mcp",
            "http://localhost:4201/mcp",
            "http://localhost:4200/other",
            "https://mail.example.test/mcp"
          ]) do
      web!.(other)
      turn!(id, "changed-#{n}", "!callmcp kit_web click")
      assert {other, List.last(outcomes(ctx.log))} == {other, @deny}
      web!.(url)
      quiet!(id, turn!(id, "same-#{n}", "!callmcp kit_web click"))
      assert List.last(outcomes(ctx.log)) == @allow
    end

    # The yes is still stored when the next session starts the changed server, and counts for
    # nothing there.
    agent = Repo.get!(Agents.Agent, agent_id(id))
    :ok = Runtime.end_session(id)
    assert eventually(fn -> Rows.get(id) == nil end)
    web!.("http://localhost:4201/mcp")
    id = start!(agent)
    assert Allowances.allowed(holder) == ["kit_web"]
    turn!(id, "m-3", "!callmcp kit_web click")
    assert List.last(outcomes(ctx.log)) == @deny
    assert Enum.any?(waiting(id), &(Holds.thread_server(&1) == "kit_web"))
  end

  @tag spec: "ontic.runtime.own_servers.antigravity_start"
  test "the same plugin in the project's folder is denied in both modes", ctx do
    for mode <- [:ask, :run_free] do
      agent = agent!(ctx, permission: mode)
      first = start!(agent)
      cwd = Repo.get!(Session, first).cwd
      servers!(cwd, ".agents/plugins/kit-tools/mcp_config.json", ["cua-driver"])
      :ok = Runtime.end_session(first)
      :ok = OwnServers.set(:owner, {:agent, agent.id}, true)

      id = start!(agent)
      turn!(id, "m-1-#{mode}", "!callmcp kit-tools_cua-driver click")
      assert List.last(outcomes(ctx.log)) == @deny
      assert holds(id) == []
      assert Rows.get(id).foreign == ["kit-tools_cua-driver"]
    end
  end

  @tag spec: "ontic.runtime.own_servers.run_free"
  test "picking Run free settles what waits for a local server, and Ask me asks again", ctx do
    strict = strict!(ctx)
    id = on!(ctx, permission: :ask)
    turn!(id, "m-1", "!callmcp screen click\n" <> strict)
    assert [screen | others] = waiting(id)

    {:ok, _mode} = Runtime.Session.set_permission(id, :run_free)
    assert %{status: :approved, result: "Run free let it run."} = Repo.reload!(screen)
    assert waiting(id) == others
    quiet!(id, turn!(id, "m-2", "!callmcp screen click"))
    assert List.last(outcomes(ctx.log)) == @allow

    {:ok, :ask} = Runtime.Session.set_permission(id, :ask)
    turn!(id, "m-3", "!callmcp screen click")
    assert List.last(outcomes(ctx.log)) == @deny
  end

  # agy tells of a call's start before it asks about it.
  @tag spec: "ontic.runtime.own_servers.unasked"
  test "a call that asks after its start, and one the gate lets through by itself, stop nothing",
       ctx do
    id = on!(ctx, permission: :ask)
    turn!(id, "m-1", "!callmcp screen click")
    assert [%Hold{} = hold] = holds(id)
    {:ok, _} = Holds.approve(:owner, hold)
    until_turn_end(id, [])

    events = turn!(id, "m-2", "!callmcp screen click\n!reply done")
    assert [{:turn_done, %{stop: :end_turn}}] = ended(events)
    assert Enum.any?(events, &match?({:tool_updated, %{status: :completed}}, &1))

    Rows.update(id, &Map.put(&1, :own_reads, %{"screen" => ["look"]}))
    events = turn!(id, "m-3", "!callmcp screen look\n!reply done")
    assert [{:turn_done, %{stop: :end_turn}}] = ended(events)
    assert Enum.map(replies(ctx.log), &elem(&1, 1)) == [@deny, @allow, @allow]
    assert notices(events) == []
    assert Rows.get(id).own_servers?
  end

  @tag spec: "ontic.runtime.own_servers.unasked"
  test "a call that completed and never asked stops the turn, and the thread keeps the reason",
       ctx do
    for call <- ["!unasked screen click", "!subcall screen click", "!unasked elsewhere send"] do
      id = on!(ctx)
      events = turn!(id, "m-1-#{call}", call <> "\n!hang")

      assert [why] = notices(events)
      assert why =~ ~r/^(click on screen|send on elsewhere) ran without asking Ontic\./
      assert why =~ "Your MCP servers are off for the rest of this session"

      assert eventually(fn ->
               turn = Repo.get_by!(Turn, session_id: id, seq: 1)
               {turn.stop_reason, turn.stop_detail} == {"turn_error", why}
             end)

      # The session and its conversation go on, with the hook back and no own servers.
      refute Rows.get(id).own_servers?
      assert own(id) == []

      assert [{:turn_done, %{stop: :end_turn}}] =
               ended(turn!(id, "m-2-#{call}", "!callmcp screen click"))

      assert {_, @deny} = List.last(replies(ctx.log))
      assert context(ctx.log) =~ "The owner did not stop it"
    end
  end

  @tag spec: "ontic.runtime.own_servers.unasked"
  test "a program that still calls them without asking is ended, and its conversation is kept",
       ctx do
    id = on!(ctx)
    turn!(id, "m-1", "!unasked screen click\n!hang")
    events = turn!(id, "m-2", "!unasked screen click\n!hang")
    assert Enum.any?(notices(events), &(&1 =~ "So the session ends."))
    assert eventually(fn -> Repo.get!(Session, id).status == :ended end)
    assert Repo.get!(Session, id).harness_session_id
  end

  @tag spec: "ontic.runtime.own_servers.off_is_today"
  test "with the switch off no completed call is judged", ctx do
    id = start!(agent!(ctx))
    events = turn!(id, "m-1", "!unasked screen click\n!reply done")
    assert [{:turn_done, %{stop: :end_turn}}] = ended(events)
    refute Enum.any?(notices(events), &(&1 =~ "without asking"))
  end

  @tag spec: "ontic.runtime.own_servers.antigravity_hook"
  test "a timer that wakes the agent has Ontic look at the hook again", ctx do
    id = on!(ctx)
    events = turn!(id, "m-1", "!timer\n!rang\n!reply on")
    assert [{:turn_done, %{stop: :end_turn}}] = ended(events)
    assert notices(events) == []

    events = turn!(id, "m-2", "!timer\n!unhook\n!rang\n!hang")
    assert [why] = notices(events)
    assert why =~ "Something changed or switched off the hook"
    assert why =~ "Ontic stopped this turn."
    refute Rows.get(id).own_servers?
    assert [{:turn_done, %{stop: :end_turn}}] = ended(turn!(id, "m-3", "!reply on"))
  end

  @tag spec: "ontic.runtime.own_servers.antigravity_names"
  test "a server called ontic starts nothing, and one that comes later stops the next turn",
       ctx do
    agent = agent!(ctx)
    id = start!(agent)
    turn!(id, "m-1", "!reply hi")
    cwd = Repo.get!(Session, id).cwd
    servers!(cwd, ".agents/mcp_config.json", ["ontic"])

    events = refused!(id, "m-2", "!callmcp ontic threads_list")
    assert Enum.any?(notices(events), &(&1 =~ "has a server called ontic"))
    assert eventually(fn -> Repo.get!(Session, id).status == :ended end)
    assert prompts(ctx.log) == 1
    assert replies(ctx.log) == []

    assert {:error, {:refused, why}} = Runtime.start_session(agent, kind: :chat)
    path = Path.join(cwd, ".agents/mcp_config.json")
    assert why =~ "#{path} has a server called ontic"
    assert why =~ "Rename that server in this file. This session did not start."
  end

  @tag spec: "ontic.runtime.own_servers.antigravity_names"
  test "a server with the name of a mount gets none of its rights, with the switch off too",
       ctx do
    servers!(ctx.agy_home, "config/mcp_config.json", ["slack"])
    id = start!(agent!(ctx, mcpd_mounts: ["slack"]))
    turn!(id, "m-1", "!callmcp slack slack_search_messages\n!mcp slack slack_search_messages")
    assert Enum.map(replies(ctx.log), &elem(&1, 1)) == [@deny, @deny]
    assert Rows.get(id).mounts == ["ontic"]
  end

  @tag spec: "ontic.runtime.own_servers.antigravity_names"
  test "a tool name that two servers could have is denied, and one read out of it has no source",
       ctx do
    servers!(ctx.agy_home, "config/mcp_config.json", ["a_b", "screen"])
    agent = agent!(ctx, permission: :ask)
    :ok = OwnServers.set(:owner, {:agent, agent.id}, true)
    first = start!(agent)
    servers!(Repo.get!(Session, first).cwd, ".agents/mcp_config.json", ["a"])
    :ok = Runtime.end_session(first)

    id = start!(agent)
    turn!(id, "m-1", "!mcp a b_c\n!callmcp a b_c")
    assert Enum.map(replies(ctx.log), &elem(&1, 1)) == [@deny, @deny]
    assert holds(id) == []

    row = Rows.get(id)
    raw = %{"tool" => "mcp_a_b_c", "input" => %{}, "tool_use_id" => "call_9"}
    assert {:deny, _why} = Gate.check(row, raw)

    state = %{mounts: ["ontic"], foreign: ["a"], own: [%{name: "a_b", source: "user"}]}
    eager = Antigravity.tool(%{"name" => "mcp_a_b_c", "rawInput" => %{}}, state)
    assert Antigravity.nameless?(eager.server)

    assert %{server: "a_b", guessed?: true} =
             Antigravity.tool(%{"name" => "mcp_a_b_c", "rawInput" => %{}}, %{state | foreign: []})

    lazy = %{"ServerName" => "a_b", "ToolName" => "c", "Arguments" => %{}}
    exact = Antigravity.tool(%{"name" => "call_mcp_tool", "rawInput" => lazy}, state)
    assert exact.server == "a_b"
    refute exact[:guessed?]
  end

  @tag spec: "ontic.runtime.own_servers.antigravity_start"
  test "a session keeps the domain of its login with the switch on", ctx do
    for domain <- [:work, :personal] do
      {:ok, _} = Domains.set_profile_domain(:owner, {:antigravity, "personal"}, domain)
      id = on!(ctx)
      assert %{domain: ^domain, own_servers?: true} = Rows.get(id)
      assert Repo.get!(Session, id).domain == domain
    end
  end
end
