defmodule OnticWeb.PageRouter do
  @moduledoc """
  The setup pages that a linked machine can show in a frame, and nothing else
  (ontic.decision.peer_ui_embed). They are the pages of `OnticWeb.Router`, with the same modules.
  """
  use OnticWeb, :router

  alias Ontic.Accounts
  alias Ontic.Fleet.Manager
  alias OnticWeb.{PageEndpoint, Paths}
  alias OnticWeb.Peer.PageLink
  alias Phoenix.LiveView

  # How often an open page asks whether the link still allows it. It also asks at once when the owner
  # changes a link, and this finds a file changed by hand.
  @check_ms to_timeout(second: 15)

  pipeline :page do
    plug :accepts, ["html"]
    plug :fetch_query_params
    plug :fetch_session
    plug :renew
    plug :fetch_live_flash
    plug :put_root_layout, html: {OnticWeb.Layouts, :root}
    plug :protect_from_forgery

    plug :put_secure_browser_headers, %{
      "content-security-policy" => "base-uri 'self'; frame-ancestors 'self'; frame-src 'self'"
    }

    plug OnticWeb.Plugs.ThemeCookie
    plug :owner
  end

  scope "/", OnticWeb do
    pipe_through :page

    live_session :page,
      on_mount: [
        {OnticWeb.PageRouter, :page},
        OnticWeb.Live.Shell,
        OnticWeb.Live.Look,
        OnticWeb.Live.Diagnose
      ] do
      live "/settings", SettingsLive, :index
      live "/settings/safety", SafetyLive, :index
      live "/settings/services", ServicesLive, :index
      live "/settings/devices", DevicesLive, :index
      live "/domains", DomainsLive, :index
      live "/updates", UpdatesLive, :index
      live "/instances", InstancesLive, :index
      live "/projects/:slug/board", ProjectTabLive, :board
      live "/projects/:slug/backfill", ProjectTabLive, :backfill
      live "/evals", StudioLive, :index
      live "/evals/new", StudioLive, :new
      live "/evals/sweeps/:agent", SweepLive, :edit
      live "/evals/:id", StudioLive, :show
      live "/evals/:id/:task/:n", StudioLive, :pair
    end
  end

  # The other Ontic asks this before it opens a socket, so a page that was open for long goes on.
  scope "/" do
    pipe_through [:fetch_session, :renew]
    get "/pass", OnticWeb.PageRouter.Pass, []
  end

  @doc "The paths of the pages that can be shown in a frame."
  @spec pages() :: [String.t()]
  def pages,
    do: for(%{plug: LiveView.Plug, path: path} <- Phoenix.Router.routes(__MODULE__), do: path)

  @doc "Whether the page at `path`, also with a query, can be shown in a frame."
  @spec page?(String.t()) :: boolean()
  def page?(path) do
    [page | _query] = String.split(path, "?")
    match?(%{plug: LiveView.Plug}, Phoenix.Router.route_info(__MODULE__, "GET", page, ""))
  end

  defp renew(conn, _opts),
    do: PageLink.renew(conn, conn.assigns.page_link, conn.assigns.page_serves)

  defp owner(conn, _opts) do
    Paths.put_prefix(PageEndpoint.prefix())
    assign(conn, :current_scope, Accounts.Scope.for_user(Accounts.owner()))
  end

  def on_mount(:page, _params, session, socket) do
    Paths.put_prefix(PageEndpoint.prefix())
    # Listens first, so no change falls between the check and the first message.
    if LiveView.connected?(socket), do: Manager.subscribe()

    if PageLink.still?(session),
      do: {:cont, shown(socket, session)},
      # The browser asks for a page again and reads the refusal.
      else: {:halt, LiveView.redirect(socket, to: PageEndpoint.prefix() <> "/settings")}
  end

  defp shown(socket, session) do
    if LiveView.connected?(socket), do: ask_later()

    socket
    # The machine that shows the page, by its name here.
    |> Phoenix.Component.assign(:page_link, session["page_link"])
    |> Phoenix.Component.assign(:current_scope, Accounts.Scope.for_user(Accounts.owner()))
    |> LiveView.attach_hook(:page_link, :handle_info, &still(&1, &2, session))
  end

  defp ask_later, do: Process.send_after(self(), {__MODULE__, :still?}, @check_ms)

  defp still({__MODULE__, :still?}, socket, session) do
    if check(session) == :ok, do: ask_later()
    {:halt, socket}
  end

  defp still(:links_changed, socket, session) do
    _ = check(session)
    {:halt, socket}
  end

  defp still(_message, socket, _session), do: {:cont, socket}

  # On a no both sockets of the page close. Its browser then loads the page again and reads the
  # refusal.
  defp check(session) do
    if PageLink.still?(session) do
      :ok
    else
      PageEndpoint.broadcast(session["live_socket_id"], "disconnect", %{})
      :closed
    end
  end

  defmodule Pass do
    @moduledoc false
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts), do: Plug.Conn.send_resp(conn, 204, "")
  end
end
