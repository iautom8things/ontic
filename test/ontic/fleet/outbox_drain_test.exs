defmodule Ontic.Fleet.OutboxDrainTest do
  # This machine, homebox, runs a peer process for annex; annex holds no key
  # for homebox. The process pulls what annex queued for homebox when the stream
  # opens and pushes what homebox queued for annex once annex is online. The
  # other machine answers through Req.Test.
  use Ontic.DataCase, async: true

  @moduletag :projects

  import Ecto.Query, only: [from: 2]
  import Ontic.RuntimeCase, only: [eventually: 1]

  alias Ontic.{FleetStub, Instances, Messages, Repo, ToolsHelpers}
  alias Ontic.Fleet.{Outbox, Peer, Store}
  alias Ontic.Jobs.PeerOutboxDrain
  alias Ontic.Runtime.Inbox
  alias Ontic.Tools.Context

  setup do
    FleetStub.use_stub!()
    # Seeded first: under another name the seeds rewrite this machine's one row, and every
    # test that makes a project waits for it.
    s = ToolsHelpers.seed!()
    ToolsHelpers.put_env(Ontic.Instances.Config, name: "homebox")
    peers!(%{})
    FleetStub.peer!("annex")
    FleetStub.write_key!("annex", "work-key", :agent_work)
    %{s: s}
  end

  defp peers!(fields) do
    entry = %{"name" => "annex", "ssh_target" => "me@annex", "allowed_domains" => ["work"]}
    File.mkdir_p!(Path.dirname(Instances.peers_path()))
    File.write!(Instances.peers_path(), Jason.encode!([Map.merge(entry, fields)]))
    File.chmod!(Instances.peers_path(), 0o600)
  end

  # annex: its stream says ready and stays open, its outbox hands over
  # `pending` once, or answers through it. Every pull, receipt and delivery
  # goes to the test.
  defp serve(pending) when is_list(pending) do
    {:ok, left} = Agent.start_link(fn -> pending end)

    serve(fn
      %{request_path: "/peer/v1/outbox/pending"} = conn ->
        messages = Agent.get_and_update(left, fn messages -> {messages, []} end)
        Req.Test.json(conn, %{"messages" => messages})

      conn ->
        Req.Test.json(conn, %{"ok" => true})
    end)
  end

  defp serve(outbox) do
    test = self()

    Req.Test.stub(Ontic.Req, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      case conn.request_path do
        "/peer/v1/events" ->
          {owner, gen} = conn.private.req_private.ontic_fleet
          send(owner, {:fleet_stream, gen, "event: ready\ndata: {}\n\n"})

          receive do
            :close_stream -> Plug.Conn.send_resp(conn, 200, "")
          end

        "/peer/v1/snapshot" ->
          FleetStub.snapshot_json(conn)

        "/peer/v1/outbox/pending" ->
          send(test, :pulled)
          outbox.(conn)

        "/peer/v1/outbox/ack" ->
          send(test, {:ack, Jason.decode!(body)})
          outbox.(conn)

        "/peer/v1/agent/messages/deliver" ->
          send(
            test,
            {:deliver, Plug.Conn.get_req_header(conn, "authorization"), Jason.decode!(body)}
          )

          Req.Test.json(conn, %{"session_id" => Ecto.UUID.generate(), "target_name" => "Env PM"})
      end
    end)
  end

  defp start_peer!, do: start_supervised!({Peer, name: "annex", callers: [self()]})

  @tag spec: "ontic.tools.remote_messages"
  test "annex's message is pulled and delivered here, and the reply is pushed back", %{s: s} do
    pm = ToolsHelpers.session!(s.pm, status: :running)
    them = Ecto.UUID.generate(version: 7)

    serve([
      %{
        "message_id" => "msg-" <> Ecto.UUID.generate(version: 7),
        "to" => pm.id,
        "text" => "Is the poller green?",
        "via" => "messages.send",
        "sender_session_id" => them,
        "sender_name" => "Env PM",
        "sender_domain" => "work"
      }
    ])

    start_peer!()

    assert_receive {:ack, %{"results" => [receipt]}}, 5_000
    assert %{"status" => "delivered", "target_name" => "Triage PM"} = receipt
    assert receipt["session_id"] == pm.id

    assert [%Inbox.Row{sender_instance: "annex", sender_name: "Env PM"} = row] =
             Repo.all(from r in Inbox.Row, where: r.session_id == ^pm.id)

    assert row.sender_session_id == them

    assert eventually(fn -> match?(%{status: :online}, Ontic.Fleet.Store.get("annex")) end)

    ctx = Context.for_session(pm)

    assert {:ok, %{delivery: "queued"}} =
             Messages.send(ctx, "annex/#{them}", "Green.", "messages.reply")

    assert_receive {:deliver, ["Bearer work-key"], delivered}, 5_000
    assert %{"to" => ^them, "text" => "Green.", "via" => "messages.reply"} = delivered

    assert eventually(fn ->
             match?(
               [%Outbox{status: :delivered, body: nil}],
               Repo.all(from o in Outbox, where: o.sender_session_id == ^pm.id)
             )
           end)
  end

  # A row for annex that nobody was told about.
  defp waits!(s) do
    now = DateTime.utc_now()

    Repo.insert!(%Outbox{
      message_id: "msg-" <> Ecto.UUID.generate(version: 7),
      sender_session_id: ToolsHelpers.session!(s.pm, status: :running).id,
      sender_agent_id: s.pm.id,
      sender_name: "Triage PM",
      sender_domain: :work,
      target_instance: "annex",
      target_ref: "env-pm",
      via: "messages.send",
      body: "Are you up?",
      next_attempt_at: now,
      expires_at: DateTime.add(now, 1, :hour)
    })
  end

  @tag spec: "ontic.tools.remote_messages"
  test "two pushes at once send a message once, and the second one comes again", %{s: s} do
    test = self()
    row = waits!(s)

    Req.Test.stub(Ontic.Req, fn conn ->
      send(test, {:deliver, self()})

      receive do
        :go_on -> Req.Test.json(conn, %{"session_id" => Ecto.UUID.generate()})
      end
    end)

    first = Task.async(fn -> Outbox.push("annex") end)
    assert_receive {:deliver, there}, 5_000
    assert Outbox.push("annex") == :busy

    assert {:snooze, _seconds} =
             PeerOutboxDrain.perform(%Oban.Job{args: %{"instance" => "annex"}})

    send(there, :go_on)
    assert Task.await(first) == nil
    assert %{status: :delivered} = Repo.reload(row)
    refute_received {:deliver, _again}
    assert Outbox.push("annex") == nil
  end

  @tag spec: "ontic.tools.remote_messages"
  test "the job leaves a machine that is away alone, and what waits goes once it is back", %{s: s} do
    serve([])
    peer = start_peer!()
    status = fn status -> match?(%{status: ^status}, Store.get("annex")) end
    assert eventually(fn -> status.(:online) end)
    assert eventually(fn -> :sys.get_state(peer).drain == nil end)
    job = %Oban.Job{args: %{"instance" => "annex"}}

    seen = fn ago ->
      heard = DateTime.add(DateTime.utc_now(), -ago, :second)
      Store.update("annex", &Map.merge(&1, %{status: :offline, last_seen_at: heard}))
    end

    row = waits!(s)
    seen.(600)
    assert PeerOutboxDrain.perform(job) == :ok
    refute_received {:deliver, _key, _message}
    assert %{status: :queued, attempts: 0} = Repo.reload(row)

    # Its line opens again: its process sends what waits, without the job.
    Peer.retry("annex")
    send(peer, :unrelated)
    :sys.replace_state(peer, &%{&1 | online?: false})
    assert_receive {:deliver, _key, %{"text" => "Are you up?"}}, 5_000
    assert eventually(fn -> match?(%{status: :delivered}, Repo.reload(row)) end)

    # One that only takes too long over its snapshot was heard of just now.
    row = waits!(s)
    seen.(5)
    assert PeerOutboxDrain.perform(job) == :ok
    assert_receive {:deliver, _key, %{"text" => "Are you up?"}}, 5_000
    assert %{status: :delivered} = Repo.reload(row)
  end

  @tag spec: "ontic.tools.remote_messages"
  test "a fetch that fails on the way is asked again without an event, and lands once", %{s: s} do
    FleetStub.use_stub!(pull_again_ms: 50)
    peers!(%{})
    FleetStub.write_key!("annex", "work-key", :agent_work)
    FleetStub.peer!("annex")
    pm = ToolsHelpers.session!(s.pm, status: :running)
    {:ok, pulls} = Agent.start_link(fn -> 0 end)

    message = %{
      "message_id" => "msg-" <> Ecto.UUID.generate(version: 7),
      "to" => pm.id,
      "text" => "Is the poller green?",
      "via" => "messages.send",
      "sender_session_id" => Ecto.UUID.generate(version: 7),
      "sender_name" => "Env PM",
      "sender_domain" => "work"
    }

    # The first fetch fails on the way, and so does the receipt of the second.
    serve(fn conn ->
      pull = conn.request_path == "/peer/v1/outbox/pending"
      if pull, do: Agent.update(pulls, &(&1 + 1))
      n = Agent.get(pulls, & &1)

      cond do
        n == 1 or (n == 2 and not pull) -> Req.Test.transport_error(conn, :closed)
        pull -> Req.Test.json(conn, %{"messages" => [message]})
        true -> Req.Test.json(conn, %{"ok" => true})
      end
    end)

    peer = start_peer!()

    for _ <- 1..2, do: assert_receive({:ack, %{"results" => [%{"status" => "delivered"}]}}, 5_000)
    assert eventually(fn -> :sys.get_state(peer).drain == nil end)
    assert :sys.get_state(peer).pull_timer == nil
    assert [%Inbox.Row{}] = Repo.all(from r in Inbox.Row, where: r.session_id == ^pm.id)
  end

  @tag spec: ["ontic.tools.remote_messages", "ontic.access.req.peer_agent_acts"]
  test "with writing allowed alone a message is fetched and opens no thread", %{s: s} do
    peers!(%{"may_call_here" => false, "may_write_here" => true})
    threads = Repo.aggregate(Ontic.Threads.Thread, :count)
    pm = ToolsHelpers.session!(s.pm, status: :running)

    serve([
      %{
        "message_id" => "msg-" <> Ecto.UUID.generate(version: 7),
        "to" => pm.id,
        "text" => "Look at this.",
        "via" => "messages.send",
        "sender_session_id" => Ecto.UUID.generate(version: 7),
        "sender_name" => "Env PM",
        "sender_domain" => "work"
      }
    ])

    start_peer!()
    assert_receive {:ack, %{"results" => [receipt]}}, 5_000
    assert %{"status" => "delivered"} = receipt
    assert receipt["session_id"] == pm.id
    assert Repo.aggregate(Ontic.Threads.Thread, :count) == threads
  end

  @tag spec: "ontic.tools.remote_messages"
  test "from an annex that may not call here nothing is pulled, and messages to it still go",
       %{s: s} do
    peers!(%{"may_call_here" => false})
    pm = ToolsHelpers.session!(s.pm, status: :running)

    serve([
      %{
        "message_id" => "msg-" <> Ecto.UUID.generate(version: 7),
        "to" => pm.id,
        "text" => "Run this.",
        "via" => "messages.send",
        "sender_session_id" => Ecto.UUID.generate(version: 7),
        "sender_name" => "Env PM",
        "sender_domain" => "work"
      }
    ])

    peer = start_peer!()
    assert eventually(fn -> match?(%{status: :online}, Ontic.Fleet.Store.get("annex")) end)
    %{gen: gen} = :sys.get_state(peer)
    send(peer, {:fleet_stream, gen, "event: outbox\ndata: {}\n\n"})

    {:ok, _} = Messages.send(Context.for_session(pm), "annex/env-pm", "Green?", "messages.send")

    # One drain runs at a time, so this push comes after both pulls.
    assert_receive {:deliver, ["Bearer work-key"], %{"text" => "Green?"}}, 5_000
    refute_received :pulled
    refute_received {:ack, _}
    assert Repo.all(from r in Inbox.Row, where: r.session_id == ^pm.id) == []
  end
end
