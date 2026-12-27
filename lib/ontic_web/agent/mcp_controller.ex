defmodule OnticWeb.Agent.McpController do
  @moduledoc """
  Ontic's MCP server for agents: JSON-RPC over MCP streamable HTTP on the
  agent endpoint. `POST /mcp` answers `initialize`, `ping`, `tools/list` and
  `tools/call` with one JSON body (a notification gets 202 and no body, and
  an empty batch gets an invalid request error), and `GET /mcp` answers 405:
  Ontic opens no server stream.

  `OnticWeb.Agent.SessionBearer` has already turned the bearer into a
  session record. `tools/list` is `Ontic.Tools.list/1` for the agent
  version the session runs, in wire names (`ontology_search`), and
  `tools/call` runs through `Ontic.Tools.call/3`, by the wire name or
  the dotted one, which refuses a tool the version does not grant with a
  JSON-RPC error naming it. A tool's error reaches the agent with the
  tools it names in wire names.

  `initialize` and `tools/list` tell the live session its harness reached
  Ontic (`Ontic.Runtime.Session.ontic_seen/1`), a cast that never holds
  the reply, so a harness that cannot report its MCP servers itself
  (Antigravity) shows `ontic` connected.
  """
  use OnticWeb, :controller

  alias Ontic.Evals.Layers.Sent, as: SentLayers
  alias Ontic.Runtime.Session
  alias Ontic.Tools
  alias Ontic.Tools.Context

  @versions ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

  @doc "GET /mcp: Ontic opens no server-sent stream."
  def stream(conn, _params) do
    conn
    |> put_resp_header("allow", "POST")
    |> send_resp(405, "")
  end

  @doc "POST /mcp: one JSON-RPC message, or a batch of them."
  def rpc(conn, _params) do
    session = conn.assigns.mcp_session

    case conn.body_params do
      %{"_json" => []} ->
        json(conn, invalid_request(nil))

      %{"_json" => batch} when is_list(batch) ->
        case batch |> Enum.map(&answer(&1, session)) |> Enum.reject(&is_nil/1) do
          [] -> send_resp(conn, 202, "")
          replies -> json(conn, replies)
        end

      message ->
        case answer(message, session) do
          nil -> send_resp(conn, 202, "")
          reply -> json(conn, reply)
        end
    end
  end

  # A notification (no id) gets no reply.
  defp answer(%{"method" => _method} = message, _session) when not is_map_key(message, "id"),
    do: nil

  defp answer(%{"id" => id, "method" => method} = message, session) do
    case handle(method, Map.get(message, "params") || %{}, session) do
      {:ok, result} ->
        %{"jsonrpc" => "2.0", "id" => id, "result" => result}

      {:error, code, text} ->
        %{"jsonrpc" => "2.0", "id" => id, "error" => %{"code" => code, "message" => text}}
    end
  end

  defp answer(message, _session),
    do: invalid_request(if(is_map(message), do: Map.get(message, "id")))

  defp invalid_request(id) do
    %{
      "jsonrpc" => "2.0",
      "id" => id,
      "error" => %{"code" => -32_600, "message" => "Not a JSON-RPC request."}
    }
  end

  defp handle("initialize", params, _session) when not is_map(params),
    do: {:error, -32_602, "initialize needs its params as an object."}

  defp handle("initialize", params, session) do
    Session.ontic_seen(session.id)
    asked = params["protocolVersion"]

    {:ok,
     %{
       "protocolVersion" => if(asked in @versions, do: asked, else: hd(@versions)),
       "capabilities" => %{"tools" => %{"listChanged" => false}},
       "serverInfo" => %{"name" => "ontic", "version" => version()}
     }}
  end

  defp handle("ping", _params, _session), do: {:ok, %{}}

  defp handle("tools/list", _params, session) do
    Session.ontic_seen(session.id)

    ctx = Context.for_session(session)
    tools = Tools.list(ctx)
    SentLayers.save(session.id, ctx.turn, SentLayers.tools(tools))

    {:ok, %{"tools" => tools}}
  end

  defp handle("tools/call", %{"name" => name} = params, session) when is_binary(name) do
    ctx = Context.for_session(session)

    case Tools.call(ctx, name, params["arguments"]) do
      {:ok, result} ->
        {shots, result} = Map.pop(result, :screenshots, [])

        {:ok,
         %{
           "content" => [%{"type" => "text", "text" => Jason.encode!(result)} | images(shots)],
           "isError" => false
         }}

      {:error, {:unknown_tool, name}} ->
        {:error, -32_602,
         "Unknown tool #{name}: this session's agent version does not grant it, so nothing ran."}

      {:error, message} ->
        {:ok,
         %{
           "content" => [%{"type" => "text", "text" => Tools.wire_text(message)}],
           "isError" => true
         }}
    end
  end

  defp handle("tools/call", _params, _session),
    do: {:error, -32_602, "tools/call needs a tool name."}

  defp handle(method, _params, _session),
    do: {:error, -32_601, "Ontic does not answer #{method}."}

  # A widget's screenshots (thread.show_part) go back as MCP image blocks,
  # so the agent sees them at once; the JSON text never carries them.
  defp images(shots) do
    for %{png: data} <- shots, do: %{"type" => "image", "data" => data, "mimeType" => "image/png"}
  end

  defp version do
    case :application.get_key(:ontic, :vsn) do
      {:ok, vsn} -> List.to_string(vsn)
      :undefined -> "0.0.0"
    end
  end
end
