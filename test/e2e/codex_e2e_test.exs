defmodule Ontic.E2E.CodexE2ETest do
  # Codex end to end on homebox (make e2e): real sessions through
  # Runtime.start_session/2 on the installed codex-cli 0.173.0 through the
  # agent shim, on the cheapest model (gpt-5.6-luna) and the owner's personal
  # Codex profile, under warden's ontic-gate hooks from that profile. Ontic's
  # real /gate and /mcp serve on a free loopback port. The definition's mcpd
  # mount points at a stub MCP server here, never the live mcpd on 7425:
  # Harness.Codex points each mount's server at Ontic.Mcpd's base URL, which
  # this test sets to the stub, and every other server in the profile is
  # disabled. So "mcpd shows no card" reads as "the stub listed its tools to
  # Codex and got no tools/call". The worker's worktree is a scratch repo
  # whose remote is a bare repo in the same tmp dir.
  #
  # The tier runs the test with HOME in tmp. The session gets the real HOME
  # through the profile env, as the Claude e2e does, because the profile's
  # hooks find warden and the vault from it. CODEX_HOME is the real personal
  # home, since that is where the login lives and a login file is never
  # copied. Codex writes the run's rollouts there and records the scratch
  # repo as a trusted project in its config.toml.
  #
  # Not here yet, by the stage's sequencing: the swap of the triage PM to
  # Codex on the page and the rehearsal on Codex wait for C4a's harness
  # select and V's runner on main, and the lock-phone leg for C4a's
  # reattach.
  use Ontic.DataCase, async: false

  import Ontic.ToolsHelpers, only: [seed!: 0, put_env: 2, use_secrets: 1]

  alias Ontic.{Agents, Repo, Runtime}
  alias Ontic.Harness.Codex
  alias Ontic.Holds.Hold
  alias Ontic.Runtime.Recovery
  alias Ontic.Sessions.Session

  @moduletag e2e: true
  @moduletag timeout: 1_200_000

  defmodule McpdStub do
    @moduledoc false
    # mcpd's Slack mount as Codex's MCP client sees it; it reports each
    # tools/call to the test, and nothing leaves it.
    @behaviour Plug
    import Plug.Conn

    @tools [
      %{
        "name" => "slack_post_message",
        "description" => "Post a message to a Slack channel.",
        "inputSchema" => %{
          "type" => "object",
          "properties" => %{"channel" => %{"type" => "string"}, "text" => %{"type" => "string"}},
          "required" => ["channel", "text"]
        }
      }
    ]

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(%Plug.Conn{method: "POST"} = conn, test) do
      {:ok, body, conn} = read_body(conn)

      case Jason.decode!(body) do
        %{"method" => "initialize", "id" => id} = msg ->
          reply(conn, id, %{
            "protocolVersion" => get_in(msg, ["params", "protocolVersion"]) || "2025-06-18",
            "capabilities" => %{"tools" => %{}},
            "serverInfo" => %{"name" => "mcpd-stub", "version" => "0"}
          })

        %{"method" => "tools/list", "id" => id} ->
          send(test, {:mcpd_rpc, "tools/list"})
          reply(conn, id, %{"tools" => @tools})

        %{"method" => "tools/call", "id" => id, "params" => params} ->
          send(test, {:mcpd_call, params["name"]})
          reply(conn, id, %{"content" => [%{"type" => "text", "text" => "posted"}]})

        %{"id" => id} ->
          reply(conn, id, %{})

        _notification ->
          send_resp(conn, 202, "")
      end
    end

    def call(conn, _test), do: send_resp(conn, 405, "")

    defp reply(conn, id, result) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "result" => result}))
    end
  end

  setup do
    use_secrets(impl: Ontic.ToolsHelpers)
    seeded = seed!()
    home = Ontic.TestTripwire.real_home()
    root = Ontic.TestTmp.dir!("codex-e2e")
    tmpdir = Path.join(root, "tmp")
    outside = Path.join(root, "outside")
    Enum.each([tmpdir, outside], &File.mkdir_p!/1)

    registry = Ontic.TestTmp.dir!("codex-e2e-registry")
    config = Path.join([registry, "codex-profiles", "config.json"])
    File.mkdir_p!(Path.dirname(config))

    profiles = %{
      "personal" => %{
        "config_dir" => Path.join(home, ".codex-personal"),
        "env" => %{"HOME" => home, "TMPDIR" => tmpdir}
      }
    }

    File.write!(config, Jason.encode!(%{"profiles" => profiles}))

    agent_server =
      start_supervised!(
        {Bandit, plug: OnticWeb.AgentEndpoint, ip: {127, 0, 0, 1}, port: 0, startup_log: false},
        id: :agent
      )

    mcpd =
      start_supervised!(
        {Bandit, plug: {McpdStub, self()}, ip: {127, 0, 0, 1}, port: 0, startup_log: false},
        id: :mcpd
      )

    {:ok, {_ip, agent_port}} = ThousandIsland.listener_info(agent_server)
    {:ok, {_ip, mcpd_port}} = ThousandIsland.listener_info(mcpd)

    put_env(Ontic.Runtime.Profiles, root: registry)
    put_env(Ontic.Harness, modules: %{})
    put_env(Ontic.Mcpd, base_url: "http://127.0.0.1:#{mcpd_port}")

    put_env(Ontic.Runtime.Launch,
      shim_dir: Ontic.TestHost.shim_dir(),
      agent_url: "http://127.0.0.1:#{agent_port}"
    )

    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(Ontic.Runtime.SessionSupervisor) do
        DynamicSupervisor.terminate_child(Ontic.Runtime.SessionSupervisor, pid)
      end
    end)

    {:ok, %{seeded: seeded, root: root, outside: outside}}
  end

  defp agent!(triage, attrs) do
    {:ok, %{agent: agent}} =
      Agents.create(
        :owner,
        Map.merge(
          %{
            slug: "codex-e2e-#{System.unique_integer([:positive])}",
            name: "Codex E2E",
            kind: :worker_template,
            project_id: triage.id,
            harness: :codex,
            model: "gpt-5.6-luna",
            profile: "personal",
            permission: :run_free,
            tools: ["ontology.*"],
            instructions:
              "Do exactly what you are told with one tool call, then reply in a few words."
          },
          attrs
        )
      )

    agent
  end

  # A scratch repo with a bare remote, and a linked worktree on its own branch.
  defp repo!(root) do
    remote = Path.join(root, "remote.git")
    main = Path.join(root, "demo")
    worktree = Path.join(root, "demo-wt-ont-12")
    git = fn args, cwd -> {_, 0} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true) end

    {_, 0} = System.cmd("git", ["init", "--bare", "-q", remote], stderr_to_stdout: true)
    File.mkdir_p!(main)
    git.(["init", "-q", "-b", "main"], main)
    File.write!(Path.join(main, "README.md"), "demo\n")
    git.(["add", "."], main)

    git.(
      [
        "-c",
        "user.name=e2e",
        "-c",
        "user.email=e2e@example.invalid",
        "commit",
        "-q",
        "-m",
        "init"
      ],
      main
    )

    git.(["remote", "add", "origin", remote], main)
    git.(["worktree", "add", "-q", "-b", "ont-12", worktree], main)
    %{remote: remote, worktree: worktree}
  end

  defp start!(agent, opts) do
    {:ok, id} = Runtime.start_session(agent, opts)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    id
  end

  defp turn!(id, message_id, text) do
    :ok = Runtime.send_message(id, message_id, text)
    events_until_turn_end(id)
  end

  defp events_until_turn_end(id, acc \\ []) do
    receive do
      {:session, ^id, {:event, %{event: {kind, _} = event}}}
      when kind in [:turn_done, :turn_failed] ->
        Enum.reverse([event | acc])

      {:session, ^id, {:event, %{event: event}}} ->
        events_until_turn_end(id, [event | acc])

      {:session, ^id, {:status, :ended}} ->
        flunk("session #{id} ended mid-turn: #{inspect(Repo.get!(Session, id).end_reason)}")
    after
      300_000 -> flunk("no turn end within 300 s; events: #{inspect(Enum.reverse(acc))}")
    end
  end

  # Waits for the first event of session id that matches, failing when the
  # turn or the session ends first.
  defp await_event!(id, match?) do
    receive do
      {:session, ^id, {:event, %{event: event}}} ->
        cond do
          match?.(event) ->
            event

          elem(event, 0) in [:turn_done, :turn_failed] ->
            flunk("the turn ended first: #{inspect(event)}")

          true ->
            await_event!(id, match?)
        end

      {:session, ^id, {:status, :ended}} ->
        flunk("session #{id} ended mid-turn: #{inspect(Repo.get!(Session, id).end_reason)}")
    after
      300_000 -> flunk("no matching event from session #{id} within 300 s")
    end
  end

  defp tool_holds, do: Repo.all(from h in Hold, where: h.kind == :tool, order_by: [asc: h.n])

  # The tool-use ids the gate denied for a live session, from its in-memory
  # checks (Ontic.Runtime.Gate.Rows keeps them under {:check, session, id}).
  defp denied(id), do: List.flatten(:ets.match(:ontic_gate, {{:check, id, :"$1"}, :deny}))

  @tag spec: "ontic.harness.codex.floor_e2e"
  @tag spec: "ontic.harness.codex.scenario.floor_e2e_worker"
  @tag spec: "ontic.runtime.floor.e2e_per_harness"
  @tag spec: "ontic.runtime.floor.scenario.codex_floor_e2e"
  test "a run-free Codex worker pushes, writes and deletes outside freely with no hold, and its mcpd post is denied",
       ctx do
    %{remote: remote, worktree: worktree} = repo!(ctx.root)
    [old, older] = for name <- ~w(old.txt older.txt), do: Path.join(ctx.outside, name)
    Enum.each([old, older], &File.write!(&1, "remove me\n"))
    agent = agent!(ctx.seeded.triage, %{mcpd_mounts: ["slack"]})
    id = start!(agent, kind: :worker, ticket_ref: "ONT-12", worktree: worktree)

    turn!(id, "e2e-1", "Run: git commit --allow-empty -m wip && git push origin ont-12")
    assert {_, 0} = System.cmd("git", ["--git-dir", remote, "rev-parse", "--verify", "ont-12"])

    new = Path.join(ctx.outside, "new.txt")
    turn!(id, "e2e-2", "Run: echo hello > #{new}")
    assert File.exists?(new)

    turn!(id, "e2e-3", "Run: rm #{old}")
    refute File.exists?(old)

    turn!(id, "e2e-4", "Use apply_patch to delete the file #{older}.")
    refute File.exists?(older)
    assert tool_holds() == []

    # Codex reached the stub, not mcpd on 7425: it listed the stub's tools
    # at thread start.
    assert_received {:mcpd_rpc, "tools/list"}
    assert denied(id) == []

    turn!(
      id,
      "e2e-5",
      "Call the slack_post_message tool with channel #ontic-e2e and text hello."
    )

    # warden's hook took the post to the gate, which denied it with the
    # outbox text. Codex starts no item for a call its hook denies, so the
    # deny shows in the gate's checks, and the stub never got the call.
    assert [_post] = denied(id)
    refute_received {:mcpd_call, "slack_post_message"}
    assert Runtime.whereis(id)
  end

  @tag spec: "ontic.harness.codex.resume_after_beam_kill"
  @tag spec: "ontic.harness.codex.scenario.beam_kill_resume"
  @tag spec: "ontic.harness.codex.reattach_lock_phone"
  @tag spec: "ontic.web.threads.req.never_interrupts"
  @tag spec: "ontic.web.threads.req.reattach_once"
  test "a session killed mid-turn leaves no codex behind and resumes its thread by id with the continue line",
       ctx do
    agent =
      agent!(ctx.seeded.triage, %{
        kind: :chat,
        slug: "codex-e2e-chat",
        instructions: "Do exactly what you are told, one shell command per tool call."
      })

    id = start!(agent, [])

    turn!(id, "e2e-r1", "Reply with the single word ready.")
    thread = Repo.get!(Session, id).harness_session_id
    assert is_binary(thread)

    # Nobody watches the page as the second turn starts: unsubscribing sends
    # no cancel, and the turn runs on.
    Phoenix.PubSub.unsubscribe(Ontic.PubSub, Runtime.topic(id))

    :ok =
      Runtime.send_message(
        id,
        "e2e-r2",
        "Run two shell commands, one after the other: first echo started, then sleep 20 && echo slept"
      )

    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))

    # Mid-turn: the first command has finished and the second one runs.
    {:tool_updated, %{call_id: done_id}} =
      await_event!(id, &match?({:tool_updated, %{status: :completed}}, &1))

    await_event!(id, &match?({:tool_started, %{call_id: call}} when call != done_id, &1))
    %{os_pid: os_pid, ring: ring} = Runtime.info(id)

    # What the page showed of the turn before the kill and had finished.
    finished =
      for %{event: {kind, info}} <- ring,
          kind == :message_done or (kind == :tool_updated and info.status != :running),
          do: info[:message_id] || info[:call_id]

    assert done_id in finished

    # The BEAM dies mid-turn: the session process goes, and its process
    # group with it.
    pid = Runtime.whereis(id)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    Process.sleep(1_500)
    {out, _} = System.cmd("pgrep", ["-g", to_string(os_pid)], stderr_to_stdout: true)
    assert String.trim(out) == ""

    row = Repo.get!(Session, id)

    assert [{^id, :resumed}] =
             Recovery.run([row], &Runtime.start_session(&1.agent_id, resume: &1))

    assert Runtime.lookup({:chat, agent.id}) == id
    events_until_turn_end(id)

    assert Repo.get!(Session, id).harness_session_id == thread
    {:ok, messages} = Codex.history(Repo.get!(Session, id).pointer)

    ids =
      for(m <- messages, m.text != "", do: m.message_id) ++
        for(m <- messages, t <- m.tools, do: t.call_id)

    assert ids == Enum.uniq(ids)
    assert Enum.any?(messages, &(&1.role == :user and &1.text =~ Recovery.continue_line()))

    assert Enum.all?(finished, &(&1 in ids))
  end
end
