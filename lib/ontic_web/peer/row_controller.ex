defmodule OnticWeb.Peer.RowController do
  @moduledoc """
  What the owner does to a thread's row from another machine's sidebar and the thread's own
  acts (`OnticWeb.ThreadLive.Act`) do not cover (ontic.web.shell.req.linked_rows), behind the
  operator key (`OnticWeb.Peer.PeerAuth`): `POST /peer/v1/operator/rows/:slug/:act`, where
  `act` is `pin`, `unpin` or `unread`. A worker's row takes the first two. `pin` takes an `at`,
  the time an unpin took away, for its Undo.

  `GET /peer/v1/operator/rows?count=50` answers the settled and snoozed threads, the `count`
  put away last (`OnticWeb.Peer.PutAway`), at most 500, and `cut` says
  that it lists no more. With `project=garden`, and `domain=work` when the caller knows it, it
  answers those of that project alone, and its `project` says so, which an older Ontic does not.

  A thread outside the calling machine's domains answers 403, and an act it does not know 404.
  """
  use OnticWeb, :controller

  alias Ontic.{Agents, Sessions, Threads, Workers}
  alias Ontic.Agents.Presence
  alias Ontic.Workers.Worker
  alias OnticWeb.Peer.{PutAway, ReadController, Scope}
  alias OnticWeb.ThreadLive.Thread

  @most 500

  def index(conn, params) do
    focus =
      with only when not is_tuple(only) <- Scope.wide_reach(conn),
           do: ReadController.key_focus(conn.assigns[:peer_domains])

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

  def act(conn, %{"slug" => slug, "act" => act} = body) do
    case Thread.load(slug) do
      %Thread{kind: :chat} = thread ->
        if Scope.shared?(conn, Thread.domain(thread)),
          do: answer(conn, run(act, thread, body)),
          else: refuse(conn, 403, "This thread is outside the allowed domains.")

      %Thread{kind: :worker, slug: ref} = thread when act in ~w(pin unpin) ->
        worker = Workers.get(ref)
        domain = if thread.project, do: thread.project.domain, else: worker.domain

        if Scope.shared?(conn, domain),
          do: answer(conn, run(act, worker, body)),
          else: refuse(conn, 403, "This worker is outside the allowed domains.")

      _none ->
        refuse(conn, 404, "No thread is called #{slug} here.")
    end
  end

  defp run("pin", %Worker{ticket_ref: ref}, body), do: Workers.pin(ref, pinned_at(body))
  defp run("unpin", %Worker{ticket_ref: ref}, _body), do: Workers.unpin(ref)

  defp run("pin", %Thread{record: nil, agent: agent}, body),
    do: Agents.pin(agent, :owner, pinned_at(body))

  defp run("pin", %Thread{record: record}, body), do: Threads.pin(record, pinned_at(body))
  defp run("unpin", %Thread{record: nil, agent: agent}, _body), do: Agents.unpin(agent)
  defp run("unpin", %Thread{record: record}, _body), do: Threads.unpin(record)

  defp run("unread", %Thread{record: record, agent: agent}, _body) do
    Sessions.mark_unread(agent, record && record.id)
    key = if record, do: {:thread, record.id}, else: {:chat, agent.id}
    Phoenix.PubSub.broadcast(Ontic.PubSub, Presence.topic(), {:thread_changed, key})
    {:ok, agent}
  end

  defp run(_act, _thread, _body), do: :unknown

  # The time an unpin took away, which its Undo brings back. Never one still ahead.
  defp pinned_at(%{"at" => text}) when is_binary(text) do
    with {:ok, at, _offset} <- DateTime.from_iso8601(text),
         :lt <- DateTime.compare(at, DateTime.utc_now()),
         do: DateTime.add(at, 0, :microsecond),
         else: (_bad_or_ahead -> nil)
  end

  defp pinned_at(_body), do: nil

  defp answer(conn, {:ok, _done}), do: json(conn, %{outcome: "done"})
  # No words, as a route an older Ontic lacks.
  defp answer(conn, :unknown), do: conn |> put_status(404) |> json(%{})

  defp answer(conn, {:error, :not_tuckable}),
    do: refuse(conn, 422, "This thread cannot be pinned.")

  defp answer(conn, {:error, _reason}),
    do: refuse(conn, 409, "Ontic could not save that. Try again.")

  defp refuse(conn, status, words), do: conn |> put_status(status) |> json(%{error: words})
end
