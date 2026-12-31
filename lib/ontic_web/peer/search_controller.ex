defmodule OnticWeb.Peer.SearchController do
  @moduledoc """
  What the owner searches for on a linked machine, found here
  (ontic.web.shell.req.palette_linked_names). It takes the operator key only.

    * `GET /peer/v1/operator/search` - the first agents, tickets, facts and sessions that hold the
      words `q`, in the domains the link serves, or in `focus` alone.

  `OnticWeb.LinkedSearch` answers.
  """
  use OnticWeb, :controller

  alias OnticWeb.LinkedSearch

  def index(conn, params), do: json(conn, LinkedSearch.answer(conn, params))
end
