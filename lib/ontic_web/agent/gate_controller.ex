defmodule OnticWeb.Agent.GateController do
  @moduledoc """
  The gate on the agent endpoint (ontic.runtime.floor). warden's `ontic-gate`
  guard posts each Bash, `apply_patch` and MCP call of an Ontic session to
  `POST /gate`, and its SessionStart hook posts `POST /gate/hello` once per
  session.

  Both need the bearer Ontic issued to the session the body names
  (`"session"`). The check reads the session's in-memory gate row
  (`Ontic.Runtime.Gate.Rows`), so a missing, unknown or revoked bearer, or
  another session's, gets 401 with no database query, no gate check, no
  hello and no hold, and warden denies the call.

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

  @doc "POST /gate/hello: the session's hooks are live. Nothing waits for it."
  def hello(conn, params) do
    with {:ok, row} <- authorize(conn, params) do
      Rows.hello!(row.session_id)
      json(conn, %{ok: true})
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
