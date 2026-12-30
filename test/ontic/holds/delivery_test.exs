defmodule Ontic.Holds.DeliveryTest do
  # async: false -- cold boot stops the browser endpoint and clears its Phoenix URL cache.
  use Ontic.DataCase, async: false
  @moduletag :holds

  import Ontic.ToolsHelpers, only: [seed!: 0, session!: 2, ctx: 1]
  alias Ontic.{Pending, Repo, TestEnv, Tools}
  alias Ontic.Holds.{Delivery, Draft, Hold, Sender}
  alias Ontic.Mcp.Mounts

  @write "slack_post_message"

  setup do
    seeded = seed!()
    ctx = ctx(session!(seeded.pm, %{}))
    table = :ets.new(:recipient, [:public, :duplicate_bag])

    pid =
      start_supervised!(
        {Bandit, plug: {__MODULE__, {self(), table}}, ip: :loopback, port: 0, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)

    mount = %{
      transport: {:http, "http://127.0.0.1:#{port}/mcp"},
      writes: [@write],
      receipt: "lookup",
      reads: %{"lookup" => %{"type" => "object"}}
    }

    mounts = %{{seeded.triage.domain, "slack"} => mount}
    TestEnv.put(Mounts, mounts)
    %{ctx: ctx, table: table, mounts: mounts}
  end

  defp draft(ctx, args \\ %{}) do
    args = Map.merge(%{"kind" => "slack_message", "body" => "hello", "to" => "C123"}, args)
    {:ok, %{hold: ref}} = Tools.call(ctx, "outbox.draft", args)

    Repo.get_by!(Hold, ref: ref)
  end

  @tag spec: "ontic.tools.list_is_the_grant"
  @tag spec: "ontic.outbox.local_mounts"
  @tag spec: "ontic.tools.served_refs_recorded"
  test "only wire and canonical granted HTTP reads reach the recipient and record visible refs once",
       %{ctx: ctx, mounts: mounts} do
    [{key, mount}] = Map.to_list(mounts)

    TestEnv.put(Mounts, %{
      key => %{mount | reads: Map.put(mount.reads, "read", %{"type" => "object"})}
    })

    ctx = %{ctx | version: %{ctx.version | tools: ["local.slack_read"]}}
    assert [%{"name" => "local_slack_read"}] = Mounts.list(ctx)

    for name <- ["local.slack.read", "local_slack.read"] do
      assert {:error, {:unknown_tool, ^name}} = Tools.call(ctx, name, %{})
    end

    refute_received :read

    project_id = ctx.session.project_id

    {:ok, node} =
      Ontic.Ontology.create_node(:owner, %{kind: :person, name: "Reader", project_id: project_id})

    {:ok, %{fact: fact}} =
      Ontic.Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: "note",
        value: "visible",
        project_id: project_id
      })

    refs = [fact.ref, fact.ref]

    for name <- ["local_slack_read", "local.slack_read"] do
      assert {:ok, %{"structuredContent" => %{"refs" => ^refs}}} =
               Tools.call(ctx, name, %{"refs" => refs})

      assert_received :read
    end

    assert Tools.served_refs(ctx.session.id, ctx.turn) == [fact.ref]
    refute_received :read
  end

  @tag spec: "ontic.outbox.local_delivery"
  test "an immediate receipt settles approval and needs no lookup", %{ctx: ctx, table: table} do
    hold = draft(ctx)
    task = Task.async(fn -> Sender.approve(hold.ref, "owner") end)
    assert_receive {:accepted, server, id}, 5000
    send(server, :release)
    assert {:ok, :decided} = Task.await(task)
    assert %{status: :sent, decided_via: :ontic} = Repo.reload!(hold)
    Delivery.reconcile()
    assert [{^id, "accepted"}] = :ets.tab2list(table)
    refute_received {:lookup, _}
  end

  @tag spec: "ontic.outbox.local_delivery"
  test "cold boot after acceptance records one receipt and a project artifact without resending",
       %{
         ctx: ctx,
         table: table
       } do
    hold = draft(ctx)
    [item] = Pending.open_for(:hold, "hold_id", hold.id)

    task =
      Task.Supervisor.async_nolink(Ontic.Holds.Sender, fn -> Sender.approve(hold.ref, "owner") end)

    assert_receive {:accepted, server, id}, 5000
    Process.exit(task.pid, :kill)
    assert_receive {:DOWN, _, :process, _, :killed}
    send(server, :release)
    assert Repo.reload!(hold).status == :approved
    assert {:error, {:decided, :approved}} = Sender.approve(hold.ref, "owner")

    render_errors = OnticWeb.Endpoint.config(:render_errors)
    :ok = Supervisor.terminate_child(Ontic.Supervisor, OnticWeb.Endpoint)

    # ExUnit restores the later TestEnv override before restarting Phoenix.
    on_exit(fn ->
      assert {:ok, _} = Supervisor.restart_child(Ontic.Supervisor, OnticWeb.Endpoint)
      assert OnticWeb.Endpoint.config(:render_errors) == render_errors
      assert is_binary(OnticWeb.Endpoint.url())
    end)

    TestEnv.put(OnticWeb.Endpoint,
      check_origin: ["http://127.0.0.1:4752"],
      url: [host: "127.0.0.1"],
      http: [port: 4752]
    )

    # Phoenix leaves its URL cached after a stop. A fresh VM has no such entry.
    :persistent_term.erase({Phoenix.Endpoint, OnticWeb.Endpoint})
    assert is_nil(Process.whereis(OnticWeb.Endpoint))

    assert_raise RuntimeError, ~r/could not find persistent term/, fn ->
      OnticWeb.Endpoint.url()
    end

    # A start asks now, also when the next question waits for later.
    {:ok, _} = Ontic.Jobs.HoldDeliveryReconcile.schedule(3000)
    pid = start_supervised!({Delivery, enabled: true, callers: Ontic.Env.test_callers()})
    assert_receive {:lookup, ^id}, 5_000
    _ = :sys.get_state(pid)
    assert Repo.reload!(hold).status == :sent
    assert [%Delivery{id: ^id, receipt: "accepted"}] = Repo.all(Delivery)
    project = Repo.get!(Ontic.Projects.Project, hold.project_id)

    artifact =
      Ontic.Ontology.node_named("artifact", "Slack message #{hold.ref} to C123",
        domain: project.domain
      )

    url = "http://127.0.0.1:4752/holds/#{hold.ref}"
    assert artifact.props == %{"hold" => hold.ref, "url" => url}
    assert Ontic.Ontology.standing?(artifact.id, "belongs_to", project.node_id)

    assert Repo.get_by!(Ontic.Ontology.Source, kind: :artifact, url: url).locator == %{
             "hold_id" => hold.id
           }

    Delivery.reconcile()
    assert %{status: :settled, receipt: "Sent at " <> _} = Repo.reload!(item)
    assert [{^id, "accepted"}] = :ets.tab2list(table)
    refute_received {:lookup, _}
  end

  @tag spec: "ontic.outbox.local_mounts"
  test "Work and unmapped profiles cannot read a personal mount", %{ctx: ctx, mounts: mounts} do
    [{_, mount}] = Map.to_list(mounts)
    mount = Map.put(mount, :reads, %{"read" => %{"type" => "object"}})
    TestEnv.put(Mounts, %{{:personal, "slack"} => mount})

    for profile <- ["work", "missing", "personal"] do
      scoped = ctx(session!(ctx.agent, harness: :codex, profile: profile))
      scoped = %{scoped | version: %{scoped.version | tools: ["local.*"]}}

      if profile == "personal" do
        assert [_] = Mounts.list(scoped)
        TestEnv.put(Ontic.Instances.Config, domains: [:work])
      end

      assert [] = Mounts.list(scoped)
      assert {:error, {:unknown_tool, _}} = Tools.call(scoped, "local_slack_read", %{})
    end
  end

  @tag spec: "ontic.outbox.local_delivery"
  test "a failed response never retries the write or redirects the receipt lookup", %{
    ctx: ctx,
    table: table,
    mounts: mounts
  } do
    hold = draft(ctx)
    task = Task.async(fn -> Sender.approve(hold.ref, "owner") end)
    assert_receive {:accepted, server, id}, 5000
    send(server, :unavailable)
    assert {:ok, :decided} = Task.await(task)
    assert Repo.reload!(hold).status == :approved
    assert {:already, %{status: :approved}} = Draft.withdraw(ctx, hold.ref)

    TestEnv.put(
      Mounts,
      Map.new(mounts, fn {k, m} ->
        {k, %{m | receipt: "other", reads: Map.put(m.reads, "other", %{})}}
      end)
    )

    Delivery.reconcile()
    assert Repo.reload!(hold).status == :approved
    TestEnv.put(Mounts, mounts)
    Delivery.reconcile()
    assert Repo.reload!(hold).status == :sent
    assert [{^id, "accepted"}] = :ets.tab2list(table)
  end

  @tag spec: "ontic.outbox.local_delivery"
  test "host revocation blocks new bindings, pending approvals and receipt recovery", %{
    ctx: ctx,
    mounts: mounts
  } do
    [{{domain, server}, _}] = Map.to_list(mounts)
    pending = draft(ctx)
    {inflight, id} = accepted(ctx)
    other = if domain == :work, do: :personal, else: :work
    TestEnv.put(Ontic.Instances.Config, domains: [other])
    assert {:error, :unavailable} = Mounts.binding(domain, server, @write)

    assert {:error, _} =
             Tools.call(ctx, "outbox.draft", %{
               "kind" => "slack_message",
               "body" => "hi",
               "to" => "C123"
             })

    assert {:error, :unavailable} = Sender.approve(pending.ref, "owner")
    Delivery.reconcile()
    refute_received {:lookup, _}
    assert Repo.reload!(inflight).status == :approved
    TestEnv.put(Ontic.Instances.Config, domains: [domain])
    Delivery.reconcile()
    assert_received {:lookup, ^id}
    assert Repo.reload!(inflight).status == :sent
    assert {:ok, %{status: :withdrawn}} = Draft.withdraw(ctx, pending.ref)
    assert {:error, {:decided, :withdrawn}} = Sender.approve(pending.ref, "owner")
  end

  @tag spec: "ontic.attention.remote_approvals"
  test "peer approval and denial record the peer actor on the ledger", %{ctx: ctx} do
    denied = draft(ctx)
    assert {:ok, %{status: :denied}} = Ontic.Attention.deny_draft(denied.ref, "ontic-peer-work")
    deny_change = Repo.get_by!(Ontic.Ledger.Change, reason: "Denied #{denied.ref}")
    assert deny_change.actor_id == "peer:work"
    assert deny_change.actor_kind == :owner
    refute Repo.get_by(Delivery, hold_id: denied.id)

    approved = draft(ctx)
    task = Task.async(fn -> Ontic.Attention.approve_draft(approved.ref, "ontic-peer-work", 0) end)
    assert_receive {:accepted, server, _}, 5000
    send(server, :unavailable)
    assert {:ok, :decided} = Task.await(task)

    approve_change =
      Repo.get_by!(Ontic.Ledger.Change, reason: "Approved #{approved.ref} for delivery")

    assert approve_change.actor_id == "peer:work"
    assert approve_change.actor_kind == :owner
  end

  @tag spec: "ontic.outbox.draft_revised"
  @tag spec: "ontic.outbox.local_delivery"
  test "a changed draft goes out once with the text they approved, and confirms no fact", %{
    ctx: ctx
  } do
    project_id = ctx.session.project_id

    {:ok, node} =
      Ontic.Ontology.create_node(:owner, %{kind: :person, name: "Zuri", project_id: project_id})

    {:ok, %{fact: fact}} =
      Ontic.Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: "note",
        value: "says hello",
        project_id: project_id
      })

    {:ok, {_, fact}} =
      Ontic.Ledger.transact(:owner, "Unreviewed for the test", fn _ ->
        {:ok, fact |> Ecto.Changeset.change(review: :unreviewed) |> Repo.update!()}
      end)

    hold = draft(ctx, %{"cites" => [fact.ref]})

    # A local draft needs no mcpd to change.
    assert {:ok, %{status: :pending, revision: 1}} =
             Draft.revise(hold.ref, "owner", 0, %{"body" => "hello Zuri"})

    assert Sender.approve(hold.ref, "owner", revision: 0) == {:error, :changed}
    # One read before the change holds the old text, and its claim takes nothing.
    assert Delivery.approve(hold, :owner) == {:error, :taken}
    refute Repo.get_by(Delivery, hold_id: hold.id)

    task = Task.async(fn -> Sender.approve(hold.ref, "owner", revision: 1) end)
    assert_receive {:accepted, server, _id}, 5000

    assert Draft.revise(hold.ref, "owner", 1, %{"body" => "too late"}) ==
             {:error, {:decided, :approved}}

    send(server, :release)
    assert Task.await(task) == {:ok, :decided}

    assert_received {:text, "hello Zuri"}
    refute_received {:text, _}
    assert %{status: :sent, result: "hello Zuri"} = Repo.reload!(hold)
    assert Repo.reload!(fact).review == :unreviewed
  end

  @tag spec: "ontic.evals.drafting_check"
  test "drafting eval distinguishes rollback storage from withdrawal", %{ctx: ctx} do
    hold = draft(ctx)
    assert {:fail, reasons} = Ontic.Evals.drafting_check(ctx.session.id, ctx.turn)
    assert {:no_card, :none} in reasons
    refute :withdrawn in reasons
    assert {:ok, _} = Draft.withdraw(ctx, hold.ref)
    assert {:fail, reasons} = Ontic.Evals.drafting_check(ctx.session.id, ctx.turn)
    assert :withdrawn in reasons
  end

  @tag spec: "ontic.outbox.local_delivery"
  @tag spec: "ontic.outbox.local_mounts"
  test "stdio isolates child env, enforces granted reads and policy, and drains replies on exit",
       %{ctx: ctx} do
    refute Ontic.Mcp.Policy.read?(%{reads: %{"post" => %{}}, writes: ["post"]}, "post")
    refute Ontic.Mcp.Policy.write?(%{writes: ["post"], receipt: "post"}, "post")

    assert {:error, :invalid_mount} =
             Ontic.Mcp.Transport.call({:http, "https://example.invalid/mcp"}, "read", %{})

    assert {:error, :invalid_mount} =
             Ontic.Mcp.Transport.call({:stdio, "unapproved", []}, "read", %{})

    script = ~S"""
    import json, os, sys
    for line in sys.stdin:
        m = json.loads(line)
        if "id" not in m: continue
        if m["id"] == 1:
            result = {"protocolVersion": m["params"]["protocolVersion"]}
        elif m["params"]["name"] == "read":
            result = {"structuredContent": m["params"]}
        else:
            assert not set(os.environ) - {"PATH","HOME","LANG","LC_CTYPE","__CF_USER_TEXT_ENCODING"}
            assert os.path.samestat(os.fstat(2), os.stat(os.devnull))
            print("discarded stderr",file=sys.stderr)
            result = {"structuredContent":{"delivery_id": m["params"]["arguments"]["delivery_id"], "receipt":"isolated"}}
        print(json.dumps({"jsonrpc":"2.0","id":m["id"],"result":result}),flush=True)
        if m["id"] == 2:
            print("extra stdout",flush=True)
            break
    """

    mount = %{
      transport: {:stdio, python3_bin(), ["-c", script]},
      writes: [@write],
      receipt: "lookup",
      reads: Map.new(["read", @write, "lookup"], &{&1, %{"type" => "object"}})
    }

    {:agent, domain} = ctx.scope
    TestEnv.put(Mounts, %{{domain, "slack"} => mount})

    assert [] = Mounts.list(%{ctx | version: %{ctx.version | tools: []}})
    assert [] = Mounts.list(%{ctx | session: %{ctx.session | kind: :eval}})
    scoped = %{ctx | version: %{ctx.version | tools: ["local.*"]}}

    assert ["local_slack_read"] =
             for(%{"name" => "local_" <> _ = name} <- Tools.list(scoped), do: name)

    assert {:ok, %{"structuredContent" => %{"name" => "read"}}} =
             Tools.call(scoped, "local_slack_read", %{})

    for tool <- [@write, "lookup", "unknown"] do
      name = "local_slack_" <> tool
      assert {:error, {:unknown_tool, ^name}} = Tools.call(scoped, name, %{})
    end

    hold = draft(ctx)
    assert {:ok, :decided} = Sender.approve(hold.ref, "owner")
    assert Repo.reload!(hold).status == :sent
    assert [%Delivery{receipt: "isolated"}] = Repo.all(Delivery)
    refute_received {_, {:data, _}}
    refute_received {_, {:exit_status, _}}
  end

  defp accepted(ctx) do
    hold = draft(ctx)
    task = Task.async(fn -> Sender.approve(hold.ref, "owner") end)
    assert_receive {:accepted, server, id}, 5000
    send(server, :unavailable)
    assert {:ok, :decided} = Task.await(task)
    {hold, id}
  end

  defp python3_bin do
    System.get_env("PATH", "/usr/bin:/bin")
    |> String.split(":", trim: true)
    |> Enum.reject(&String.ends_with?(&1, "/.asdf/shims"))
    |> Enum.find_value(fn dir ->
      path = Path.join(dir, "python3")
      if File.regular?(path) and not File.dir?(path), do: path
    end) || System.find_executable("python3")
  end

  def init(state), do: state

  def call(conn, {owner, table}) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    request = Jason.decode!(body)

    case request do
      %{"method" => "initialize"} ->
        respond(conn, request, %{"protocolVersion" => "2025-06-18"})

      %{"method" => "notifications/initialized"} ->
        Plug.Conn.send_resp(conn, 202, "")

      %{"method" => "tools/call", "params" => %{"name" => "read"}} ->
        send(owner, :read)
        respond(conn, request, %{structuredContent: request["params"]["arguments"]})

      %{"method" => "tools/call"} ->
        %{"name" => name, "arguments" => %{"delivery_id" => id} = arguments} = request["params"]

        outcome =
          case name do
            @write ->
              :ets.insert(table, {id, "accepted"})
              send(owner, {:accepted, self(), id})
              send(owner, {:text, arguments["text"]})

              receive do
                :release -> :ok
                :unavailable -> :unavailable
              after
                5000 -> :timeout
              end

            "lookup" ->
              send(owner, {:lookup, id})
          end

        [{^id, receipt}] = :ets.lookup(table, id)

        if outcome == :unavailable do
          Plug.Conn.send_resp(conn, 503, "")
        else
          respond(conn, request, %{structuredContent: %{delivery_id: id, receipt: receipt}})
        end
    end
  end

  defp respond(conn, request, result) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(
      200,
      Jason.encode!(%{jsonrpc: "2.0", id: request["id"], result: result})
    )
  end
end
