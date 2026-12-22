defmodule OnticWeb.AgentEndpoint do
  @moduledoc """
  The agent endpoint on 127.0.0.1:4849: `/healthz` and `/ops/*` now, `/mcp`
  and `/gate` once B2 and C3 land. Nothing proxies it. The browser endpoint
  on 127.0.0.1:4848 is the only tailnet serve target, and its router has none
  of these paths, so it answers 404 for them (ontic.decision.split_endpoints).

  It keeps no session and serves no static files. Requests log like the
  browser endpoint's, except `/healthz`, which bin/ontic-ship polls every
  second while it verifies a deploy.
  """

  use Phoenix.Endpoint, otp_app: :ontic

  plug :direct_only
  plug Plug.RequestId
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint], log: {__MODULE__, :log_level, []}

  # A JSON Unicode escape can take six bytes per HTML byte, plus the RPC envelope.
  @body_limit 6 * Ontic.Parts.Html.max_bytes() + 64 * 1024
  # JSON decodes escape-heavy strings within Plug's default heap bound.
  @mcp_parser Plug.Parsers.init(
                length: @body_limit,
                parsers: [:json],
                pass: ["*/*"],
                json_decoder: JSON
              )
  # The gate hook blocks a call whose POST fails, so /gate takes large tool input.
  @parser Plug.Parsers.init(
            length: 8_000_000,
            parsers: [:json],
            pass: ["*/*"],
            json_decoder: Phoenix.json_library()
          )

  plug :parse_body
  plug Plug.Head
  plug OnticWeb.AgentRouter

  defp parse_body(%{path_info: ["mcp"]} = conn, _opts), do: Plug.Parsers.call(conn, @mcp_parser)
  defp parse_body(conn, _opts), do: Plug.Parsers.call(conn, @parser)

  @doc false
  def direct_only(conn, _) do
    if OnticWeb.Plugs.LoopbackOnly.check_conn(conn, :agent) != :ok,
      do: conn |> Plug.Conn.send_resp(403, "Forbidden") |> Plug.Conn.halt(),
      else: conn
  end

  @doc "The level a request logs at; a /healthz poll writes no line."
  @spec log_level(Plug.Conn.t()) :: Logger.level() | false
  def log_level(%Plug.Conn{path_info: ["healthz"]}), do: false
  def log_level(_conn), do: :info
end
