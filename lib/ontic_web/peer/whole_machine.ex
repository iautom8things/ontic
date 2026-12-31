defmodule OnticWeb.Peer.WholeMachine do
  @moduledoc """
  Lets only a link through that manages this machine (`OnticWeb.Peer.Scope.manages?/1`), and with
  `all: true` only one that hides nothing of it either (`OnticWeb.Peer.Scope.manages_all?/1`).
  Every other one reads a refusal that names nothing. The scope lets a link with no domain through,
  since it narrows a link for one alone, so the controllers of what belongs to the whole machine
  ask here.
  """
  @behaviour Plug

  import Plug.Conn

  alias OnticWeb.Peer.Scope

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, opts) do
    if if(opts[:all], do: Scope.manages_all?(conn), else: Scope.manages?(conn)),
      do: conn,
      else:
        conn
        |> put_status(403)
        |> Phoenix.Controller.json(%{error: "Nothing by that name is shared with your machine."})
        |> halt()
  end
end
