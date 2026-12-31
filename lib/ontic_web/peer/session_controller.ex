defmodule OnticWeb.Peer.SessionController do
  @moduledoc """
  A session of this machine as another of the owner's machines reads it
  (ontic.web.shell.req.linked_session): `GET /peer/v1/sessions/:id`, its
  record, the thread it belongs to and a page of its turns, each with what was said in it: the
  newest with `at=latest`, those before `before`, those around `turn`, those after `after`,
  else the first. `before` and `next` say where the pages beside it start, and `way` how the
  session goes on. `POST /peer/v1/operator/sessions/:id/continue` starts it again as Resume and
  the composer of its page here do, and answers the thread that takes the message. `said` is `ok`, or why the messages are
  missing: `gone` when the harness no longer holds them, `none` when it has none yet, else `unread`.
  One that runs has `live` and its MCP servers, and
  `POST /peer/v1/operator/sessions/:id/servers` asks its harness for them again.
  The turns then carry only who started each and when. A session of a domain
  the key does not serve reads as one that is not here.
  """
  use OnticWeb, :controller

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Domains, Repo, Runtime}
  alias Ontic.Projects.Shared
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Sessions.{Session, Turn}
  alias OnticWeb.Peer.{ReadController, Scope}
  alias OnticWeb.{LinkedSessions, SessionComponents, SessionLive}
  alias OnticWeb.SessionLive.Linked
  alias OnticWeb.ThreadLive.RemoteHealth

  @unnamed "Another agent"

  def show(conn, %{"id" => id} = params) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Session{} = session <- Repo.get(Session, uuid),
         true <- Scope.shared?(conn, session.domain) do
      focus = ReadController.key_focus(conn.assigns.peer_domains)
      {who, page} = page(session, request(params), focus)
      who = unnamed(conn, session, who)
      kin = kin(conn, session, who)

      json(
        conn,
        session
        |> record(Scope.one(conn))
        |> Map.merge(servers(session, Scope.one(conn)))
        |> Map.merge(Linked.who_json(who))
        |> Map.merge(kin)
        |> Map.merge(asked_by(page, who.asker, kin["asker"]))
      )
    else
      _missing_or_outside -> conn |> put_status(404) |> json(%{error: "no session #{id}"})
    end
  end

  @doc "A page of the sessions here (`OnticWeb.LinkedSessions.answer/2`)."
  def index(conn, params), do: json(conn, LinkedSessions.answer(conn, params))

  @doc "Asks the harness of a session that runs what its MCP servers do now. The page reads the report."
  def refresh_servers(conn, %{"id" => id}) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Session{status: status} = session when status != :ended <- Repo.get(Session, uuid),
         true <- Scope.shared?(conn, session.domain) do
      :ok = Runtime.Session.refresh_mcp(session.id)
      json(conn, %{"asked" => true})
    else
      _missing_or_outside -> conn |> put_status(404) |> json(%{error: "no session #{id}"})
    end
  end

  # What a session that runs last said of its MCP servers.
  defp servers(session, only) do
    if session.status != :ended and Rows.get(session.id) != nil,
      do: %{"live" => true, "mcp" => RemoteHealth.servers_json(session, only)},
      else: %{}
  end

  @doc "Starts the session again and answers its thread, or 409 with the reason."
  def continue(conn, %{"id" => id}) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Session{} = session <- Repo.get(Session, uuid),
         true <- Scope.shared?(conn, session.domain),
         false <- closed_chat?(session, closed(conn, session)) do
      case SessionLive.go_on(session) do
        {:ok, path} -> json(conn, %{"thread" => Linked.slug(path)})
        {:error, words} -> conn |> put_status(409) |> json(%{error: hidden(conn, session, words)})
      end
    else
      _missing_or_outside -> conn |> put_status(404) |> json(%{error: "no session #{id}"})
    end
  end

  # A login that the link may not use has no name there.
  defp record(session, only) do
    session =
      if Domains.shown?(only, {session.harness, session.profile}),
        do: session,
        else: %{session | profile: nil, domain: nil}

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
      "profile" => session.profile,
      "domain" => session.domain,
      "usage" => session.usage
    }
  end

  # An agent whose own project the link may not see can run a session that it sees. It has no name
  # there, and its own chat stays closed to the link.
  defp unnamed(conn, session, who) do
    if agent = closed(conn, session) do
      chat? = closed_chat?(session, agent)

      Map.merge(who, %{
        name: if(who.name == agent.name, do: @unnamed, else: who.name),
        path: if(chat?, do: nil, else: who.path),
        way: if(chat?, do: nil, else: Map.update!(who.way, :line, &hidden(&1, agent))),
        agent: nil,
        version: nil
      })
    else
      who
    end
  end

  # The agent of `session` when the link may not know its name.
  defp closed(_conn, %Session{agent_id: nil}), do: nil

  defp closed(conn, %Session{agent_id: id}) do
    if id in Shared.unnamed(Scope.one(conn), [id]), do: Agents.get(id)
  end

  defp closed_chat?(session, agent),
    do: agent != nil and session.kind == :chat and session.thread_id == nil

  defp hidden(conn, session, words), do: hidden(words, closed(conn, session))

  defp hidden(words, agent) when is_binary(words) and is_map(agent),
    do: String.replace(words, agent.name, @unnamed)

  defp hidden(words, _agent), do: words

  # The first turn of a helper names the agent that asked, as `kin/3` may name it.
  defp asked_by(page, %{name: name}, %{"name" => name}), do: page

  defp asked_by(page, %{name: name}, _unnamed) do
    turns =
      for turn <- page["turns"] do
        case turn do
          %{"from" => %{"name" => ^name, "instance" => nil} = from} ->
            %{turn | "from" => %{from | "name" => @unnamed, "helper" => nil}}

          _other ->
            turn
        end
      end

    %{page | "turns" => turns}
  end

  defp asked_by(page, nil, _none), do: page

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

    asker =
      asked && conn |> asker(see.(Repo.get(Session, asked)), who.asker) |> Linked.asker_json()

    earlier = see.(who.earlier)
    later = see.(who.later)

    %{
      "earlier" => earlier && earlier.id,
      "later" =>
        later && %{"id" => later.id, "how" => SessionComponents.recovery(session, later)},
      "asker" => asker || nil,
      "agent" => who.agent && who.agent.name,
      "agent_slug" => who.agent && who.agent.slug,
      "version" => who.version,
      "started_by" => started_by(conn, session, who, asker),
      "way" => who.way && Linked.way_json(who.way, session.kind != :helper or leads?(asker))
    }
  end

  defp leads?(asker), do: is_map(asker) and asker["thread"] != nil

  defp asker(_conn, nil, _asker), do: nil
  defp asker(_conn, _session, nil), do: nil

  defp asker(conn, session, asker) do
    case closed(conn, session) do
      nil -> asker
      agent -> %{asker | name: @unnamed, path: if(!closed_chat?(session, agent), do: asker.path)}
    end
  end

  # The thread that a helper answers and an agent of a third machine may be of a domain that the
  # link does not serve.
  defp started_by(_conn, %Session{kind: :helper}, _who, asker),
    do: if(is_map(asker), do: asker["name"])

  defp started_by(conn, _session, %{from_afar?: true} = who, _asker),
    do: if(Scope.one(conn), do: "An agent", else: who.started_by)

  defp started_by(_conn, _session, who, _asker), do: who.started_by

  defp page(session, request, focus) do
    case SessionLive.page(session, request, focus) do
      {:ok, %{turns: [_ | _]} = page} ->
        rows = rows(session, from(t in Turn, where: t.seq in ^Enum.map(page.turns, & &1.seq)))
        {page.who, Linked.json(page, Map.new(rows, &{&1["seq"], &1}), focus)}

      {:ok, page} ->
        bare = bare(session, request)
        {page.who, Map.put(bare, "said", if(bare["turns"] == [], do: "ok", else: "none"))}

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
