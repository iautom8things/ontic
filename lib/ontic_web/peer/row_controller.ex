defmodule OnticWeb.Peer.RowController do
  @moduledoc """
  What the owner does to a thread's row from another machine's sidebar and the thread's own
  acts (`OnticWeb.ThreadLive.Act`) do not cover (ontic.web.shell.req.linked_rows), behind the
  operator key (`OnticWeb.Peer.PeerAuth`): `POST /peer/v1/operator/rows/:slug/:act`, where
  `act` is `pin`, `unpin` or `unread`.

  A thread outside the calling machine's domains answers 403, and an act it does not know 404.
  """
  use OnticWeb, :controller

  alias Ontic.{Agents, Sessions, Threads}
  alias Ontic.Agents.Presence
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ThreadLive.Thread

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
