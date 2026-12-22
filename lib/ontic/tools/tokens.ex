defmodule Ontic.Tools.Tokens do
  @moduledoc """
  The per-session MCP bearer. `issue/1` returns the plaintext once, and
  `mcp_tokens` keeps only its SHA-256 hash with the session id. A token has
  no expiry of its own: it stays good for the whole session, however long a
  worker runs, until `revoke/1` at the session's end.

  C1's `Ontic.Runtime.start_session/2` calls `issue/1` before launch and
  `revoke/1` when the session ends. `OnticWeb.Agent.SessionBearer` calls
  `session_for/1` on every `/mcp` request.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Repo
  alias Ontic.Sessions.{McpToken, Session}

  @doc """
  Issues a bearer for `session_id` and returns it. This is the only time the
  plaintext exists outside the harness's environment; nothing logs or
  stores it.
  """
  @spec issue(String.t()) :: {:ok, String.t()}
  def issue(session_id) do
    token = "ontic_" <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    Repo.insert!(%McpToken{session_id: session_id, token_hash: McpToken.hash(token)})
    {:ok, token}
  end

  @doc "Revokes every live bearer of `session_id`. Returns how many it revoked."
  @spec revoke(String.t()) :: non_neg_integer()
  def revoke(session_id) do
    {count, _} =
      Repo.update_all(
        from(t in McpToken, where: t.session_id == ^session_id and is_nil(t.revoked_at)),
        set: [revoked_at: DateTime.utc_now(), updated_at: DateTime.utc_now()]
      )

    count
  end

  @doc """
  The session a bearer belongs to, while the bearer is not revoked:
  `{:ok, session}` or `:error`.
  """
  @spec session_for(String.t() | nil) :: {:ok, Session.t()} | :error
  def session_for(token) when is_binary(token) and token != "" do
    hash = McpToken.hash(token)

    case Repo.one(
           from t in McpToken,
             join: s in Session,
             on: s.id == t.session_id,
             where: t.token_hash == ^hash and is_nil(t.revoked_at),
             select: s
         ) do
      nil -> :error
      session -> {:ok, session}
    end
  end

  def session_for(_token), do: :error
end
