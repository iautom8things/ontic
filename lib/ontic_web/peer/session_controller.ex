defmodule OnticWeb.Peer.SessionController do
  @moduledoc """
  A session of this machine as another of the owner's machines reads it
  (ontic.web.shell.req.linked_session): `GET /peer/v1/sessions/:id`, its
  record, the thread it belongs to and a page of its turns, each with what was said in it: the
  newest with `at=latest`, those before `before`, those around `turn`, those after `after`,
  else the first. `before` and `next` say where the pages beside it start. `said` is `ok`, or why the messages are
  missing: `gone` when the harness no longer holds them, else `unread`.
  The turns then carry only who started each and when. A session of a domain
  the key does not serve reads as one that is not here.
  """
  use OnticWeb, :controller

  import Ecto.Query, only: [from: 2]

  alias Ontic.Repo
  alias Ontic.Sessions.{Session, Turn}
  alias OnticWeb.Peer.{ReadController, Scope}
  alias OnticWeb.{SessionComponents, SessionLive}
  alias OnticWeb.SessionLive.Linked

  def show(conn, %{"id" => id} = params) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Session{} = session <- Repo.get(Session, uuid),
         true <- Scope.shared?(conn, session.domain) do
      focus = ReadController.key_focus(conn.assigns.peer_domains)
      {who, page} = page(session, request(params), focus)

      json(
        conn,
        session
        |> record()
        |> Map.merge(Linked.who_json(who))
        |> Map.merge(kin(conn, session, who))
        |> Map.merge(page)
      )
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
      "ended_at" => session.ended_at,
      "end_reason" => session.end_reason,
      "effort" => session.effort,
      "usage" => session.usage
    }
  end

  # The sessions before and after this one and the thread a helper answers, each only when
  # the link may see it.
  defp kin(conn, session, who) do
    see = fn
      # The route asked about this session alone, so each of the others is asked by itself.
      %Session{} = other ->
        if Scope.session?(conn, other.id) and Scope.shared?(conn, other.domain), do: other

      nil ->
        nil
    end

    asked = session.kind == :helper && session.parent_session_id
    earlier = see.(who.earlier)
    later = see.(who.later)

    %{
      "earlier" => earlier && earlier.id,
      "later" =>
        later && %{"id" => later.id, "how" => SessionComponents.recovery(session, later)},
      "asker" => if(asked && see.(Repo.get(Session, asked)), do: Linked.asker_json(who.asker))
    }
  end

  defp page(session, request, focus) do
    case SessionLive.page(session, request, focus) do
      {:ok, %{turns: [_ | _]} = page} ->
        rows = rows(session, from(t in Turn, where: t.seq in ^Enum.map(page.turns, & &1.seq)))
        {page.who, Linked.json(page, Map.new(rows, &{&1["seq"], &1}), focus)}

      {:ok, page} ->
        bare = bare(session, request)
        {page.who, Map.put(bare, "said", if(bare["turns"] == [], do: "ok", else: "unread"))}

      {:error, :gone, who} ->
        {who, session |> bare(request) |> Map.put("said", "gone")}

      {:error, _reason, who} ->
        {who, session |> bare(request) |> Map.put("said", "unread")}
    end
  end

  # The turns on record, when there are no messages to show with them.
  defp bare(session, request) do
    bounds = from(t in Turn, where: t.session_id == ^session.id, select: {min(t.seq), max(t.seq)})

    case Repo.one(bounds) do
      {nil, nil} ->
        %{"turns" => [], "before" => nil, "next" => nil}

      {min, max} ->
        {first, last, _mode} = SessionLive.window(%{first: min, last: max}, request)

        %{
          "turns" =>
            rows(
              session,
              from(t in Turn, where: t.seq >= ^first and t.seq <= ^last, order_by: t.seq)
            ),
          "before" => if(first > min, do: first),
          "next" => if(last < max, do: last)
        }
    end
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

  defp request(%{"at" => "latest"}), do: :latest
  defp request(%{"before" => text}), do: request(:earlier, text)
  defp request(%{"turn" => text}), do: request(:jump, text)
  defp request(%{"after" => text}), do: request(:more, text)
  defp request(_params), do: :first

  defp request(way, text) when is_binary(text) do
    case Integer.parse(text) do
      {n, ""} when n >= 0 -> {way, n}
      _other -> :first
    end
  end

  defp request(_way, _none), do: :first
end
