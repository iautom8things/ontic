defmodule OnticWeb.Peer.ChildController do
  @moduledoc """
  Send in a new thread on this machine's thread, from another of the owner's machines
  (ontic.web.threads.req.linked_new_thread), behind the operator key.

    * `POST /peer/v1/operator/threads/:slug/children` opens a thread under it with `text`,
      `message_id` and the `attachments` the thread took before, named after `title`.
    * `GET /peer/v1/operator/threads/:slug/children/:message_id` answers the thread that
      message opened.

  Both answer its `slug` and `title`. A thread outside the domains the calling machine may see
  gets 403. For a thread of a project that is only shared it takes a link that gets all of the
  project, and the new one runs on a login of the link's domain (ontic.access.req.shared_project).
  """
  use OnticWeb, :controller

  alias Ontic.{Attachments, Runtime}
  alias Ontic.Threads.Child
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ThreadLive.{NewChild, Remote, Thread}

  plug :put_thread

  def create(conn, params) do
    thread = conn.assigns.thread
    scope = Thread.image_scope(thread, Runtime.lookup(thread.key))
    files = Attachments.taken(params["attachments"], scope)
    {text, mid} = {params["text"] || "", params["message_id"]}

    cond do
      NewChild.offer(thread) == nil ->
        refuse(conn, 422, "No new thread opens from this one.")

      not (is_binary(text) and is_binary(mid) and mid != "") or
          (String.trim(text) == "" and files == []) ->
        refuse(conn, 422, "Write a message first.")

      length(files) != length(List.wrap(params["attachments"])) ->
        refuse(conn, 422, "An attachment is not there any more. Remove it and attach it again.")

      true ->
        title = if is_binary(params["title"]), do: params["title"], else: text

        link = if conn.assigns[:opened], do: Scope.one(conn)

        case NewChild.open(thread, mid, title, text, files, link) do
          {:ok, child} -> answer(conn, child)
          {:error, words} -> refuse(conn, 422, Remote.told(words, thread, Scope.one(conn)))
        end
    end
  end

  def show(conn, %{"message_id" => mid}) do
    child = Child.of(mid)

    if child && from?(child, conn.assigns.thread),
      do: answer(conn, child),
      else: refuse(conn, 404, "No thread was opened with this message.")
  end

  defp from?(child, %Thread{record: %{id: id}}), do: child.parent_thread_id == id
  defp from?(child, %Thread{agent: %{id: id}}), do: child.opener == "chat:" <> id
  defp from?(_child, _thread), do: false

  defp answer(conn, child), do: json(conn, %{slug: child.id, title: child.title})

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

  defp refuse(conn, status, words), do: conn |> put_status(status) |> json(%{error: words})
end
