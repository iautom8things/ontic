defmodule OnticWeb.Plugs.TrustedProxy do
  @moduledoc "Authenticated HTTPS ingress to the browser listener only."
  import Plug.Conn
  alias OnticWeb.Plugs.LoopbackOnly

  @token "x-ontic-proxy-token"

  def config!(origins, token) do
    origins = String.split(origins, ",")

    unless byte_size(token) >= 32 and
             Enum.all?(origins, &public_origin?/1) do
      raise "Trusted proxy requires exact HTTPS origins and a token of at least 32 bytes"
    end

    %{origins: origins, digest: :crypto.hash(:sha256, token)}
  end

  defp public_origin?("https://" <> host) do
    Regex.match?(~r/\A[a-z0-9][a-z0-9.-]*[a-z0-9]\z/, host) and
      not LoopbackOnly.loopback_host?(host) and not String.starts_with?(host, "127.") and
      not String.ends_with?(host, ".localhost")
  end

  defp public_origin?(_), do: false

  # Bandit defaults an unqualified Host on the plaintext loopback hop to 80.
  # Explicit port 80 and mismatched absolute-form authorities are forbidden.
  defp authority?(conn) do
    case get_req_header(conn, "host") do
      [] -> conn.port == 443
      [host] when host == conn.host -> conn.port in [80, 443]
      [host] -> host == conn.host <> ":443" and conn.port == 443
      _ -> false
    end
  end

  def call(conn, config) do
    origin = "https://" <> conn.host
    token = get_req_header(conn, @token)
    proto = get_req_header(conn, "x-forwarded-proto")
    conn = conn |> delete_req_header(@token) |> delete_req_header("x-forwarded-proto")

    with %{origins: origins, digest: expected} <- config,
         true <- LoopbackOnly.loopback_ip?(conn.remote_ip),
         true <- origin in origins,
         true <- authority?(conn),
         ["https"] <- proto,
         [secret] <- token,
         true <- Plug.Crypto.secure_compare(:crypto.hash(:sha256, secret), expected),
         false <- LoopbackOnly.forwarded_headers?(conn.req_headers),
         true <- valid_origin?(conn, origin),
         false <- local_route?(conn.path_info) do
      %{conn | scheme: :https, port: 443}
    else
      _ ->
        case conn.path_info do
          ["snaps", "enter" | _] -> conn |> send_resp(404, "Not found") |> halt()
          _ -> conn |> send_resp(403, "Forbidden") |> halt()
        end
    end
  end

  defp local_route?(["setup" | _]), do: true
  defp local_route?(["snaps", "enter" | _]), do: true
  defp local_route?(_), do: false

  defp valid_origin?(conn, origin) do
    case get_req_header(conn, "origin") do
      [^origin] -> true
      [] -> conn.method in ["GET", "HEAD"] and List.first(conn.path_info) != "live"
      _ -> false
    end
  end
end
