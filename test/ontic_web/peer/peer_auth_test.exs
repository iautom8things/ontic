defmodule OnticWeb.Peer.PeerAuthTest do
  # /peer/v1 on the agent endpoint and its peer keys, and the browser
  # endpoint's 404 for /peer. The keys live in this test's own config dir.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform

  alias Ontic.FleetStub

  @routes ~w(/peer/v1/snapshot /peer/v1/snapshot/rest/a-page /peer/v1/events /peer/v1/projects/triage /peer/v1/sessions/0193b0b6-0000-7000-8000-000000000000 /peer/v1/tickets/bw-1)

  setup do
    FleetStub.use_stub!()
    FleetStub.write_key!("annex", "operator-key-for-tests")
    FleetStub.write_key!("annex", "agent-key-for-tests", :agent_work)
    FleetStub.link!("annex")
    File.write!(Ontic.Ops.Key.path(), "ops-key-for-tests")
    :ok
  end

  defp read(conn, path, peer, bearer) do
    conn = if peer, do: put_req_header(conn, "x-ontic-peer", peer), else: conn
    conn = if bearer, do: put_req_header(conn, "authorization", "Bearer " <> bearer), else: conn
    dispatch(conn, OnticWeb.AgentEndpoint, :get, path, nil)
  end

  @tag spec: "ontic.access.req.peer_bearer"
  test "a missing or wrong name or key, the ops key and the browser cookie get 401", %{
    conn: conn
  } do
    owner = register_and_log_in_owner(%{conn: conn}).conn

    for {c, peer, bearer} <- [
          {conn, "annex", nil},
          {conn, "annex", "wrong-key"},
          {conn, "annex", "ops-key-for-tests"},
          {conn, nil, "operator-key-for-tests"},
          {conn, "../annex", "operator-key-for-tests"},
          {conn, "attic", "operator-key-for-tests"},
          {owner, nil, nil}
        ] do
      body = c |> read("/peer/v1/snapshot", peer, bearer) |> json_response(401)
      assert %{"error" => _} = body
      refute inspect(body) =~ "operator-key-for-tests"
    end
  end

  @tag spec: "ontic.platform.database_gone"
  test "while the database is gone a call with the right key hears so, and another only its 401",
       %{conn: conn} do
    Ontic.TestEnv.put(:database_gone, DateTime.utc_now())
    refused = read(conn, "/peer/v1/snapshot", "annex", "operator-key-for-tests")
    assert %{"error" => why} = json_response(refused, 503)
    assert why == "#{Ontic.Instances.name()}'s database does not answer."

    answer = Req.Response.new(status: 503, headers: refused.resp_headers)
    assert Ontic.Fleet.Answer.words(answer) == "That machine's database does not answer."
    assert conn |> read("/peer/v1/snapshot", "annex", "wrong-key") |> json_response(401)
  end

  @tag spec: "ontic.access.req.peer_bearer"
  test "an agent key gets 403 on every read route, and the operator key reads the snapshot", %{
    conn: conn
  } do
    for path <- @routes do
      assert %{"error" => _} =
               conn |> read(path, "annex", "agent-key-for-tests") |> json_response(403)
    end

    assert %{"instance" => _, "waiting" => _, "capabilities" => %{"harnesses" => _}} =
             conn
             |> read("/peer/v1/snapshot", "annex", "operator-key-for-tests")
             |> json_response(200)
  end

  defp peers!(json) do
    File.write!(Ontic.Instances.peers_path(), json)
    File.chmod!(Ontic.Instances.peers_path(), 0o600)
  end

  @tag spec: "ontic.access.req.peer_bearer"
  test "a machine that may not call here is refused for every scope with the right key", %{
    conn: conn
  } do
    FleetStub.write_key!("annex", "personal-key-for-tests", :agent_personal)

    calls =
      for(path <- @routes, do: {path, "operator-key-for-tests"}) ++
        [
          {"/peer/v1/outbox/pending", "operator-key-for-tests"},
          {"/peer/v1/operator/threads", "operator-key-for-tests"},
          {"/peer/v1/agent/threads", "agent-key-for-tests"},
          {"/peer/v1/agent/workers/status", "personal-key-for-tests"}
        ]

    entry = ~s("name":"annex","ssh_target":"me@annex","allowed_domains":["work","personal"])

    # The last two could hide the setting, so they let nobody through either.
    for json <- [
          ~s([{#{entry},"may_call_here":false}]),
          ~s([{#{entry},"may_call_here":"no"}]),
          ~s([{#{entry},"may_call_here":false)
        ] do
      peers!(json)

      for {path, key} <- calls do
        assert %{"error" => "wrong peer key"} =
                 conn |> read(path, "annex", key) |> json_response(401)
      end
    end

    peers!(~s([{#{entry}}]))

    assert conn
           |> read("/peer/v1/snapshot", "annex", "operator-key-for-tests")
           |> json_response(200)

    assert conn
           |> read("/peer/v1/agent/threads", "annex", "agent-key-for-tests")
           |> json_response(200)
  end

  @tag spec: "ontic.access.req.peer_bearer"
  test "a retired machine is refused with the right key until its link is on again", %{conn: conn} do
    calls = [
      {"/peer/v1/operator/threads", "operator-key-for-tests"},
      {"/peer/v1/snapshot", "agent-key-for-tests"}
    ]

    status = fn {path, key} -> read(conn, path, "annex", key).status end
    entry = %{name: "annex", ssh_target: "me@annex", allowed_domains: ["work"], enabled: false}
    peers!(Jason.encode!([entry]))
    Ontic.Instances.reconcile_peers!([%{name: "annex", allowed_domains: [:work]}])
    # A link that is off one way, by the owner's own choice, still lets that machine in.
    assert Enum.map(calls, status) == [200, 403]

    Ontic.Projects.Instance
    |> Ontic.Repo.get_by!(name: "annex")
    |> Ecto.Changeset.change(retired_at: DateTime.utc_now())
    |> Ontic.Repo.update!()

    assert Enum.map(calls, status) == [401, 401]

    peers!(Jason.encode!([%{entry | enabled: true}]))
    assert Enum.map(calls, status) == [200, 403]
  end

  @tag spec: "ontic.access.req.peer_bearer"
  test "PeerAuth compares keys with secure_compare and never with ==" do
    source = File.read!("lib/ontic_web/peer/peer_auth.ex")

    assert source =~ "Plug.Crypto.secure_compare("
    refute source =~ "=="
  end

  @tag spec: "ontic.access.req.browser_refuses_agent_paths"
  test "the browser endpoint answers 404 for /peer and every path under it", %{conn: conn} do
    owner = register_and_log_in_owner(%{conn: conn}).conn

    for path <- ["/peer", "/peer/v1" | @routes] do
      owner
      |> put_req_header("x-ontic-peer", "annex")
      |> put_req_header("authorization", "Bearer operator-key-for-tests")
      |> dispatch(OnticWeb.Endpoint, :get, path, nil)
      |> response(404)
    end
  end
end
