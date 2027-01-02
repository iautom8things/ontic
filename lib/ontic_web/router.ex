defmodule OnticWeb.Router do
  use OnticWeb, :router

  import OnticWeb.UserAuth

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {OnticWeb.Layouts, :root}
    plug :protect_from_forgery
    # The embedding document checks even a sandboxed frame's own location changes.
    plug :put_secure_browser_headers, %{
      "content-security-policy" => "base-uri 'self'; frame-ancestors 'self'; frame-src 'self'"
    }

    plug OnticWeb.Plugs.ThemeCookie
    plug OnticWeb.Plugs.ActivityCookie
    plug OnticWeb.Plugs.RailModeCookie
    plug :fetch_current_scope_for_user
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  pipeline :setup do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {OnticWeb.Layouts, :root}
    plug :put_secure_browser_headers
    plug OnticWeb.Plugs.ThemeCookie
    plug OnticWeb.Plugs.LoopbackOnly
    plug :require_no_owner
    plug :protect_from_forgery
  end

  # First-run owner claim on direct loopback only (ontic.access.req.loopback_owner_claim).
  # Returns 403 for proxied/tailnet requests and 404 immediately once an owner exists.
  scope "/", OnticWeb do
    pipe_through :setup

    live_session :setup, on_mount: [{OnticWeb.UserAuth, :require_setup_loopback}] do
      live "/setup", SetupLive, :new
    end

    post "/setup", SetupController, :create, log: false
  end

  # The home-screen app's manifest, to a request with no session
  # (ontic.web.shell.req.home_screen_manifest).
  scope "/", OnticWeb do
    get "/manifest.webmanifest", ManifestController, :show
  end

  # Sign-in, outside the shell. A signed-in owner who opens /login lands on /.
  scope "/", OnticWeb do
    pipe_through :browser

    live_session :login, on_mount: [{OnticWeb.UserAuth, :redirect_if_authenticated}] do
      live "/login", LoginLive, :new
    end

    post "/login", UserSessionController, :create
    delete "/logout", UserSessionController, :delete
  end

  # Where a page capture's Chromium comes in, with a ticket in place of a
  # login (OnticWeb.SnapController).
  scope "/", OnticWeb do
    pipe_through :browser
    get "/snaps/enter/:ticket", SnapController, :enter
  end

  # Every page. A signed-out request redirects to /login and comes back after
  # sign-in (ontic.access.req.deep_link_returns). The Shell hook lights the
  # nav and sets the title; the Look hook renders the live style element and
  # the look toast; the Diagnose hook takes every failure's Diagnose. Every live route here has a place or a parent entry in
  # OnticWeb.Nav (test/ontic_web/nav_test.exs).
  scope "/", OnticWeb do
    pipe_through [:browser, :require_authenticated_user]

    live_session :ontic,
      on_mount: [
        {OnticWeb.UserAuth, :require_authenticated},
        OnticWeb.Live.Shell,
        OnticWeb.Live.Look,
        OnticWeb.Live.Diagnose,
        OnticWeb.PaletteComponents
      ] do
      live "/", ThreadLive, :home
      live "/chat/:slug", ThreadLive, :show
      live "/threads", ThreadsLive, :index
      live "/agents", AgentLive, :index
      live "/agents/new", AgentLive, :new
      live "/agents/:slug", AgentLive, :show
      live "/evals", StudioLive, :index
      live "/evals/new", StudioLive, :new
      live "/evals/sweeps/:agent", SweepLive, :edit
      live "/evals/:id", StudioLive, :show
      live "/evals/:id/:task/:n", StudioLive, :pair
      live "/memory", MemoryLive, :index
      live "/updates", UpdatesLive, :index
      live "/settings", SettingsLive, :index
      live "/settings/safety", SafetyLive, :index
      live "/settings/services", ServicesLive, :index
      live "/settings/shortcuts", ShortcutsLive, :index
      live "/settings/devices", DevicesLive, :index
      live "/look", LookLive, :index
      live "/domains", DomainsLive, :index
      live "/projects", ProjectLive, :index
      live "/projects/new", NewProjectLive, :new
      live "/projects/:slug", ProjectLive, :show
      live "/projects/:slug/edit", ProjectLive, :edit
      live "/projects/:slug/archive", ArchiveLive, :show
      live "/sessions", SessionsLive, :index
      live "/sessions/:id", SessionLive, :show
      live "/instances", InstancesLive, :index
      live "/instances/:instance/chat/:slug", ThreadLive, :remote_show
      live "/instances/:instance/agents/:slug", LinkedAgentLive, :show
      live "/instances/:instance/projects/:slug", ProjectLive, :remote
      live "/instances/:instance/projects/:slug/archive", ArchiveLive, :remote
      live "/instances/:instance/sessions/:id", SessionLive, :remote
      live "/instances/:instance/settings", LinkedSettingsLive, :show
      live "/instances/:instance/setup/*page", SetupPageLive, :show
      live "/instances/:instance/evals", StudioLive, :index
      live "/instances/:instance/evals/new", StudioLive, :new
      live "/instances/:instance/evals/sweeps/:agent", SweepLive, :edit
      live "/instances/:instance/evals/:id", StudioLive, :show
      live "/instances/:instance/evals/:id/:task/:n", StudioLive, :pair
      live "/instances/:instance/schedules/commands/:id", CommandRoutineLive, :remote
      live "/workers", WorkersLive, :index
      live "/watches", WatchesLive, :index
      live "/schedules", SchedulesLive, :index
      live "/schedules/commands/:id", CommandRoutineLive, :show
      live "/prs", PrsLive, :index
      live "/artifacts", ArtifactsLive, :index
      live "/terminals", TerminalsLive, :index
      live "/usage", UsageLive, :index
      live "/tickets", TicketsLive, :index
      live "/tickets/new", TicketsLive, :new
      live "/tickets/:board/:id", TicketsLive, :show
    end

    # A branch's app starting in its own tab, outside the shell
    # (ontic.worktrees.preview).
    live_session :preview,
      on_mount: [{OnticWeb.UserAuth, :require_authenticated}, OnticWeb.Live.Diagnose] do
      live "/chat/:slug/preview", PreviewLive, :show
      live "/chat/:slug/terminal/:id", TerminalLive, :show
      live "/instances/:instance/chat/:slug/preview", PreviewLive, :show
      live "/instances/:instance/chat/:slug/terminal/:id", LinkedTerminalLive, :show
    end

    # Uploads and artifact files where they live, read only, under the
    # allowlist in Ontic.Files (ontic.web.project.req.files_allowlist).
    get "/files/a/:id", FileController, :attachment
    get "/instances/:instance/files/a/:id", FileController, :remote_attachment
    get "/files/artifacts/:id", FileController, :artifact
    get "/files/artifacts/:id/thumb", FileController, :artifact_thumb
    get "/instances/:instance/files/artifacts/:key", FileController, :linked_artifact
    get "/instances/:instance/files/artifacts/:key/thumb", FileController, :linked_thumb
    get "/instances/:instance/files/artifacts/:slug/:key", FileController, :remote_artifact
    get "/files/widgets/:key", WidgetController, :show
    get "/files/:source_id", FileController, :show
    get "/instances/:instance/projects/:slug/files/:source_id", FileController, :linked_source

    # Annotate page: a fresh render of a page, and an annotated snapshot on
    # its way to another thread (ontic.web.shell.req.page_snap_capture).
    post "/snaps/page", SnapController, :page
    post "/snaps", SnapController, :create

    # A picture or a file for the owner's own words on a card (ontic.attention.own_words).
    post "/holds/:hold/files", AnswerFileController, :create
    post "/instances/:instance/chat/:slug/files", AnswerFileController, :linked
  end

  # Other scopes may use custom stacks.
  # scope "/api", OnticWeb do
  #   pipe_through :api
  # end

  # Enable LiveDashboard and Swoosh mailbox preview in development
  if Application.compile_env(:ontic, :dev_routes) do
    # If you want to use the LiveDashboard in production, you should put
    # it behind authentication and allow only admins to access it.
    # If your application does not have an admins-only section yet,
    # you can use Plug.BasicAuth to set up some basic authentication
    # as long as you are also using SSL (which you should anyway).
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through :browser

      get "/sign-in", OnticWeb.PreviewSessionController, :create

      live_dashboard "/dashboard", metrics: OnticWeb.Telemetry
      forward "/mailbox", Plug.Swoosh.MailboxPreview
    end
  end
end
