defmodule OnticWeb.Peer.ThreadFilesController do
  @moduledoc """
  What a thread made and changed, for another of the owner's machines
  (ontic.web.threads.req.linked_artifacts, linked_diff), behind the operator key and below
  `GET /peer/v1/operator/threads/:slug`:

    * `/artifacts` lists its artifacts, or with `older` the widgets older sessions showed.
    * `/artifacts/:key` answers what one shows, and `/artifacts/:key/image` (`from`) an image's
      bytes, a piece at a time when asked.
    * `/marks` (`from`, `agents`) answers a page of the turns that the history strip marks.
    * `/shown/:id` (`session`) answers what a chart, a widget or files in its messages show,
      and `/shown/:id/content` (`token`, `from`) a piece of the widget, packed.
    * `/diff` (`scope`, `limit`) lists the changed files of its folder.
    * `/diff/file` (`scope`, `files`, `path`, `limit`) answers the lines of one of them.

  A thread outside the domains the calling machine may see gets 403.
  """
  use OnticWeb, :controller

  alias OnticWeb.Peer.{Piece, Scope}
  alias OnticWeb.ThreadLive.{Marks, Remote, RemoteArtifacts, RemoteDiff, Thread}

  plug :put_thread

  # The turns that the history strip marks (ontic.web.threads.req.turn_marks). An older Ontic
  # does not ask for those of agents.
  def marks(conn, params) do
    thread = conn.assigns.thread
    session = Remote.session(thread, Ontic.Runtime.lookup(thread.key))

    from =
      with "" <> text <- params["from"],
           {from, ""} <- Integer.parse(text),
           do: from,
           else: (_ -> nil)

    json(conn, Marks.page(thread, session, from, 30, reach(conn), params["agents"] == "1"))
  end

  def artifacts(conn, params) do
    thread = conn.assigns.thread

    json(
      conn,
      if(params["older"],
        do: RemoteArtifacts.older_json(thread, reach(conn)),
        else: RemoteArtifacts.list_json(thread, reach(conn))
      )
    )
  end

  def artifact(conn, %{"key" => key}),
    do: answer(conn, RemoteArtifacts.preview_json(conn.assigns.thread, key, reach(conn)))

  def artifact_image(conn, %{"key" => key} = params) do
    case RemoteArtifacts.image(conn.assigns.thread, key, reach(conn)) do
      {:ok, image} ->
        Piece.send_image(conn, params, image)

      {:error, :not_found} ->
        refuse(conn, 404, "The thread has no such image.")
    end
  end

  def shown(conn, %{"id" => id} = params) do
    %{thread: thread, peer_domains: domains} = conn.assigns
    opened? = conn.assigns[:opened] == true
    answer(conn, RemoteArtifacts.shown_json(thread, id, params["session"], domains, opened?))
  end

  # The token was given with the answer above, to who may see this entry of this thread.
  def shown_content(conn, %{"id" => id, "token" => token} = params) do
    case RemoteArtifacts.content(id, token) do
      nil -> refuse(conn, 404, "The thread has no such widget.")
      path -> Piece.send_piece(conn, params, path, "application/gzip")
    end
  end

  def diff(conn, params),
    do: answer(conn, RemoteDiff.files_json(conn.assigns.thread, params, Scope.one(conn)))

  def diff_file(conn, params),
    do: answer(conn, RemoteDiff.lines_json(conn.assigns.thread, params, Scope.one(conn)))

  # The domains of the link, or `{:opened, domain}` in a thread of a project that the owner opened.
  defp reach(conn),
    do: with(only when is_atom(only) <- Scope.reach(conn), do: conn.assigns.peer_domains)

  defp put_thread(%{params: %{"slug" => slug}} = conn, _opts) do
    with %Thread{} = thread <- Thread.load(slug),
         {:domain, true} <- {:domain, Scope.shared?(conn, Thread.domain(thread))} do
      assign(conn, :thread, thread)
    else
      nil ->
        conn |> refuse(404, "No thread is called #{slug} here.") |> halt()

      {:domain, false} ->
        conn |> refuse(403, "This thread is outside the allowed domains.") |> halt()
    end
  end

  defp answer(conn, {:ok, json}), do: json(conn, json)
  defp answer(conn, {:error, words}), do: refuse(conn, 422, words)
  defp answer(conn, nil), do: refuse(conn, 404, "The thread has no such artifact.")

  defp refuse(conn, status, words), do: conn |> put_status(status) |> json(%{error: words})
end
