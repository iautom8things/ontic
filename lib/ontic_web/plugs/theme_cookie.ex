defmodule OnticWeb.Plugs.ThemeCookie do
  @moduledoc """
  Reads the theme cookie on every browser request and assigns `:theme`, which
  the root layout writes as `data-theme` on html (ontic.web.shell.req.theme_cookie).

  The cookie holds system, light or dark. Light and dark give
  `data-theme="light"` and `data-theme="dark"`; system, a missing cookie or
  any other value give no attribute, so the OS setting wins. The server
  renders the right theme on first paint, with no inline script. A3b's theme
  segment writes the cookie.
  """
  @behaviour Plug

  import Plug.Conn

  @cookie "theme"

  @doc "The cookie's name."
  @spec cookie() :: String.t()
  def cookie, do: @cookie

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    conn = fetch_cookies(conn)
    assign(conn, :theme, theme(conn.cookies[@cookie]))
  end

  @doc "The `data-theme` value for a cookie value: \"light\", \"dark\" or nil."
  @spec theme(String.t() | nil) :: String.t() | nil
  def theme("light"), do: "light"
  def theme("dark"), do: "dark"
  def theme(_value), do: nil
end
