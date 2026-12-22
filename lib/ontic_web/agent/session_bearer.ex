defmodule OnticWeb.Agent.SessionBearer do
  @moduledoc """
  The `/mcp` credential check: `Authorization: Bearer <token>` must hash to
  an `mcp_tokens` row that is not revoked (`Ontic.Tools.Tokens`). A
  missing, unknown or revoked token gets 401 and halts, so no tool runs. The
  agent endpoint keeps no session, so a browser cookie never stands in for
  the bearer. On success the session record is `conn.assigns.mcp_session`.
  """
  @behaviour Plug

  import Plug.Conn

  alias Ontic.Tools.Tokens

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         trimmed = String.trim(token),
         :ok <- Ontic.Env.adopt_bearer_callers(trimmed),
         {:ok, session} <- Tokens.session_for(trimmed) do
      assign(conn, :mcp_session, session)
    else
      _ ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(
          401,
          Jason.encode!(%{error: "A session bearer is required: Authorization: Bearer <token>."})
        )
        |> halt()
    end
  end
end
