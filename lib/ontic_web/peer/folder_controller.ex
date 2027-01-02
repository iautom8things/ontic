defmodule OnticWeb.Peer.FolderController do
  @moduledoc """
  The folders here, for the owner on a linked machine who picks one for a project
  (ontic.web.project.req.linked_folders):

    * `GET /peer/v1/operator/folders` - the folder `path` with the folders in it.
    * `POST /peer/v1/operator/folders` - makes the folder `name` in `parent`.

  `OnticWeb.LinkedFolders` answers, in the domains the link serves. A refusal is a sentence and no
  error.
  """
  use OnticWeb, :controller

  alias OnticWeb.LinkedFolders

  def index(conn, params), do: json(conn, LinkedFolders.answer(params, conn.assigns.peer_domains))
  def create(conn, params), do: json(conn, LinkedFolders.make(params, conn.assigns.peer_domains))
end
