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
  alias Ontic.Fleet.{Outbox, Peer}
  alias Ontic.Runtime.Inbox
  alias Ontic.Tools.Context

  setup do
    FleetStub.use_stub!()
    ToolsHelpers.put_env(Ontic.Instances.Config, name: "homebox")
    peers!(%{})
    FleetStub.peer!("annex")
    FleetStub.write_key!("annex", "work-key", :agent_work)
    %{s: ToolsHelpers.seed!()}
  end

  defp peers!(fields) do
    entry = %{"name" => "annex", "ssh_target" => "me@annex", "allowed_domains" => ["work"]}
    File.mkdir_p!(Path.dirname(Instances.peers_path()))
    File.write!(Instances.peers_path(), Jason.encode!([Map.merge(entry, fields)]))
    File.chmod!(Instances.peers_path(), 0o600)
  end

  # annex: its stream says ready and stays open, its outbox hands over
  # `pending` once, and every pull, receipt and delivery goes to the test.
  defp serve(pending) do
    test = self()
    {:ok, left} = Agent.start_link(fn -> pending end)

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
          messages = Agent.get_and_update(left, fn messages -> {messages, []} end)
          Req.Test.json(conn, %{"messages" => messages})

        "/peer/v1/outbox/ack" ->
          send(test, {:ack, Jason.decode!(body)})
          Req.Test.json(conn, %{"ok" => true})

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
