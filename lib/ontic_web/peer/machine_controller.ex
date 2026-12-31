defmodule OnticWeb.Peer.MachineController do
  @moduledoc """
  This machine as a whole, for the owner on a linked one
  (ontic.web.shell.req.linked_machine). It takes the operator key only, and only over a link
  that `OnticWeb.Peer.Scope.whole_machine?/1` lets see all of it. Every other link reads a
  refusal that names nothing, and its snapshot has none of this either.

    * `POST /peer/v1/operator/machine/check` - reads the programs, logins, skills and MCP
      servers here again and asks mcpd, as Check now does. Answers the state of mcpd.
  """
  use OnticWeb, :controller

  alias Ontic.HostCatalog
  alias Ontic.Mcpd.Poller
  alias OnticWeb.Peer.{ReadController, Scope}

  plug :whole_machine

  def check(conn, _params) do
    started = HostCatalog.check_now()
    if Process.whereis(Poller), do: Poller.poll()
    json(conn, %{"mcpd" => ReadController.mcpd_json(), "checking" => started != :cooldown})
  end

  # The scope lets a link with no domain through, since it narrows a link for one alone.
  defp whole_machine(conn, _opts) do
    if Scope.whole_machine?(conn.assigns[:peer_domains]),
      do: conn,
      else:
        conn
        |> put_status(403)
        |> json(%{error: "Nothing by that name is shared with your machine."})
        |> halt()
  end
end
