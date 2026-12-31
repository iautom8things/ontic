defmodule OnticWeb.Peer.CliSessionController do
  @moduledoc """
  The sessions on this machine's disk that a CLI made outside Ontic, for Import CLI session on a
  linked machine (`OnticWeb.LinkedCliSessions`). It reads the disk only when it is asked.
  """
  use OnticWeb, :controller

  alias OnticWeb.LinkedCliSessions

  @doc "The one that `source` names, or the newest ones."
  def index(conn, %{"source" => source} = params) when is_binary(source),
    do: json(conn, LinkedCliSessions.find(conn, params))

  def index(conn, params), do: json(conn, LinkedCliSessions.search(conn, params))

  @doc "Opens one as a thread here."
  def attach(conn, params), do: json(conn, LinkedCliSessions.attach(conn, params))
end
