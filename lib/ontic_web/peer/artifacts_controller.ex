defmodule OnticWeb.Peer.ArtifactsController do
  @moduledoc """
  Everything agents made here, for the owner's Artifacts page on a linked machine
  (ontic.artifacts.linked_library), behind the operator key:

    * `GET /peer/v1/artifacts` lists a page (`q`, `kind`, `source`, `project`, `agent`,
      `domain`, `shared`, `limit`, `cursor`).
    * `GET /peer/v1/artifacts/:key` answers one row and what it shows.
    * `GET /peer/v1/artifacts/:key/image` (`from`) answers an image's bytes, a piece
      at a time when asked (`OnticWeb.Peer.Piece`).
    * `GET /peer/v1/artifacts/:key/thumb` (`theme`) answers the small picture of its tile, once
      `Ontic.Artifacts.Thumbs` drew it.

  All four read through `OnticWeb.LinkedArtifacts`, so what the list leaves out for a link
  is not there under its key either. A link that gets all of the projects the owner opened to it
  sees what those made alone too (ontic.access.req.shared_project).
  """
  use OnticWeb, :controller

  alias OnticWeb.LinkedArtifacts
  alias OnticWeb.Peer.{Piece, Scope}

  def index(conn, params), do: json(conn, LinkedArtifacts.page_json(params, reach(conn)))

  def show(conn, %{"key" => key} = params) do
    case LinkedArtifacts.item_json(key, params, reach(conn)) do
      nil -> gone(conn)
      json -> json(conn, json)
    end
  end

  def image(conn, %{"key" => key} = params) do
    case LinkedArtifacts.image(key, reach(conn)) do
      {:ok, image} ->
        Piece.send_image(conn, params, image)

      {:error, :not_found} ->
        gone(conn)
    end
  end

  def thumb(conn, %{"key" => key} = params) do
    theme = if params["theme"] == "dark", do: "dark", else: "light"

    case LinkedArtifacts.thumb(key, theme, reach(conn)) do
      {:ok, %{bytes: bytes, mime: mime}} ->
        conn |> put_resp_header("content-type", mime) |> send_resp(200, bytes)

      {:ok, path} ->
        conn |> put_resp_header("content-type", "image/png") |> send_file(200, path)

      {:error, :not_found} ->
        gone(conn)
    end
  end

  defp reach(conn),
    do: with(only when is_atom(only) <- Scope.wide_reach(conn), do: conn.assigns.peer_domains)

  defp gone(conn), do: conn |> put_status(404) |> json(%{error: "No such artifact is here."})
end
