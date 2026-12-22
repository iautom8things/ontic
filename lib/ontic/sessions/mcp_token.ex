defmodule Ontic.Sessions.McpToken do
  @moduledoc """
  A session's MCP bearer, kept only as its SHA-256 hash. Postgres refuses a
  value that is not 32 bytes, so the bearer itself never fits.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "mcp_tokens" do
    field :session_id, Ecto.UUID
    field :token_hash, :binary
    field :expires_at, :utc_datetime_usec
    field :revoked_at, :utc_datetime_usec
    timestamps()
  end

  @doc "The hash `mcp_tokens` stores for a bearer."
  @spec hash(String.t()) :: binary()
  def hash(token), do: :crypto.hash(:sha256, token)
end
