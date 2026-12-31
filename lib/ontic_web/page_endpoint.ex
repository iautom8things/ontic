defmodule OnticWeb.PageEndpoint do
  @moduledoc """
  The setup pages of this machine for a frame in the Ontic of a linked one
  (ontic.decision.peer_ui_embed). It opens no port: `OnticWeb.Peer.PageController` hands it each
  request once the key and the link are checked.

  Its paths start with `/peer-ui/<name of this machine>`, where the other Ontic shows them. It has a
  session cookie of its own (`OnticWeb.Peer.PageLink`), and no sign-in of the owner is made for it.
  """
  use Phoenix.Endpoint, otp_app: :ontic

  alias OnticWeb.Peer.PageLink

  # What differs in each session, the path of the cookie, is only for the answer.
  @session [
    store: :cookie,
    key: "_ontic_page",
    signing_salt: "setup page there",
    same_site: "Lax",
    http_only: true
  ]
  @reads Plug.Session.init(@session)

  @connect [connect_info: [:peer_data, :uri, session: @session]]

  # The other Ontic checks the origin, since only it knows its own address. It also closes a
  # socket whose owner signed out there.
  socket "/live", Phoenix.LiveView.Socket,
    websocket: [check_origin: false, compress: true] ++ @connect,
    longpoll: false

  socket "/live/uploads", Phoenix.LiveView.Socket,
    websocket: [check_origin: false] ++ @connect,
    longpoll: false

  plug Plug.Static, at: "/", from: :ontic, gzip: true, only: OnticWeb.static_paths()
  plug :session
  plug OnticWeb.PageRouter

  @doc "Starts it with the name of this machine, which is known only then."
  @spec start() :: Supervisor.on_start()
  def start do
    start_link(
      url: [host: "localhost", path: prefix()],
      secret_key_base: OnticWeb.Endpoint.config(:secret_key_base)
    )
  end

  @doc "What each path of these pages starts with."
  @spec prefix() :: String.t()
  def prefix, do: "/peer-ui/" <> Ontic.Instances.name()

  @doc """
  Answers a request of the linked machine `name`, which serves the domains `serves`. A pass of
  another link is as none. One of this link that ran out gets new time with a page, and opens no
  socket.
  """
  @spec enter(Plug.Conn.t(), String.t(), [PageLink.domain()]) :: Plug.Conn.t()
  def enter(conn, name, serves) do
    conn = conn |> Plug.Conn.assign(:page_link, name) |> Plug.Conn.assign(:page_serves, serves)
    conn = if passed?(conn, name), do: conn, else: without_pass(conn)

    case OnticWeb.Restarting.call(conn) do
      %{halted: true} = answered -> answered
      conn -> call(conn, [])
    end
  end

  defp passed?(conn, name) do
    session =
      %{conn | secret_key_base: config(:secret_key_base)}
      |> Plug.Session.call(@reads)
      |> Plug.Conn.fetch_session()
      |> Plug.Conn.get_session()

    if Plug.Conn.get_req_header(conn, "upgrade") == [],
      do: PageLink.of?(session, name),
      else: PageLink.valid?(session, name)
  end

  # The choice of the theme comes along with it and stays.
  defp without_pass(conn) do
    kept =
      for header <- Plug.Conn.get_req_header(conn, "cookie"),
          {name, value} <- Plug.Conn.Cookies.decode(header),
          name != @session[:key],
          do: name <> "=" <> value

    if kept == [],
      do: Plug.Conn.delete_req_header(conn, "cookie"),
      else: Plug.Conn.put_req_header(conn, "cookie", Enum.join(kept, "; "))
  end

  defp session(conn, _opts) do
    options = Keyword.put(@session, :path, prefix())
    Plug.Session.call(conn, Plug.Session.init(options))
  end
end
