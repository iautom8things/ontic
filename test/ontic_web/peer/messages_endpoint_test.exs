defmodule OnticWeb.Peer.MessagesEndpointTest do
  # The agent endpoint's message routes as another machine, annex, calls
  # them: deliver with an agent key, and the outbox it drains with the
  # operator key. The PM's session here runs work, the chief personal.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform

  import Ecto.Query, only: [from: 2]

  alias Ontic.{FleetStub, Repo, ToolsHelpers}
  alias Ontic.Fleet.Outbox
  alias Ontic.Runtime.Inbox

  setup do
    FleetStub.use_stub!(heartbeat_ms: 60_000)
    FleetStub.write_key!("annex", "operator-key")
    FleetStub.write_key!("annex", "work-key", :agent_work)
    FleetStub.write_key!("annex", "personal-key", :agent_personal)
    FleetStub.link!("annex")
    %{s: ToolsHelpers.seed!()}
  end

  defp call(method, path, key, body \\ nil) do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer " <> key)
    |> put_req_header("content-type", "application/json")
    |> dispatch(OnticWeb.AgentEndpoint, method, path, body && Jason.encode!(body))
  end

  defp message(fields) do
    Map.merge(
      %{
        "message_id" => "msg-" <> Ecto.UUID.generate(version: 7),
        "to" => "triage-pm",
        "text" => "Is the poller green?",
        "via" => "messages.send",
        "sender_session_id" => Ecto.UUID.generate(version: 7),
        "sender_name" => "Env PM"
      },
      fields
    )
  end

  defp inbox(session_id), do: Repo.all(from r in Inbox.Row, where: r.session_id == ^session_id)

  @tag spec: "ontic.domains.req.remote_message_notice"
  test "an operator key cannot bypass malformed policy or a disabled or refused peer", %{s: s} do
    sender = ToolsHelpers.session!(s.chief) |> Ontic.Tools.Context.for_session()
    peers = Ontic.Instances.peers_path()

    for {config, reason} <- [
          {"[", "valid peers.json"},
          {~s([{"name":"annex","ssh_target":"me@annex","allowed_domains":["work"],"enabled":false}]),
           "connection to annex is switched off, so the message was not sent"},
          {~s([{"name":"annex","ssh_target":"me@annex","allowed_domains":["work"],"enabled":false},{"name":"annex","ssh_target":"me@annex","allowed_domains":["work"]}]),
           "connection to annex is switched off"},
          {~s([{"name":"annex","ssh_target":"","allowed_domains":["work"]}]),
           "The entry for annex in this machine's peers.json needs an ssh_target, so the message was not sent"}
        ] do
      File.write!(peers, config)
      File.chmod!(peers, 0o600)

      assert {:error, why} =
               Ontic.Messages.send(sender, "annex/env-pm", "Private", "messages.send")

      assert why =~ reason
      refute Repo.exists?(from row in Outbox, where: row.sender_session_id == ^sender.session.id)
    end
  end

  @tag spec: "ontic.platform.quiet_boot"
  test "a quiet boot answers no peer, so a waiting message stays queued", %{s: s} do
    sender = ToolsHelpers.session!(s.pm) |> Ontic.Tools.Context.for_session()

    {:ok, %{message_id: id}} =
      Ontic.Messages.send(sender, "annex/env-pm", "Wait here", "messages.send")

    receipt = %{"message_id" => id, "status" => "delivered"}
    Ontic.TestEnv.put(:start_background, :quiet)

    for {method, path, key, body} <- [
          {:get, "/peer/v1/outbox/pending", "operator-key", nil},
          {:post, "/peer/v1/outbox/ack", "operator-key", %{"results" => [receipt]}},
          {:post, "/peer/v1/agent/messages/deliver", "work-key", message(%{})}
        ] do
      assert %{"error" => "Ontic runs quiet" <> _} =
               method |> call(path, key, body) |> json_response(503)
    end

    assert %Outbox{status: :queued, body: "Wait here"} = Repo.get_by!(Outbox, message_id: id)

    Ontic.TestEnv.put(:start_background, false)

    assert %{"messages" => [%{"message_id" => ^id}]} =
             call(:get, "/peer/v1/outbox/pending", "operator-key") |> json_response(200)
  end

  @tag spec: "ontic.domains.req.remote_message_notice"
  test "a machine that is not listed here gets work alone, and a personal message stays here", %{
    s: s
  } do
    File.write!(Ontic.Instances.peers_path(), "[]")

    sender =
      s.chief |> ToolsHelpers.session!(%{kind: :helper}) |> Ontic.Tools.Context.for_session()

    assert {:error, "The link to annex is for work only" <> _} =
             Ontic.Messages.send(sender, "annex/env-pm", "Forward", "messages.send")

    assert %{"messages" => []} =
             call(:get, "/peer/v1/outbox/pending", "operator-key") |> json_response(200)
  end

  @tag spec: "ontic.domains.req.chief_messages"
  test "the chief of staff there writes with the work key, and its own chat here stays closed", %{
    s: s
  } do
    entry = %{name: "annex", ssh_target: "me@annex", allowed_domains: ["work"]}
    File.write!(Ontic.Instances.peers_path(), Jason.encode!([entry]))
    File.chmod!(Ontic.Instances.peers_path(), 0o600)
    route = "/peer/v1/agent/messages/from-chief"
    pm = ToolsHelpers.session!(s.pm)

    assert %{"session_id" => id} =
             call(:post, route, "work-key", message(%{"to" => pm.id})) |> json_response(200)

    assert id == pm.id

    assert %{"error" => _} =
             call(:post, route, "personal-key", message(%{})) |> json_response(422)

    # Who may answer it still reads nothing of it.
    {:ok, thread} = Ontic.Threads.create_standalone(%{title: "Quillfeather plans"})
    chat = ToolsHelpers.session!(s.chief, %{thread_id: thread.id})
    read = call(:get, "/peer/v1/agent/sessions/#{chat.id}", "work-key")
    assert %{"error" => _} = json_response(read, 422)
    threads = call(:get, "/peer/v1/agent/threads", "work-key")
    assert json_response(threads, 200)
    refute threads.resp_body =~ "Quillfeather"

    # The key goes with the link.
    :ok = Ontic.Fleet.Links.remove("annex")
    assert call(:post, route, "work-key", message(%{"to" => pm.id})).status == 401
    assert [_only_one] = inbox(pm.id)
  end

  @tag spec: "ontic.domains.req.operator_messages"
  test "a personal agent there writes to the Operator with the work key, pushed or fetched" do
    entry = %{name: "annex", ssh_target: "me@annex", allowed_domains: ["work"]}
    File.write!(Ontic.Instances.peers_path(), Jason.encode!([entry]))
    File.chmod!(Ontic.Instances.peers_path(), 0o600)
    route = "/peer/v1/agent/messages/to-operator"
    to_operator = message(%{"to" => "operator"})

    # The Operator of a machine for both domains is personal, so nobody is there.
    assert %{"error" => "No agent or session goes by operator."} =
             call(:post, route, "work-key", to_operator) |> json_response(422)

    Ontic.TestEnv.put(Ontic.Instances.Config, domains: [:work], seed_set: :work)
    agent = Ontic.Agents.get("operator")
    {:ok, _} = Ontic.Agents.update(:owner, agent, %{profile: "work"}, agent.version)
    operator = ToolsHelpers.session!(agent, %{profile: "work", domain: :work})

    assert %{"session_id" => id} =
             call(:post, route, "work-key", to_operator) |> json_response(200)

    assert id == operator.id
    assert %{"error" => _} = call(:post, route, "personal-key", to_operator) |> json_response(422)

    held =
      for to <- ["operator", "triage-pm"],
          do: message(%{"to" => to, "to_operator" => true, "sender_domain" => "personal"})

    test = self()

    Req.Test.stub(Ontic.Req, fn
      %{method: "GET"} = conn ->
        Req.Test.json(conn, %{"messages" => held})

      conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:results, Jason.decode!(body)["results"]})
        Req.Test.json(conn, %{})
    end)

    assert :ok = Ontic.Fleet.Outbox.pull("annex", Req.new(plug: {Req.Test, Ontic.Req}))

    assert_received {:results,
                     [
                       %{"status" => "delivered"},
                       %{"status" => "failed", "error" => "No agent or session" <> _}
                     ]}

    assert [_pushed, _fetched] = inbox(operator.id)
  end

  @tag spec: "ontic.tools.remote_messages"
  test "a fetch gets a row that waits for its next push, not a parked, expired or untakable one",
       %{s: s} do
    sender = ToolsHelpers.session!(s.pm) |> Ontic.Tools.Context.for_session()

    queue = fn text, to, fields ->
      {:ok, %{message_id: id}} =
        Ontic.Messages.send(sender, "annex/" <> to, text, "messages.send")

      Outbox |> Repo.get_by!(message_id: id) |> Ecto.Changeset.change(fields) |> Repo.update!()
    end

    pull = fn ->
      %{"messages" => rows} =
        call(:get, "/peer/v1/outbox/pending", "operator-key") |> json_response(200)

      Enum.map(rows, & &1["message_id"])
    end

    ack = fn row, fields ->
      receipt = Map.put(fields, "message_id", row.message_id)
      call(:post, "/peer/v1/outbox/ack", "operator-key", %{"results" => [receipt]})
    end

    failed_push = queue.("After a failed push", "env-pm", %{})
    :ok = Outbox.retry!(failed_push, "Could not reach annex.")
    # Another recipient's: a later one to the same waits for the first.
    fresh = queue.("Fresh", "triage-pm", %{})
    queue.("Parked", "env-pm", %{next_attempt_at: nil})
    queue.("Expired", "env-pm", %{expires_at: DateTime.add(DateTime.utc_now(), -1, :second)})

    # Two fetches at the same time get the same rows, oldest first.
    ids = [failed_push.message_id, fresh.message_id]
    assert pull.() == ids
    assert pull.() == ids

    # The other machine could not take the first: it is not asked again at once.
    ack.(failed_push, %{"status" => "retry", "error" => "It could not take the message."})
    assert pull.() == [fresh.message_id]

    Repo.update!(
      Ecto.Changeset.change(Repo.reload!(failed_push), next_attempt_at: DateTime.utc_now())
    )

    assert pull.() == ids

    # Both fetches answer: the second receipt changes nothing.
    ack.(failed_push, %{"status" => "delivered", "target_name" => "Env PM"})
    ack.(failed_push, %{"status" => "failed", "error" => "Too late"})
    assert %{status: :delivered, body: nil, last_error: nil} = Repo.reload!(failed_push)
    assert pull.() == [fresh.message_id]
  end

  @tag spec: "ontic.tools.remote_messages"
  test "deliver stamps the machine and domain from the key, never from the body", %{s: s} do
    pm = ToolsHelpers.session!(s.pm, status: :running)

    # A running session with no process here takes it into its inbox.
    body =
      message(%{
        "to" => pm.id,
        "sender_instance" => "homebox",
        "sender_domain" => "personal",
        "instance" => "homebox",
        "sender_name" => "Owner"
      })

    assert %{"session_id" => id, "target_name" => "Triage PM"} =
             call(:post, "/peer/v1/agent/messages/deliver", "work-key", body)
             |> json_response(200)

    assert id == pm.id

    assert [%Inbox.Row{sender_instance: "annex", by: :peer} = row] = inbox(pm.id)
    # A name that would read as the owner's reads as unknown.
    assert row.sender_name == "Unknown agent"

    assert row.text =~
             "[Ontic: Unknown agent on annex, session annex/#{body["sender_session_id"]},"

    # The same message id again lands nowhere new.
    assert %{"session_id" => ^id} =
             call(:post, "/peer/v1/agent/messages/deliver", "work-key", body)
             |> json_response(200)

    assert length(inbox(pm.id)) == 1
  end

  @tag spec: "ontic.runtime.session.req.remote_message_sender"
  test "personal delivery queues a safe header and keeps the title in metadata", %{s: s} do
    chief = ToolsHelpers.session!(s.chief)

    body =
      message(%{
        "to" => chief.id,
        "personal_sender_name" => "Private notes",
        "sender_name" => "Env PM"
      })

    assert %{"session_id" => id} =
             call(:post, "/peer/v1/agent/messages/deliver", "personal-key", body)
             |> json_response(200)

    assert id == chief.id

    assert [
             %Inbox.Row{
               sender_name: "Env PM",
               text: text,
               attachments: %{"personal_sender_name" => "Private notes"}
             }
           ] = inbox(id)

    assert text =~ "[Ontic: Env PM on annex"
    refute text =~ "Private notes"
  end

  @tag spec: "ontic.domains.req.remote_message_notice"
  test "a personal key's message to a work agent answers 409 with its domain and writes nothing",
       %{s: s} do
    pm = ToolsHelpers.session!(s.pm, status: :running)

    assert %{"domain" => "work", "target_name" => "Triage PM"} =
             call(:post, "/peer/v1/agent/messages/deliver", "personal-key", message(%{}))
             |> json_response(409)

    assert inbox(pm.id) == []

    assert %{"error" => "No agent or session goes by chief-of-staff-2."} =
             call(
               :post,
               "/peer/v1/agent/messages/deliver",
               "work-key",
               message(%{"to" => "chief-of-staff-2"})
             )
             |> json_response(422)
  end

  @tag spec: "ontic.domains.req.remote_message_notice"
  test "a machine listed here for one domain delivers nothing under the other's key", %{s: s} do
    %{agent: agent} = Ontic.RuntimeCase.env_pm!()
    env = ToolsHelpers.session!(agent, status: :running)
    pm = ToolsHelpers.session!(s.pm, status: :running)
    path = Ontic.Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))

    list = fn domains ->
      entry = %{"name" => "annex", "ssh_target" => "me@annex", "allowed_domains" => domains}
      File.write!(path, Jason.encode!([entry]))
      File.chmod!(path, 0o600)
    end

    deliver = fn key, to, status ->
      call(:post, "/peer/v1/agent/messages/deliver", key, message(%{"to" => to}))
      |> json_response(status)
    end

    list.(["work"])

    assert %{"error" => why} = deliver.("personal-key", env.id, 422)
    assert why =~ "does not let annex see anything personal."

    list.(["personal"])
    assert %{"error" => why} = deliver.("work-key", pm.id, 422)
    assert why =~ "does not let annex see anything work."
    assert inbox(pm.id) == []

    list.(["work"])
    said = "No agent or session goes by #{env.id}."
    assert %{"error" => ^said} = deliver.("work-key", env.id, 422)

    list.(["work", "personal"])

    assert %{
             "error" => "a personal project is in the personal domain.",
             "target_name" => "a personal project"
           } = deliver.("work-key", env.id, 409)

    assert inbox(env.id) == []
    deliver.("personal-key", env.id, 200)
    assert [%Inbox.Row{by: :peer}] = inbox(env.id)
  end

  @tag spec: "ontic.tools.remote_messages"
  test "deliver takes only agent keys, and the outbox only the operator key" do
    assert call(:post, "/peer/v1/agent/messages/file", "operator-key", %{}) |> json_response(403)
    assert call(:get, "/peer/v1/outbox/file", "work-key") |> json_response(403)

    assert call(:post, "/peer/v1/agent/messages/deliver", "operator-key", message(%{}))
           |> json_response(403)

    assert call(:get, "/peer/v1/outbox/pending", "work-key") |> json_response(403)

    assert call(:post, "/peer/v1/outbox/ack", "work-key", %{"results" => []})
           |> json_response(403)
  end

  @tag spec: "ontic.runtime.session.req.news_after_recovery"
  test "a message that comes while Recovery works is asked for again", %{s: s} do
    Ontic.TestEnv.put(Ontic.Runtime.Recovery, running: true)
    message = message(%{})
    answer = call(:post, "/peer/v1/agent/messages/deliver", "work-key", message)
    assert %{"error" => _still_starting} = json_response(answer, 503)
    assert call(:get, "/peer/v1/agent/workers/status", "work-key") |> json_response(200)

    Ontic.TestEnv.put(Ontic.Runtime.Recovery, running: false)
    pm = ToolsHelpers.session!(s.pm, status: :running)
    message = %{message | "to" => pm.id}

    assert call(:post, "/peer/v1/agent/messages/deliver", "work-key", message)
           |> json_response(200)

    assert [_row] = inbox(pm.id)
  end

  @tag spec: "ontic.tools.message_files"
  test "a file is handed out before its message, and a piece is taken with an agent key", %{s: s} do
    sender = ToolsHelpers.session!(s.pm) |> Ontic.Tools.Context.for_session()
    path = Path.join(System.tmp_dir!(), "#{Ecto.UUID.generate()}.log")
    File.write!(path, "3 retries")
    on_exit(fn -> File.rm(path) end)

    {:ok, %{message_id: id}} =
      Ontic.Messages.send(sender, "annex/env-pm", "Look.", "messages.send", [path])

    pending = fn ->
      call(:get, "/peer/v1/outbox/pending", "operator-key") |> json_response(200)
    end

    assert %{"messages" => [], "files" => [%{"message_id" => ^id, "files" => [file]}]} =
             pending.()

    query = URI.encode_query(message_id: id, sha256: file["sha256"], offset: 2)
    answer = call(:get, "/peer/v1/outbox/file?" <> query, "operator-key") |> json_response(200)
    assert Base.decode64!(answer["data"]) == "retries"

    receipt = %{"message_id" => id, "status" => "files"}
    call(:post, "/peer/v1/outbox/ack", "operator-key", %{"results" => [receipt]})
    assert %{"messages" => [%{"files" => [^file]}], "files" => []} = pending.()
    assert call(:get, "/peer/v1/outbox/file?" <> query, "operator-key") |> json_response(422)

    piece = Map.merge(file, %{"message_id" => id, "offset" => 0, "data" => Base.encode64("3 re")})
    take = &call(:post, "/peer/v1/agent/messages/file", "work-key", &1)
    assert %{"have" => 4} = take.(piece) |> json_response(200)
    assert %{"error" => _} = take.(%{piece | "data" => "?"}) |> json_response(422)
  end
end
