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

  A fact that the thread cites is `OnticWeb.ThreadLive.RemoteFact` (req.linked_facts), at
  `GET /peer/v1/operator/threads/:slug/facts/:ref`.

  The board of a swarm that the thread coordinates is `OnticWeb.ThreadLive.RemoteSwarm`
  (req.linked_swarm_board):

    * `GET /peer/v1/operator/threads/:slug/swarms/:id` answers the swarm and a page of posts,
      the newest or those `before` or `after` one.
    * `.../swarms/:id/found` answers what its members changed and the pictures they made, and
      `.../swarms/:id/lines` the lines of the file `path` of the member `by`.

  `GET /peer/v1/operator/threads/:slug/preview` is a WebSocket that carries one connection of the
  owner's browser to the preview of the thread's branch (`OnticWeb.Peer.PreviewSocket`).

  A thread outside the domains the calling
  machine may see gets 403.
  """
  use OnticWeb, :controller

  alias OnticWeb.MemoryFacts
  alias OnticWeb.Peer.{LinkedSocket, PreviewSocket, ReadController, Scope}
  alias OnticWeb.ThreadLive.Remote, as: RemoteThread
  alias OnticWeb.ThreadLive.{RemoteCouncil, RemoteFact, RemotePreview, RemoteSwarm}
  alias OnticWeb.ThreadLive.{RemoteTabs, Thread}

  def ledger(conn, params), do: tab(conn, params, "ledger")
  def context(conn, params), do: tab(conn, params, "context")

  def council(conn, %{"id" => id} = params) do
    with_thread(conn, params, fn thread ->
      case RemoteCouncil.json(thread, id, Scope.one(conn)) do
        nil ->
          refuse(conn, 404, "The thread has no such council.")

        json ->
          json = if Scope.opens?(conn, :all), do: json, else: RemoteCouncil.opened_json(json)
          json(conn, json)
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
      case RemoteThread.compaction_json(thread, id, Scope.reach(conn)) do
        nil -> refuse(conn, 404, "The thread keeps no such summary.")
        json -> json(conn, json)
      end
    end)
  end

  def fact(conn, %{"ref" => ref} = params) do
    with_thread(conn, params, fn _thread ->
      case cited(ref, Scope.reach(conn), focus(conn)) do
        nil -> refuse(conn, 404, "There is no such fact.")
        json -> json(conn, json)
      end
    end)
  end

  # In a thread of an opened project a fact goes by its own project and by what it is about.
  defp cited(ref, {:opened, _only} = reach, _focus) do
    with %{} = json <- RemoteFact.json(ref, :all, reach),
         %{} <- MemoryFacts.get(json.id, reach),
         do: json
  end

  defp cited(ref, _reach, focus), do: RemoteFact.json(ref, focus)

  def swarm(conn, %{"id" => id} = params),
    do: of_swarm(conn, params, &RemoteSwarm.board_json(&1, id, params, Scope.reach(conn)))

  def swarm_found(conn, %{"id" => id} = params),
    do: of_swarm(conn, params, &RemoteSwarm.found_json(&1, id, Scope.reach(conn)))

  def swarm_lines(conn, %{"id" => id} = params),
    do: of_swarm(conn, params, &RemoteSwarm.lines_json(&1, id, params, Scope.reach(conn)))

  defp of_swarm(conn, params, read) do
    with_thread(conn, params, fn thread ->
      case read.(thread) do
        nil -> refuse(conn, 404, "The thread has no such swarm.")
        json -> json(conn, json)
      end
    end)
  end

  def preview(conn, %{"slug" => slug} = params) do
    only = Scope.reach(conn)

    with_thread(conn, params, fn thread ->
      with {:port, port} when port != nil <- {:port, RemotePreview.port(thread, only)},
           :ok <- WebSockAdapter.UpgradeValidation.validate_upgrade(conn) do
        link = %{assigns: Map.take(conn.assigns, ~w(opened peer_domains peer_name peer_shares)a)}
        still? = fn -> still?(link, slug, only) end

        conn
        |> LinkedSocket.upgrade(PreviewSocket, %{port: port}, still?, timeout: :infinity)
        |> halt()
      else
        {:port, nil} -> refuse(conn, 404, "This thread has no preview.")
        {:error, _words} -> refuse(conn, 400, "This address takes a WebSocket.")
      end
    end)
  end

  defp still?(link, slug, only) do
    thread = Thread.load(slug)
    thread != nil and Scope.still?(link, thread) and RemotePreview.open?(thread, only)
  end

  defp tab(conn, params, name),
    do:
      with_thread(conn, params, &json(conn, RemoteTabs.json(&1, name, RemoteTabs.seen_by(conn))))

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
