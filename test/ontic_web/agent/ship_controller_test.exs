defmodule OnticWeb.Agent.ShipControllerTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform

  import Ontic.ToolsHelpers

  alias Ontic.Runtime.Records

  setup :clean_secrets

  setup do
    seeded = seed!()
    %{seeded: seeded}
  end

  defp get_from_agent(conn, path), do: dispatch(conn, OnticWeb.AgentEndpoint, :get, path, nil)

  defp get_caller(bearer) do
    build_conn()
    |> put_req_header("authorization", "Bearer " <> bearer)
    |> get_from_agent("/ship/caller")
  end

  @tag spec: ["ontic.deploy.req.ship_receipt", "ontic.deploy.req.ops_routes_agent_endpoint_only"]
  test "returns authenticated session_id, kind, active turn_seq, instance_id and boot_id for chat and worker",
       %{seeded: s} do
    chat = session!(s.pm, turn: 3)

    conn = get_caller(bearer!(chat))
    body = json_response(conn, 200)

    assert body["session_id"] == chat.id
    assert body["kind"] == "chat"
    assert body["turn_seq"] == 3
    assert is_binary(body["instance_id"])
    assert body["boot_id"] == Ontic.Application.boot_id()
    assert body["receipt_protocol"] == 2

    # Browser endpoint refuses /ship/caller with 404
    browser =
      build_conn()
      |> log_in_user(Ontic.AccountsFixtures.owner_fixture())
      |> put_req_header("authorization", "Bearer " <> bearer!(chat))
      |> dispatch(OnticWeb.Endpoint, :get, "/ship/caller")

    assert browser.status == 404

    # Worker with an open turn is also eligible
    worker = session!(s.worker, kind: :worker, ticket_ref: "ONT-77", turn: 2)

    worker_body = worker |> bearer!() |> get_caller() |> json_response(200)
    assert worker_body["session_id"] == worker.id
    assert worker_body["kind"] == "worker"
    assert worker_body["turn_seq"] == 2

    direct =
      build_conn()
      |> Plug.Conn.assign(:mcp_session, chat)
      |> OnticWeb.Agent.ShipController.caller(%{})

    assert direct.status == 200
  end

  @tag spec: "ontic.deploy.req.ship_receipt"
  test "requires SessionBearer (401), refuses ineligible kinds (403) and idle or ended sessions (409)",
       %{seeded: s} do
    # Missing bearer -> 401
    assert get_from_agent(build_conn(), "/ship/caller").status == 401

    # Helper session -> 403
    helper = session!(s.pm, kind: :helper)
    assert helper |> bearer!() |> get_caller() |> json_response(403)

    # Extractor session -> 403
    extractor = session!(s.extractor, kind: :extractor)
    assert extractor |> bearer!() |> get_caller() |> json_response(403)

    # Idle chat session with no open turn -> 409
    idle = session!(s.pm, status: :idle, turn: 0)
    assert idle |> bearer!() |> get_caller() |> json_response(409)

    # Waiting chat session whose last turn already ended (no open turn) -> 409
    waiting = session!(s.pm, status: :waiting, turn: 1)
    Records.end_open_turn!(waiting, "end_turn", DateTime.utc_now())
    assert waiting |> bearer!() |> get_caller() |> json_response(409)

    # Ended chat session (with unrevoked bearer) -> 409
    ended = session!(s.pm, turn: 0)
    token = bearer!(ended)
    Records.end_row!(ended, :ended_by_owner, DateTime.utc_now())
    assert token |> get_caller() |> json_response(409)
  end
end
