defmodule OnticWeb.Peer.ArtifactsController do
  @moduledoc """
  Everything agents made here, for the owner's Artifacts page on a linked machine
  (ontic.artifacts.linked_library), behind the operator key:

    * `GET /peer/v1/artifacts` lists a page (`q`, `kind`, `source`, `project`, `agent`,
      `domain`, `limit`, `cursor`).
    * `GET /peer/v1/artifacts/:key` answers one row and what it shows.
    * `GET /peer/v1/artifacts/:key/image` (`from`) answers an image's bytes, a piece
      at a time when asked (`OnticWeb.Peer.Piece`).
    * `GET /peer/v1/artifacts/:key/thumb` (`theme`) answers the small picture of its tile, once
      `Ontic.Artifacts.Thumbs` drew it.

  All four read through `OnticWeb.LinkedArtifacts`, so what the list leaves out for a link
  is not there under its key either.
  """
  use OnticWeb, :controller

  alias OnticWeb.LinkedArtifacts
  alias OnticWeb.Peer.Piece

  def index(conn, params), do: json(conn, LinkedArtifacts.page_json(params, domains(conn)))

  def show(conn, %{"key" => key} = params) do
    case LinkedArtifacts.item_json(key, params, domains(conn)) do
      nil -> gone(conn)
      json -> json(conn, json)
    end
  end

  def image(conn, %{"key" => key} = params) do
    case LinkedArtifacts.image(key, domains(conn)) do
      {:ok, image} ->
        Piece.send_image(conn, params, image)

      {:error, :not_found} ->
        gone(conn)
    end
  end

  def thumb(conn, %{"key" => key} = params) do
    theme = if params["theme"] == "dark", do: "dark", else: "light"

    case LinkedArtifacts.thumb(key, theme, domains(conn)) do
      {:ok, %{bytes: bytes, mime: mime}} ->
        conn |> put_resp_header("content-type", mime) |> send_resp(200, bytes)

      {:ok, path} ->
        conn |> put_resp_header("content-type", "image/png") |> send_file(200, path)

      {:error, :not_found} ->
        gone(conn)
    end
  end

  defp domains(conn), do: conn.assigns.peer_domains

  defp gone(conn), do: conn |> put_status(404) |> json(%{error: "No such artifact is here."})
end
