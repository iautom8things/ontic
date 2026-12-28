defmodule OnticWeb.Peer.RowController do
  @moduledoc """
  What the owner does to a thread's row from another machine's sidebar and the thread's own
  acts (`OnticWeb.ThreadLive.Act`) do not cover (ontic.web.shell.req.linked_rows), behind the
  operator key (`OnticWeb.Peer.PeerAuth`): `POST /peer/v1/operator/rows/:slug/:act`, where
  `act` is `pin`, `unpin` or `unread`.

  `GET /peer/v1/operator/rows?count=50` answers the settled and snoozed threads, the `count`
  put away last (`OnticWeb.Peer.PutAway`), at most 500, and `cut` says
  that it lists no more. With `project=garden`, and `domain=work` when the caller knows it, it
  answers those of that project alone, and its `project` says so, which an older Ontic does not.

  A thread outside the calling machine's domains answers 403, and an act it does not know 404.
  """
  use OnticWeb, :controller

  alias Ontic.{Agents, Sessions, Threads}
  alias Ontic.Agents.Presence
  alias OnticWeb.Peer.{PutAway, ReadController, Scope}
  alias OnticWeb.ThreadLive.Thread

  @most 500

  def index(conn, params) do
    focus = ReadController.key_focus(conn.assigns[:peer_domains])
    most = count(params["count"])

    case params["project"] do
      "" <> slug when slug != "" ->
        page = PutAway.page(focus, most, {domain(params["domain"]), slug})
        json(conn, page |> cut(most) |> Map.put("project", slug))

      _none ->
        json(conn, focus |> PutAway.page(most) |> cut(most))
    end
  end

  # At the limit asking for more brings no more.
  defp cut(page, most) do
    more? = Enum.sum(Map.values(page["counts"])) > length(page["rows"])
    Map.put(page, "cut", most == @most and more?)
  end

  defp domain("work"), do: :work
  defp domain("personal"), do: :personal
  defp domain(_other), do: nil

  defp count(text) when is_binary(text) do
    case Integer.parse(text) do
      {n, ""} when n > 0 -> min(n, @most)
      _other -> 50
    end
  end

  defp count(_none), do: 50

  def act(conn, %{"slug" => slug, "act" => act}) do
    case Thread.load(slug) do
      %Thread{kind: :chat} = thread ->
        if Scope.shared?(conn, Thread.domain(thread)),
          do: answer(conn, run(act, thread)),
          else: refuse(conn, 403, "This thread is outside the allowed domains.")

      _none ->
        refuse(conn, 404, "No thread is called #{slug} here.")
    end
  end

  defp run("pin", %Thread{record: nil, agent: agent}), do: Agents.pin(agent)
  defp run("pin", %Thread{record: record}), do: Threads.pin(record)
  defp run("unpin", %Thread{record: nil, agent: agent}), do: Agents.unpin(agent)
  defp run("unpin", %Thread{record: record}), do: Threads.unpin(record)

  defp run("unread", %Thread{record: record, agent: agent}) do
    Sessions.mark_unread(agent, record && record.id)
    key = if record, do: {:thread, record.id}, else: {:chat, agent.id}
    Phoenix.PubSub.broadcast(Ontic.PubSub, Presence.topic(), {:thread_changed, key})
    {:ok, agent}
  end

  defp run(_act, _thread), do: :unknown

  defp answer(conn, {:ok, _done}), do: json(conn, %{outcome: "done"})
  # No words, as a route an older Ontic lacks.
  defp answer(conn, :unknown), do: conn |> put_status(404) |> json(%{})

  defp answer(conn, {:error, :not_tuckable}),
    do: refuse(conn, 422, "This thread cannot be pinned.")

  defp answer(conn, {:error, _reason}),
    do: refuse(conn, 409, "Ontic could not save that. Try again.")

  defp refuse(conn, status, words), do: conn |> put_status(status) |> json(%{error: words})
end
