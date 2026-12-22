defmodule OnticWeb.Plugs.ActivityCookie do
  @moduledoc """
  Reads the activity cookie on every browser request and assigns
  `:activity`, which the root layout writes as `data-activity` on html
  (ontic.web.shell.req.activity_mode), as `OnticWeb.Plugs.ThemeCookie`
  does for the theme.

  The cookie holds all, quiet or zen, which the Activity switch in the
  rail's Settings writes. Quiet, the default for a missing cookie or any
  other value, folds routine tool calls (reads, searches, listings); Zen
  hides a turn's work rows too; All shows every call. Tailwind variants on
  the rows read the attribute, so the mode costs no assign and no query,
  and the first paint is already right.
  """
  @behaviour Plug

  import Plug.Conn

  @cookie "activity"

  @doc "The cookie's name."
  @spec cookie() :: String.t()
  def cookie, do: @cookie

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    conn = fetch_cookies(conn)
    assign(conn, :activity, activity(conn.cookies[@cookie]))
  end

  @doc ~s(The `data-activity` value for a cookie value: "all", "zen", else "quiet".)
  @spec activity(String.t() | nil) :: String.t()
  def activity("all"), do: "all"
  def activity("zen"), do: "zen"
  def activity(_value), do: "quiet"
end
