defmodule Ontic.Harness.CodexTest do
  # Ontic.Harness.Codex on codex-cli 0.174.0's schema and the recordings in
  # test/fixtures/codex (spike S0c's and the synthetic ones built from them):
  # the module's functions line by line, and whole sessions through
  # Runtime.start_session/2 against test/fixtures/codex/fake_app_server, a
  # fake that replays a recording and logs its start, its stdin and what it
  # printed, in order. No model call.
  use Ontic.RuntimeCase, async: true

  @moduletag :harness

  import Phoenix.ConnTest, only: [build_conn: 0, get: 2]
  import Phoenix.LiveViewTest
  import Ontic.ToolsHelpers, only: [session!: 1, session!: 2, ctx: 1, put_env: 2]

  alias Ontic.{Agents, FakeHarness, Holds, Repo, Runtime, Tools}
  alias Ontic.Harness.Codex
  alias Ontic.Harness.Codex.Schema
  alias Ontic.Holds.Hold
  alias Ontic.Runtime.Gate
  alias Ontic.Runtime.Gate.{Call, Normalize, Rows}
  alias Ontic.Runtime.Launch
  alias Ontic.Runtime.Session.Core
  alias Ontic.Sessions.{Session, Turn}

  @endpoint OnticWeb.Endpoint

  @fixtures Path.expand("../../fixtures/codex", __DIR__)
  @fake Path.join(@fixtures, "fake_app_server")
  @bin Path.expand("../../support/bin", __DIR__)
  @shims "/Users/example/.local/bin"

  defmodule AskGate do
    @moduledoc false
    # Stands in for the gate where a test needs one answer: ask/2 answers
    # what :codex_test_gate says and reports each call to the test.
    def ask(call, context) do
      send(Ontic.Env.fetch!(:codex_test_pid), {:ask, call, context})
      Ontic.Env.fetch!(:codex_test_gate)
    end

    def answer(call, context) do
      send(Ontic.Env.fetch!(:codex_test_pid), {:answer, call, context})
      {:deny, "#{call.server} is not mounted for this agent."}
    end
  end

  ## Fixtures

  defp records(name) do
    @fixtures
    |> Path.join(name)
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  # A recording's handshake, everything before its first turn/start:
  # initialize, initialized, thread/start and its notice, the MCP status.
  defp handshake_records(name \\ "turn_basic.jsonl") do
    name
    |> records()
    |> Enum.take_while(&(not match?(%{"dir" => "out", "msg" => %{"method" => "turn/start"}}, &1)))
  end

  # A recording through its nth turn/completed.
  defp through_turn(records, n) do
    {taken, _seen} =
      Enum.reduce_while(records, {[], 0}, fn record, {taken, seen} ->
        seen =
          if match?(%{"msg" => %{"method" => "turn/completed"}}, record), do: seen + 1, else: seen

        if seen == n,
          do: {:halt, {[record | taken], seen}},
          else: {:cont, {[record | taken], seen}}
      end)

    Enum.reverse(taken)
  end

  # A fake bearer, built here so no token shape is committed.
  defp fake_bearer, do: Enum.join(["tok", "test", "123"], "-")

  defp launch(attrs) do
    struct!(
      %Launch{
        session_id: "0193f1c2-7a4e-7b10-9c3d-5e6f7a8b9c0d",
        harness: :codex,
        executable: "/shims/codex",
        argv: ["app-server"],
        env: [],
        cwd: "/tmp/ontic-work",
        model: "gpt-5.6-luna",
        profile: "work",
        profile_home: "/tmp/ontic-test/.codex-work",
        instructions: "Answer briefly.",
        permission: :ask,
        mcpd_mounts: []
      },
      attrs
    )
  end

  defp decode(iodata) do
    iodata
    |> IO.iodata_to_binary()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  # Replays a recording through the module: "in" lines go to handle_line/2,
  # and each recorded turn/start is the owner's prompt going in through
  # command/2. Returns {events, written messages, state}.
  defp replay(records, state) do
    {events, written, state, asked} =
      Enum.reduce(records, {[], [], state, []}, fn
        %{"dir" => "in", "msg" => msg}, {events, written, state, asked} ->
          {e, r, state} = Codex.handle_line(Jason.encode!(msg), state)
          r = Enum.flat_map(r, &decode/1)
          {events ++ e, written ++ r, state, asked ++ skills_ids(r)}

        %{"dir" => "out", "msg" => %{"method" => "turn/start", "params" => params}},
        {events, written, state, asked} ->
          {e, r, state} = answer_skills(asked, state)
          [%{"text" => text}] = params["input"]
          prompt = %{message_id: params["clientUserMessageId"], text: text, context: nil}
          {:write, data, state} = Codex.command({:prompt, prompt}, state)
          {events ++ e, written ++ r ++ decode(data), state, []}

        _other, acc ->
          acc
      end)

    {e, r, state} =
      if state.phase == :ready, do: answer_skills(asked, state), else: {[], [], state}

    {events ++ e, written ++ r, state}
  end

  # The recordings predate skills/list; like the fake app-server, an empty
  # list answers it, before the next prompt or once the thread is ready.
  defp skills_ids(written), do: for(%{"id" => id, "method" => "skills/list"} <- written, do: id)

  defp answer_skills(ids, state) do
    Enum.reduce(ids, {[], [], state}, fn id, {events, out, state} ->
      reply = %{"id" => id, "result" => %{"data" => [%{"cwd" => "", "skills" => []}]}}
      {e, r, state} = Codex.handle_line(Jason.encode!(reply), state)
      {events ++ e, out ++ Enum.flat_map(r, &decode/1), state}
    end)
  end

  defp started(attrs \\ %{}) do
    {[init], state} = attrs |> launch() |> Codex.handshake()
    {decode(init), state}
  end

  # A module state whose thread is ready, after the recorded handshake.
  defp ready(attrs \\ %{}) do
    {_init, state} = started(attrs)
    {_events, _written, state} = replay(handshake_records(), state)
    state
  end

  defp line(msg), do: Jason.encode!(msg)

  @tag spec: "ontic.harness.codex.one_turn_at_a_time"
  test "steer targets the active turn and counts as read once Codex records it" do
    assert Codex.steers() == :turn
    state = ready()
    prompt = %{message_id: "m-1", text: "start", context: nil, turn_seq: 1}
    assert {:error, :no_turn} = Codex.command({:steer, prompt}, state)
    {:write, start, state} = Codex.command({:prompt, prompt}, state)
    [%{"id" => request}] = decode(start)
    assert {:error, :no_turn} = Codex.command({:steer, prompt}, state)

    {[], [], state} =
      Codex.handle_line(line(%{id: request, result: %{turn: %{id: "active"}}}), state)

    prompt = %{prompt | message_id: "m-2", text: "redirect"}
    assert {:error, :no_turn} = Codex.command({:steer, %{prompt | turn_seq: 2}}, state)
    {:write, wire, pending} = Codex.command({:steer, prompt}, state)
    assert [%{"method" => "turn/steer", "id" => id, "params" => params}] = decode(wire)

    assert params == %{
             "expectedTurnId" => "active",
             "threadId" => state.thread,
             "input" => Codex.turn_params(prompt, state)["input"],
             "clientUserMessageId" => "m-2"
           }

    for response <- [%{error: %{code: -1}}, %{result: %{turnId: "stale"}}] do
      assert {[{:steer_result, %{message_id: "m-2", accepted: false}}], [], next} =
               Codex.handle_line(line(Map.put(response, :id, id)), pending)

      assert next.turn == state.turn
    end

    # Taking it is not reading it: that is the item Codex records (0.179.0).
    {[], [], taken} =
      Codex.handle_line(line(%{id: id, result: %{turnId: "active"}}), pending)

    item = %{type: "userMessage", id: "u-2", clientId: "m-2", content: []}

    read =
      line(%{
        method: "item/started",
        params: %{threadId: state.thread, turnId: "active", item: item}
      })

    assert {[{:steer_result, %{message_id: "m-2", accepted: true}}], [], next} =
             Codex.handle_line(read, taken)

    assert {[], [], ^next} = Codex.handle_line(read, next)

    {:write, _, cancelling} = Codex.command(:cancel, state)
    assert {:error, :no_turn} = Codex.command({:steer, prompt}, cancelling)

    # turn/completed fails and clears unanswered turn/steer requests; late replies are ignored.
    {:write, s1, st} =
      Codex.command(
        {:steer, %{message_id: "steer-1", text: "First nudge", context: nil, turn_seq: 1}},
        state
      )

    [%{"id" => s1_id}] = decode(s1)

    completed =
      line(%{
        "method" => "turn/completed",
        "params" => %{
          "threadId" => st.thread,
          "turn" => %{"id" => "active", "status" => "completed"}
        }
      })

    {events, [], after_turn} = Codex.handle_line(completed, st)

    assert events == [
             {:steer_result, %{message_id: "steer-1", accepted: false}},
             {:turn_done, %{stop: :end_turn}}
           ]

    assert {[], [], _} =
             Codex.handle_line(
               line(%{"id" => s1_id, "result" => %{"turnId" => "active"}}),
               after_turn
             )
  end

  defp on_thread(%{"msg" => %{"params" => %{"threadId" => _}}} = record, thread),
    do: put_in(record, ["msg", "params", "threadId"], thread)

  defp on_thread(record, _thread), do: record

  @tag spec: "ontic.harness.codex.write_fence"
  test "the gate answers a native request in Run free, and Ask me sends it to the owner" do
    params = %{itemId: "call", threadId: "t", turnId: "turn", command: "date", cwd: "/tmp"}
    msg = line(%{id: 7, method: "item/commandExecution/requestApproval", params: params})

    for mode <- [:run_free, :gate_answered] do
      state = %{ready() | native?: true, mode: mode}
      assert {[], [answer], _} = Codex.handle_line(msg, state)
      assert [%{"id" => 7, "result" => %{"decision" => "accept"}}] = decode(answer)
    end

    assert {[approval_requested: _], [], _} =
             Codex.handle_line(msg, %{ready() | native?: true, mode: :ask})
  end

  @tag :capture_log
  @tag spec: "ontic.harness.codex.write_fence"
  test "native MCP items from another server end the session, and native handshake stops without a trusted hook" do
    state = %{ready() | native?: true}

    for method <- ["item/started", "item/completed"], server <- ["external", nil] do
      item = %{type: "mcpToolCall", id: "call", server: server, tool: "read", arguments: %{}}
      msg = line(%{method: method, params: %{threadId: "child", item: item}})
      assert {events, [], %{phase: :failed}} = Codex.handle_line(msg, state)
      assert Enum.any?(events, &match?({:turn_failed, _}, &1))
      refute Enum.any?(events, &match?({:tool_started, _}, &1))
    end

    {[%{"id" => init}], state} = started(%{native?: true})

    assert {:write, [], state} =
             Codex.command({:prompt, %{message_id: "first", text: "hello", context: nil}}, state)

    {[], writes, state} =
      Codex.handle_line(line(%{id: init, result: %{userAgent: "ontic/0.177.1"}}), state)

    assert [%{"method" => "initialized"}, %{"method" => "account/read", "id" => account}] =
             decode(writes)

    for result <- [%{}, %{account: nil}, %{account: %{type: "unknown"}}] do
      assert {_, [], %{phase: :failed}} =
               Codex.handle_line(line(%{id: account, result: result}), state)
    end

    {[], writes, state} =
      Codex.handle_line(line(%{id: account, result: %{account: %{type: "chatgpt"}}}), state)

    assert [%{"method" => "hooks/list", "id" => id}] = decode(writes)

    {{events, [], failed}, log} =
      ExUnit.CaptureLog.with_log(fn ->
        Codex.handle_line(line(%{id: id, result: %{data: []}}), state)
      end)

    assert failed.phase == :failed
    assert Enum.any?(events, &match?({:turn_failed, _}, &1))
    assert log =~ "session=#{state.session}"
    assert log =~ "Codex did not verify the Ontic hook and workspace sandbox."
    refute log =~ "hello"
  end

  ## The fake app-server

  defp script!(records, name \\ "script.jsonl") do
    path = Path.join(Ontic.TestTmp.dir!("codex-script"), name)
    File.write!(path, Enum.map_join(records, "", &(Jason.encode!(&1) <> "\n")))
    path
  end

  # Points the runtime at the fake app-server replaying the script, as the
  # codex agent shim of a tmp registry; returns %{log, registry, homes}.
  defp fake_codex!(script, extra_env \\ []) do
    log = Path.join(Ontic.TestTmp.dir!("fake-codex"), "codex.log")

    fake =
      FakeHarness.setup(
        profile_env: [{"FAKE_CODEX_SCRIPT", script}, {"FAKE_CODEX_LOG", log}] ++ extra_env
      )

    codex = Path.join(fake.shims, "codex")
    File.rm!(codex)
    File.ln_s!(@fake, codex)
    put_env(Ontic.Harness, modules: %{})
    %{log: log, root: fake.root}
  end

  defp home(fake, profile), do: Path.join([fake.root, "homes", "codex-#{profile}"])

  defp rollout!(%{"home" => home, "id" => id}) do
    path = Path.join([home, "sessions", "rollout-2026-12-05-#{id}.jsonl"])
    File.mkdir_p!(Path.dirname(path))
    File.touch!(path)
  end

  defp fake_log(log) do
    case File.read(log) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
      {:error, _} -> []
    end
  end

  defp stdin(log), do: for(%{"stdin" => msg} <- fake_log(log), do: msg)
  defp starts(log), do: for(%{"start" => start} <- fake_log(log), do: start)
  defp sent(log, method), do: for(%{"method" => ^method} = msg <- stdin(log), do: msg)

  defp agent!(attrs \\ %{}) do
    triage = Ontic.Projects.get_by_slug("triage", as: :owner)

    {:ok, %{agent: agent}} =
      Agents.create(
        :owner,
        Map.merge(
          %{
            slug: "codex-#{System.unique_integer([:positive])}",
            name: "Codex test agent",
            kind: :chat,
            project_id: triage.id,
            harness: :codex,
            model: "gpt-5.6-luna",
            profile: "work",
            permission: :ask,
            instructions: "You are the triage PM. Answer from the ontology."
          },
          attrs
        )
      )

    agent
  end

  # A Codex agent on the personal project.
  defp personal_agent!(profile) do
    env = Ontic.ToolsHelpers.env_project!()
    agent!(%{project_id: env.id, profile: profile, name: "Env PM"})
  end

  defp usage_bin!(rows) do
    file = Path.join(Ontic.TestTmp.dir!("agent-usage"), "out.json")
    File.write!(file, Jason.encode!(rows))

    put_env(Ontic.Usage,
      env: [{"PATH", @bin <> ":" <> System.get_env("PATH", "")}, {"FAKE_AGENT_USAGE_OUT", file}]
    )
  end

  defp holds(kind), do: Repo.all(from h in Hold, where: h.kind == ^kind, order_by: h.n)

  ## The schema contract

  @tag spec: "ontic.harness.codex.schema_contract"
  @tag spec: "ontic.harness.codex.scenario.requests_validate"
  @tag spec: "ontic.harness.codex.scenario.stale_fixture_fails"
  test "every message the module writes and every recorded line validates against the pinned schema, and a stale fixture fails" do
    {[initialize], state} = started(%{cwd: "/tmp/T/triage"})
    initialize_reply = line(%{"id" => 1, "result" => %{"userAgent" => "ontic/0.174.0 (Mac OS)"}})

    {[], written, state} = Codex.handle_line(initialize_reply, state)
    [initialized, thread_start] = Enum.flat_map(written, &decode/1)
    assert thread_start["params"]["cwd"] == "/tmp/T/triage"

    {[], [status, skills, models], _state} =
      Codex.handle_line(line(%{"id" => 2, "result" => %{"thread" => %{"id" => "thr_01"}}}), state)

    {_, resuming} = started(%{resume_id: "thr_01"})
    {[], [_initialized, resume], _state} = Codex.handle_line(initialize_reply, resuming)

    state = ready()

    {:write, turn_start, state} =
      Codex.command(
        {:prompt, %{message_id: "m-1", text: "What's open?", context: nil, turn_seq: 1}},
        state
      )

    {_events, _written, state} =
      Codex.handle_line(
        line(%{
          "id" => 5,
          "result" => %{"turn" => %{"id" => "turn_9", "items" => [], "status" => "inProgress"}}
        }),
        state
      )

    {:write, steer, _state} =
      Codex.command(
        {:steer, %{message_id: "m-2", text: "redirect", context: nil, turn_seq: 1}},
        state
      )

    {:write, interrupt, _state} = Codex.command(:cancel, state)

    {[], [unsupported], _state} =
      Codex.handle_line(line(%{"id" => 44, "method" => "item/tool/call", "params" => %{}}), state)

    requests = %{
      41 => "item/commandExecution/requestApproval",
      42 => "item/fileChange/requestApproval",
      43 => "mcpServer/elicitation/request"
    }

    answers =
      for verdict <- ~w(accept decline cancel),
          {id, kind} <- [{41, :command}, {42, :file}, {43, :elicitation}],
          do: decode(Codex.answer_line(%{request_id: id, kind: kind}, verdict))

    messages =
      [initialize, initialized, thread_start] ++
        decode(status) ++
        decode(skills) ++
        decode(models) ++
        decode(resume) ++
        decode(turn_start) ++
        decode(steer) ++
        decode(interrupt) ++
        List.flatten(answers) ++ decode(unsupported)

    assert Enum.map(messages, &(&1["method"] || "answer")) |> Enum.uniq() ==
             ~w(initialize initialized thread/start mcpServerStatus/list skills/list model/list thread/resume turn/start turn/steer turn/interrupt answer)

    refute Map.has_key?(get_in(thread_start, ["params", "config"]) || %{}, "mcp_servers")

    for message <- messages do
      assert :ok = Schema.validate(message, :client, requests), inspect(message)
    end

    assert Schema.validate_recordings(@fixtures) == []

    dir = Ontic.TestTmp.dir!("codex-fixtures")

    for name <- ["turn_basic.jsonl", "stale/v1_turn_start.jsonl"],
        do: File.cp!(Path.join(@fixtures, name), Path.join(dir, Path.basename(name)))

    assert [error | _] = Schema.validate_recordings(dir)
    assert error =~ "v1_turn_start.jsonl:1"
    assert error =~ "turn/start"

    assert Enum.join(Schema.validate_recordings(dir), "\n") =~
             "params.conversationId is not in the schema"
  end

  ## Launch

  @tag spec: "ontic.harness.codex.launch_profile"
  @tag spec: "ontic.harness.codex.mcp_only_ontic"
  @tag spec: "ontic.harness.codex.scenario.launch_team_home"
  test "the session runs the codex shim with app-server under the profile's CODEX_HOME, the token only in its env" do
    put_env(Launch, shim_dir: @shims)
    agent = personal_agent!("team")
    version = Agents.current_version(agent)

    {:ok, launch} =
      Launch.build(version, %{id: Ecto.UUID.generate(), kind: :chat, token: fake_bearer()}, nil)

    assert launch.executable == Path.join(@shims, "codex")
    assert "app-server" in Codex.argv(launch)
    refute Enum.any?(Codex.argv(launch), &(&1 =~ ~r/\bcx\b/ or &1 =~ fake_bearer()))

    # The session, on the fake shim of a tmp registry mapping team to its home.
    fake = fake_codex!(script!(handshake_records()))
    team_home = home(fake, "team")
    id = start!(agent)
    await_event(id, {:session_started, _})

    [start] = starts(fake.log)
    assert start["env"]["CODEX_HOME"] == team_home
    token = start["env"]["ONTIC_MCP_TOKEN"]
    assert is_binary(token) and token != ""
    assert hd(start["argv"]) == "app-server"
    refute Enum.any?(start["argv"], &String.contains?(&1, token))

    for path <- Path.wildcard(Path.join(team_home, "**"), match_dot: true),
        File.regular?(path),
        do: refute(File.read!(path) =~ token)

    assert eventually(fn -> Repo.get!(Session, id).binary_version == "0.173.0" end)
  end

  @tag spec: "ontic.harness.codex.project_settings"
  test "a project's settings about Ontic's server stay out, and the thread says so" do
    fake = fake_codex!(script!(handshake_records()))
    env = Ontic.ToolsHelpers.env_project!()
    project = Ontic.Paths.workdir(Ontic.Projects.Project.folder(env))
    File.mkdir_p!(Path.join(project, ".codex"))
    settings = ~s([mcp_servers.ontic]\nhttp_headers={"X-Project"="yes"})
    File.write!(Path.join(project, ".codex/config.toml"), settings)

    id = start!(agent!(%{project_id: env.id, profile: "personal"}))
    %{event: {:notice, %{text: text}}} = await_event(id, {:notice, %{text: "The project's" <> _}})
    assert text =~ "change ontic, which only Ontic may set"

    [%{"argv" => argv}] = starts(fake.log)
    assert "projects={" <> trust = Enum.find(argv, &String.starts_with?(&1, "projects="))
    assert trust =~ ~s("#{project}"={trust_level="untrusted"})
  end

  @tag spec: "ontic.harness.codex.mcp_only_ontic"
  @tag spec: "ontic.harness.codex.scenario.mcp_argv"
  @tag spec: "ontic.harness.codex.scenario.no_mounts_disables_mcpd"
  test "the argv names ontic through -c with bearer_token_env_var and disables every other configured server" do
    fake = FakeHarness.setup()
    put_env(Ontic.Harness, modules: %{})
    work = Path.join([fake.root, "homes", "codex-work"])
    File.mkdir_p!(work)

    File.write!(Path.join(work, "config.toml"), """
    model = "gpt-5.6"

    [mcp_servers.mcpd]
    url = "http://127.0.0.1:7425/mcp"

    [mcp_servers.mcpd.http_headers]
    X-Mcpd-Client = "codex"

    [mcp_servers.slack]
    url = "http://127.0.0.1:7425/mcp/slack"
    http_headers_helper = "/usr/local/bin/mcpd-headers"

    [mcp_servers.exoterm-artifacts]
    url = "https://exoterm.dev/mcp/artifacts"

    [mcp_servers."figma"]
    command = "figma-mcp"

    [mcp_servers.jira]
    command = "issue-mcp"
    """)

    session = %{id: Ecto.UUID.generate(), kind: :chat, token: fake_bearer()}
    put_env(Ontic.Mcpd, base_url: "http://127.0.0.1:59999/")

    with_mounts = %{
      Agents.current_version(agent!(%{mcpd_mounts: ["slack", "jira"]}))
      | profile: "work"
    }

    without = Agents.current_version(agent!())

    {:ok, launch} = Launch.build(with_mounts, session, nil)
    plan = Codex.mcp_plan(launch.profile_home, launch.mcpd_mounts)
    argv = Codex.argv(%{launch | codex_mcp_plan: plan})

    {_init, state} = started(%{codex_mcp_plan: plan, mcpd_mounts: launch.mcpd_mounts})
    {events, _, _} = replay(handshake_records(), state)
    notices = for {:notice, %{text: text}} <- events, do: text
    assert Enum.any?(notices, &(&1 =~ "jira uses a local command" and &1 =~ "codex-profile sync"))
    refute Enum.any?(argv, &String.starts_with?(&1, "mcp_servers.jira.url="))
    refute "mcp_servers.jira.enabled=false" in argv

    flags =
      argv
      |> Enum.chunk_every(2, 1)
      |> Enum.flat_map(fn
        ["-c", value] -> [value]
        _ -> []
      end)

    assert ~s(mcp_servers.ontic.url="http://127.0.0.1:4849/mcp") in flags or
             Enum.any?(
               flags,
               &(&1 =~ ~r{^mcp_servers\.ontic\.url="http://127\.0\.0\.1:\d+/mcp"$})
             )

    assert ~s(mcp_servers.ontic.bearer_token_env_var="ONTIC_MCP_TOKEN") in flags
    assert "mcp_servers.exoterm-artifacts.enabled=false" in flags
    assert "mcp_servers.figma.enabled=false" in flags
    assert "mcp_servers.mcpd.enabled=false" in flags
    refute "mcp_servers.slack.enabled=false" in flags
    # A mount reaches mcpd at Ontic's configured URL, never the profile's.
    assert ~s(mcp_servers.slack.url="http://127.0.0.1:59999/mcp/slack") in flags
    assert "features.apps=false" in flags
    refute Enum.any?(argv, &String.contains?(&1, fake_bearer()))
    assert List.keyfind(launch.env, "ONTIC_MCP_TOKEN", 0) == {"ONTIC_MCP_TOKEN", fake_bearer()}

    {:ok, bare} = Launch.build(without, session, nil)
    bare_plan = Codex.mcp_plan(bare.profile_home, bare.mcpd_mounts)
    bare_flags = Codex.argv(%{bare | codex_mcp_plan: bare_plan})

    for server <- ~w(mcpd slack exoterm-artifacts figma jira),
        do: assert("mcp_servers.#{server}.enabled=false" in bare_flags)

    refute Enum.any?(
             bare_flags,
             &(&1 =~ "mcp_servers.ontic.enabled" or &1 =~ ~r/^mcp_servers\.(?!ontic\.)[^.]+\.url=/)
           )
  end

  ## Threads

  @tag spec: "ontic.harness.codex.thread_start_resume"
  @tag spec: "ontic.harness.codex.scenario.new_thread"
  @tag spec: "ontic.harness.codex.scenario.resume_thread"
  test "a new session starts a thread and stores its id; the next one resumes it with no context block" do
    agent = agent!()
    version = Agents.current_version(agent)
    instructions = version.instructions
    fake = fake_codex!(script!(through_turn(records("usage_two_turns.jsonl"), 1)))

    id = start!(agent, limits: %{idle_ms: 400})
    say!(id, "m-1", "What's open on triage?")
    await_event(id, {:turn_done, _})

    assert [
             %{"method" => "initialize"},
             %{"method" => "initialized"},
             %{"method" => "thread/start"} = start | _
           ] =
             stdin(fake.log)

    assert start["params"]["cwd"] == Ontic.Paths.workdir("triage")

    assert start["params"]["developerInstructions"] ==
             instructions
             |> Ontic.Agents.WritingRule.append()
             |> Ontic.Agents.HouseLines.append(Ontic.Tools.held(version),
               harness: :codex,
               runs_workers?: Ontic.Tools.grants?(version.tools, "workers.start")
             )

    assert [%{"params" => %{"threadId" => "thr_01", "input" => [%{"text" => first}]}}] =
             sent(fake.log, "turn/start")

    assert String.starts_with?(first, "<ontic-context>")

    await_status(id, :ended, 5_000)
    session = Repo.get!(Session, id)
    assert session.end_reason == :idle
    assert %{"harness" => "codex", "id" => "thr_01"} = session.pointer
    assert session.profile == "work" and session.harness_session_id == "thr_01"
    refute Codex.resumable?(session.pointer)
    rollout!(session.pointer)
    assert Codex.resumable?(session.pointer)

    again = fake_codex!(script!(records("resume_thread.jsonl")))
    next = start!(agent)
    say!(next, "m-2", "And ONT-14?")
    await_event(next, {:turn_done, _})

    assert [%{"params" => %{"threadId" => "thr_01"}}] = sent(again.log, "thread/resume")
    assert sent(again.log, "thread/start") == []

    assert [%{"params" => %{"input" => [%{"text" => "And ONT-14?"}]}}] =
             sent(again.log, "turn/start")

    assert Repo.get!(Session, next).harness_session_id == "thr_01"
  end

  ## Events

  @tag spec: "ontic.harness.codex.events_normalized"
  @tag spec: "ontic.harness.codex.scenario.fixture_events"
  test "notifications become events with Codex's item ids, and gated calls are named the way the floor reads them" do
    {events, _written, _state} = replay(records("turn_basic.jsonl"), started() |> elem(1))

    assert [
             {:text_delta, %{message_id: "msg_7", text: "Two "}},
             {:text_delta, %{message_id: "msg_7", text: "tickets"}}
           ] =
             for({:text_delta, _} = e <- events, do: e)

    assert [{:message_done, %{message_id: "msg_7", role: :assistant}}] =
             for({:message_done, _} = e <- events, do: e)

    tools = for {:tool_started, t} <- events, into: %{}, do: {t.call_id, t}
    assert Map.keys(tools) |> Enum.sort() == ~w(cmd_3 mcp_4 mcp_5)
    assert tools["cmd_3"].summary == "git status"
    assert tools["cmd_3"].name == "Bash"
    refute Gate.gated?(tools["cmd_3"].name)
    assert Gate.gated?(tools["mcp_4"].name)
    refute Gate.gated?(tools["mcp_5"].name)

    assert [_, _, _] = for({:tool_updated, %{status: :completed}} = e <- events, do: e)
    assert {:session_started, %{harness_session_id: "thr_01", version: "0.173.0"}} = hd(events)
    assert List.last(events) == {:turn_done, %{stop: :end_turn}}
  end

  @tag spec: "ontic.harness.codex.events_normalized"
  @tag spec: "ontic.harness.codex.scenario.unknown_method"
  @tag spec: "ontic.harness.codex.req.compaction"
  test "unknown notification methods yield nothing, and contextCompaction marks compaction" do
    state = ready()

    {:write, _, state} =
      Codex.command({:prompt, %{message_id: "m-1", text: "Hi", context: nil}}, state)

    delta = fn text ->
      line(%{
        "method" => "item/agentMessage/delta",
        "params" => %{
          "threadId" => "thr_01",
          "turnId" => "turn_1",
          "itemId" => "msg_8",
          "delta" => text
        }
      })
    end

    {e1, [], state} = Codex.handle_line(delta.("Two "), state)

    {[], [], ^state} =
      Codex.handle_line(
        line(%{"method" => "thread/futureNotice", "params" => %{"x" => 1}}),
        state
      )

    {e2, [], state} = Codex.handle_line(delta.("tickets"), state)

    assert e1 ++ e2 == [
             {:text_delta, %{message_id: "msg_8", text: "Two "}},
             {:text_delta, %{message_id: "msg_8", text: "tickets"}}
           ]

    assert state.turn != nil

    compaction = %{
      "method" => "item/completed",
      "params" => %{
        "threadId" => "thr_01",
        "turnId" => "turn_1",
        "item" => %{"type" => "contextCompaction", "id" => "cc_1"}
      }
    }

    assert {[{:compacted, %{message_id: "cc_1"}}], [], _state} =
             Codex.handle_line(line(compaction), state)
  end

  @tag spec: "ontic.harness.codex.one_turn_at_a_time"
  @tag spec: "ontic.harness.codex.scenario.mid_turn_message_waits"
  test "a message the running turn refuses is the next turn/start, after the turn's completion" do
    wait = Path.join(Ontic.TestTmp.dir!("codex-wait"), "go")

    refusal = [
      %{"dir" => "out", "msg" => %{"id" => 90, "method" => "turn/steer"}},
      %{
        "dir" => "in",
        "msg" => %{"id" => 90, "error" => %{"code" => -32_600, "message" => "not steerable"}}
      }
    ]

    script =
      Enum.flat_map(records("mid_turn.jsonl"), fn
        %{"dir" => "wait"} = record -> refusal ++ [%{record | "file" => wait}]
        record -> [record]
      end)

    fake = fake_codex!(script!(script))
    id = start!(agent!())
    say!(id, "m-1", "What's open on triage?")
    await_event(id, {:text_delta, %{message_id: "msg_3a"}})

    say!(id, "m-2", "Also check ONT-12")
    _ = :sys.get_state(Runtime.whereis(id))
    assert [_one] = sent(fake.log, "turn/start")

    File.write!(wait, "")
    await_event(id, {:turn_done, _})
    await_event(id, {:turn_done, _})

    log = fake_log(fake.log)

    completed =
      Enum.find_value(log, fn
        %{
          "printed" => %{
            "method" => "turn/completed",
            "params" => %{"turn" => %{"id" => "turn_3"}}
          },
          "n" => n
        } ->
          n

        _ ->
          nil
      end)

    starts = for %{"stdin" => %{"method" => "turn/start"} = msg, "n" => n} <- log, do: {n, msg}
    assert [{first, _}, {second, msg}] = starts
    assert first < completed and second > completed

    assert %{"threadId" => "thr_01", "input" => [%{"text" => "Also check ONT-12"}]} =
             msg["params"]
  end

  ## Approvals

  @tag spec: "ontic.harness.codex.approvals_ask_holds"
  @tag spec: "ontic.harness.codex.scenario.ask_allow_once"
  @tag spec: "ontic.harness.codex.scenario.ask_deny"
  @tag spec: "ontic.harness.codex.scenario.ontic_tool_no_hold"
  @tag spec: "ontic.runtime.floor.ask_once_only"
  @tag spec: "ontic.runtime.floor.ontic_tools_allowed"
  @tag spec: "ontic.runtime.floor.scenario.codex_and_acp_never_always"
  test "ask holds wait for Allow once and Deny, which answer accept and decline; Ontic's tool is accepted with no hold" do
    fake = fake_codex!(script!(records("approvals.jsonl")))
    id = start!(agent!())
    say!(id, "m-1", "Fetch the deps, then tidy notes.")

    %{event: {:approval_requested, ask}} =
      await_event(id, {:approval_requested, %{request_id: 41}})

    assert %{call_id: "cmd_41", tool: "Bash", input_summary: "mix deps.get"} = ask
    assert [hold_41] = holds(:ask)
    _ = :sys.get_state(Runtime.whereis(id))
    refute Enum.any?(stdin(fake.log), &(&1["id"] == 41))

    assert {:ok, _} = Holds.approve(:owner, hold_41)

    await_event(id, {:approval_requested, %{request_id: 43}})
    assert [_, hold_43] = holds(:ask)
    assert {:ok, _} = Holds.deny(:owner, hold_43)

    await_event(id, {:turn_done, %{stop: :end_turn}})

    answers =
      for %{"id" => rid, "result" => result} <- stdin(fake.log), into: %{}, do: {rid, result}

    assert answers == %{
             41 => %{"decision" => "accept"},
             43 => %{"decision" => "decline"},
             44 => %{"action" => "accept", "content" => %{}}
           }

    assert Repo.get!(Hold, hold_43.id).status == :denied
    assert length(holds(:ask)) == 2
    refute Jason.encode!(stdin(fake.log)) =~ ~r/ForSession|acceptWith|persist/

    [thread_start] = sent(fake.log, "thread/start")
    assert thread_start["params"]["approvalPolicy"] == "untrusted"
  end

  @tag spec: "ontic.harness.codex.approvals_ask_holds"
  @tag spec: "ontic.harness.codex.write_fence"
  @tag spec: "ontic.harness.codex.scenario.run_free_policy"
  @tag spec: "ontic.harness.codex.scenario.worker_no_fence"
  test "every thread runs danger-full-access with approvalPolicy untrusted, run free and ask alike" do
    demo = Ontic.TestTmp.dir!("demo")
    worktree = Path.join(Path.dirname(demo), "demo-wt-ont-12")
    File.mkdir_p!(worktree)

    for permission <- [:run_free, :ask] do
      fake = fake_codex!(script!(records("run_free.jsonl")))
      agent = agent!(%{kind: :worker_template, permission: permission})
      ticket = "ONT-12-#{permission}"
      id = start!(agent, kind: :worker, ticket_ref: ticket, worktree: worktree)
      say!(id, "m-1", "Commit and push.")
      await_event(id, {:turn_done, _})

      [thread_start] = sent(fake.log, "thread/start")
      assert thread_start["params"]["approvalPolicy"] == "untrusted"
      assert thread_start["params"]["approvalsReviewer"] == "user"
      assert thread_start["params"]["sandbox"] == "danger-full-access"
      assert thread_start["params"]["cwd"] == worktree

      written = Jason.encode!(stdin(fake.log)) <> Enum.join(hd(starts(fake.log))["argv"], " ")
      refute written =~ ~r/workspace-write|writable_?[rR]oots|workspaceWrite/
      Runtime.end_session(id)
      await_status(id, :ended)
    end
  end

  @tag spec: "ontic.harness.codex.approvals_ask_holds"
  @tag spec: "ontic.harness.codex.scenario.run_free_from_the_gate"
  @tag spec: "ontic.runtime.floor.run_free_no_floor"
  test "a run-free request is answered from the hook's gate check, or from the gate when no hook checked it" do
    demo = Ontic.TestTmp.dir!("demo")
    worktree = Path.join(Path.dirname(demo), "demo-wt-ont-13")
    File.mkdir_p!(worktree)
    proceed = Path.join(demo, "hook-checked")

    {before_hook, after_hook} =
      Enum.split_while(records("run_free_floor.jsonl"), fn record ->
        not match?(
          %{"msg" => %{"method" => "item/started", "params" => %{"item" => %{"id" => "cmd_1"}}}},
          record
        )
      end)

    script = before_hook ++ [%{"dir" => "wait", "file" => proceed} | after_hook]
    fake = fake_codex!(script!(script))
    agent = agent!(%{kind: :worker_template, permission: :run_free})
    id = start!(agent, kind: :worker, ticket_ref: "ONT-13", worktree: worktree)
    say!(id, "m-1", "Clean up the old files.")

    # The hook's check recorded a deny for cmd_1 before Codex asked about
    # it, and Codex's request reads that verdict instead of a second check.
    :ok = Rows.checked!(id, "cmd_1", :deny)

    File.touch!(proceed)
    await_event(id, {:turn_done, %{stop: :end_turn}})

    answers =
      for %{"id" => rid, "result" => result} <- stdin(fake.log), into: %{}, do: {rid, result}

    # cmd_2, `rm /srv/ontic-floor/keep.txt` outside the worktree, which no hook
    # checked, met the gate through Codex's own request, and Run free let it run.
    assert answers == %{60 => %{"decision" => "decline"}, 61 => %{"decision" => "accept"}}
    assert Rows.checked?(id, "cmd_2")
    assert holds(:tool) == [] and holds(:ask) == []
  end

  @tag spec: "ontic.harness.codex.approvals_ask_holds"
  @tag spec: "ontic.harness.codex.scenario.outside_cwd_held"
  @tag spec: "ontic.runtime.floor.delete_roots"
  @tag spec: "ontic.runtime.floor.ask_once_only"
  @tag spec: "ontic.runtime.floor.run_free_no_floor"
  test "the gate checks each request at the command's own cwd: Run free runs a delete outside the worktree, ask-me holds it" do
    worktree = "/srv/ontic-wt"
    outside = "/srv/ontic-floor"
    agent = agent!()
    session = session!(agent, %{cwd: worktree})

    context =
      Gate.context(
        cwd: worktree,
        worktree: worktree,
        tmpdir: "/private/var/folders/q1/T",
        scratchpad: "/private/tmp/claude-501/s/abc",
        home: "/Users/example",
        mode: :run_free
      )

    :ok =
      Rows.open(
        session.id,
        Map.merge(context, %{
          agent_id: agent.id,
          project_id: agent.project_id,
          kind: :chat,
          pid: self()
        })
      )

    on_exit(fn -> Rows.close(session.id) end)

    request = fn id, command, cwd ->
      line(%{
        "method" => "item/commandExecution/requestApproval",
        "id" => id,
        "params" => %{
          "threadId" => "thr_01",
          "turnId" => "turn_1",
          "itemId" => "cmd_#{id}",
          "startedAtMs" => 1,
          "command" => "/bin/zsh -lc '#{command}'",
          "cwd" => cwd
        }
      })
    end

    decision = fn [reply] -> Jason.decode!(IO.iodata_to_binary(reply))["result"]["decision"] end

    prompt = fn permission ->
      state = ready(%{session_id: session.id, cwd: worktree, permission: permission})

      {:write, _, state} =
        Codex.command({:prompt, %{message_id: "m-1", text: "Tidy up.", context: nil}}, state)

      state
    end

    # Run free: every delete runs, in the worktree and outside it, with no hold.
    free = prompt.(:run_free)
    assert {[], reply, free} = Codex.handle_line(request.(70, "rm keep.txt", worktree), free)
    assert decision.(reply) == "accept"

    for {id, command} <- [
          {71, "rm keep.txt"},
          {72, "git clean -fdx"},
          {73, ~s(find . -name "*.log" -delete)}
        ] do
      assert {[], reply, _} = Codex.handle_line(request.(id, command, outside), free)
      assert decision.(reply) == "accept", command
    end

    assert holds(:tool) == []

    # Ask: a session allowance for rm -rf build covers it in the worktree,
    # never from outside, where the ask offers only Allow once and Deny.
    :ok = Rows.update(session.id, &Map.put(&1, :mode, :ask))
    ask = prompt.(:ask)
    build = %{tool: "Bash", input: %{"command" => "/bin/zsh -lc 'rm -rf build'"}, cwd: worktree}

    :ok =
      Rows.allow_session!(
        session.id,
        Call.session_key(Normalize.call(build, Rows.get(session.id)))
      )

    assert {[], reply, ask} = Codex.handle_line(request.(80, "rm -rf build", worktree), ask)
    assert decision.(reply) == "accept"

    assert {[{:approval_requested, %{request_id: 81}}], [], _} =
             Codex.handle_line(request.(81, "rm -rf build", outside), ask)

    assert [asked] = holds(:ask)
    assert asked.payload["cwd"] == outside
    assert asked.payload["offers"] == ~w(allow_once deny)
  end

  ## Stop

  @tag spec: "ontic.harness.codex.interrupt"
  @tag spec: "ontic.harness.codex.scenario.stop_mid_turn"
  test "Stop writes turn/interrupt for the thread and running turn, and the next prompt goes to the same process" do
    fake = fake_codex!(script!(records("stop_mid_turn.jsonl")))
    id = start!(agent!())
    say!(id, "m-1", "Check every board.")
    await_event(id, {:message_done, %{message_id: "msg_9"}})
    %{os_pid: os_pid} = Runtime.info(id)

    :ok = Runtime.stop_turn(id)
    %{event: {:turn_done, done}} = await_event(id, {:turn_done, _})
    assert done.stop == :cancelled
    await_status(id, :idle)

    say!(id, "m-2", "Look at ONT-14 instead")
    await_event(id, {:turn_done, %{stop: :end_turn}})

    assert [%{"params" => %{"threadId" => "thr_01", "turnId" => "turn_9"}}] =
             sent(fake.log, "turn/interrupt")

    assert [_, %{"params" => %{"threadId" => "thr_01"}}] = sent(fake.log, "turn/start")
    assert %{os_pid: ^os_pid} = Runtime.info(id)
    assert [_one] = starts(fake.log)
  end

  @tag spec: "ontic.harness.codex.interrupt"
  @tag spec: "ontic.harness.codex.approvals_ask_holds"
  @tag spec: "ontic.harness.codex.scenario.stop_with_open_ask"
  test "Stop answers an open request cancel and settles its ask; a later tap writes nothing" do
    fake = fake_codex!(script!(records("stop_open_ask.jsonl")))
    id = start!(agent!())
    say!(id, "m-1", "Clean the build.")
    await_event(id, {:approval_requested, %{request_id: 42}})
    [hold] = holds(:ask)
    assert OnticWeb.ThreadLive.Thread.ask(id, 42).id == hold.id

    :ok = Runtime.stop_turn(id)
    await_event(id, {:turn_done, %{stop: :cancelled}})
    await_status(id, :idle)

    settled = Repo.get!(Hold, hold.id)
    assert settled.status == :withdrawn and settled.result == Holds.turn_receipt()

    assert {:error, :decided} = Holds.approve(:owner, hold)
    _ = :sys.get_state(Runtime.whereis(id))

    assert [%{"result" => %{"decision" => "cancel"}}] =
             for(%{"id" => 42} = m <- stdin(fake.log), do: m)

    assert [%{"params" => %{"turnId" => "turn_10"}}] = sent(fake.log, "turn/interrupt")
  end

  ## Usage, quota and login

  @tag spec: "ontic.harness.codex.usage"
  @tag spec: "ontic.harness.codex.scenario.usage_two_turns"
  test "usage records each turn's own tokens from thread totals, and the session sums its turns" do
    # Codex's own config can set a tier that nobody picked in Ontic.
    fast = fn
      %{"dir" => "in", "msg" => %{"result" => %{"thread" => _}}} = record ->
        put_in(record, ["msg", "result", "serviceTier"], "priority")

      record ->
        record
    end

    fake_codex!(script!(Enum.map(records("usage_two_turns.jsonl"), fast)))
    id = start!(agent!())
    say!(id, "m-1", "What's open?")
    %{event: {:usage, first}} = await_event(id, {:usage, _})
    assert first.cost_usd == nil
    await_event(id, {:turn_done, _})
    say!(id, "m-2", "And ONT-14?")
    await_event(id, {:turn_done, _})

    assert eventually(fn -> Repo.get!(Session, id).usage["input"] == 10_500 end)
    [one, two] = Repo.all(from t in Turn, where: t.session_id == ^id, order_by: t.seq)
    assert %{"input" => 6_000, "cache_read" => 2_000, "output" => 200} = one.usage
    assert %{"input" => 4_500, "cache_read" => 3_000, "output" => 700} = two.usage

    assert %{"input" => 10_500, "cache_read" => 5_000, "output" => 900} =
             Repo.get!(Session, id).usage

    refute Map.has_key?(two.usage, "cost_usd")

    assert %{"model" => "gpt-5.6-luna", "model_confirmed" => true, "binary_version" => "0.173.0"} =
             two.usage

    refute Map.has_key?(two.usage, "models")
    refute Map.has_key?(Repo.get!(Session, id).usage, "model")

    # Each turn says the tier it ran at. The session's own stays what the thread picked,
    # which decides whether it can resume.
    assert one.usage["service_tier"] == "priority" and two.usage["service_tier"] == "priority"
    assert %{service_tier: nil} = session = Repo.get!(Session, id)
    refute Map.has_key?(session.usage, "service_tier")
  end

  @tag spec: "ontic.runtime.session.req.turn_model"
  test "a turn Codex moves to another model, and a thread switched between turns, keep the names that answered" do
    thread = "thr_01"

    # Codex names the new model just before it counts the turn's tokens.
    {records, _turn} =
      Enum.flat_map_reduce(records("usage_two_turns.jsonl"), 0, fn
        %{"msg" => %{"method" => "thread/tokenUsage/updated", "params" => params}} = record, 0 ->
          rerouted = %{
            "threadId" => thread,
            "turnId" => params["turnId"],
            "fromModel" => "gpt-5.6-luna",
            "toModel" => "gpt-5.6-terra",
            "reason" => "highRiskCyberActivity"
          }

          {[record, notice("model/rerouted", rerouted), record], 1}

        %{"msg" => %{"method" => "turn/completed"}} = record, 1 ->
          settings = %{"threadId" => thread, "threadSettings" => %{"model" => "gpt-5.6-sol"}}
          {[record, notice("thread/settings/updated", settings)], 2}

        record, seen ->
          {[record], seen}
      end)

    fake_codex!(script!(records))
    id = start!(agent!())
    say!(id, "m-1", "What's open?")
    await_event(id, {:turn_done, _})
    say!(id, "m-2", "And ONT-14?")
    await_event(id, {:turn_done, _})
    assert eventually(fn -> Repo.get_by!(Turn, session_id: id, seq: 2).ended_at end)

    [one, two] = Repo.all(from t in Turn, where: t.session_id == ^id, order_by: t.seq)

    assert %{"model" => "gpt-5.6-terra", "models" => ["gpt-5.6-luna", "gpt-5.6-terra"]} =
             one.usage

    assert %{"model" => "gpt-5.6-sol", "model_confirmed" => true} = two.usage
    refute Map.has_key?(two.usage, "models")
  end

  defp notice(method, params),
    do: %{"dir" => "in", "msg" => %{"method" => method, "params" => params}}

  @tag spec: "ontic.harness.codex.quota_and_login"
  @tag spec: "ontic.harness.codex.scenario.quota_reset_in_error"
  test "a usage-limit failure ends the turn and session as quota with the reset time from the error" do
    put_env(Codex, utc_offset: 0)
    fake_codex!(script!(records("quota.jsonl")))
    id = start!(personal_agent!("team"))
    say!(id, "m-1", "What's open?")

    %{event: {:turn_failed, failed}} = await_event(id, {:turn_failed, _})
    assert failed.reason == :quota
    assert failed.reset_at == ~U[2026-12-05 15:05:00Z]
    await_status(id, :ended)
    assert %{end_reason: :quota, reset_at: reset} = Repo.get!(Session, id)
    assert DateTime.compare(reset, ~U[2026-12-05 15:05:00Z]) == :eq
  end

  @tag spec: "ontic.harness.codex.quota_and_login"
  @tag spec: "ontic.harness.codex.scenario.quota_reset_from_agent_usage"
  test "with no reset time in the error, the reset comes from agent-usage for the session's profile, else none" do
    row = fn profile, at ->
      %{
        "profile" => profile,
        "tool" => "codex",
        "window" => "7d",
        "used_percent" => 100.0,
        "state" => "blocked",
        "ends_at" => at
      }
    end

    usage_bin!([
      row.("personal", "2026-12-30T00:00:00Z"),
      row.("team", "2026-12-05T18:00:00Z"),
      row.("work", "2026-12-07T09:00:00Z")
    ])

    {events, _, _} =
      replay(records("quota_no_reset.jsonl"), started(%{profile: "team"}) |> elem(1))

    assert {:turn_failed, %{reason: :quota, reset_at: ~U[2026-12-05 18:00:00Z]}} =
             List.last(events)

    usage_bin!([row.("personal", "2026-12-30T00:00:00Z")])

    {events, _, _} =
      replay(records("quota_no_reset.jsonl"), started(%{profile: "team"}) |> elem(1))

    assert {:turn_failed, %{reason: :quota, reset_at: nil, detail: detail}} = List.last(events)
    assert detail =~ "could not learn when the limit resets"
  end

  @tag spec: "ontic.harness.codex.quota_and_login"
  @tag spec: "ontic.harness.codex.scenario.login_expired"
  test "S0c's expired-login turn ends the turn and session as login_expired with no reset" do
    s0c = records("login_expired.jsonl")

    at =
      Enum.find_index(s0c, &match?(%{"dir" => "out", "msg" => %{"method" => "turn/start"}}, &1))

    %{"msg" => %{"id" => s0c_id}} = Enum.at(s0c, at)

    turn =
      s0c
      |> Enum.drop(at + 1)
      |> Enum.take_while(&(not match?(%{"msg" => %{"method" => "turn/completed"}}, &1)))
      |> Enum.filter(&(&1["dir"] == "in"))

    completed =
      Enum.find(Enum.drop(s0c, at + 1), &match?(%{"msg" => %{"method" => "turn/completed"}}, &1))

    out = %{"dir" => "out", "msg" => %{"id" => s0c_id, "method" => "turn/start"}}

    # The recorded turn ran on S0c's thread; spliced after turn_basic's
    # handshake it runs on that session's thread.
    turn = Enum.map(turn ++ [completed], &on_thread(&1, "thr_01"))

    fake_codex!(script!(handshake_records() ++ [out | turn]))
    id = start!(personal_agent!("personal"))
    say!(id, "m-1", "Run exactly this shell command: echo hello > out.txt . Then reply DONE.")

    %{event: {:turn_failed, failed}} = await_event(id, {:turn_failed, _})
    assert %{reason: :login_expired, reset_at: nil} = failed
    await_status(id, :ended)
    assert Repo.get!(Session, id).end_reason == :login_expired
  end

  ## The MCP set

  @tag spec: "ontic.harness.codex.mcp_set_proof"
  @tag spec: "ontic.runtime.floor.mcp_set_proof"
  @tag spec: "ontic.harness.codex.scenario.extra_server_denied"
  @tag spec: "ontic.runtime.floor.scenario.codex_apps_denied"
  test "a server outside the definition's set keeps the session running, named once, and the gate denies its tools" do
    records =
      Enum.map(records("mcp_extra_server.jsonl"), fn
        %{"dir" => "in", "msg" => %{"id" => 3, "result" => %{"data" => _}}} = record ->
          update_in(
            record,
            ["msg", "result", "data", Access.filter(&(&1["name"] == "mcpd"))],
            fn entry ->
              Map.put(entry, "runtimeStatus", "connected")
            end
          )

        record ->
          record
      end)

    fake = fake_codex!(script!(records))
    work = home(fake, "work")
    File.mkdir_p!(work)

    File.write!(
      Path.join(work, "config.toml"),
      "[mcp_servers.mcpd]\nurl = \"http://127.0.0.1:7425/mcp\"\n[mcp_servers.figma]\ncommand = \"figma\"\n"
    )

    path = Path.join(work, "config.toml")
    trace = :trace.session_create(:s1_codex_reads, self(), [])
    :trace.function(trace, {Ontic.Ops.Disk, :read, 2}, [{[path, :_], [], []}], [])
    :trace.process(trace, :all, true, [:call])

    agent = agent!(%{mcpd_mounts: ["slack"]})
    {:ok, id} = Task.async(fn -> Runtime.start_session(agent) end) |> Task.await()
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    say!(id, "m-1", "What's open?")
    await_event(id, {:turn_done, %{stop: :end_turn}})

    assert [_] = sent(fake.log, "turn/start")
    assert [start] = starts(fake.log)
    assert "mcp_servers.figma.enabled=false" in start["argv"]
    assert "mcp_servers.mcpd.enabled=false" in start["argv"]

    delivered = :trace.delivered(trace, :all)
    assert_receive {:trace_delivered, :all, ^delivered}
    assert_receive {:trace, _, :call, {Ontic.Ops.Disk, :read, [^path, _]}}
    refute_received {:trace, _, :call, {Ontic.Ops.Disk, :read, [^path, _]}}
    :trace.session_destroy(trace)

    assert_received {:session, ^id, {:event, %{event: {:notice, %{text: notice}}}}}

    assert notice ==
             "codex_apps loaded though this agent does not mount it. Its tools are denied."

    assert_received {:session, ^id, {:event, %{event: {:notice, %{text: "mcpd loaded" <> _}}}}}
    refute_received {:session, ^id, {:event, %{event: {:notice, _}}}}
    assert Repo.get!(Session, id).foreign_servers == ["codex_apps", "mcpd"]

    row = Rows.get(id)
    assert "codex_apps" in row.foreign
    assert "mcpd" in row.foreign

    assert {:deny, "codex_apps is not mounted for this agent."} =
             Gate.check(row, %{
               tool: "mcp__codex_apps__search_documents",
               input: %{"q" => "x"},
               tool_use_id: "mcp_9",
               cwd: row.cwd
             })
  end

  @tag spec: "ontic.harness.codex.mcp_set_proof"
  @tag spec: "ontic.harness.codex.scenario.extra_server_denied"
  @tag spec: "ontic.harness.codex.scenario.exact_set_proceeds"
  test "the MCP check names each foreign server in one notice, passes the exact set, and ends a session without ontic" do
    state = ready(%{mcpd_mounts: ["mcpd"]})
    assert state.foreign == [] and state.phase == :ready

    {_init, state} = started(%{mcpd_mounts: ["mcpd"]})
    {events, _written, state} = replay(handshake_records("mcp_extra_server.jsonl"), state)
    assert state.phase == :ready

    assert [
             {:notice,
              %{
                text:
                  "codex_apps loaded though this agent does not mount it. Its tools are denied."
              }}
           ] =
             for({:notice, _} = n <- events, do: n)

    assert {:session_started, %{mcp: %{foreign: ["codex_apps"]}}} = hd(events)

    {_init, state} = started()

    {:write, [], state} =
      Codex.command({:prompt, %{message_id: "m-1", text: "Hi", context: nil}}, state)

    {events, written, state} = replay(records("mcp_no_ontic.jsonl"), state)
    assert state.phase == :failed
    refute Enum.any?(written, &(&1["method"] == "turn/start"))
    assert {:turn_failed, %{reason: :error, detail: detail}} = List.last(events)
    assert detail =~ "(ontic)"
  end

  @tag :capture_log
  @tag spec: "ontic.harness.codex.mcp_set_proof"
  @tag spec: "ontic.workers.crash_words"
  test "a session Codex refuses before its first prompt keeps the reason on its row" do
    fake_codex!(script!(records("mcp_no_ontic.jsonl")))
    id = start!(personal_agent!("personal"))
    await_status(id, :ended)

    session = Repo.get!(Session, id)
    assert session.end_reason == :error
    assert Ontic.Workers.last_error(session) =~ "Codex did not load Ontic's MCP server (ontic)"
  end

  ## History

  defp rollout!(home, thread, opts \\ []) do
    path =
      Path.join([
        home,
        "sessions",
        "2026",
        "12",
        "05",
        "rollout-2026-12-05T10-00-00-#{thread}.jsonl"
      ])

    File.mkdir_p!(Path.dirname(path))
    text = @fixtures |> Path.join("rollouts/thr_01_two_turns.jsonl") |> File.read!()

    File.write!(
      path,
      String.replace(text, "TOKEN-PLACEHOLDER", Keyword.get(opts, :token, "redacted-before"))
    )

    path
  end

  @tag spec: "ontic.harness.codex.history_reader"
  @tag spec: "ontic.web.threads.req.activity_copy"
  test "a reloaded read, search and listing read as they did live, a search that found nothing reads No matches, and a declined MCP call reads Denied" do
    home = Path.join(Ontic.TestTmp.dir!("codex-actions"), ".codex-team")

    path =
      Path.join([
        home,
        "sessions",
        "2026",
        "12",
        "05",
        "rollout-2026-12-05T11-00-00-thr_02.jsonl"
      ])

    File.mkdir_p!(Path.dirname(path))
    File.cp!(Path.join(@fixtures, "rollouts/thr_02_command_actions.jsonl"), path)

    {:ok, messages} = Codex.history(%{"harness" => "codex", "home" => home, "id" => "thr_02"})
    [%{tools: [read, search, list, miss, post]}] = for %{tools: [_ | _]} = m <- messages, do: m

    # What app-server's item/completed carries live for the same commands.
    live = [
      {read, %{"type" => "read", "name" => "backoff.ex", "path" => "lib/poller/backoff.ex"}},
      {search, %{"type" => "search", "query" => "retry_after", "path" => "lib"}},
      {list, %{"type" => "listFiles", "path" => "lib/poller"}},
      {miss, %{"type" => "search", "query" => "retry_later", "path" => "lib"}}
    ]

    for {stored, action} <- live do
      command = stored.input["command"]
      action = Map.put(action, "command", command)
      words = Ontic.Activity.call("Bash", %{"command" => command, "commandActions" => [action]})
      assert Ontic.Activity.call(stored.name, stored.input) == words
    end

    assert Enum.map([read, search, list, miss], &Ontic.Activity.call(&1.name, &1.input).family) ==
             [:file, :code, :code, :code]

    assert %{denied: true, name: "mcp__slack__post_message"} = post

    [run] = for %{type: :run} = run <- OnticWeb.ThreadLive.Entries.stored(messages), do: run

    assert Enum.map(run.calls, & &1.status) == [
             :completed,
             :completed,
             :completed,
             :completed,
             :denied
           ]

    assert %{hint: "No matches"} = Enum.find(run.calls, &(&1.call_id == "cmd_miss"))

    # Each call line keeps its path, query or directory beside the verb.
    for {id, verb, target, meta} <- [
          {"cmd_read", "Read", "poller/backoff.ex", "3 lines"},
          {"cmd_search", "Searched for", "retry_after", "1 line"},
          {"cmd_list", "Listed", "lib/poller", "2 lines"},
          {"cmd_miss", "Searched for", "retry_later", "No matches"}
        ] do
      line = call_line!(Enum.find(run.calls, &(&1.call_id == id)))
      assert line_text(line, ".o-v") == verb
      assert line_text(line, ".o-tg") == target
      assert line_text(line, ".o-meta") =~ meta
      assert Enum.empty?(LazyHTML.query(line, ".o-hd"))
    end

    # A described command still shows its head in place of the target.
    words =
      Ontic.Activity.call("Bash", %{"command" => "rg -n retry lib", "description" => "Find it"})

    described = call_line!(Map.merge(words, %{call_id: "sh_1", status: :completed}))
    assert line_text(described, ".o-hd") == words.head
    assert Enum.empty?(LazyHTML.query(described, ".o-tg"))
  end

  defp call_line!(call) do
    (&OnticWeb.ThreadComponents.call_line/1)
    |> render_component(call: call)
    |> LazyHTML.from_fragment()
  end

  defp line_text(line, selector),
    do: line |> LazyHTML.query(selector) |> LazyHTML.text() |> String.trim()

  @tag spec: "ontic.harness.codex.history_reader"
  @tag spec: "ontic.harness.codex.scenario.history_gone"
  @tag spec: "ontic.web.threads.req.session_reader"
  @tag spec: "ontic.web.threads.req.gone_from_storage"
  @tag spec: "ontic.web.threads.scenario.gone_from_storage"
  @tag spec: "ontic.web.threads.scenario.reader_on_each_harness"
  test "the session reader shows a Codex thread from its rollout, and one Codex no longer has reads as gone",
       %{seeded: s} do
    %{conn: conn} = OnticWeb.ConnCase.register_and_log_in_owner(%{conn: build_conn()})
    put_env(Ontic.Harness, modules: %{})
    home = Path.join(Ontic.TestTmp.dir!("codex-reader"), ".codex-work")
    store = rollout!(home, "thr_01")

    read =
      session!(s.pm, %{
        harness: :codex,
        model: "gpt-5.6-luna",
        profile: "work",
        status: :ended,
        end_reason: :idle,
        ended_at: DateTime.utc_now(),
        harness_session_id: "thr_01",
        turn: 2,
        pointer: %{"harness" => "codex", "home" => home, "id" => "thr_01", "store" => store}
      })

    {:ok, view, _html} = live(conn, "/sessions/#{read.id}")
    assert render_async(view) =~ "Two tickets: ONT-12 and ONT-14."
    assert has_element?(view, "#t-1", "What's open?")
    assert has_element?(view, "#t-2 #call-patch_2")

    gone =
      session!(s.pm, %{
        harness: :codex,
        model: "gpt-5.6-luna",
        profile: "work",
        status: :ended,
        end_reason: :idle,
        ended_at: DateTime.utc_now(),
        harness_session_id: "thr_02",
        pointer: %{"harness" => "codex", "home" => home, "id" => "thr_02"}
      })

    assert {:error, :gone} = Codex.history(gone.pointer)
    before = Repo.get!(Session, gone.id)
    {:ok, view, _html} = live(conn, "/sessions/#{gone.id}")
    render_async(view)
    assert has_element?(view, "#reader-gone", "Codex no longer has this conversation")
    assert Repo.get!(Session, gone.id) == before
  end

  @tag spec: "ontic.harness.codex.agent_reads_rollout"
  @tag spec: "ontic.harness.codex.scenario.agent_reads_rollout_as_stored"
  @tag spec: "ontic.harness.codex.scenario.agent_read_refuses_missing"
  test "conversations.read on a Codex pointer reads its own rollout as stored and refuses a pointer with no file",
       %{seeded: s} do
    t = Ontic.TestTmp.dir!("codex-read")
    home = Path.join(t, ".codex-work")
    token = Enum.join(["FAKE", "CANARY", "TOKEN", "123"], "-")
    rollout!(home, "thr_01", token: token)
    # The pointer's store names another thread's rollout; only thr_01's own file counts.
    store = rollout!(home, "thr_02", token: "OTHER-THREAD-TOKEN")

    past =
      session!(s.pm, %{
        harness: :codex,
        model: "gpt-5.6-luna",
        profile: "work",
        status: :ended,
        harness_session_id: "thr_01",
        pointer: %{"harness" => "codex", "home" => home, "id" => "thr_01", "store" => store}
      })

    reader = session!(s.pm)
    assert {:ok, result} = Tools.call(ctx(reader), "conversations.read", %{"session" => past.id})

    text = Jason.encode!(result)
    assert text =~ token
    assert text =~ "Two tickets: ONT-12 and ONT-14."
    refute text =~ "OTHER-THREAD-TOKEN"

    empty =
      session!(s.pm, %{
        harness: :codex,
        model: "gpt-5.6-luna",
        profile: "work",
        status: :ended,
        harness_session_id: "thr_404",
        pointer: %{"harness" => "codex", "home" => home, "id" => "thr_404"}
      })

    assert {:error, why} = Tools.call(ctx(reader), "conversations.read", %{"session" => empty.id})
    assert why =~ "Codex no longer has"
  end

  @tag spec: "ontic.harness.codex.resume_after_beam_kill"
  @tag spec: "ontic.runtime.session.req.recovery"
  test "a session stopped mid-turn on Codex resumes its thread by id with the continue line" do
    mid_turn = Enum.take_while(records("stop_mid_turn.jsonl"), &(&1["dir"] != "note"))
    fake = fake_codex!(script!(mid_turn))
    agent = agent!()
    id = start!(agent)
    say!(id, "m-1", "Check every board.")
    await_event(id, {:message_done, %{message_id: "msg_9"}})
    rollout!(Repo.get!(Session, id).pointer)

    # The BEAM dies: the session process and Gate.Rows go with its process
    # group, and the row stays live mid-turn as Recovery finds it at next boot.
    Ontic.Runtime.Gate.Rows.close(id)
    kill!(Ontic.Runtime.whereis(id))
    [%{"pid" => os_pid}] = starts(fake.log)
    assert eventually(fn -> not os_alive?(os_pid) end)

    resumed = records("resume_thread.jsonl")
    again = fake_codex!(script!(resumed))
    row = Repo.get!(Session, id)
    assert row.status in [:running, :waiting]

    assert [{^id, :resumed}] =
             Ontic.Runtime.Recovery.run([row], &Runtime.start_session(&1.agent_id, resume: &1))

    assert Runtime.lookup({:chat, agent.id}) == id
    next = id
    await_event(next, {:turn_done, _})

    assert [%{"params" => %{"threadId" => "thr_01"}}] = sent(again.log, "thread/resume")
    assert [%{"params" => %{"input" => [%{"text" => continue}]}}] = sent(again.log, "turn/start")
    assert continue == "[Ontic: recovery]\n\n" <> Ontic.Runtime.Recovery.continue_line()
    assert Repo.get!(Session, next).harness_session_id == "thr_01"
  end

  @tag spec: "ontic.harness.codex.req.daybreak"
  test "a resumed thread saves its Daybreak choice at Codex only when Codex has another one" do
    for {program, saved, sent} <- [
          {"daybreakBlue", nil, [true]},
          {"daybreakBlue", true, []},
          {nil, true, [false]},
          {nil, nil, []}
        ] do
      {_init, state} = started(%{resume_id: "thr_01", access_program: program})
      reply = line(%{"id" => 1, "result" => %{"userAgent" => "ontic/0.174.0 (Mac OS)"}})
      {[], _written, state} = Codex.handle_line(reply, state)
      thread = %{"id" => "thr_01", "daybreakEnabled" => saved}

      {[], written, _state} =
        Codex.handle_line(line(%{"id" => 2, "result" => %{"thread" => thread}}), state)

      updates =
        for %{"method" => "thread/metadata/update"} = msg <- Enum.flat_map(written, &decode/1) do
          assert :ok = Schema.validate(msg, :client, %{})
          assert msg["params"]["threadId"] == "thr_01"
          msg["params"]["daybreakEnabled"]
        end

      assert updates == sent
    end
  end

  ## Subagent threads

  # The scrubbed probes' threads: the session's own and its subagent's.
  @own "00000000-0000-4000-8000-000000000002"
  @child "00000000-0000-4000-8000-000000000006"
  @cx1 "probe_cx1_child_turn.jsonl"
  @cx2b "probe_cx2b_child_outlives_turn.jsonl"
  @at ~U[2026-12-07 12:30:00Z]

  # Replays a probe from its turn/start through the module and a session
  # core, as a live session runs them: the owner's message starts the core's
  # turn and goes out as the recorded turn/start. `on` runs after each
  # record and returns {state, core}. Returns {events, state, core}.
  defp drive(records, state, on \\ fn _record, state, core -> {state, core} end) do
    {core, _} = Core.handle(Core.new(id: "s1"), {:started, @at})
    message = %{id: "row-1", message_id: "m-1", by: :owner, text: "go"}
    {core, _} = Core.handle(core, {:message, message, @at})

    start =
      Enum.find_index(
        records,
        &match?(%{"dir" => "out", "msg" => %{"method" => "turn/start"}}, &1)
      )

    records
    |> Enum.drop(start)
    |> Enum.reduce({[], state, core}, fn record, {all, state, core} ->
      {events, _written, state} = replay([record], state)
      core = Enum.reduce(events, core, &elem(Core.handle(&2, {:event, &1, @at}), 0))
      {state, core} = on.(record, state, core)
      {all ++ events, state, core}
    end)
  end

  defp on_child?(%{"msg" => %{"params" => %{"threadId" => @child}}}), do: true
  defp on_child?(_record), do: false

  defp child_items(records),
    do:
      for(
        %{"msg" => %{"params" => %{"item" => %{"id" => id}}}} = r <- records,
        on_child?(r),
        do: id
      )

  @tag spec: "ontic.harness.codex.child_threads"
  @tag spec: "ontic.harness.codex.usage"
  @tag spec: "ontic.harness.codex.scenario.child_turn_stays_out"
  @tag spec: "ontic.harness.codex.req.subagent_model"
  test "probe CX1: a subagent's turn/completed leaves the turn running, its text stays out, spawn model reaches start, and no usage is negative" do
    records = records(@cx1)
    child_end = Enum.find(records, &(on_child?(&1) and &1["msg"]["method"] == "turn/completed"))

    on = fn record, state, core ->
      if record == child_end, do: send(self(), {:after_child_end, core.status, core.turn.seq})
      {state, core}
    end

    {events, _state, core} = drive(records, %{ready() | thread: @own}, on)

    assert_received {:after_child_end, :running, 1}
    assert [{:turn_done, %{stop: :end_turn}}] = for({:turn_done, _} = e <- events, do: e)
    assert List.last(events) == {:turn_done, %{stop: :end_turn}}
    assert core.status == :idle and core.end_reason == nil

    assert [{:work_started, %{work_id: @child, name: "pwd_worker"}}] =
             for({:work_started, _} = e <- events, do: e)

    assert [%{tool_uses: 1, last_action: "Bash"}, %{tokens: 21_372}, %{tokens: 42_864}] =
             for({:work_updated, info} <- events, do: info)

    assert [
             {:work_done,
              %{
                work_id: @child,
                status: :completed,
                summary: "`/tmp/ontic-work`",
                tokens: 42_864,
                tool_uses: 1,
                duration_ms: 4192
              }}
           ] = for({:work_done, _} = e <- events, do: e)

    child = child_items(records)
    assert child != []

    # Its message and its call stay out; only its approval names the call.
    refute Enum.any?(events, fn {kind, info} ->
             kind in [:text_delta, :message_done, :tool_started, :tool_updated] and
               (info[:message_id] in child or info[:call_id] in child)
           end)

    assert [%{work_id: @child, call_id: call}] =
             for({:approval_requested, %{work_id: _} = a} <- events, do: a)

    assert call in child

    # The turn counts the subagent's 42,864 tokens beside the session thread's 82,668.
    usage = for {:usage, u} <- events, do: u
    assert Enum.all?(usage, &(&1.input >= 0 and &1.cache_read >= 0 and &1.output >= 0))

    assert usage |> Enum.map(&(&1.input + &1.cache_read + &1.output)) |> Enum.sum() ==
             82_668 + 42_864

    # The subagent's part stands apart, without the model and tier that Codex did not say.
    turn =
      Enum.reduce(usage, %{}, fn u, sum -> Map.update(sum, :parts, u.parts, &(&1 ++ u.parts)) end)

    {own, child} = Enum.split_with(turn.parts, & &1[:service_tier])

    whole = fn parts ->
      parts |> Enum.map(&(&1.input + &1.cache_read + &1.output)) |> Enum.sum()
    end

    assert whole.(own) == 82_668 and whole.(child) == 42_864
    assert Enum.all?(child, &(&1.model == nil))

    # Spawn's model and effort reach the subagent's start.
    spawn = %{
      "dir" => "in",
      "msg" => %{
        "method" => "item/started",
        "params" => %{
          "threadId" => @own,
          "turnId" => "turn-spawn",
          "item" => %{
            "type" => "collabAgentToolCall",
            "id" => "call_spawn",
            "tool" => "spawnAgent",
            "status" => "inProgress",
            "senderThreadId" => @own,
            "receiverThreadIds" => [@child],
            "model" => "gpt-6.2-sol",
            "reasoningEffort" => "high"
          }
        }
      }
    }

    at =
      Enum.find_index(
        records,
        &match?(%{"dir" => "out", "msg" => %{"method" => "turn/start"}}, &1)
      )

    {spawn_events, _, _} =
      drive(List.insert_at(records, at + 1, spawn), %{ready() | thread: @own})

    assert [{:work_started, %{work_id: @child, model: "gpt-6.2-sol", effort: "high"}}] =
             for({:work_started, _} = e <- spawn_events, do: e)
  end

  @tag spec: "ontic.harness.codex.usage"
  test "what a subagent spends after the turn counts in the next one, and a repeated total counts nothing" do
    spent = fn thread, total, last ->
      counts = &%{"inputTokens" => &1, "cachedInputTokens" => 0, "outputTokens" => 0}

      Jason.encode!(%{
        "method" => "thread/tokenUsage/updated",
        "params" => %{
          "threadId" => thread,
          "turnId" => "t",
          "tokenUsage" => %{"total" => counts.(total), "last" => counts.(last)}
        }
      })
    end

    idle = %{ready() | thread: @own, turn: nil}
    running = &%{&1 | turn: %{id: "t", seq: 1, cancel: nil}}

    # A resumed Codex repeats what an earlier thread had spent.
    {[], [], state} = Codex.handle_line(spent.(@child, 900, 100), idle)
    # 50 more in the turn and 7 more after it.
    {[], [], state} = Codex.handle_line(spent.(@child, 950, 50), running.(state))
    {[], [], state} = Codex.handle_line(spent.(@child, 957, 7), %{state | turn: nil})

    {[{:usage, %{input: 67}}, {:fill, _}], [], state} =
      Codex.handle_line(spent.(@own, 10, 10), running.(state))

    assert {[{:usage, %{input: 5}}, {:fill, _}], [], _state} =
             Codex.handle_line(spent.(@own, 15, 5), state)
  end

  @tag spec: "ontic.harness.codex.child_threads"
  @tag spec: "ontic.harness.codex.scenario.child_outlives_turn"
  @tag spec: "ontic.runtime.session.req.work_outside_turn"
  test "probe CX2b: a subagent outlives the turn, its later approval reaches the gate, and the owner's answer reaches Codex" do
    put_env(Codex, gate: AskGate)
    put_env(:codex_test_pid, self())
    put_env(:codex_test_gate, :ask)
    records = records(@cx2b)

    own_end =
      Enum.find(records, &(&1["msg"]["method"] == "turn/completed" and not on_child?(&1)))

    child_ask =
      Enum.find(records, &(on_child?(&1) and &1["msg"]["method"] =~ "requestApproval"))

    on = fn
      ^own_end, state, core ->
        send(self(), {:own_end, core.status, core.turn, Map.keys(core.work)})
        {state, core}

      ^child_ask, state, core ->
        send(self(), {:child_asked, core.status})
        {core, effects} = Core.handle(core, {:command, {:approval, 1, :allow}, @at})
        [{:harness, answer}] = for {:harness, _} = e <- effects, do: e
        {:write, line, state} = Codex.command(answer, state)
        send(self(), {:answered, decode(line)})
        {state, core}

      _record, state, core ->
        {state, core}
    end

    {events, _state, core} = drive(records, %{ready() | thread: @own}, on)

    assert_received {:own_end, :idle, nil, [@child]}
    assert_received {:ask, %{work_id: @child, tool: "Bash"}, _context}
    assert_received {:child_asked, :waiting}
    assert_received {:answered, [%{"id" => 1, "result" => %{"decision" => "accept"}}]}

    after_end =
      events
      |> Enum.drop_while(&(not match?({:turn_done, _}, &1)))
      |> Enum.drop(1)
      |> Enum.map(&elem(&1, 0))

    assert after_end == ~w(work_updated approval_requested work_updated work_updated work_done)a

    assert [%{summary: "hi", tokens: 48_651, tool_uses: 1, duration_ms: 24_341}] =
             for({:work_done, done} <- events, do: done)

    assert core.status == :idle and core.work == %{} and core.approvals == %{}
    assert Map.has_key?(core.timers, :idle)
  end

  @tag spec: "ontic.runtime.floor.desktop_pointer"
  test "a command stopped for the desktop driver is declined, and the running turn reads why" do
    put_env(Codex, gate: AskGate)
    put_env(:codex_test_pid, self())
    why = Ontic.Desktop.pointer("/opt/demo/cua-driver")
    put_env(:codex_test_gate, {:deny, why})

    state = %{ready() | thread: "thr_01", turn: %{id: "turn_1", seq: 1, cancel: nil}}
    on_exit(fn -> Rows.close(state.session) end)

    ask = fn state ->
      Codex.handle_line(
        line(%{
          "id" => 9,
          "method" => "item/commandExecution/requestApproval",
          "params" => %{
            "threadId" => "thr_01",
            "turnId" => "turn_1",
            "itemId" => "cmd_1",
            "command" => "screencapture -x a.png",
            "cwd" => "/tmp"
          }
        }),
        state
      )
    end

    assert {[], lines, _state} = ask.(state)
    assert_received {:ask, %{tool: "Bash"}, %{mute?: false}}

    assert [
             %{"id" => 9, "result" => %{"decision" => "decline"}},
             %{
               "method" => "turn/steer",
               "params" => %{
                 "threadId" => "thr_01",
                 "expectedTurnId" => "turn_1",
                 "input" => [%{"type" => "text", "text" => ^why}]
               }
             }
           ] = decode(lines)

    # With no turn to tell, the gate hears that nobody would read its reason.
    put_env(:codex_test_gate, :allow)
    ask.(%{state | turn: nil})
    assert_received {:ask, _call, %{mute?: true}}
  end

  @tag spec: "ontic.harness.codex.req.image_generation"
  @tag spec: "ontic.harness.codex.req.image_content"
  test "Codex's image tool shows its saved image live and in its rollout, and local image input uses high detail" do
    state = ready()
    on_exit(fn -> Rows.close(state.session) end)

    item = %{
      "type" => "imageGeneration",
      "id" => "ig_1",
      "status" => "completed",
      "revisedPrompt" => "A red fox in snow",
      "savedPath" => "/tmp/codex-home/generated_images/thr_01/ig_1.png"
    }

    {events, [], _state} =
      Codex.handle_line(
        line(%{
          "method" => "item/completed",
          "params" => %{"threadId" => "thr_01", "item" => item}
        }),
        state
      )

    assert [
             {:tool_started, %{call_id: "ig_1", name: "image_generation"}},
             {:tool_updated,
              %{
                call_id: "ig_1",
                status: :completed,
                image_sources: [{:path, "/tmp/codex-home/generated_images/thr_01/ig_1.png"}]
              }}
           ] = events

    # Inline data with no saved file, and the rollout's snake_case keys.
    assert [{:base64, "iVBO"}] = Codex.generated_image(%{"result" => "iVBO"})
    assert [{:path, "/a/b.png"}] = Codex.generated_image(%{"saved_path" => "/a/b.png"})
    assert [] = Codex.generated_image(%{"status" => "generating"})

    # The rollout's ImageGeneration item survives a reload as the same call.
    home = Path.join(Ontic.TestTmp.dir!("codex-image-rollout"), ".codex-home")
    path = Path.join([home, "sessions", "2026", "12", "05", "rollout-2026-12-05-thr_ig.jsonl"])
    File.mkdir_p!(Path.dirname(path))

    records =
      for {type, item} <- [
            {"UserMessage",
             %{"id" => "user_turn_1", "content" => [%{"type" => "text", "text" => "A fox"}]}},
            {"ImageGeneration",
             %{"id" => "ig_1", "status" => "completed", "saved_path" => "/a/ig_1.png"}},
            {"AgentMessage",
             %{"id" => "msg_1", "content" => [%{"type" => "Text", "text" => "Here it is."}]}}
          ] do
        Jason.encode!(%{
          "timestamp" => "2026-12-05T10:00:00.000Z",
          "type" => "event_msg",
          "payload" => %{
            "type" => "item_completed",
            "turn_id" => "turn_1",
            "item" => Map.put(item, "type", type)
          }
        })
      end

    File.write!(path, Enum.join(records, "\n") <> "\n")

    {:ok, messages} = Codex.history(%{"harness" => "codex", "home" => home, "id" => "thr_ig"})
    assert [%{call_id: "ig_1", name: "image_generation"}] = Enum.flat_map(messages, & &1.tools)

    img_path = "/tmp/ontic-image.png"

    input = %{
      message_id: "attach",
      text: "Inspect this",
      context: nil,
      attachments: [%{path: img_path, mime: "image/png"}]
    }

    {:write, wire, _state} = Codex.command({:prompt, input}, ready())
    assert [%{"method" => "turn/start", "params" => %{"input" => items}}] = decode(wire)

    assert items == [
             %{"type" => "text", "text" => "Inspect this"},
             %{"type" => "localImage", "path" => img_path, "detail" => "high"}
           ]
  end

  # The same MCP tool open on both threads: one call allowed through the
  # hook's gate check, the other never approved. An interrupted subagent
  # turn leaves its calls open with no item/completed (probe cx2).
  @tag spec: "ontic.harness.codex.child_threads"
  @tag spec: "ontic.harness.codex.scenario.requests_stay_on_their_thread"
  test "an approval request resolves only to its own thread's call, and a subagent's turn end forgets its calls" do
    put_env(Codex, gate: AskGate)
    put_env(:codex_test_pid, self())
    put_env(:codex_test_gate, :ask)
    child = "thr_child"

    started = fn thread, id, at ->
      item = %{
        "type" => "mcpToolCall",
        "id" => id,
        "server" => "exoterm-artifacts",
        "tool" => "delete",
        "status" => "inProgress",
        "arguments" => %{},
        "startedAtMs" => at
      }

      %{"method" => "item/started", "params" => %{"threadId" => thread, "item" => item}}
    end

    completed = fn thread, id ->
      %{
        "method" => "item/completed",
        "params" => put_in(started.(thread, id, 0)["params"], ["item", "status"], "completed")
      }
    end

    elicit = fn thread, rid ->
      meta = %{"codex_approval_kind" => "mcp_tool_call", "tool_name" => "delete"}

      %{
        "method" => "mcpServer/elicitation/request",
        "id" => rid,
        "params" => %{"threadId" => thread, "serverName" => "exoterm-artifacts", "_meta" => meta}
      }
    end

    turn = fn thread, method, status ->
      %{"method" => method, "params" => %{"threadId" => thread, "turn" => %{"status" => status}}}
    end

    run = fn msgs, state ->
      Enum.reduce(msgs, {[], [], state}, fn msg, {events, written, state} ->
        {e, w, state} = Codex.handle_line(line(msg), state)
        {events ++ e, written ++ Enum.flat_map(w, &decode/1), state}
      end)
    end

    # Run free: the subagent's unapproved delete goes to the gate under its
    # own call, though the session's newer delete carries an allow.
    state = ready(%{permission: :run_free, mcpd_mounts: ["exoterm-artifacts"]})
    on_exit(fn -> Rows.close(state.session) end)
    Rows.checked!(state.session, "own-1", :allow)

    {:write, _, state} =
      Codex.command({:prompt, %{message_id: "m-1", text: "Go", context: nil}}, state)

    {_events, written, state} =
      run.([started.("thr_01", "own-1", 2000), started.(child, "child-1", 1500)], state)

    assert written == []
    {_events, written, state} = run.([elicit.(child, 77), elicit.("thr_01", 78)], state)

    assert [
             %{"id" => 77, "result" => %{"action" => "decline"}},
             %{"id" => 78, "result" => %{"action" => "accept"}}
           ] = written

    assert_received {:answer, %{tool_use_id: "child-1", work_id: ^child}, _}
    refute_received {:answer, _, _}

    # The subagent's allowed delete is cut off by its interrupted turn; the
    # session's later, unapproved delete still goes to the gate.
    Rows.checked!(state.session, "child-2", :allow)

    {events, _written, state} =
      run.(
        [
          turn.(child, "turn/started", "inProgress"),
          started.(child, "child-2", 3000),
          turn.(child, "turn/completed", "interrupted")
        ],
        state
      )

    assert [
             {:work_started, _},
             {:work_updated, %{work_id: ^child, tool_uses: 1, last_action: "mcp__" <> _}},
             {:work_done, %{work_id: ^child, status: :stopped, tool_uses: 1}}
           ] = events

    assert state.child_items == %{}

    {_events, written, _state} =
      run.(
        [completed.("thr_01", "own-1"), started.("thr_01", "own-2", 1000), elicit.("thr_01", 88)],
        state
      )

    assert [%{"id" => 88, "result" => %{"action" => "decline"}}] = written
    assert_received {:answer, %{tool_use_id: "own-2", work_id: nil}, _}

    # Ask: each thread's hold names that thread's own call.
    state = ready(%{permission: :ask, mcpd_mounts: ["exoterm-artifacts"]})

    {:write, _, state} =
      Codex.command({:prompt, %{message_id: "m-1", text: "Go", context: nil}}, state)

    {events, [], _state} =
      run.(
        [
          started.("thr_01", "own-1", 2000),
          started.(child, "child-1", 1500),
          elicit.(child, 77),
          elicit.("thr_01", 78)
        ],
        state
      )

    asks =
      for {:approval_requested, a} <- events, do: Map.take(a, [:request_id, :call_id, :work_id])

    assert asks == [
             %{request_id: 77, call_id: "child-1", work_id: child},
             %{request_id: 78, call_id: "own-1"}
           ]
  end

  ## Skills and MCP status (probe S3)

  describe "skills and MCP status" do
    # The probe asked skills/list (3) before mcpServerStatus/list (4); the
    # harness asks the status first, so the replies swap ids here.
    defp s3_reply(id, as) do
      %{"msg" => msg} =
        Enum.find(
          records("probes/probe_s3_skills_status.jsonl"),
          &match?(%{"dir" => "in", "msg" => %{"id" => ^id, "result" => _}}, &1)
        )

      %{msg | "id" => as}
    end

    defp s3_ready do
      {_init, state} = started(%{mcpd_mounts: ["cedar", "datadog"]})
      {[], _written, state} = Codex.handle_line(line(s3_reply(1, 1)), state)
      {[], written, state} = Codex.handle_line(line(s3_reply(2, 2)), state)

      assert [
               %{"id" => 3, "method" => "mcpServerStatus/list"},
               %{
                 "id" => 4,
                 "method" => "skills/list",
                 "params" => %{"cwds" => ["/tmp/ontic-work"]}
               },
               %{"id" => "models-0", "method" => "model/list"}
             ] = Enum.flat_map(written, &decode/1)

      {skills, [], state} = Codex.handle_line(line(s3_reply(3, 4)), state)

      status = s3_reply(4, 3)
      ontic = %{"name" => "ontic", "runtimeStatus" => "connected", "tools" => %{"a" => %{}}}
      status = update_in(status, ["result", "data"], &[ontic | &1])
      {events, _written, state} = Codex.handle_line(line(status), state)
      {skills, events, state}
    end

    @tag spec: "ontic.harness.codex.req.skills_and_status"
    @tag spec: "ontic.harness.codex.req.skill_mentions"
    test "before any prompt: skills/list gives the catalog, mcpServerStatus/list every server, and mid-sentence skills route as $name" do
      {skills, events, state} = s3_ready()

      assert [{:commands, %{entries: entries}}] = skills
      assert length(entries) == 50

      assert %{name: "bruh", path: "/tmp/ontic-test/home/" <> _} =
               Enum.find(state.skills, &(&1.name == "bruh"))

      assert [{:session_started, _}, {:mcp_status, %{servers: servers}} | _] = events
      by_name = Map.new(servers, &{&1.name, &1})

      assert %{status: :connected, tools: 1, foreign?: false} = by_name["ontic"]
      assert %{status: :failed, tools: 0, error: "MCP startup failed" <> _} = by_name["cedar"]
      assert %{status: :connected, tools: 5, foreign?: false} = by_name["datadog"]
      assert %{status: :connected, foreign?: true} = by_name["cua-driver"]
      assert hd(servers).name == "ontic"

      text = "/bruh then run /board-triage, and $bruh again; leave `/deliver` and /tmp alone"

      params =
        Codex.turn_params(%{message_id: "m-1", text: text, context: nil}, %{state | thread: "t"})

      assert [
               %{
                 "type" => "text",
                 "text" =>
                   "$bruh then run $board-triage, and $bruh again; leave `/deliver` and /tmp alone"
               },
               %{"type" => "skill", "name" => "bruh", "path" => "/tmp/ontic-test/home/" <> _},
               %{
                 "type" => "skill",
                 "name" => "board-triage",
                 "path" => "/tmp/ontic-test/home/" <> _
               }
             ] = params["input"]

      plain = Codex.turn_params(%{message_id: "m-2", text: "see /tmp/x", context: nil}, state)
      assert [%{"type" => "text", "text" => "see /tmp/x"}] = plain["input"]
    end

    @tag spec: "ontic.harness.codex.req.skills_and_status"
    @tag spec: "ontic.runtime.session.req.command_turns"
    test "a Turn-1 /skill waits for skills/list when the status answers first, and skills are not hidden" do
      {_init, state} = started(%{mcpd_mounts: ["cedar", "datadog"]})

      {:write, [], state} =
        Codex.command({:prompt, %{message_id: "m-1", text: "/bruh go", context: nil}}, state)

      {[], _written, state} = Codex.handle_line(line(s3_reply(1, 1)), state)
      {[], _written, state} = Codex.handle_line(line(s3_reply(2, 2)), state)

      status = s3_reply(4, 3)
      ontic = %{"name" => "ontic", "runtimeStatus" => "connected", "tools" => %{"a" => %{}}}
      status = update_in(status, ["result", "data"], &[ontic | &1])
      {_events, [], state} = Codex.handle_line(line(status), state)
      assert state.phase == :ready

      {[{:commands, %{entries: entries}}], [data], state} =
        Codex.handle_line(line(s3_reply(3, 4)), state)

      assert [%{"method" => "turn/start", "params" => %{"input" => input}}] = decode(data)

      assert [
               %{"type" => "text", "text" => "$bruh go"},
               %{"type" => "skill", "name" => "bruh"}
             ] = input

      assert Enum.any?(entries, &(&1["name"] == "relay"))
      assert Enum.any?(state.skills, &(&1.name == "relay"))
    end
  end

  ## An agent's question (requestUserInput)

  defp user_input(id, questions) do
    line(%{
      "method" => "item/tool/requestUserInput",
      "id" => id,
      "params" => %{
        "threadId" => "thr_01",
        "turnId" => "turn_1",
        "itemId" => "ask_#{id}",
        "questions" => questions
      }
    })
  end

  @questions [
    %{
      "id" => "color",
      "header" => "Color",
      "question" => "Which color should the button be?",
      "isOther" => true,
      "isSecret" => false,
      "options" => [%{"label" => "Red", "description" => "Warm"}, %{"label" => "Blue"}]
    },
    %{
      "id" => "token",
      "header" => "Token",
      "question" => "Paste the deploy token.",
      "isOther" => false,
      "isSecret" => true,
      "options" => nil
    }
  ]

  @tag spec: "ontic.harness.codex.req.request_user_input"
  test "requestUserInput waits for the owner even on Run free, and their answers go back keyed by question id" do
    state = ready(%{permission: :run_free})

    {:write, _, state} =
      Codex.command({:prompt, %{message_id: "m-1", text: "Hi", context: nil}}, state)

    assert {[{:approval_requested, asked}], [], state} =
             Codex.handle_line(user_input(60, @questions), state)

    assert %{request_id: 60, kind: :question, input_summary: "Which color should the button be?"} =
             asked

    assert [
             %{"id" => "color", "options" => [%{"label" => "Red"}, %{"label" => "Blue"}]} = color,
             %{"id" => "token", "options" => [], "other" => true, "secret" => true}
           ] = asked.questions

    assert %{"multiple" => false, "other" => true, "secret" => false} = color

    answers = %{"color" => ["Blue"], "token" => ["s3cr3t"]}
    {:write, reply, _state} = Codex.command({:approval, 60, {:answers, answers}, nil}, state)
    [message] = decode(reply)

    assert message == %{
             "id" => 60,
             "result" => %{
               "answers" => %{
                 "color" => %{"answers" => ["Blue"]},
                 "token" => %{"answers" => ["s3cr3t"]}
               }
             }
           }

    assert :ok = Schema.validate(message, :client, %{60 => "item/tool/requestUserInput"})

    # A dismissed question answers with empty answers, never a decision.
    {[{:approval_requested, _}], [], st} = Codex.handle_line(user_input(61, @questions), state)
    {:write, dismissed, _} = Codex.command({:approval, 61, :deny, "Owner dismissed it."}, st)
    assert [%{"id" => 61, "result" => %{"answers" => %{}}}] = decode(dismissed)
  end

  describe "reliability regressions" do
    test "turn/completed errors, turn/start refusals, and classify_exit never report :end_turn and detect quota/login" do
      state = ready(%{model: "opus"})

      {:write, _, active} =
        Codex.command({:prompt, %{message_id: "m-1", text: "Hi", context: nil}}, state)

      {[], [], active} =
        Codex.handle_line(
          line(%{"id" => 5, "result" => %{"turn" => %{"id" => "turn_err_1"}}}),
          active
        )

      # model_not_found -> :turn_error + warning log
      model_err = %{
        "method" => "turn/completed",
        "params" => %{
          "threadId" => active.thread,
          "turn" => %{
            "id" => "turn_err_1",
            "status" => "failed",
            "error" => %{
              "codexErrorInfo" => "modelNotFound",
              "message" => "The 'opus' model is not supported."
            }
          }
        }
      }

      {{events, [], next}, log} =
        ExUnit.CaptureLog.with_log(fn -> Codex.handle_line(line(model_err), active) end)

      assert [{:notice, %{text: text}}, {:turn_done, %{stop: :turn_error}}] = events
      assert text =~ "opus"
      assert log =~ "codex turn error"
      assert log =~ "modelNotFound"

      # contextWindowExceeded -> :context_exhausted
      {:write, _, active2} =
        Codex.command({:prompt, %{message_id: "m-2", text: "Big", context: nil}}, next)

      {[], [], active2} =
        Codex.handle_line(
          line(%{"id" => 6, "result" => %{"turn" => %{"id" => "turn_err_2"}}}),
          active2
        )

      ctx_err = %{
        "method" => "turn/completed",
        "params" => %{
          "threadId" => active2.thread,
          "turn" => %{
            "id" => "turn_err_2",
            "status" => "failed",
            "error" => %{
              "codexErrorInfo" => "contextWindowExceeded",
              "message" => "Context window exceeded"
            }
          }
        }
      }

      {{events, [], next2}, log} =
        ExUnit.CaptureLog.with_log(fn -> Codex.handle_line(line(ctx_err), active2) end)

      assert [{:notice, _}, {:turn_done, %{stop: :context_exhausted}}] = events
      assert log =~ "context_exhausted"

      # failed_request(:turn_start, ...) for generic error, quota, and login_expired
      {:write, _, starting} =
        Codex.command({:prompt, %{message_id: "m-3", text: "Hi", context: nil}}, next2)

      {{events, [], _}, log} =
        ExUnit.CaptureLog.with_log(fn ->
          Codex.handle_line(
            line(%{"id" => 7, "error" => %{"code" => -32_602, "message" => "invalid model"}}),
            starting
          )
        end)

      assert [
               {:notice, %{text: "Codex refused the prompt: invalid model."}},
               {:turn_done, %{stop: :turn_error}}
             ] =
               events

      assert log =~ "codex turn/start refused"

      {{events, [], _}, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          Codex.handle_line(
            line(%{
              "id" => 7,
              "error" => %{
                "codexErrorInfo" => "usageLimitExceeded",
                "message" => "You've hit your usage limit"
              }
            }),
            starting
          )
        end)

      assert [{:turn_failed, %{reason: :quota}}] = events

      {{events, [], _}, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          Codex.handle_line(
            line(%{
              "id" => 7,
              "error" => %{"codexErrorInfo" => "unauthorized", "message" => "401"}
            }),
            starting
          )
        end)

      assert [{:turn_failed, %{reason: :login_expired}}] = events

      assert Codex.classify_exit(1, "You've hit your usage limit", state) == :quota
      assert Codex.classify_exit(1, "Error: rate_limit_exceeded", state) == :quota
      assert Codex.classify_exit(1, "401 Unauthorized", state) == :login_expired
      assert Codex.classify_exit(137, "", state) == :crashed
    end

    test "an error without a message still counts as a limit, and the log names only its keys" do
      {:write, _, starting} =
        Codex.command({:prompt, %{message_id: "m-1", text: "Hi", context: nil}}, ready())

      [id] = for {id, :turn_start} <- starting.requests, do: id
      refused = fn error -> Codex.handle_line(line(%{"id" => id, "error" => error}), starting) end

      # The reset stands beside the message, and Codex's own text names it.
      limit = %{
        "codexErrorInfo" => "usageLimitExceeded",
        "additionalDetails" => "try again at Dec 5th, 2026 3:05 PM"
      }

      {{events, [], _}, _log} = ExUnit.CaptureLog.with_log(fn -> refused.(limit) end)

      assert [{:turn_failed, %{reason: :quota, reset_at: %DateTime{}, detail: detail}}] = events
      assert detail == "Codex is at its usage limit."

      {{events, [], _}, log} =
        ExUnit.CaptureLog.with_log(fn -> refused.(%{"code" => -32_602, "hint" => "x"}) end)

      assert [{:notice, %{text: "Codex refused the prompt: it gave no reason in words."}}, _] =
               events

      assert log =~ "Codex sent an error without a message: code -32602, keys code, hint"
    end

    test "prompts with filesystem paths or URLs never wait on skills/list; slash/dollar skills arm and flush timeout" do
      Ontic.TestEnv.put(Codex, skills_wait_ms: 2_500)
      {_, state} = started()
      init = line(%{"id" => 1, "result" => %{"userAgent" => "codex/0.174.0"}})
      {[], _, state} = Codex.handle_line(init, state)

      {[], _req, mcp_state} =
        Codex.handle_line(
          line(%{"id" => 2, "result" => %{"thread" => %{"id" => "thr_skills_1"}}}),
          state
        )

      {_events, _skills_req, ready} =
        Codex.handle_line(
          line(%{
            "id" => 3,
            "result" => %{
              "data" => [
                %{
                  "name" => "ontic",
                  "runtimeStatus" => "connected",
                  "tools" => %{"ontic_ping" => %{}},
                  "resources" => [],
                  "resourceTemplates" => [],
                  "authStatus" => "bearerToken"
                }
              ]
            }
          }),
          mcp_state
        )

      # Ready, skills/list still in flight (skills_ready?: false).
      assert ready.phase == :ready
      refute ready.skills_ready?
      assert Codex.skills_timeout_ms(ready) == nil

      # Worker kickoff with absolute paths, URLs, and $price must NOT block on skills/list!
      path_prompt = %{
        message_id: "m-path",
        text:
          "Your worktree is /Users/example/dev/home/cedar-bw-1 on branch bw-1. Check https://github.com/org/repo and lib/foo.ex ($50 budget).",
        context: nil
      }

      {:write, replies, after_path} = Codex.command({:prompt, path_prompt}, ready)
      assert [%{"method" => "turn/start"}] = Enum.flat_map(replies, &decode/1)
      assert Codex.skills_timeout_ms(after_path) == nil

      # A real slash command or $skill DOES wait on skills/list and exposes skills_timeout_ms/1 + flush_skills_timeout/1.
      for skill_text <- [
            "/implement bw-1",
            "Please run /critical-review on this PR.",
            "Use $ship-it"
          ] do
        {:write, replies, waiting} =
          Codex.command(
            {:prompt, %{message_id: "m-skill", text: skill_text, context: nil}},
            ready
          )

        assert replies == []
        ms = Codex.skills_timeout_ms(waiting)
        assert is_integer(ms) and ms in 0..2_500

        {{[], flushed, done_state}, log} =
          ExUnit.CaptureLog.with_log(fn -> Codex.flush_skills_timeout(waiting) end)

        assert [%{"method" => "turn/start"}] = Enum.flat_map(flushed, &decode/1)
        assert done_state.skills_ready?
        assert Codex.skills_timeout_ms(done_state) == nil
        assert log =~ "skills/list timed out"
      end
    end
  end
end
