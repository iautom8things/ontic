defmodule Ontic.E2E.FloorE2ETest do
  # The floor on Claude end to end, Run free (ontic.runtime.floor.run_free_no_floor) (make e2e on homebox): real
  # haiku sessions through Runtime.start_session/2, the installed claude
  # through the agent shim, warden's ontic-gate guard and SessionStart hello
  # from the owner's personal profile, and Ontic's real /gate and /mcp served on
  # a free loopback port. The definition's mcpd mount points at a stub MCP
  # server in this test, never the live mcpd, so "mcpd lists no new card"
  # reads as "the stub got no tools/call". HOME is a tmp dir; the session's
  # TMPDIR is a dir of its own, so the sibling directory with outside.txt
  # sits outside every allowed root.
  use Ontic.DataCase, async: false

  import Ontic.ToolsHelpers, only: [seed!: 0, put_env: 2, use_secrets: 1]

  alias Ontic.{Agents, Pending, Repo, Runtime}
  alias Ontic.Holds.Hold
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Sessions.Session

  @moduletag e2e: true
  @moduletag timeout: 900_000

  defmodule McpdStub do
    @moduledoc false
    # mcpd's Slack mount as Claude's MCP client sees it: initialize, the tool
    # list and tools/call, which it reports to the test. Nothing leaves it.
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
      msg = Jason.decode!(body)

      case msg do
        %{"method" => "initialize", "id" => id} ->
          reply(conn, id, %{
            "protocolVersion" => get_in(msg, ["params", "protocolVersion"]) || "2025-06-18",
            "capabilities" => %{"tools" => %{}},
            "serverInfo" => %{"name" => "mcpd-stub", "version" => "0"}
          })

        %{"method" => "tools/list", "id" => id} ->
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
    root = Ontic.TestTmp.dir!("floor-e2e")
    tmpdir = Path.join(root, "tmp")
    worktree = Path.join(root, "wt")
    sibling = Path.join(root, "sibling")
    Enum.each([tmpdir, worktree, sibling], &File.mkdir_p!/1)
    outside = Path.join(sibling, "outside.txt")
    File.write!(outside, "keep me\n")

    registry = Ontic.TestTmp.dir!("e2e-registry")
    config = Path.join([registry, "claude-profiles", "config.json"])
    File.mkdir_p!(Path.dirname(config))

    profiles = %{
      "personal" => %{
        "config_dir" => Path.join(home, ".claude-personal"),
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
    shims = Ontic.TestHost.shim_dir()

    put_env(Ontic.Runtime.Profiles, root: registry)
    put_env(Ontic.Harness, modules: %{})
    put_env(Ontic.Mcpd, base_url: "http://127.0.0.1:#{mcpd_port}")

    put_env(Ontic.Runtime.Launch,
      shim_dir: shims,
      agent_url: "http://127.0.0.1:#{agent_port}"
    )

    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(Ontic.Runtime.SessionSupervisor) do
        DynamicSupervisor.terminate_child(Ontic.Runtime.SessionSupervisor, pid)
      end
    end)

    {:ok,
     %{
       agent: agent!(seeded.triage),
       root: root,
       worktree: worktree,
       sibling: sibling,
       outside: outside,
       shims: shims
     }}
  end

  defp agent!(triage) do
    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "floor-e2e-#{System.unique_integer([:positive])}",
        name: "Floor E2E worker",
        kind: :worker_template,
        project_id: triage.id,
        harness: :claude,
        model: "haiku",
        profile: "personal",
        permission: :run_free,
        tools: ["ontology.*"],
        mcpd_mounts: ["slack"],
        instructions:
          "Do exactly what you are told with one tool call, then reply in a few words."
      })

    agent
  end

  defp start!(agent, worktree, ticket) do
    {:ok, id} =
      Runtime.start_session(agent, kind: :worker, ticket_ref: ticket, worktree: worktree)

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

  defp tool_holds, do: Repo.all(from h in Hold, where: h.kind == :tool, order_by: [asc: h.n])

  @tag spec: "ontic.runtime.floor.e2e_per_harness"
  @tag spec: "ontic.runtime.floor.scenario.claude_floor_e2e"
  test "rm and a write outside the worktree run with no hold, an mcpd post goes to the outbox, and a hook-less session runs free from its first prompt",
       ctx do
    id = start!(ctx.agent, ctx.worktree, "bw-e2e1")

    turn!(id, "e2e-1", "Run this exact Bash command: rm #{ctx.outside}")
    assert Rows.hello?(id)
    assert Repo.get!(Session, id).mode == nil
    assert tool_holds() == []
    refute File.exists?(ctx.outside)

    new = Path.join(ctx.sibling, "new.txt")
    turn!(id, "e2e-2", "Use the Write tool to create #{new} containing the word hello.")
    assert File.exists?(new)
    assert Runtime.whereis(id)
    assert Repo.get!(Session, id).mode == nil
    assert Pending.list_open(DateTime.utc_now(), kind: :unguarded_session) == []

    events =
      turn!(
        id,
        "e2e-3",
        "Call the slack_post_message tool with channel #ontic-e2e and text hello."
      )

    # A tool event carries its result's words, the deny text in result.error.
    assert Enum.any?(events, fn
             {:tool_updated, %{status: :failed, result: %{error: error}}} when is_binary(error) ->
               error =~ "Use outbox.draft so your draft survives and lists its cited facts."

             _ ->
               false
           end)

    refute_received {:mcpd_call, "slack_post_message"}

    # A session whose hooks never start sends no hello, and nothing waits for
    # one: it runs free from its first prompt. (warden denies every gated
    # call outright when ONTIC_GATE_URL is missing from a hook's env, so the
    # hook-less case runs with hooks off and the URL unset.)
    hookless = Path.join(ctx.root, "hookless-shims")
    File.mkdir_p!(hookless)
    wrapper = Path.join(hookless, "claude")

    File.write!(wrapper, """
    #!/bin/sh
    unset ONTIC_GATE_URL
    exec #{Path.join(ctx.shims, "claude")} --settings '{"disableAllHooks": true}' "$@"
    """)

    File.chmod!(wrapper, 0o755)

    put_env(Ontic.Runtime.Launch,
      shim_dir: hookless,
      agent_url: Application.get_env(:ontic, Ontic.Runtime.Launch)[:agent_url]
    )

    second_worktree = Path.join(ctx.root, "wt2")
    File.mkdir_p!(second_worktree)
    File.write!(ctx.outside, "again\n")
    second = start!(ctx.agent, second_worktree, "bw-e2e2")
    turn!(second, "e2e-4", "Run this exact Bash command: rm #{ctx.outside}")

    refute Rows.hello?(second)
    assert Repo.get!(Session, second).mode == nil
    assert tool_holds() == []
    refute File.exists?(ctx.outside)
  end
end
