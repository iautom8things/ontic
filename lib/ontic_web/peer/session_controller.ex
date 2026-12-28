defmodule OnticWeb.Peer.SessionController do
  @moduledoc """
  A session of this machine as another of the owner's machines reads it
  (ontic.web.shell.req.federated_views): `GET /peer/v1/sessions/:id`, its
  record, the thread it belongs to and a page of its turns after `after`,
  each with what was said in it. `said` is `ok`, or why the messages are
  missing: `gone` when the harness no longer holds them, else `unread`.
  The turns then carry only who started each and when. A session of a domain
  the key does not serve reads as one that is not here.
  """
  use OnticWeb, :controller

  import Ecto.Query, only: [from: 2]

  alias Ontic.Repo
  alias Ontic.Sessions.{Session, Turn}
  alias OnticWeb.Peer.{ReadController, Scope}
  alias OnticWeb.SessionLive
  alias OnticWeb.SessionLive.Linked

  @page 25

  def show(conn, %{"id" => id} = params) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Session{} = session <- Repo.get(Session, uuid),
         true <- Scope.shared?(conn, session.domain) do
      focus = ReadController.key_focus(conn.assigns.peer_domains)
      json(conn, session |> record() |> Map.merge(page(session, after_seq(params), focus)))
    else
      _missing_or_outside -> conn |> put_status(404) |> json(%{error: "no session #{id}"})
    end
  end

  defp record(session) do
    %{
      "id" => session.id,
      "kind" => session.kind,
      "harness" => session.harness,
      "model" => session.model,
      "status" => session.status,
      "ticket_ref" => session.ticket_ref,
      "started_at" => session.started_at,
      "ended_at" => session.ended_at
    }
  end

  defp page(session, after_seq, focus) do
    request = if after_seq, do: {:more, after_seq}, else: :first

    case SessionLive.page(session, request, focus) do
      {:ok, %{turns: [_ | _]} = page} ->
        rows = rows(session, from(t in Turn, where: t.seq in ^Enum.map(page.turns, & &1.seq)))
        Linked.json(page, Map.new(rows, &{&1["seq"], &1}), focus)

      {:ok, page} ->
        bare = bare(session, after_seq)
        said = if bare["turns"] == [], do: "ok", else: "unread"
        page |> Linked.json(%{}, focus) |> Map.merge(bare) |> Map.put("said", said)

      {:error, :gone, who} ->
        who |> Linked.who_json() |> Map.merge(bare(session, after_seq)) |> Map.put("said", "gone")

      {:error, _reason, who} ->
        who
        |> Linked.who_json()
        |> Map.merge(bare(session, after_seq))
        |> Map.put("said", "unread")
    end
  end

  # The turns on record, when there are no messages to show with them.
  defp bare(session, after_seq) do
    found =
      rows(
        session,
        from(t in Turn, where: t.seq > ^(after_seq || 0), order_by: t.seq, limit: @page + 1)
      )

    {turns, more} = Enum.split(found, @page)
    %{"turns" => turns, "next" => if(more != [], do: List.last(turns)["seq"])}
  end

  defp rows(session, query) do
    for turn <- Repo.all(from t in query, where: t.session_id == ^session.id) do
      %{
        "seq" => turn.seq,
        "by" => turn.by,
        "started_at" => turn.started_at,
        "ended_at" => turn.ended_at,
        "stop_reason" => turn.stop_reason
      }
    end
  end

  defp after_seq(%{"after" => text}) when is_binary(text) do
    case Integer.parse(text) do
      {n, ""} when n >= 0 -> n
      _other -> nil
    end
  end

  defp after_seq(_params), do: nil
end
