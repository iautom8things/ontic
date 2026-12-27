defmodule Ontic.Mcp.TransportTest do
  # A server on this machine answers one protocol version, and says what it was asked.
  use ExUnit.Case, async: true
  @moduletag :holds

  alias Ontic.Mcp.Transport

  defp serve(version) do
    server =
      {Bandit, plug: {__MODULE__, {self(), version}}, ip: :loopback, port: 0, startup_log: false}

    pid = start_supervised!(server, id: version)
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    {:http, "http://127.0.0.1:#{port}/mcp"}
  end

  def init(state), do: state

  def call(conn, {test, version}) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    request = Jason.decode!(body)
    header = &Plug.Conn.get_req_header(conn, &1)
    asked = request["params"]["protocolVersion"]
    seen = {asked, header.("mcp-protocol-version"), header.("mcp-session-id")}
    send(test, {version, request["method"], seen})

    case request["method"] do
      "initialize" ->
        conn
        |> Plug.Conn.put_resp_header("mcp-session-id", "session-1")
        |> answer(request, %{protocolVersion: version})

      "notifications/initialized" ->
        Plug.Conn.send_resp(conn, 202, "")

      "tools/list" ->
        answer(conn, request, %{tools: [%{name: "find_note"}]})
    end
  end

  defp answer(conn, request, result) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(
      200,
      Jason.encode!(%{jsonrpc: "2.0", id: request["id"], result: result})
    )
  end

  @tag spec: "ontic.outbox.local_mounts"
  test "it asks for the newest version and goes on in the one the server answers" do
    for version <- ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"] do
      assert {:ok, [%{"name" => "find_note"}]} = Transport.tools(serve(version))
      assert_received {^version, "initialize", {"2025-11-25", [], []}}

      for method <- ["notifications/initialized", "tools/list"],
          do: assert_received({^version, ^method, {nil, [^version], ["session-1"]}})
    end
  end

  @tag spec: "ontic.outbox.local_mounts"
  test "a version it does not know ends the call after the first request" do
    for version <- ["2099-01-01", nil] do
      assert {:error, :unknown} = Transport.tools(serve(version))
      assert_received {^version, "initialize", _}
      refute_received {^version, _, _}
    end
  end
end
