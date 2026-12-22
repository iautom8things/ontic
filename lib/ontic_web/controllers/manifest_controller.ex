defmodule OnticWeb.ManifestController do
  @moduledoc """
  The home-screen app's manifest (ontic.web.shell.req.home_screen_manifest),
  served to a request with no session. iOS reads it when the icon is added,
  so its launch and theme colors come from the owner's night canvas
  (`Ontic.Look.night_canvas/0`): a launch at night opens on the night look
  instead of a white flash. The 512 px icon keeps the mark inside the
  maskable safe zone, and iOS keeps the 180 px apple-touch-icon.
  """
  use OnticWeb, :controller

  @icons [
    %{src: "/apple-touch-icon.png", sizes: "180x180", type: "image/png"},
    %{src: "/images/icon-192.png", sizes: "192x192", type: "image/png", purpose: "any"},
    %{src: "/images/icon-512.png", sizes: "512x512", type: "image/png", purpose: "any maskable"}
  ]

  def show(conn, _params) do
    canvas = Ontic.Look.night_canvas()

    manifest = %{
      id: "/",
      name: "Ontic",
      short_name: "Ontic",
      description: "Agents, threads and projects on your computer.",
      start_url: "/",
      scope: "/",
      display: "standalone",
      background_color: canvas,
      theme_color: canvas,
      icons: @icons
    }

    conn
    |> put_resp_content_type("application/manifest+json")
    |> send_resp(200, Jason.encode!(manifest))
  end
end
