defmodule OnticWeb.Agent.GateController do
  @moduledoc """
  The gate on the agent endpoint (ontic.runtime.floor). Native Codex's
  session-only hook (`Ontic.Runtime.HookPlan`, priv/bin/ontic-gate) posts
  each tool call to `POST /gate`. So does any Codex with the owner's own MCP servers
  on, its MCP calls alone. Claude, Grok, Antigravity and legacy Codex
  ask over their own protocols, and come here only from a hook the host's
  profile still has.

  It needs the credential Ontic issued to the session the body names
  (`"session"`). The check reads the session's in-memory gate row
  (`Ontic.Runtime.Gate.Rows`), so a missing, unknown or revoked one, or
  another session's, gets 401 with no database query, no gate check and no
  hold.

  `POST /gate` answers `{"decision": "allow" | "deny" | "hold", "reason": text}`
  from `Ontic.Runtime.Gate.check/2`: allow and deny from memory, a hold
  opened at once and never waited on. Allow may carry a note in `reason`.
  Bodies stay out of the request log.
  """
  use OnticWeb, :controller

  alias Ontic.Runtime.Gate
  alias Ontic.Runtime.Gate.Rows

  @doc "POST /gate: the gate's answer for one tool call."
  def check(conn, params) do
    with {:ok, row} <- authorize(conn, params) do
      {decision, reason} = Gate.check(row, params)
      json(conn, %{decision: decision, reason: reason || ""})
    end
  end

  @doc """
  POST /gate/desktop: what Antigravity's hook answers for one shell command, in agy's own
  words. A refusal with the pointer to the desktop driver, or nothing
  (ontic.runtime.floor.desktop_pointer).
  """
  def desktop(conn, params) do
    with {:ok, row} <- authorize(conn, params) do
      call = params["toolCall"]
      command = is_map(call) && is_map(call["args"]) && call["args"]["CommandLine"]

      raw = %{
        "tool" => "Bash",
        "command" => command,
        "cwd" => params["cwd"],
        "tool_use_id" => is_map(call) && call["id"]
      }

      case is_binary(command) && Gate.desktop_pointer(row, raw) do
        "" <> reason -> json(conn, %{decision: "deny", reason: reason})
        _goes_on -> json(conn, %{})
      end
    end
  end

  defp authorize(conn, params) do
    token =
      case get_req_header(conn, "authorization") do
        ["Bearer " <> token] -> String.trim(token)
        _ -> nil
      end

    case Rows.authorize(params["session"], token) do
      {:ok, row} ->
        Ontic.Env.adopt_session_callers(row.session_id)
        {:ok, row}

      :error ->
        conn
        |> put_status(:unauthorized)
        |> json(%{error: "The gate needs the bearer Ontic issued to this session."})
    end
  end
end
