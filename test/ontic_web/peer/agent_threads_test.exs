defmodule OnticWeb.Peer.AgentThreadsTest do
  # POST /peer/v1/agent/threads and GET /peer/v1/agent/sessions/:id (TG3):
  # an agent on another machine opens a project thread here and reads a
  # session, only with an agent key, in that key's domain, once per
  # idempotency key. The opened thread runs on the fake harness.
  use Ontic.RuntimeCase, async: true

  @moduletag :web_platform

  import OnticWeb.ConnCase, only: [build_conn: 0]

  import Phoenix.ConnTest,
    only: [dispatch: 5, json_response: 2, response: 2]

  import Plug.Conn, only: [put_req_header: 3]

  alias Ontic.{FakeHarness, FleetStub, Repo, ToolsHelpers}
  alias Ontic.Runtime.Inbox.Row
  alias Ontic.Threads.Thread

  @session "6f1c1f0e-8a52-4b38-9d1a-0c2f1f7d9a11"

  setup do
    FleetStub.use_stub!()
    FleetStub.write_key!("annex", "work-key", :agent_work)
    FleetStub.write_key!("annex", "personal-key", :agent_personal)
    FleetStub.write_key!("annex", "operator-key", :operator)
    :ok
  end

  defp call(endpoint \\ OnticWeb.AgentEndpoint, key, method, path, params) do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer " <> key)
    |> put_req_header("x-ontic-agent", "coordinator")
    |> put_req_header("x-ontic-session", @session)
    |> dispatch(endpoint, method, path, params)
  end

  defp brief do
    %{
      "title" => "Check retries",
      "brief" => "Read the retry module.",
      "project" => "triage",
      "idempotency_key" => "idem-1",
      "opener" => "thread:t-7"
    }
  end

  @tag spec: ["ontic.platform.peer_thread_open", "ontic.tools.thread_open"]
  test "a work key opens a work project's thread once per idempotency key, with the caller in its inbox",
       %{log: log, seeded: s} do
    answer = call("work-key", :post, "/peer/v1/agent/threads", brief()) |> json_response(200)
    assert %{"thread_id" => id, "session_id" => session_id, "key" => key} = answer
    assert key == "thread:" <> id
    assert Repo.get!(Thread, id).project_id == s.triage.id

    assert call("work-key", :post, "/peer/v1/agent/threads", brief()) |> json_response(200) ==
             answer

    assert Repo.aggregate(
             from(t in Thread,
               where: t.title == "Check retries" and t.project_id == ^s.triage.id
             ),
             :count
           ) == 1

    assert %Row{sender_instance: "annex", sender_session_id: @session, via: "thread.open"} =
             Repo.get_by!(Row, session_id: session_id)

    assert %{started_by: :agent, starter_name: "coordinator", parent_thread_id: nil} =
             thread = Repo.get!(Thread, id)

    assert thread.opener == "annex:thread:t-7" and thread.owner_last_wrote_at == nil

    assert eventually(fn ->
             Enum.any?(
               FakeHarness.prompts(log),
               &String.ends_with?(
                 &1["text"],
                 "[Ontic: coordinator on annex, session annex/#{@session}, sent this with thread.open. Not from Owner.]\n\nRead the retry module."
               )
             )
           end)
  end

  @tag spec: "ontic.platform.peer_thread_open"
  test "retries that overlap open one thread and send its brief once", %{log: log, seeded: s} do
    ask = fn -> call("work-key", :post, "/peer/v1/agent/threads", brief()) end
    answers = for _ <- 1..3, do: Task.async(ask)
    answers = for task <- answers, do: task |> Task.await(30_000) |> json_response(200)
    assert [%{"thread_id" => id}] = Enum.uniq(answers)
    assert [%{id: ^id}] = Repo.all(from t in Thread, where: t.title == "Check retries")
    assert Repo.get!(Thread, id).project_id == s.triage.id

    briefs = fn ->
      Enum.count(FakeHarness.prompts(log), &(&1["text"] =~ "Read the retry module."))
    end

    assert eventually(fn -> briefs.() == 1 end)

    # Another request of the same machine is not held up by it, and opens its own.
    other = Map.put(brief(), "idempotency_key", "idem-2")

    assert %{"thread_id" => two} =
             call("work-key", :post, "/peer/v1/agent/threads", other) |> json_response(200)

    assert two != id
  end

  @tag spec: "ontic.platform.peer_thread_open"
  test "the other domain's project answers 409, the operator key 403, the browser port 404, and invalid sessions 422" do
    assert %{"domain" => "work"} =
             call("personal-key", :post, "/peer/v1/agent/threads", brief())
             |> json_response(409)

    call("operator-key", :post, "/peer/v1/agent/threads", brief()) |> response(403)

    call(OnticWeb.Endpoint, "work-key", :post, "/peer/v1/agent/threads", brief())
    |> response(404)

    for session <- [nil, "bad", "1234567890123456"] do
      conn =
        build_conn()
        |> put_req_header("x-ontic-peer", "annex")
        |> put_req_header("authorization", "Bearer work-key")

      conn = if session, do: put_req_header(conn, "x-ontic-session", session), else: conn

      assert %{"error" => "A valid sender session ID is required."} =
               conn
               |> dispatch(OnticWeb.AgentEndpoint, :post, "/peer/v1/agent/threads", brief())
               |> json_response(422)
    end

    assert Repo.aggregate(from(t in Thread, where: t.title == "Check retries"), :count) == 0
  end

  @tag spec: "ontic.tools.remote_conversations"
  test "a work key reads no personal session", %{seeded: s} do
    personal = ToolsHelpers.session!(s.pm, %{domain: :personal})

    assert %{"error" => error} =
             call("work-key", :get, "/peer/v1/agent/sessions/#{personal.id}", %{})
             |> json_response(422)

    assert error =~ "personal domain"
  end
end
