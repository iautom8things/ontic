defmodule OnticWeb.Peer.ThreadTabsController do
  @moduledoc """
  The Inspector tabs of a thread for another of the owner's machines
  (ontic.web.threads.req.linked_tabs), behind the operator key.

    * `GET /peer/v1/operator/threads/:slug/ledger` answers what waits, was promised and
      stands guard for the thread.
    * `GET /peer/v1/operator/threads/:slug/context` answers what carries over between its
      sessions.

  Both are `OnticWeb.ThreadLive.RemoteTabs`. A thread outside the domains the calling
  machine may see gets 403.
  """
  use OnticWeb, :controller

  alias OnticWeb.Peer.{ReadController, Scope}
  alias OnticWeb.ThreadLive.{RemoteTabs, Thread}

  def ledger(conn, params), do: tab(conn, params, "ledger")
  def context(conn, params), do: tab(conn, params, "context")

  defp tab(conn, %{"slug" => slug}, name) do
    domains = conn.assigns.peer_domains

    with %Thread{} = thread <- Thread.load(slug),
         {:domain, true} <- {:domain, Scope.shared?(conn, Thread.domain(thread))} do
      json(conn, RemoteTabs.json(thread, name, ReadController.key_focus(domains)))
    else
      nil ->
        refuse(conn, 404, "No thread is called #{slug} here.")

      {:domain, false} ->
        refuse(conn, 403, "This thread is outside the allowed domains.")
    end
  end

  defp refuse(conn, status, words), do: conn |> put_status(status) |> json(%{error: words})
end
