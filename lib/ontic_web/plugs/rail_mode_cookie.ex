defmodule OnticWeb.Plugs.RailModeCookie do
  @moduledoc """
  Reads the rail mode cookie on every browser request and puts it in the
  session as `"rail_mode"` (and assigns `:rail_mode`), so a LiveView's
  dead render and its connected mount read the same mode and the rail
  never moves on connect (ontic.web.shell.req.keep_in_place).

  The cookie holds flow or fixed, which Keep threads in place in the
  Preferences group writes. Fixed, the default for a missing cookie or any
  other value, keeps every row where it is while agents work; flow orders
  the rail by attention. A flow they picked themselves stays flow.
  """
  @behaviour Plug

  import Plug.Conn

  @cookie "rail_mode"

  @doc "The cookie's name, which is also the session key."
  @spec cookie() :: String.t()
  def cookie, do: @cookie

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    conn = fetch_cookies(conn)
    mode = mode(conn.cookies[@cookie])

    conn
    |> then(&if(get_session(&1, @cookie) == mode, do: &1, else: put_session(&1, @cookie, mode)))
    |> assign(:rail_mode, mode)
  end

  @doc ~s(The rail mode for a cookie or session value: "flow", else "fixed".)
  @spec mode(String.t() | nil) :: String.t()
  def mode("flow"), do: "flow"
  def mode(_value), do: "fixed"
end
