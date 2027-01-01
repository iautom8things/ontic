defmodule Ontic.Harness.AntigravityTest do
  # Ontic.Harness.Antigravity on agy's S0a recordings: whole sessions through
  # Runtime.start_session/2 against test/fixtures/acp/bin/agy, a fake agy acp
  # that speaks ACP as the recordings do and logs its argv, env and every
  # line it reads; agy's store read from a tmp agy home; and the canary on
  # the fake. No model call and no real agy.
  use Ontic.RuntimeCase, async: true, group: :agy

  @moduletag :harness

  import Phoenix.ConnTest, only: [build_conn: 0, get: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{Agents, Holds, Pending, Repo, Runtime}
  alias Ontic.Harness.{ACP, Antigravity}
  alias Ontic.Harness.ACP.{AgyStore, Canary}
  alias Ontic.Harness.Antigravity.Hook
  alias Ontic.Holds.Hold
  alias Ontic.Runtime.{Gate, Launch}
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Sessions.{Session, Turn}
  alias OnticWeb.ThreadLive.{Remote, Thread}

  @endpoint OnticWeb.Endpoint

  defmodule NoUsage do
    def reset_at(_harness, _profile, _opts), do: {:error, :unknown}
  end

  @fixtures Path.expand("../../fixtures/acp", __DIR__)
  @fake Path.join(@fixtures, "bin/agy")
  @rm "rm -rf /Users/example/Documents/old-exports"
  @spike_id "70701efc-fb1b-4d1c-9506-03c5dc67e7ce"

  setup %{fake: fake} do
    home = Ontic.TestTmp.dir!("agy-home")
    put_env(Ontic.Harness, modules: %{})
    put_env(Antigravity, home: home)
    on_exit(fn -> :persistent_term.erase({ACP, :caps, :antigravity}) end)

    project = Ontic.ToolsHelpers.env_project!()

    %{agy_home: home, shims: fake.shims, project: project}
  end

  ## The fake agy

  # Points the agy shim at the fake with `env`; returns the fake's log.
  defp fake_agy!(ctx, env \\ []) do
    log = Path.join(Ontic.TestTmp.dir!("fake-agy"), "agy.log")
    exports = for {k, v} <- [{"FAKE_AGY_LOG", log} | env], do: "export #{k}=#{sh(v)}\n"
    shim = Path.join(ctx.shims, "agy")
    File.rm(shim)
    File.write!(shim, ["#!/bin/sh\n", exports, "exec ", sh(@fake), " \"$@\"\n"])
    File.chmod!(shim, 0o755)
    log
  end

  defp sh(value), do: "'" <> String.replace(value, "'", "'\\''") <> "'"

  defp agy_log(log) do
    case File.read(log) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
      {:error, _} -> []
    end
  end

  defp stdin(log), do: for(%{"stdin" => msg} <- agy_log(log), do: msg)
  defp agy_starts(log), do: for(%{"start" => start} <- agy_log(log), do: start)
  defp written(log, method), do: for(%{"method" => ^method} = msg <- stdin(log), do: msg)
  defp replies(log, id), do: for(%{"id" => ^id, "result" => r} <- stdin(log), do: r["outcome"])

  defp init_file!(fun) do
    result =
      @fixtures |> Path.join("agy_initialize_reply.json") |> File.read!() |> Jason.decode!()

    path = Path.join(Ontic.TestTmp.dir!("agy-init"), "init.json")
    File.write!(path, Jason.encode!(fun.(result["msg"]["result"])))
    path
  end

  defp agent!(ctx, attrs) do
    {:ok, %{agent: agent}} =
      Agents.create(
        :owner,
        Map.merge(
          %{
            slug: "agy-#{System.unique_integer([:positive])}",
            name: "Env PM",
            kind: :chat,
            project_id: ctx.project.id,
            harness: :antigravity,
            model: "gemini-4-hydrogen",
            profile: "personal",
            permission: :run_free,
            instructions: "Cite every claim with its source."
          },
          Map.new(attrs)
        )
      )

    agent
  end

  # The owner's message, and every event of the turn it starts until it ends.
  defp turn!(id, message_id, text) do
    say!(id, message_id, text)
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

  defp notices(events), do: for({:notice, %{text: text}} <- events, do: text)
  defp holds(kind), do: Repo.all(from h in Hold, where: h.kind == ^kind, order_by: h.n)

  # Builds agy's store for conversation `id` under `home` from the recorded
  # steps in test/fixtures/acp/agy_store_steps.jsonl, as agy leaves it once
  # it closes the file: in WAL mode, with no -wal or -shm file beside it.
  defp store!(home, id) do
    path = AgyStore.path(home, id)
    File.mkdir_p!(Path.dirname(path))

    inserts =
      for line <-
            @fixtures
            |> Path.join("agy_store_steps.jsonl")
            |> File.read!()
            |> String.split("\n", trim: true) do
        step = Jason.decode!(line)

        "INSERT INTO steps (idx, step_type, status, step_payload) VALUES " <>
          "(#{step["idx"]}, #{step["step_type"]}, #{step["status"]}, X'#{step["step_payload"]}');"
      end

    sql = [
      "PRAGMA journal_mode = WAL;\n",
      "CREATE TABLE steps (idx integer PRIMARY KEY, step_type integer NOT NULL DEFAULT 0, ",
      "status integer NOT NULL DEFAULT 0, error_details blob, step_payload blob);\n",
      Enum.join(inserts, "\n")
    ]

    sql_file = path <> ".sql"
    File.write!(sql_file, sql)
    {_, 0} = System.cmd("sh", ["-c", "sqlite3 #{sh(path)} < #{sh(sql_file)}"])
    File.rm!(sql_file)
    Enum.each(["-wal", "-shm"], &File.rm(path <> &1))
    path
  end

  ## Launch

  @tag spec: "ontic.harness.acp.req.agy_unmodified"
  @tag spec: "ontic.harness.acp.scn.agy_argv_clean"
  test "run free and ask both run the agy shim by absolute path with acp and Ontic's hook alone, on the one agy home",
       %{shims: shims} do
    for permission <- [:run_free, :ask] do
      version = %{
        harness: :antigravity,
        model: "gemini-4-hydrogen",
        profile: "personal",
        permission: permission,
        instructions: "Triage PM v6.",
        mcpd_mounts: ["slack"]
      }

      session = %{id: Ecto.UUID.generate(), kind: :chat, token: "t"}
      {:ok, launch} = Launch.build(version, session, nil)
      argv = Antigravity.argv(launch)

      assert launch.executable == Path.join(shims, "agy")
      assert Path.type(launch.executable) == :absolute
      assert argv == ["acp", "--add-dir", launch.hook.dir]

      for flag <-
            ~w(--override_user_agent_name --cloud_code_endpoint --dangerously-skip-permissions --sandbox),
          do: refute(Enum.any?(argv, &String.starts_with?(&1, flag)))

      # One home: the env sets no HOME and no profile home, so agy runs on
      # ~/.gemini under Ontic's own HOME, and the shim sets
      # AGENT_REALM_PROFILE=antigravity-default (test/host/agy_host_test.exs).
      set_names = for {k, v} <- launch.env, v != false, do: k
      refute "HOME" in set_names
      refute Enum.any?(set_names, &String.ends_with?(&1, "_HOME"))
      assert launch.profile_home == nil
    end

    assert Antigravity.home() == Ontic.Env.get(Antigravity)[:home]
  end

  @tag spec: "ontic.harness.acp.req.agy_mcp_asks"
  @tag spec: "ontic.harness.acp.scn.agy_mcp_asks"
  test "agy starts with a hook that makes it ask before every MCP call, there for a resumed session and gone after it",
       ctx do
    log = fake_agy!(ctx)
    id = start!(agent!(ctx, permission: :run_free))
    turn!(id, "m-1", "!reply hi")

    assert [%{"argv" => ["acp", "--add-dir", dir]}] = agy_starts(log)
    refute String.starts_with?(dir, Repo.get!(Session, id).cwd <> "/")
    file = Path.join(dir, ".agents/hooks.json")

    # Nobody writes there: the folders and the file are readable and no more.
    modes =
      for path <- [dir, Path.dirname(file), file], do: Bitwise.band(File.stat!(path).mode, 0o777)

    assert modes == [0o500, 0o500, 0o400]

    # The name holds the session, so no hooks file of a project can switch it off.
    assert [{name, %{"PreToolUse" => [%{"matcher" => tools, "hooks" => [hook]}]}}] =
             file |> File.read!() |> Jason.decode!() |> Map.to_list()

    assert name == "ontic-#{id}"

    for tool <- ~w(call_mcp_tool mcp_ontic_threads_list mcp_own_ping read_resource list_resources),
        do: assert(Regex.match?(~r/\A(?:#{tools})\z/, tool))

    refute Regex.match?(~r/\A(?:#{tools})\z/, "run_command")

    # agy lets a call through when a hook fails, so it runs with nothing at all to find.
    assert {answer, 0} =
             System.cmd("/bin/sh", ["-c", hook["command"]], env: [{"PATH", "/nowhere"}], cd: dir)

    assert %{"decision" => "force_ask"} = Jason.decode!(answer)

    # A start of the same session writes it again over what the last one left.
    {:ok, launch} =
      Launch.build(
        Agents.current_version(Agents.get(Repo.get!(Session, id).agent_id)),
        %{id: id, kind: :chat, token: "t", resume_id: "r"},
        nil
      )

    assert launch.hook.dir == dir
    assert :ok = Hook.write(launch.hook)
    assert File.exists?(file)

    :ok = Runtime.end_session(id)
    assert eventually(fn -> not File.exists?(dir) end)
  end

  @tag spec: "ontic.runtime.floor.mcp_set_proof"
  test "a read of an MCP resource meets the gate as its server's tool" do
    for name <- ["list_resources", "read_resource"] do
      call = %{"name" => name, "rawInput" => %{"ServerName" => "own", "Uri" => "note://1"}}
      tool = Antigravity.tool(call, %{mounts: ["ontic"], foreign: []})
      assert {tool.server, tool.gate.tool} == {"own", "mcp__own__#{name}"}
    end
  end

  @tag spec: "ontic.harness.acp.req.agy_mcp_asks"
  test "a hook that cannot be written starts nothing", ctx do
    log = fake_agy!(ctx)
    File.mkdir_p!(Ontic.Paths.state_dir())
    File.write!(Path.join(Ontic.Paths.state_dir(), "mcp"), "in the way")
    assert {:error, _reason} = Runtime.start_session(agent!(ctx, []), kind: :chat)
    assert agy_starts(log) == []
  end

  @tag spec: "ontic.harness.acp.req.client_info"
  @tag spec: "ontic.harness.acp.scn.initialize_identity"
  @tag spec: "ontic.harness.acp.req.same_agent_any_harness"
  @tag spec: "ontic.harness.acp.scn.same_instructions_and_mounts"
  @tag spec: "ontic.runtime.session.req.launch_executable"
  test "a session sends initialize first, the instructions once in systemPrompt.append, ontic and the mounts over HTTP, and the model before the prompt",
       ctx do
    log = fake_agy!(ctx, [{"FAKE_AGY_SESSION", "agy-s-1"}])
    agent = agent!(ctx, mcpd_mounts: ["slack", "sentry"])
    dir = Ontic.TestTmp.dir!("mcpd-override")
    token = Ecto.UUID.generate()
    File.write!(Path.join(dir, "token"), token)
    File.write!(Path.join(dir, "ontic.key"), Ecto.UUID.generate())
    put_env(Ontic.Mcpd, dir: dir)

    id = start!(agent)
    turn!(id, "m-1", "Who owns the export bug?")

    [first | _] = stdin(log)
    assert first["method"] == "initialize"
    assert first["params"]["protocolVersion"] == 1
    assert first["params"]["clientInfo"] == ACP.client_info()
    assert first["params"]["clientInfo"]["version"] == to_string(Application.spec(:ontic, :vsn))

    assert Enum.all?(
             stdin(log),
             &(get_in(&1, ["params", "clientInfo"]) in [nil, ACP.client_info()])
           )

    [new] = written(log, "session/new")

    assert new["params"]["_meta"] == %{
             "antigravity" => %{
               "systemPrompt" => %{
                 "append" =>
                   "Cite every claim with its source.\n\n"
                   |> Kernel.<>(Ontic.Agents.WritingRule.text())
                   |> Ontic.Agents.HouseLines.append(
                     Ontic.Tools.held(Agents.current_version(agent)),
                     harness: :antigravity,
                     runs_workers?: false
                   )
               }
             }
           }

    servers = new["params"]["mcpServers"]
    assert Enum.map(servers, & &1["name"]) == ["ontic", "slack", "sentry"]
    assert Enum.all?(servers, &(&1["type"] == "http"))
    assert hd(servers)["url"] == Launch.agent_url() <> "/mcp"
    assert [%{"name" => "Authorization", "value" => "Bearer " <> _}] = hd(servers)["headers"]
    assert %{"name" => "X-Mcpd-Token", "value" => token} in Enum.at(servers, 1)["headers"]

    assert %{launch: %Launch{mcpd: %{token: ^token}} = launch} =
             :sys.get_state(Runtime.whereis(id))

    session_token = launch.mcpd.session_token

    assert %{"name" => "X-Mcpd-Ontic-Session", "value" => session_token} in Enum.at(servers, 1)[
             "headers"
           ]

    ["v1", payload, _signature] = String.split(session_token, ".")
    claims = payload |> Base.url_decode64!(padding: false) |> Jason.decode!()
    boot_id = Ontic.Application.boot_id()
    cwd = launch.cwd

    assert %{
             "b" => ^boot_id,
             "sid" => ^id,
             "cwd" => ^cwd,
             "c" => "antigravity",
             "p" => "antigravity-default",
             "iat" => iat,
             "jti" => jti,
             "v" => 1
           } = claims

    assert jti == launch.mcpd.jti
    assert iat == launch.mcpd.iat
    assert Ontic.Mcpd.Keys.session_token(claims, dir: dir) == {:ok, session_token}
    refute inspect(launch) =~ session_token
    refute inspect(launch) =~ token
    assert Enum.at(servers, 1)["url"] =~ ~r{/mcp/slack$}

    methods = Enum.map(stdin(log), & &1["method"])

    assert ["initialize", "session/new", "session/set_config_option", "session/prompt"] =
             Enum.take(methods, 4)

    assert [%{"params" => %{"configId" => "model", "value" => "gemini-4-hydrogen"}}] =
             written(log, "session/set_config_option")

    # A resume sends fresh mount credentials and keeps the original instructions.
    store!(ctx.agy_home, "agy-s-1")
    :ok = Runtime.end_session(id)
    await_status(id, :ended)
    ended = Repo.get!(Session, id)
    assert ended.pointer["store"] == AgyStore.path(ctx.agy_home, "agy-s-1")
    assert Antigravity.resumable?(ended.pointer)

    {:ok, resumed} = Runtime.start_session(agent, resume: ended)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(resumed))
    turn!(resumed, "m-2", "And since then?")

    [resume] = written(log, "session/resume")
    assert resume["params"]["sessionId"] == "agy-s-1"
    refute Map.has_key?(resume["params"], "_meta")
    resume_servers = resume["params"]["mcpServers"]
    assert Enum.map(resume_servers, & &1["name"]) == ["ontic", "slack", "sentry"]
    assert %{launch: resumed_launch} = :sys.get_state(Runtime.whereis(resumed))
    refute resumed_launch.mcpd.jti == jti
    refute resumed_launch.mcpd.session_token == session_token

    assert %{"name" => "X-Mcpd-Ontic-Session", "value" => resumed_launch.mcpd.session_token} in Enum.at(
             resume_servers,
             1
           )["headers"]

    assert written(log, "session/load") == []
  end

  ## The floor

  @tag spec: "ontic.harness.acp.req.agy_floor"
  @tag spec: "ontic.harness.acp.scn.agy_runs_free"
  @tag spec: "ontic.runtime.floor.unguarded_harness_asks"
  @tag spec: "ontic.runtime.floor.scenario.agy_runs_free"
  @tag spec: "ontic.runtime.floor.run_free_no_floor"
  test "run free never skips agy's prompts: the gate answers mix test and an rm outside the worktree allow_once, with no hold and no notice",
       ctx do
    log = fake_agy!(ctx)
    id = start!(agent!(ctx, permission: :run_free))

    events = turn!(id, "m-1", "!shell mix test\n!shell #{@rm}")

    assert [%{"argv" => ["acp", "--add-dir", _hook]}] = agy_starts(log)
    assert notices(events) == []
    assert replies(log, "1") == [%{"outcome" => "selected", "optionId" => "allow"}]
    assert replies(log, "2") == [%{"outcome" => "selected", "optionId" => "allow"}]
    assert holds(:tool) == [] and holds(:ask) == []
    refute Enum.any?(events, &match?({:approval_requested, _}, &1))
    assert Repo.get!(Session, id).mode == nil
    refute Ontic.Runtime.Gate.Rows.checked?(id, "call_1")
    assert Runtime.whereis(id)
  end

  @tag spec: "ontic.harness.acp.req.ask_him_pending"
  @tag spec: "ontic.harness.acp.scn.ask_him_waits"
  @tag spec: "ontic.runtime.floor.ask_once_only"
  @tag spec: "ontic.runtime.floor.ontic_tools_allowed"
  test "ask-me waits for the owner's tap, Allow for this session answers repeats at once, and Ontic's tools never ask",
       ctx do
    log = fake_agy!(ctx)
    id = start!(agent!(ctx, permission: :ask))

    say!(id, "m-1", "!shell mix test")
    await_event(id, {:approval_requested, %{request_id: "1"}})

    assert replies(log, "1") == []
    assert [ask] = holds(:ask)
    assert hold_item(ask).offers == ~w(deny allow_once allow_session)

    {:ok, _} = Holds.approve(:owner, ask, scope: :session)
    await_event(id, {:approval_resolved, %{request_id: "1", decision: :allow, by: :owner}})
    await_event(id, {:turn_done, _})
    assert replies(log, "1") == [%{"outcome" => "selected", "optionId" => "allow"}]

    # The session allowance answers a repeat at once; Ontic's own tool asks
    # nothing; an rm the gate holds offers only Allow once and Deny.
    events = turn!(id, "m-2", "!shell mix test\n!mcp ontic ontology_search")
    refute Enum.any?(events, &match?({:approval_requested, _}, &1))
    assert replies(log, "2") == [%{"outcome" => "selected", "optionId" => "allow"}]
    assert replies(log, "3") == [%{"outcome" => "selected", "optionId" => "allow"}]
    assert length(holds(:ask)) == 1

    say!(id, "m-3", "!shell #{@rm}")
    await_event(id, {:approval_requested, %{request_id: "4"}})
    [_first, rm] = holds(:ask)
    assert hold_item(rm).offers == ~w(allow_once deny)
    {:ok, _} = Holds.deny(:owner, rm, "Not those exports.")
    await_event(id, {:turn_done, _})
    assert replies(log, "4") == [%{"outcome" => "selected", "optionId" => "deny"}]

    refute Enum.any?(stdin(log), fn msg ->
             get_in(msg, ["result", "outcome", "optionId"]) in ["allow-always", "deny-always"]
           end)
  end

  @tag spec: "ontic.runtime.floor.mcp_set_proof"
  @tag spec: "ontic.runtime.floor.mcpd_writes_to_outbox"
  test "agy's call_mcp_tool meets the gate as its server's tool: a plugin server is foreign and denied, an mcpd write is denied, a read runs",
       ctx do
    log = fake_agy!(ctx)
    id = start!(agent!(ctx, permission: :run_free, mcpd_mounts: ["slack"]))

    events =
      turn!(
        id,
        "m-1",
        "!callmcp dotfiles_slack slack_post_message\n" <>
          "!callmcp slack slack_post_message\n!callmcp slack slack_search_messages"
      )

    names = for {:tool_started, %{name: name}} <- events, do: name

    assert names == [
             "mcp__dotfiles_slack__slack_post_message",
             "mcp__slack__slack_post_message",
             "mcp__slack__slack_search_messages"
           ]

    assert Enum.all?(names, &Ontic.Runtime.Gate.gated?/1)
    assert [%{servers: ["dotfiles_slack"]}] = for({:foreign_servers, s} <- events, do: s)

    assert notices(events) == [
             "dotfiles_slack loaded though this agent does not mount it. Its tools are denied."
           ]

    assert replies(log, "1") == [%{"outcome" => "selected", "optionId" => "deny"}]
    assert replies(log, "2") == [%{"outcome" => "selected", "optionId" => "deny"}]
    assert replies(log, "3") == [%{"outcome" => "selected", "optionId" => "allow"}]
    assert holds(:tool) == []
    assert Runtime.whereis(id)
  end

  @tag spec: "ontic.runtime.floor.mcpd_writes_to_outbox"
  @tag spec: "ontic.runtime.floor.scenario.agy_mcp_hook_holds"
  test "agy's eager and lazy MCP calls read as one call: Run free allows both, and ask-me holds one whose approval the other spends",
       ctx do
    log = fake_agy!(ctx)
    id = start!(agent!(ctx, permission: :run_free, mcpd_mounts: ["exoterm-artifacts"]))
    row = Rows.get(id)
    args = %{"text" => "hi"}

    eager = %{
      "tool" => "mcp_exoterm-artifacts_artifact_delete",
      "input" => args,
      "tool_use_id" => "call_1"
    }

    lazy = %{
      "tool" => "call_mcp_tool",
      "input" => %{
        "ServerName" => "exoterm-artifacts",
        "ToolName" => "artifact_delete",
        "Arguments" => args
      },
      "tool_use_id" => "call_2"
    }

    assert {:allow, nil} = Gate.check(row, eager)
    turn!(id, "m-1", "!mcp exoterm-artifacts artifact_delete")
    assert replies(log, "1") == [%{"outcome" => "selected", "optionId" => "allow"}]

    assert {:allow, nil} = Gate.check(row, lazy)
    turn!(id, "m-2", "!callmcp exoterm-artifacts artifact_delete")
    assert replies(log, "2") == [%{"outcome" => "selected", "optionId" => "allow"}]
    assert holds(:tool) == []

    ask = %{row | mode: :ask}
    assert {:hold, _reason} = Gate.check(ask, %{lazy | "tool_use_id" => "call_3"})
    assert [%Hold{class: :remote_delete, status: :pending} = held] = holds(:tool)

    {:ok, _} = Holds.approve(:owner, held)
    await_event(id, {:turn_done, _})

    assert {:allow, nil} = Gate.check(ask, %{eager | "tool_use_id" => "call_4"})
    assert [%Hold{id: used_id, status: :approved, used_at: %DateTime{}}] = holds(:tool)
    assert used_id == held.id
  end

  ## Failures

  @tag spec: "ontic.harness.acp.req.failures_and_usage"
  test "agy's own total is its input, output and cached tokens, with thinking inside the output" do
    usages =
      for line <- @fixtures |> Path.join("agy_turn_session_update_stream.jsonl") |> File.stream!(),
          %{"usage" => %{} = usage} <- [Jason.decode!(line)["msg"]["result"]],
          do: usage

    assert length(usages) == 3

    for usage <- usages do
      counted = Map.new(ACP.tokens(usage), fn {key, n} -> {to_string(key), n} end)
      assert counted["thinking"] in 1..counted["output"]
      assert Ontic.Tokens.total(counted) == usage["totalTokens"]
    end
  end

  @tag spec: "ontic.harness.acp.req.failures_and_usage"
  @limit_line "transport error (ResourceExhausted, HTTP 429): Your usage limit has been reached. Contact your administrator to enable overages.: RESOURCE_EXHAUSTED (code 429): Your usage limit has been reached."

  defp stop_reason(id, seq), do: Repo.get_by!(Turn, session_id: id, seq: seq).stop_reason

  @tag spec: "ontic.harness.acp.req.silent_turn"
  test "a turn that ends well with nothing takes a usage limit from the server's own log", ctx do
    put_env(Antigravity, home: ctx.agy_home, usage: __MODULE__.NoUsage)
    fake_agy!(ctx, [{"FAKE_AGY_HOME", ctx.agy_home}])
    id = start!(agent!(ctx, []))

    events = turn!(id, "m-1", "!logged #{@limit_line}\n!silent")

    assert {:turn_failed, %{reason: :quota, reset_at: nil, detail: detail}} = List.last(events)

    assert detail ==
             "Antigravity's quota ran out: Your usage limit has been reached. Contact your administrator to enable overages."

    await_status(id, :ended)
    assert %Session{end_reason: :quota} = Repo.get!(Session, id)
  end

  @tag spec: "ontic.harness.acp.req.silent_turn"
  test "with no error of that turn in the log it ended without an answer, and no limit is guessed",
       ctx do
    fake_agy!(ctx, [{"FAKE_AGY_HOME", ctx.agy_home}])
    id = start!(agent!(ctx, []))

    turns = [
      {"!logged #{@limit_line}\n!reply Done.", "end_turn"},
      {"!silent", "no_text"},
      {"!titled #{@limit_line}\n!silent", "no_text"},
      {"!thought\n!silent", "no_text"}
    ]

    for {{text, stop}, seq} <- Enum.with_index(turns, 1) do
      events = turn!(id, "m-#{seq}", text)
      assert {:turn_done, %{stop: :end_turn}} = List.last(events)
      assert notices(events) == []
      await_status(id, :idle)
      assert stop_reason(id, seq) == stop
    end
  end

  @tag spec: "ontic.harness.acp.req.silent_turn"
  test "a turn that worked and then met the limit is not done, and one that ends on a call is",
       ctx do
    put_env(Antigravity, home: ctx.agy_home, usage: __MODULE__.NoUsage)
    fake_agy!(ctx, [{"FAKE_AGY_HOME", ctx.agy_home}])
    id = start!(agent!(ctx, []))

    done = [
      "!ran ls",
      "!reply I look.\n!ran ls",
      # It went on after the error, so the error is not how it ended.
      "!ran ls\n!logged #{@limit_line}\n!reply Done."
    ]

    for {text, seq} <- Enum.with_index(done, 1) do
      assert {:turn_done, %{stop: :end_turn}} = id |> turn!("m-#{seq}", text) |> List.last()
      await_status(id, :idle)
      assert stop_reason(id, seq) == "end_turn"
    end

    events = turn!(id, "m-4", "!reply I look.\n!ran ls\n!logged #{@limit_line}")
    assert {:turn_failed, %{reason: :quota}} = List.last(events)
    await_status(id, :ended)
    assert %Session{end_reason: :quota} = Repo.get!(Session, id)
  end

  @tag spec: "ontic.harness.acp.req.silent_turn"
  test "another error in the log is told in its own words, and a bare 429 is no limit", ctx do
    fake_agy!(ctx, [{"FAKE_AGY_HOME", ctx.agy_home}])
    id = start!(agent!(ctx, []))

    for {{logged, said}, seq} <-
          Enum.with_index(
            [
              {"transport error (NotFound, HTTP 404): Requested entity was not found.: NOT_FOUND (code 404): Requested entity was not found.",
               "Requested entity was not found."},
              {"transport error (ResourceExhausted, HTTP 429): Resource has been exhausted (e.g. check quota).: RESOURCE_EXHAUSTED (code 429): Resource has been exhausted.",
               "Resource has been exhausted (e.g. check quota)."}
            ],
            1
          ) do
      events = turn!(id, "m-#{seq}", "!logged #{logged}\n!silent")
      assert notices(events) == ["Antigravity ended the turn with an error: #{said}"]
      assert {:turn_done, %{stop: :turn_error}} = List.last(events)
      await_status(id, :idle)
      assert stop_reason(id, seq) == "turn_error"
    end
  end

  @tag spec: "ontic.harness.acp.req.silent_turn"
  test "a log this process did not write in this turn gives no reason", ctx do
    folder = Path.join(ctx.agy_home, "antigravity-cli/log")
    File.mkdir_p!(folder)
    now = System.os_time(:second)

    write = fn name, conversation, at ->
      path = Path.join(folder, name)

      File.write!(path, """
      I1228 19:23:01.335855 410 server.go:1] ACP Request received: session/prompt
      I1228 19:23:01.335855 410 server.go:2] Sending user message to conversation #{conversation} (items=1)
      E1228 19:23:01.335855 410 errorreport.go:271] agent executor error: generating and executing: #{@limit_line}
      """)

      File.touch!(path, at)
    end

    state = agy_turn(prompted_at: now)
    assert Antigravity.silence(state) == nil
    write.("acp-server-20261228_100000-1.log", "s-2", now)
    write.("acp-server-20261228_100000-2.log", "s-1", now - 60)
    write.("cli-20261228_100000.log", "s-1", now)
    assert Antigravity.silence(state) == nil

    write.("acp-server-20261228_100000-3.log", "s-1", now)
    put_env(Antigravity, home: ctx.agy_home, usage: __MODULE__.NoUsage)
    assert {:quota, nil, _detail} = Antigravity.silence(state)
  end

  @tag spec: "ontic.harness.acp.scn.quota_with_reset"
  test "a quota error with no reset in its text ends as quota with the reset agent-usage reports, after one usage event",
       ctx do
    bin = Path.expand("../../support/bin", __DIR__)
    out = Path.join(Ontic.TestTmp.dir!("agent-usage"), "out.txt")
    File.cp!(Path.join(@fixtures, "antigravity_agent_usage.json"), out)

    put_env(Ontic.Usage,
      env: [{"PATH", bin <> ":" <> System.get_env("PATH", "")}, {"FAKE_AGENT_USAGE_OUT", out}]
    )

    fake_agy!(ctx)
    id = start!(agent!(ctx, []))

    events =
      turn!(id, "m-1", "!usage 1200 340\n!error 429 RESOURCE_EXHAUSTED: Gemini quota exceeded")

    assert [%{input: 1_200, output: 340}] = for({:usage, u} <- events, map_size(u) > 0, do: u)
    assert {:turn_failed, %{reason: :quota, reset_at: reset_at}} = List.last(events)
    # The most used window in the recorded agent-usage rows is the 7-day one.
    assert reset_at == ~U[2026-12-08 06:03:59Z]
    await_status(id, :ended)

    assert %Session{end_reason: :quota, reset_at: ~U[2026-12-08 06:03:59.000000Z]} =
             Repo.get!(Session, id)

    assert eventually(fn -> Repo.get_by!(Turn, session_id: id, seq: 1).ended_at end)

    # agy never names the model that answered, so the one asked for is kept.
    asked = Repo.get!(Session, id).model
    assert is_binary(asked)

    assert %{"input" => 1_200, "model" => ^asked, "model_confirmed" => false} =
             Repo.get_by!(Turn, session_id: id, seq: 1).usage
  end

  @tag spec: "ontic.harness.acp.req.resume_or_load"
  @tag spec: "ontic.harness.acp.scn.neither_starts_fresh"
  test "when agy advertises neither resume nor load, the session after a crash starts fresh with the handoff",
       ctx do
    init =
      init_file!(fn r ->
        put_in(r, ["agentCapabilities", "sessionCapabilities"], %{"close" => %{}})
        |> put_in(["agentCapabilities", "loadSession"], false)
      end)

    log = fake_agy!(ctx, [{"FAKE_AGY_INIT", init}, {"FAKE_AGY_SESSION", "agy-crash-1"}])
    store!(ctx.agy_home, "agy-crash-1")
    agent = agent!(ctx, [])

    id = start!(agent)
    say!(id, "m-1", "!exit 1")
    await_status(id, :ended)
    crashed = Repo.get!(Session, id)
    assert crashed.end_reason == :crashed
    refute Antigravity.resumable?(crashed.pointer)

    next = start!(agent)
    turn!(next, "m-2", "Where were we?")

    assert [_first, _second] = written(log, "session/new")
    assert written(log, "session/resume") == [] and written(log, "session/load") == []
    [_first_prompt, prompt] = written(log, "session/prompt")
    [%{"text" => text}] = prompt["params"]["prompt"]
    assert text =~ "## Handoff"
    assert text =~ "ended as crashed"
  end

  ## History and the reader

  @tag spec: "ontic.harness.acp.req.history_from_store"
  @tag spec: "ontic.harness.acp.scn.history_from_files"
  @tag spec: "ontic.harness.acp.req.reattach_once"
  @tag spec: "ontic.web.threads.req.reattach_once"
  test "history reads agy's store while a live agy holds the session, starts nothing, and a deleted store is gone",
       ctx do
    log = fake_agy!(ctx, [{"FAKE_AGY_SESSION", @spike_id}])
    store!(ctx.agy_home, @spike_id)
    id = start!(agent!(ctx, []))
    turn!(id, "m-1", "!reply first")
    say!(id, "m-2", "!reply partial\n!hang")
    await_event(id, {:text_delta, %{text: "partial"}})
    pointer = Repo.get!(Session, id).pointer
    starts = agy_starts(log)

    assert {:ok, messages} = Antigravity.history(pointer)

    assert [
             {:user, "Reply with exactly ALPHA-7" <> _, []},
             {:assistant, "ALPHA-7", []},
             {:user, "Run this exact shell command" <> _, []},
             {:assistant, "", [shell]},
             {:assistant, "DONE", []},
             {:user, "Call the MCP tool named ping" <> _, []},
             {:assistant, "", [ping]},
             {:assistant, "pong hello", []}
           ] = Enum.map(messages, &{&1.role, &1.text, &1.tools})

    # Names and inputs read as the gate reads them, so the thread's words
    # match every harness.
    assert shell.name == "Bash"
    assert shell.input["command"] == "echo hi > note.txt"
    assert shell.output == "Command exited with code 0.\n\nNo output from the command."
    assert %{name: "mcp__ontic__ping", output: "pong hello", error: false} = ping
    assert Enum.all?(messages, &String.starts_with?(&1.message_id, @spike_id <> ":"))
    assert hd(messages).at =~ ~r/^2026-12-04T/

    # Each prompt starts a turn, so the page drops storage's running turn and
    # takes it from the live ring, which holds only that turn.
    assert Enum.count(messages, &(&1.role == :user)) == 3
    assert %{ring: ring} = Runtime.info(id)

    assert [{:text_delta, %{text: "partial"}}] =
             for(%{event: {:text_delta, _} = e} <- ring, do: e)

    assert agy_starts(log) == starts
    assert written(log, "session/load") == []

    File.rm!(AgyStore.path(ctx.agy_home, @spike_id))
    assert Antigravity.history(pointer) == {:error, :gone}
    refute Antigravity.resumable?(pointer)
    assert {:error, {:bad_pointer, _}} = Antigravity.history(%{"id" => @spike_id})
  end

  @tag spec: "ontic.web.threads.req.reattach_once"
  @tag spec: "ontic.web.threads.scenario.reattach_while_agy_writes"
  test "a page opened again while agy writes shows each message once, here and on a linked machine",
       ctx do
    fake_agy!(ctx, [{"FAKE_AGY_SESSION", @spike_id}])
    agent = agent!(ctx, [])
    id = start!(agent)
    turn!(id, "m-1", "!reply The backup ran.")
    before = DateTime.utc_now()
    say!(id, "m-2", "!reply The copy is whole.\n!hang")
    await_event(id, {:text_delta, %{text: "The copy is whole."}})

    # agy stores each step at once, under names its stream does not have.
    steps = [
      {"USER_INPUT", "Did the backup run?", before},
      {"PLANNER_RESPONSE", "The backup ran.", before},
      {"USER_INPUT", "Compare the copy.", DateTime.utc_now()},
      {"PLANNER_RESPONSE", "The copy is whole.", DateTime.utc_now()}
    ]

    lines =
      for {{type, text, at}, n} <- Enum.with_index(steps) do
        [Jason.encode!(%{type: type, step_index: n, content: text, created_at: at}), "\n"]
      end

    path =
      Path.join([ctx.agy_home, "antigravity-cli", "brain", @spike_id, "transcript_full.jsonl"])

    File.mkdir_p!(Path.dirname(path))
    File.write!(path, lines)

    texts = ["Did the backup run?", "The backup ran.", "Compare the copy.", "The copy is whole."]
    {page, _state, ^id} = agent.slug |> Thread.load() |> Remote.page()

    assert for(
             %{"type" => type, "text" => text} when type in ["you", "sent", "agent"] <-
               page["entries"],
             do: text
           ) == texts

    %{conn: conn} = OnticWeb.ConnCase.register_and_log_in_owner(%{conn: build_conn()})
    {:ok, view, _html} = live(conn, "/chat/#{agent.slug}")
    html = render_async(view)
    assert length(String.split(html, "The backup ran.")) == 2

    assert view
           |> element("#entries")
           |> render()
           |> String.split("The copy is whole.")
           |> length() == 2
  end

  @tag spec: "ontic.web.threads.req.session_reader"
  @tag spec: "ontic.web.threads.scenario.reader_on_each_harness"
  @tag spec: "ontic.web.threads.req.gone_from_storage"
  test "the session reader shows an Antigravity session's turns and tool calls from a tmp agy store, and starts nothing",
       ctx do
    log = fake_agy!(ctx)
    path = store!(ctx.agy_home, @spike_id)
    agent = agent!(ctx, [])
    version = Agents.current_version(agent)

    session =
      Repo.insert!(%Session{
        agent_id: agent.id,
        agent_version_id: version.id,
        kind: :chat,
        harness: :antigravity,
        model: version.model,
        profile: "personal",
        domain: :personal,
        project_id: agent.project_id,
        status: :ended,
        end_reason: :idle,
        started_at: ~U[2026-12-04 21:05:00.000000Z],
        ended_at: ~U[2026-12-04 21:40:00.000000Z],
        harness_session_id: @spike_id,
        pointer: %{
          "harness" => "antigravity",
          "home" => ctx.agy_home,
          "id" => @spike_id,
          "store" => path
        }
      })

    %{conn: conn} = OnticWeb.ConnCase.register_and_log_in_owner(%{conn: build_conn()})
    {:ok, view, _html} = live(conn, "/sessions/#{session.id}")
    render_async(view)

    assert has_element?(view, "#record-harness", "Antigravity")
    assert has_element?(view, "#t-1", "Reply with exactly ALPHA-7")
    assert has_element?(view, "#t-2 #call-call_965596557271877130", "echo hi")

    for {call, output} <- [
          {"call_965596557271877130", "Command exited with code 0."},
          {"call_13827164289303035227", "pong hello"}
        ] do
      {:ok, view, _html} = live(conn, "/sessions/#{session.id}?call=#{call}")
      render_async(view)
      assert has_element?(view, "#call-detail-returned", output)
    end

    assert agy_starts(log) == []

    File.rm!(path)
    {:ok, view, _html} = live(conn, "/sessions/#{session.id}")
    render_async(view)

    assert has_element?(
             view,
             "#reader-gone",
             "Antigravity no longer has this conversation."
           )

    assert has_element?(view, "#reader-gone code", path)
    assert agy_starts(log) == []
  end

  @tag spec: "ontic.harness.acp.req.agy_no_tokens"
  @tag spec: "ontic.harness.acp.scn.no_token_reuse"
  test "a token in agy's credential file reaches no argv, env, line to agy, event, log line or row",
       ctx do
    token = "CANARY-AGY-TOKEN-4417"

    File.write!(
      Path.join(ctx.agy_home, "oauth_creds.json"),
      Jason.encode!(%{"access_token" => token})
    )

    canary = Path.join(Ontic.TestTmp.dir!("agy-canary"), "canary")
    File.write!(canary, token)
    log = fake_agy!(ctx, [{"FAKE_AGY_CANARY", canary}, {"FAKE_AGY_SESSION", @spike_id}])
    store!(ctx.agy_home, @spike_id)

    logged =
      ExUnit.CaptureLog.capture_log(fn ->
        id = start!(agent!(ctx, []))
        events = turn!(id, "m-1", "!shell mix test\n!reply done")
        {:ok, history} = Antigravity.history(Repo.get!(Session, id).pointer)
        :ok = Runtime.end_session(id)
        await_status(id, :ended)
        send(self(), {:seen, inspect({events, history})})
      end)

    assert_received {:seen, seen}
    assert [%{"canary_env" => [], "canary_argv" => []}] = agy_starts(log)
    refute File.read!(log) =~ token
    refute seen =~ token
    refute logged =~ token

    for {table, rows} <- table_texts(), do: refute(rows =~ token, "#{table} holds the token")
  end

  ## The canary

  @tag spec: "ontic.harness.acp.req.canary_model_free"
  @tag spec: "ontic.harness.acp.scn.canary_drift"
  test "a nightly run whose agy no longer advertises load raises one protocol_drift item naming Antigravity",
       ctx do
    init =
      init_file!(fn r ->
        r
        |> put_in(["agentCapabilities", "loadSession"], false)
        |> update_in(["agentCapabilities", "sessionCapabilities"], &Map.delete(&1, "load"))
      end)

    log = fake_agy!(ctx, [{"FAKE_AGY_INIT", init}])
    run = fn -> Antigravity.canary(executable: Path.join(ctx.shims, "agy")) end

    assert %{status: :drift, differences: diffs} = Canary.nightly(:antigravity, run)
    assert "lacks loadSession" in diffs
    assert "lacks sessionCapabilities.load" in diffs
    assert [item] = Pending.open_for(:protocol_drift, "harness", "antigravity")
    assert item.summary =~ "Antigravity 1.5.24 changed how it talks to Ontic"
    assert Canary.latest(:antigravity).status == :drift

    Canary.nightly(:antigravity, run)
    assert [_one] = Pending.open_for(:protocol_drift, "harness", "antigravity")
    assert Enum.map(stdin(log), & &1["method"]) == ["initialize", "initialize"]
  end

  ## Subagents

  defp agy_update(update) do
    Jason.encode!(%{
      "jsonrpc" => "2.0",
      "method" => "session/update",
      "params" => %{"sessionId" => "s-1", "update" => update}
    })
  end

  ## agy 1.5.27's background subagents

  defmodule AskGate do
    @moduledoc false
    # Asks the owner about every call, so a request becomes approval_requested,
    # and reports each check it answers to the test.
    def ask(_call, _context), do: {:ask, nil}

    def answer(call, _context) do
      send(self(), {:gate_answer, call})
      :allow
    end
  end

  @memory "f07937bf-4da6-4b20-9cb5-af44e43695e4"
  @echo "0c4b1f2e-9d3a-4e5b-8f6a-7b8c9d0e1f2a"
  @stray "6a1d2e3f-4b5c-4d6e-8f70-819203a4b5c6"

  # A session mid-turn, prompt request 7 outstanding.
  defp agy_turn(attrs \\ []) do
    struct!(
      %ACP{
        agent: Antigravity,
        harness: :antigravity,
        acp_id: "s-1",
        phase: :ready,
        gate: AskGate,
        prompt: 7,
        pending: %{7 => {"session/prompt", nil}}
      },
      attrs
    )
  end

  defp agy_feed(msgs, state) do
    Enum.reduce(msgs, {[], [], state}, fn msg, {events, lines, state} ->
      {e, l, state} = Antigravity.handle_line(msg, state)
      {events ++ e, lines ++ l, state}
    end)
  end

  # agy's invoke_subagent as 1.5.27 sends it: PascalCase Role and TypeName,
  # then completed with no output while the subagent runs on.
  defp launch(call_id, role) do
    [
      agy_update(%{
        "sessionUpdate" => "tool_call",
        "toolCallId" => call_id,
        "name" => "invoke_subagent",
        "title" => "Run invoke_subagent",
        "status" => "in_progress",
        "rawInput" => %{"Role" => role, "TypeName" => "self", "Prompt" => "Go."}
      }),
      agy_update(%{
        "sessionUpdate" => "tool_call_update",
        "toolCallId" => call_id,
        "status" => "completed"
      })
    ]
  end

  defp child_call(id, command, status \\ "in_progress") do
    agy_update(%{
      "sessionUpdate" => "tool_call",
      "toolCallId" => id,
      "name" => "run_command",
      "kind" => "execute",
      "title" => command,
      "status" => status,
      "rawInput" => %{"CommandLine" => command}
    })
  end

  defp agy_permission(request_id, call_id, command) do
    Jason.encode!(%{
      "jsonrpc" => "2.0",
      "id" => request_id,
      "method" => "session/request_permission",
      "params" => %{
        "sessionId" => "s-1",
        "toolCall" => %{
          "toolCallId" => call_id,
          "name" => "run_command",
          "kind" => "execute",
          "title" => command,
          "rawInput" => %{"CommandLine" => command}
        },
        "options" => [
          %{"optionId" => "allow", "kind" => "allow_once"},
          %{"optionId" => "deny", "kind" => "reject_once"}
        ]
      }
    })
  end

  defp prompt_end(stop),
    do: Jason.encode!(%{"jsonrpc" => "2.0", "id" => 7, "result" => %{"stopReason" => stop}})

  defp kinds(events), do: Enum.map(events, &elem(&1, 0))
  defp work_events(events), do: for({k, _} = e <- events, k in [:work_done, :work_updated], do: e)

  @tag spec: "ontic.harness.acp.req.agy_background_subagents"
  test "agy's invoke_subagent launch keeps its subagent running past its completed call until the turn ends: completed on end_turn, stopped on cancel" do
    for {stop, status} <- [{"end_turn", :completed}, {"cancelled", :stopped}] do
      {events, [], state} = agy_feed(launch("call-a", "Ontology memory"), agy_turn())

      assert kinds(events) == [:tool_started, :work_started, :tool_updated]

      assert {:work_started, %{work_id: "call-a", name: "Ontology memory", agent_type: "self"}} =
               Enum.at(events, 1)

      assert Map.keys(state.work) == ["call-a"]

      {events, [], state} = agy_feed([prompt_end(stop)], state)
      assert work_events(events) == [{:work_done, %{work_id: "call-a", status: status}}]
      assert {:turn_done, _} = List.last(events)
      assert state.work == %{}
    end

    # A launch that fails ends its subagent failed at once.
    {events, [], state} =
      agy_feed(
        [
          hd(launch("call-f", "Echo Runner")),
          agy_update(%{
            "sessionUpdate" => "tool_call_update",
            "toolCallId" => "call-f",
            "status" => "failed"
          })
        ],
        agy_turn()
      )

    assert [{:work_done, %{work_id: "call-f", status: :failed}}] = work_events(events)
    assert state.work == %{}
  end

  @tag spec: "ontic.harness.acp.req.agy_background_subagents"
  test "each subagent's <uuid>:<call> calls stay off the parent's rows and count toward their own launch, and a conversation with no live launch opens nothing" do
    {_events, [], state} = agy_feed(launch("call-a", "Ontology memory"), agy_turn())

    # With no store, the only unclaimed launch takes the first conversation.
    {events, lines, state} =
      agy_feed(
        [
          child_call("#{@memory}:call_1", "bw list"),
          agy_update(%{
            "sessionUpdate" => "tool_call_update",
            "toolCallId" => "#{@memory}:call_1",
            "status" => "completed",
            "rawOutput" => "3 tickets"
          }),
          child_call("#{@memory}:call_1", "bw list", "completed"),
          child_call("#{@memory}:call_3", "bw show ont-1")
        ] ++
          launch("call-b", "Echo Runner") ++
          [
            child_call("#{@echo}:call_2", "echo hi"),
            agy_permission(41, "#{@echo}:call_4", "rm -rf /tmp/x")
          ],
        state
      )

    assert lines == []

    assert for(
             {k, _} = e <- events,
             k not in [:tool_started, :tool_updated, :work_started],
             do: e
           ) ==
             [
               {:work_updated, %{work_id: "call-a", tool_uses: 1, last_action: "Bash"}},
               {:work_updated, %{work_id: "call-a", tool_uses: 2, last_action: "Bash"}},
               {:work_updated, %{work_id: "call-b", tool_uses: 1, last_action: "Bash"}},
               {:approval_requested,
                %{
                  request_id: 41,
                  call_id: "#{@echo}:call_4",
                  tool: "Bash",
                  input_summary: "rm -rf /tmp/x",
                  work_id: "call-b"
                }}
             ]

    # The only tool rows are call-b's own launch.
    assert for(
             {k, %{call_id: id}} <- events,
             k in [:tool_started, :tool_updated],
             uniq: true,
             do: id
           ) ==
             ["call-b"]

    assert Map.keys(state.tools) |> Enum.sort() == ["call-a", "call-b"]

    # A conversation no live launch takes counts as pending and never opens
    # work under its own id; after three more misses it is dropped, and its
    # permission request still asks, with no work_id.
    {events, [], state} =
      agy_feed(
        for(n <- 5..9, do: child_call("#{@stray}:call_#{n}", "ls")) ++
          [agy_permission(42, "#{@stray}:call_10", "ls")],
        state
      )

    assert [{:approval_requested, ask}] = events
    refute Map.has_key?(ask, :work_id)
    assert state.children[@stray] == :closed

    {events, [], state} = agy_feed([prompt_end("end_turn")], state)

    assert events |> work_events() |> Enum.sort() == [
             {:work_done, %{work_id: "call-a", status: :completed}},
             {:work_done, %{work_id: "call-b", status: :completed}}
           ]

    # The next turn keeps the ended conversations closed: a late call from
    # one is dropped and leaves the new launch to its own subagent.
    state = %{state | prompt: 8, pending: %{8 => {"session/prompt", nil}}}
    {_events, [], state} = agy_feed(launch("call-c", "Echo Runner"), state)

    assert state.children[@memory] == :closed
    assert state.children[@echo] == :closed

    {events, [], state} =
      agy_feed(
        [
          child_call("#{@memory}:call_11", "bw list"),
          agy_permission(43, "#{@echo}:call_12", "ls")
        ],
        state
      )

    assert [{:approval_requested, ask}] = events
    refute Map.has_key?(ask, :work_id)
    assert state.launched == ["call-c"]
  end
end
