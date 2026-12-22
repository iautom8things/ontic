defmodule Ontic.Runtime.Gate.RunFree do
  @moduledoc """
  Signed `ONTIC_GATE_MODE=run_free` attestation and live downgrade revocation
  matching `warden/internal/ontic/run_free.go`.

  When a session launches in `:run_free` mode and `ops.key` is readable, Ontic
  emits:

    * `ONTIC_GATE_MODE=run_free`
    * `ONTIC_GATE_MODE_SIG` — unpadded URL-safe Base64 of
      `HMAC-SHA256(trim(ops.key), "ontic-gate-mode/v1/<session_id>/<token_hash>/run_free")`
      where `token_hash` is lowercase hex `SHA-256(ONTIC_MCP_TOKEN)`.

  If a live session is downgraded to `:ask`, Ontic writes an empty revocation
  marker at `<config_dir>/gate-ask/<hex_lower(sha256(session_id)[0..15])>` so
  warden immediately falls back to `POST /gate`. Switching back to Run free or
  ending the session removes the marker.
  """

  alias Ontic.Ops.Key

  @env_mode "ONTIC_GATE_MODE"
  @env_sig "ONTIC_GATE_MODE_SIG"
  @mode_run_free "run_free"

  @doc "Env variable names reserved for signed gate-mode attestation."
  @spec env_names() :: [String.t()]
  def env_names, do: [@env_mode, @env_sig]

  @doc """
  Pure HMAC-SHA256 attestation matching `warden/internal/ontic/run_free.go`
  `SignGateMode(opsKey, session, token, mode)`. Returns `nil` when any input
  is empty after trimming `ops_key`.
  """
  @spec sign(String.t(), String.t(), String.t(), String.t()) :: String.t() | nil
  def sign(ops_key, session_id, mcp_token, mode \\ @mode_run_free)

  def sign(ops_key, session_id, mcp_token, mode)
      when is_binary(ops_key) and is_binary(session_id) and is_binary(mcp_token) and
             is_binary(mode) do
    trimmed = String.trim(ops_key)

    if trimmed == "" or session_id == "" or mcp_token == "" or mode == "" do
      nil
    else
      :crypto.mac(:hmac, :sha256, trimmed, signing_message(session_id, mcp_token, mode))
      |> Base.url_encode64(padding: false)
    end
  end

  def sign(_ops_key, _session_id, _mcp_token, _mode), do: nil

  @doc """
  Launch env entries for `permission`, `session_id`, and `mcp_token`.

  Emits `ONTIC_GATE_MODE` and `ONTIC_GATE_MODE_SIG` only when launching in
  `:run_free` mode and `ops.key` is readable as a regular file via
  `Ontic.Ops.Key`. Fails closed (returns `[]`) otherwise.
  """
  @spec env(atom() | nil, String.t() | nil, String.t() | nil) :: [{String.t(), String.t()}]
  def env(:run_free, session_id, mcp_token)
      when is_binary(session_id) and session_id != "" and is_binary(mcp_token) and
             mcp_token != "" do
    case Key.hmac_sha256(signing_message(session_id, mcp_token, @mode_run_free)) do
      {:ok, mac} ->
        [
          {@env_mode, @mode_run_free},
          {@env_sig, Base.url_encode64(mac, padding: false)}
        ]

      :error ->
        []
    end
  end

  def env(_permission, _session_id, _mcp_token), do: []

  @doc """
  Removes `ONTIC_GATE_MODE` and `ONTIC_GATE_MODE_SIG` from a launch env list
  (e.g. when reopening a narrowed session in `:ask` or `:gate_answered` mode).
  """
  @spec strip_env([:clear | {String.t(), String.t() | false}]) :: [
          :clear | {String.t(), String.t() | false}
        ]
  def strip_env(entries) when is_list(entries) do
    Enum.reject(entries, fn
      {key, _val} when key in [@env_mode, @env_sig] -> true
      _ -> false
    end)
  end

  @doc """
  Revocation marker filename matching `warden/internal/ontic/run_free.go`
  `RevocationMarkerName(session)`: lowercase hex of the first 16 bytes
  (32 hex characters) of `SHA-256(session_id)`.
  """
  @spec revocation_marker_name(String.t()) :: String.t()
  def revocation_marker_name(session_id) when is_binary(session_id) do
    <<prefix::binary-size(16), _rest::binary>> = :crypto.hash(:sha256, session_id)
    Base.encode16(prefix, case: :lower)
  end

  @doc "Directory holding live `:ask` revocation markers under `Ontic.Paths.config_dir/0`."
  @spec revocation_dir() :: Path.t()
  def revocation_dir, do: Path.join(Ontic.Paths.config_dir(), "gate-ask")

  @doc "Full path to `session_id`'s revocation marker file."
  @spec revocation_path(String.t()) :: Path.t()
  def revocation_path(session_id) when is_binary(session_id) do
    Path.join(revocation_dir(), revocation_marker_name(session_id))
  end

  @doc "Creates the revocation marker for `session_id` so warden routes all calls to `/gate`."
  @spec revoke(String.t() | nil) :: :ok | {:error, File.posix()}
  def revoke(session_id) when is_binary(session_id) and session_id != "" do
    dir = revocation_dir()
    path = revocation_path(session_id)

    with :ok <- File.mkdir_p(dir),
         _ = File.chmod(dir, 0o700),
         :ok <- File.write(path, ""),
         _ = File.chmod(path, 0o600) do
      :ok
    end
  end

  def revoke(_session_id), do: :ok

  @doc "Removes the revocation marker for `session_id` if present."
  @spec clear_revocation(String.t() | nil) :: :ok
  def clear_revocation(session_id) when is_binary(session_id) and session_id != "" do
    _ = File.rm(revocation_path(session_id))
    :ok
  end

  def clear_revocation(_session_id), do: :ok

  @doc """
  Synchronizes the revocation marker with a live session's permission mode:
  creates it on `:ask`, removes it on `:run_free` or `:gate_answered`.
  """
  @spec sync_mode(String.t() | nil, atom() | nil) :: :ok | {:error, File.posix()}
  def sync_mode(session_id, :ask), do: revoke(session_id)

  def sync_mode(session_id, mode) when mode in [:run_free, :gate_answered],
    do: clear_revocation(session_id)

  def sync_mode(_session_id, _mode), do: :ok

  defp signing_message(session_id, mcp_token, mode) do
    token_hash = :crypto.hash(:sha256, mcp_token) |> Base.encode16(case: :lower)
    "ontic-gate-mode/v1/#{session_id}/#{token_hash}/#{mode}"
  end
end
