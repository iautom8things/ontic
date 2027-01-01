defmodule OnticWeb.Agent.OpsControllerTest do
  # /ops on the agent endpoint and its bearer. The key lives in a config
  # root of the test's own.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform

  @endpoint OnticWeb.AgentEndpoint

  setup do
    Ontic.TestTmp.own_root!(:config)
    :ok
  end

  defp write_key(key) do
    File.write!(Ontic.Ops.Key.path(), key)
    File.chmod!(Ontic.Ops.Key.path(), 0o600)
  end

  defp ping(conn, nil), do: get(conn, "/ops/ping")
  defp ping(conn, header), do: conn |> put_req_header("authorization", header) |> get("/ops/ping")

  @tag spec: ["ontic.deploy.req.ops_bearer", "ontic.access.req.ops_bearer"]
  test "missing, empty, or wrong bearer gets 401, right key gets 200, and /healthz still answers" do
    for header <- ["Bearer ", "Bearer wrong-key", "Bearer anything"] do
      assert build_conn() |> ping(header) |> json_response(401)
    end

    write_key("\n")
    assert build_conn() |> ping("Bearer ") |> json_response(401)
    assert build_conn() |> get("/healthz") |> response(200)

    key = 32 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
    write_key(key <> "\n")

    assert %{"error" => _} = build_conn() |> ping(nil) |> json_response(401)

    assert %{"error" => "wrong ops bearer"} =
             build_conn() |> ping("Bearer wrong") |> json_response(401)

    assert build_conn() |> ping("Bearer ") |> json_response(401)
    assert build_conn() |> ping("Bearer #{key}") |> json_response(200) == %{"pong" => true}
    refute build_conn() |> ping("Bearer wrong") |> response(401) =~ key
  end

  @tag spec: "ontic.platform.copy_keep_status"
  test "/ops/keep says how the machine stands, and takes only a time as since" do
    write_key("letmein\n")
    ask = &(build_conn() |> put_req_header("authorization", "Bearer letmein") |> get(&1))
    assert %{"state" => "off", "looking" => false} = json_response(ask.("/ops/keep"), 200)
    since = DateTime.to_iso8601(DateTime.utc_now())
    assert %{"state" => "off"} = json_response(ask.("/ops/keep?since=#{since}"), 200)
    assert %{"error" => _} = json_response(ask.("/ops/keep?since=soon"), 400)
  end

  @tag spec: "ontic.access.req.ops_bearer"
  test "the key is compared in constant time" do
    source = File.read!("lib/ontic/ops/key.ex")

    assert source =~ "Plug.Crypto.secure_compare(presented, key)"
    refute source =~ ~r/(==|!=)\s*key\b|\bkey\s*(==|!=)/
  end

  @tag spec: "ontic.deploy.req.print_interrupted_turns"
  test "/ops/turns reads not installed until the session runtime lands" do
    assert OnticWeb.OpsController.turns(build_conn(), %{}) |> json_response(200) ==
             %{"running_turns" => "not installed"}

    write_key("ops-key-for-tests")

    assert build_conn()
           |> put_req_header("authorization", "Bearer ops-key-for-tests")
           |> get("/ops/turns")
           |> json_response(200) == %{"running_turns" => "not installed"}

    assert build_conn() |> get("/ops/turns") |> json_response(401)
  end
end
