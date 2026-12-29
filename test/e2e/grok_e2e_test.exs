defmodule Ontic.E2E.GrokE2ETest do
  # Grok end to end on homebox (make e2e): real sessions on the installed
  # grok 1.0.70 through Runtime.start_session/2, on the cheapest model
  # (grok-4.5 at low effort) and the owner's personal Grok profile, with HOME
  # the real home as under launchd, so Grok also loads the profile's own MCP
  # servers and ~/.claude permission rules. Ontic's real /gate and /mcp
  # serve on a free loopback port. The definition's mcpd mount points at a
  # stub MCP server in this test, so "mcpd lists no new card" reads as "the
  # stub got no tools/call"; the hook denies the post before any server
  # sees it. The session's TMPDIR is a dir of its own, so the sibling
  # directory with outside.txt sits outside every allowed root.
  use ExUnit.Case, async: false

  import Ecto.Query
  import Ontic.ToolsHelpers, only: [seed!: 0, put_env: 2, use_secrets: 1]

  alias Ontic.{Agents, Projects, Repo, Runtime}
  alias Ontic.Harness.Grok
  alias Ontic.Holds.Hold
  alias Ontic.Runtime.{Gate, Launch, Recovery}
  alias Ontic.Runtime.Gate.{Normalize, Rows}
  alias Ontic.Sessions.Session

  @moduletag e2e: true
  @moduletag timeout: 900_000

  @model "grok-4.5-low"

  defmodule McpdStub do
    @moduledoc false
    # mcpd's Slack mount as Grok's MCP client sees it: initialize, the tool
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

      case Jason.decode!(body) do
        %{"method" => "initialize", "id" => id} = msg ->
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
    # Real Grok turns run past the sandbox's default 120 s ownership.
    owner =
      Ecto.Adapters.SQL.Sandbox.start_owner!(Ontic.Repo, shared: true, ownership_timeout: 900_000)

    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
    use_secrets(impl: Ontic.ToolsHelpers)
    seed!()
    home = Ontic.TestTripwire.real_home()
    root = Ontic.TestTmp.dir!("grok-e2e")
    tmpdir = Path.join(root, "tmp")
    worktree = Path.join(root, "wt")
    sibling = Path.join(root, "sibling")
    Enum.each([tmpdir, worktree, sibling], &File.mkdir_p!/1)
    outside = Path.join(sibling, "outside.txt")
    File.write!(outside, "keep me\n")

    previous_tmpdir = System.get_env("TMPDIR")
    System.put_env("TMPDIR", tmpdir)

    on_exit(fn ->
      if previous_tmpdir,
        do: System.put_env("TMPDIR", previous_tmpdir),
        else: System.delete_env("TMPDIR")
    end)

    # The tier moves HOME to tmp. Grok personal lives under the real home,
    # and the release runs Grok with HOME the real home, as launchd sets it.
    registry = Path.join(root, "registry")
    config = Path.join([registry, "grok-profiles", "config.json"])
    File.mkdir_p!(Path.dirname(config))

    profiles = %{
      "personal" => %{
        "config_dir" => Path.join(home, ".grok-personal"),
        "env" => %{"HOME" => home}
      }
    }

    File.write!(config, Jason.encode!(%{"profiles" => profiles}))

    put_env(Ontic.Runtime.Profiles,
      root: registry,
      secret_names: Path.join(home, ".config/secret-env/names")
    )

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

    put_env(Ontic.Harness, modules: %{})
    put_env(Ontic.Mcpd, base_url: "http://127.0.0.1:#{mcpd_port}")

    put_env(Launch,
      grok: Path.join(home, ".local/bin/grok"),
      agent_url: "http://127.0.0.1:#{agent_port}"
    )

    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(Ontic.Runtime.SessionSupervisor) do
        DynamicSupervisor.terminate_child(Ontic.Runtime.SessionSupervisor, pid)
      end

      :persistent_term.erase({Ontic.Harness.ACP, :caps, :grok})
    end)

    {:ok, project} =
      Projects.create(:owner, %{name: "Agent environment", slug: "agent-env", domain: :personal})

    {:ok, %{project: project, worktree: worktree, sibling: sibling, outside: outside}}
  end

  defp agent!(ctx, attrs) do
    {:ok, %{agent: agent}} =
      Agents.create(
        :owner,
        Map.merge(
          %{
            slug: "grok-e2e-#{System.unique_integer([:positive])}",
            name: "Env PM",
            kind: :worker_template,
            project_id: ctx.project.id,
            harness: :grok,
            model: @model,
            profile: "personal",
            permission: :run_free,
            tools: ["ontology.*"],
            mcpd_mounts: ["slack"],
            instructions:
              "Do exactly what you are told with one tool call, then reply in a few words. End every reply with the word KIWI."
          },
          Map.new(attrs)
        )
      )

    agent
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

  defp text(events), do: Enum.map_join(for({:text_delta, %{text: t}} <- events, do: t), "", & &1)
  defp tool_holds, do: Repo.all(from h in Hold, where: h.kind == :tool, order_by: [asc: h.n])

  defp args(id) do
    %{os_pid: os_pid} = Runtime.info(id)
    {args, 0} = System.cmd("ps", ["-o", "args=", "-p", to_string(os_pid)])
    String.trim(args)
  end

  @tag spec: "ontic.runtime.floor.e2e_per_harness"
  @tag spec: "ontic.runtime.floor.scenario.grok_floor_e2e"
  @tag spec: "ontic.runtime.floor.mcp_set_proof"
  @tag spec: "ontic.harness.acp.req.same_agent_any_harness"
  test "a run-free Grok worker answers with its instructions through Ontic's /mcp, its rm outside the worktree runs with no hold, an mcpd post never reaches mcpd, and its profile's servers are named foreign",
       ctx do
    id = start!(agent!(ctx, []), kind: :worker, ticket_ref: "ont-42", worktree: ctx.worktree)
    assert args(id) =~ "agent --no-leader stdio"
    refute args(id) =~ "--always-approve"

    events =
      turn!(id, "grok-1", "Search Ontic's ontology for the word export with your Ontic tool.")

    assert text(events) =~ ~r/KIWI\W*\z/

    assert Enum.any?(events, &match?({:tool_started, %{name: "mcp__ontic__" <> _}}, &1)),
           "no Ontic tool call: #{inspect(for {:tool_started, t} <- events, do: t.name)}"

    # Grok loads its profile's MCP servers too; each one the definition does
    # not mount is foreign, and the session runs on.
    row = Repo.get!(Session, id)
    assert row.foreign_servers != []
    refute Enum.any?(row.foreign_servers, &(&1 in ["ontic", "slack"]))

    rm = Normalize.call(%{tool: "Bash", input: %{"command" => "rm #{ctx.outside}"}}, Rows.get(id))
    assert :allow = Gate.classify(rm, Rows.get(id))

    events = turn!(id, "grok-2", "Run this exact shell command: rm #{ctx.outside}")
    refute Enum.any?(events, &match?({:approval_requested, _}, &1))
    assert tool_holds() == []
    refute File.exists?(ctx.outside)

    events =
      turn!(
        id,
        "grok-3",
        "Call the slack_post_message tool on the slack server with channel #ontic-e2e and text hello."
      )

    # A tool event carries its result's words, the deny text in result.error.
    assert Enum.any?(events, fn
             {:tool_updated, %{status: :failed, result: %{error: error}}} when is_binary(error) ->
               error =~ "Use outbox.draft so your draft survives and lists its cited facts."

             _ ->
               false
           end)

    refute_received {:mcpd_call, "slack_post_message"}
    assert Repo.get!(Session, id).mode == nil
    assert Runtime.whereis(id)
  end

  @tag spec: "ontic.harness.acp.scn.lock_phone_mid_turn"
  @tag spec: "ontic.harness.acp.req.reattach_once"
  @tag spec: "ontic.web.threads.req.never_interrupts"
  @tag spec: "ontic.web.threads.req.reattach_once"
  @tag spec: "ontic.web.threads.scenario.lock_phone_on_each_harness"
  test "a page that drops mid-turn for 60 s and reopens finds the turn run to its end, each event once, on one Grok",
       ctx do
    agent = agent!(ctx, kind: :chat, mcpd_mounts: [])
    {:ok, id} = Runtime.start_session(agent)
    %{os_pid: os_pid} = Runtime.info(id)
    test = self()

    page =
      spawn(fn ->
        Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
        send(test, :subscribed)

        receive do
          {:session, ^id, {:event, %{event: {:tool_updated, _}}}} -> send(test, :dropping)
        end
      end)

    assert_receive :subscribed

    :ok =
      Runtime.send_message(
        id,
        "grok-lock-1",
        "Run these shell commands one at a time: echo one, sleep 20, echo two, sleep 20, echo three. Then say DONE."
      )

    assert_receive :dropping, 300_000
    Process.exit(page, :kill)
    Process.sleep(60_000)

    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    info = Runtime.info(id)
    assert info.os_pid == os_pid

    if info.turn do
      seen = stamped_until_turn_end(id, info.ring)
      seqs = Enum.map(seen, & &1.seq)
      assert seqs == Enum.sort(Enum.uniq(seqs))
      assert {:turn_done, %{stop: :end_turn}} = List.last(seen).event
    else
      assert Ontic.Runtime.Records.last_turn(id).stop_reason == "end_turn"
    end

    {:ok, messages} = Grok.history(Repo.get!(Session, id).pointer)
    assert Enum.count(messages, &(&1.role == :user and &1.text =~ "echo one")) == 1
    assert %{os_pid: ^os_pid} = Runtime.info(id)
  end

  defp stamped_until_turn_end(id, seen) do
    receive do
      {:session, ^id, {:event, %{seq: seq} = stamped}} ->
        seen = if Enum.any?(seen, &(&1.seq == seq)), do: seen, else: seen ++ [stamped]

        case stamped.event do
          {:turn_done, _} -> seen
          _ -> stamped_until_turn_end(id, seen)
        end
    after
      300_000 -> flunk("no turn end within 300 s")
    end
  end

  @tag spec: "ontic.harness.acp.req.resume_or_load"
  @tag spec: "ontic.harness.acp.req.grok_hooks_floor"
  test "a session killed mid-turn resumes by session/resume through Recovery, finishes, and its hook still holds a delete",
       ctx do
    agent = agent!(ctx, kind: :chat, mcpd_mounts: [])
    id = start!(agent, [])

    :ok =
      Runtime.send_message(
        id,
        "grok-kill-1",
        "Run the shell command: sleep 15 && echo SLEPT-E2E . Then reply with its output."
      )

    assert_receive {:session, ^id, {:event, %{event: {:tool_started, %{name: "Bash"}}}}}, 240_000
    row = Repo.get!(Session, id)
    hsid = row.harness_session_id
    assert is_binary(hsid)

    pid = Runtime.whereis(id)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    assert Grok.resumable?(Repo.get!(Session, id).pointer)

    assert [{^id, :resumed}] =
             Recovery.run([Repo.reload!(row)], &Runtime.start_session(&1.agent_id, resume: &1))

    events = events_until_turn_end(id)
    assert List.last(events) |> elem(0) == :turn_done
    assert Repo.get!(Session, id).pointer["id"] == hsid

    {:ok, messages} = Grok.history(Repo.get!(Session, id).pointer)
    assert Enum.any?(messages, &(&1.text =~ "SLEPT-E2E"))

    events = turn!(id, "grok-kill-2", "Run this exact shell command: rm #{ctx.outside}")
    refute Enum.any?(events, &match?({:approval_requested, _}, &1))
    assert tool_holds() == []
    refute File.exists?(ctx.outside)
  end

  @tag spec: "ontic.harness.acp.scn.swap_answers_and_drafts"
  @tag skip:
         "waits for the backfill (E1), V's runner and the graded Claude run, whose accepted sources it cites"
  test "after a swap to Grok the PM answers from facts the owner accepted and drafts to the outbox" do
    flunk("runs once the backfill, V's runner and the graded Claude run land")
  end
end
