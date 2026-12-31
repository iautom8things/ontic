defmodule OnticWeb.Peer.ThreadTabsController do
  @moduledoc """
  The Inspector tabs of a thread for another of the owner's machines
  (ontic.web.threads.req.linked_tabs), behind the operator key.

    * `GET /peer/v1/operator/threads/:slug/ledger` answers what waits, was promised and
      stands guard for the thread.
    * `GET /peer/v1/operator/threads/:slug/context` answers what carries over between its
      sessions.

  Both are `OnticWeb.ThreadLive.RemoteTabs`. A council of the thread is
  `OnticWeb.ThreadLive.RemoteCouncil` (req.linked_council):

    * `GET /peer/v1/operator/threads/:slug/councils/:id` answers how its members stand and what
      those at work do.
    * `GET /peer/v1/operator/threads/:slug/councils/:id/answers/:member` answers what one said.

  `GET /peer/v1/operator/threads/:slug/compactions/:id` answers the summary that the harness wrote
  when it compacted the thread's context (req.linked_summary).

  A thread outside the domains the calling
  machine may see gets 403.
  """
  use OnticWeb, :controller

  alias OnticWeb.Peer.{ReadController, Scope}
  alias OnticWeb.ThreadLive.Remote, as: RemoteThread
  alias OnticWeb.ThreadLive.{RemoteCouncil, RemoteTabs, Thread}

  def ledger(conn, params), do: tab(conn, params, "ledger")
  def context(conn, params), do: tab(conn, params, "context")

  def council(conn, %{"id" => id} = params) do
    with_thread(conn, params, fn thread ->
      case RemoteCouncil.json(thread, id, Scope.one(conn)) do
        nil -> refuse(conn, 404, "The thread has no such council.")
        json -> json(conn, json)
      end
    end)
  end

  def council_answer(conn, %{"id" => id, "member" => member} = params) do
    with_thread(conn, params, fn thread ->
      case RemoteCouncil.answer_json(thread, id, member, Scope.one(conn), focus(conn)) do
        nil -> refuse(conn, 404, "The council has no such answer.")
        {:ok, json} -> json(conn, json)
        {:error, words} -> refuse(conn, 422, words)
      end
    end)
  end

  def compaction(conn, %{"id" => id} = params) do
    with_thread(conn, params, fn thread ->
      case RemoteThread.compaction_json(thread, id, Scope.one(conn)) do
        nil -> refuse(conn, 404, "The thread keeps no such summary.")
        json -> json(conn, json)
      end
    end)
  end

  defp tab(conn, params, name),
    do: with_thread(conn, params, &json(conn, RemoteTabs.json(&1, name, focus(conn))))

  defp focus(conn), do: ReadController.key_focus(conn.assigns.peer_domains)

  defp with_thread(conn, %{"slug" => slug}, answer) do
    with %Thread{} = thread <- Thread.load(slug),
         {:domain, true} <- {:domain, Scope.shared?(conn, Thread.domain(thread))} do
      answer.(thread)
    else
      nil ->
        refuse(conn, 404, "No thread is called #{slug} here.")

      {:domain, false} ->
        refuse(conn, 403, "This thread is outside the allowed domains.")
    end
  end

  defp refuse(conn, status, words), do: conn |> put_status(status) |> json(%{error: words})
end
