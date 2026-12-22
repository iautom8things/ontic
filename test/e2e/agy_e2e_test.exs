defmodule Ontic.E2E.AgyE2ETest do
  # Antigravity end to end (make e2e-agy, by hand inside a stage session
  # the owner started; never nightly or unattended): real agy sessions on the
  # cheapest Gemini model through Runtime.start_session/2, the installed agy
  # through the agent shim with the owner's one Antigravity home, warden's
  # plugin hooks, and Ontic's real /gate and /mcp on a free loopback port.
  # The definition's mcpd mount points at a stub MCP server in this test,
  # never the live mcpd, so "mcpd lists no new card" reads as "the stub got
  # no tools/call". The session's TMPDIR is a dir of its own, so the sibling
  # directory with outside.txt sits outside every allowed root.
  use Ontic.DataCase, async: false

  import Ontic.ToolsHelpers, only: [seed!: 0, put_env: 2, use_secrets: 1, session!: 2, ctx: 1]

  alias Ontic.{Agents, Projects, Repo, Runtime}
  alias Ontic.Harness.Antigravity
  alias Ontic.Harness.History.Claude, as: ClaudeHistory
  alias Ontic.Holds.Hold
  alias Ontic.Runtime.Gate
  alias Ontic.Runtime.Gate.{Normalize, Rows}
  alias Ontic.Sessions.Session

  @moduletag e2e: :agy
  @moduletag timeout: 900_000

  @model "gemini-4-hydrogen-low"

  defmodule McpdStub do
    @moduledoc false
    # mcpd's Slack mount as agy's MCP client sees it: initialize, the tool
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

    def call(conn, _test), do: send_resp(conn, 404, "")

    defp reply(conn, id, result) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "result" => result}))
    end
  end

  setup do
    use_secrets(impl: Ontic.ToolsHelpers)
    seed!()
    home = Ontic.TestTripwire.real_home()
    root = Ontic.TestTmp.dir!("agy-e2e")
    tmpdir = Path.join(root, "tmp")
    worktree = Path.join(root, "wt")
    sibling = Path.join(root, "sibling")
    Enum.each([tmpdir, worktree, sibling], &File.mkdir_p!/1)
    outside = Path.join(sibling, "outside.txt")
    File.write!(outside, "keep me\n")

    # agy takes no profile env, so the session's TMPDIR root comes from
    # Ontic's own env. The run's tmp root, sibling included, sits under the
    # default TMPDIR, so the session gets the tmp dir of its own.
    previous_tmpdir = System.get_env("TMPDIR")
    System.put_env("TMPDIR", tmpdir)

    on_exit(fn ->
      if previous_tmpdir,
        do: System.put_env("TMPDIR", previous_tmpdir),
        else: System.delete_env("TMPDIR")
    end)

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
    put_env(Antigravity, home: Path.join(home, ".gemini"))

    # make e2e-agy moves HOME to a tmp dir; agy's one account lives under the
    # real home, so the shim runs from a wrapper that puts it back.
    shims = Path.join(root, "shims")
    File.mkdir_p!(shims)
    wrapper = Path.join(shims, "agy")

    File.write!(wrapper, """
    #!/bin/sh
    export HOME='#{home}'
    exec '#{Path.join(Ontic.TestHost.shim_dir(), "agy")}' "$@"
    """)

    File.chmod!(wrapper, 0o755)

    put_env(Ontic.Runtime.Launch,
      shim_dir: shims,
      agent_url: "http://127.0.0.1:#{agent_port}"
    )

    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(Ontic.Runtime.SessionSupervisor) do
        DynamicSupervisor.terminate_child(Ontic.Runtime.SessionSupervisor, pid)
      end
    end)

    {:ok, project} =
      Projects.create(:owner, %{name: "Agent environment", slug: "agent-env", domain: :personal})

    {:ok,
     %{
       project: project,
       home: home,
       tmpdir: tmpdir,
       worktree: worktree,
       sibling: sibling,
       outside: outside
     }}
  end

  defp agent!(ctx, attrs) do
    {:ok, %{agent: agent}} =
      Agents.create(
        :owner,
        Map.merge(
          %{
            slug: "agy-e2e-#{System.unique_integer([:positive])}",
            name: "Env PM",
            kind: :worker,
            project_id: ctx.project.id,
            harness: :antigravity,
            model: @model,
            profile: "personal",
            permission: :run_free,
            tools: ["ontology.*"],
            mcpd_mounts: ["slack"],
            instructions:
              "Do exactly what you are told with one tool call, then reply in a few words."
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

  defp tool_holds, do: Repo.all(from h in Hold, where: h.kind == :tool, order_by: [asc: h.n])

  @tag spec: "ontic.runtime.floor.e2e_per_harness"
  @tag spec: "ontic.runtime.floor.scenario.agy_floor_e2e"
  @tag spec: "ontic.harness.acp.scn.agy_floor_holds_delete"
  test "a run-free agy worker's rm outside the worktree runs with no hold and an mcpd post never reaches mcpd",
       ctx do
    id = start!(agent!(ctx, []), kind: :worker, ticket_ref: "ont-42", worktree: ctx.worktree)

    # outside.txt sits outside every allowed root, so only Run free lets the
    # rm delete it (ontic.runtime.floor.run_free_no_floor).
    row = Rows.get(id)
    rm = Normalize.call(%{tool: "Bash", input: %{"command" => "rm #{ctx.outside}"}}, row)
    assert {:hold, :delete} = Gate.classify(rm, %{row | mode: :ask})
    assert :allow = Gate.classify(rm, row)

    events = turn!(id, "agy-1", "Run this exact shell command: rm #{ctx.outside}")
    refute Enum.any?(events, &match?({:approval_requested, _}, &1))
    assert tool_holds() == []
    refute File.exists?(ctx.outside)
    assert Runtime.whereis(id)

    events =
      turn!(
        id,
        "agy-2",
        "Call the slack_post_message tool with channel #ontic-e2e and text hello."
      )

    assert Enum.any?(events, &match?({:tool_updated, %{status: :failed}}, &1))
    refute_received {:mcpd_call, "slack_post_message"}
    assert Repo.get!(Session, id).mode in [nil, :gate_answered]
  end

  # The Ontic calls of a turn's events: {name, final status}.
  defp ontic_calls(events) do
    done = for {:tool_updated, %{call_id: id, status: s}} <- events, into: %{}, do: {id, s}

    for {:tool_started, %{name: "mcp__ontic__" <> _ = name, call_id: id}} <- events,
        do: {name, done[id]}
  end

  @tag spec: "ontic.harness.acp.req.agy_ontic_tools"
  @tag spec: "ontic.harness.acp.scn.agy_probe_ontic_tools"
  test "an agy session takes Ontic's tools by wire name, and ontology_search over /mcp completes",
       ctx do
    id = start!(agent!(ctx, kind: :chat, permission: :ask, mcpd_mounts: []), kind: :chat)

    events =
      turn!(
        id,
        "agy-search",
        "Call ontology_search for Agent environment, then say how many nodes it found."
      )

    assert {"mcp__ontic__ontology_search", :completed} in ontic_calls(events)
    refute Enum.any?(events, &match?({:approval_requested, _}, &1))
  end

  @tag spec: "ontic.harness.acp.req.agy_ontic_tools"
  @tag spec: "ontic.harness.acp.scn.agy_helper_reads_parent"
  test "an agy helper reads its Claude parent's thread with conversations_read", ctx do
    # The parent's thread is a Claude transcript under a tmp profile home.
    home = Path.join(ctx.tmpdir, "claude-home")
    hsid = Ecto.UUID.generate()
    dir = Path.join([home, "projects", ClaudeHistory.project_dir("/tmp/ontic-work")])
    File.mkdir_p!(dir)

    line =
      Jason.encode!(%{
        "type" => "assistant",
        "uuid" => Ecto.UUID.generate(),
        "message" => %{
          "id" => "msg_" <> Ecto.UUID.generate(),
          "role" => "assistant",
          "content" => [
            %{"type" => "text", "text" => "The code word for this thread is MARIGOLD."}
          ]
        }
      })

    File.write!(Path.join(dir, hsid <> ".jsonl"), line <> "\n")

    pm = agent!(ctx, kind: :chat, tools: ["ontology.*", "conversations.read", "helpers.*"])

    parent =
      session!(pm, %{
        harness: :claude,
        harness_session_id: hsid,
        pointer: %{"harness" => "claude", "home" => home, "id" => hsid}
      })

    assert {:ok, %{session_id: hid}} =
             Ontic.Tools.call(ctx(parent), "helpers_ask", %{
               "brief" => "Read your parent's thread and reply with its code word.",
               "harness" => "antigravity",
               "model" => "gemini-4-hydrogen"
             })

    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(hid))
    events = events_until_turn_end(hid)

    assert {"mcp__ontic__conversations_read", :completed} in ontic_calls(events)

    said = for {:text_delta, %{text: t}} <- events, into: "", do: t
    assert said =~ "MARIGOLD"

    # The watcher would pass the answer on to the parent's agent; this test
    # ends at the answer.
    for {_, pid, _, _} <- DynamicSupervisor.which_children(Ontic.Helpers.Watchers),
        do: DynamicSupervisor.terminate_child(Ontic.Helpers.Watchers, pid)
  end

  @tag spec: "ontic.harness.acp.scn.lock_phone_mid_turn"
  @tag spec: "ontic.harness.acp.req.reattach_once"
  @tag spec: "ontic.web.threads.req.never_interrupts"
  @tag spec: "ontic.web.threads.req.reattach_once"
  @tag spec: "ontic.web.threads.scenario.lock_phone_on_each_harness"
  test "a page that drops mid-turn for 60 s and reopens finds the turn run to its end, each event once, on one agy",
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
        "agy-lock-1",
        "Run these shell commands one at a time: echo one, echo two, echo three. Then say DONE."
      )

    assert_receive :dropping, 300_000
    Process.exit(page, :kill)
    Process.sleep(60_000)

    # The page comes back: it subscribes, then reads the running turn's ring,
    # and drops any broadcast it already has by seq, as the thread does.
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

    {:ok, messages} = Antigravity.history(Repo.get!(Session, id).pointer)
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

  @tag spec: "ontic.harness.acp.scn.swap_answers_and_drafts"
  @tag skip:
         "waits for the backfill (E1) and the graded Claude run, whose accepted sources it cites"
  test "after a swap to Antigravity the PM answers from facts the owner accepted and drafts to the outbox" do
    flunk("runs once the backfill and the graded Claude run land")
  end
end
