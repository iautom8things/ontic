defmodule OnticWeb.LinkedSessions do
  @moduledoc """
  The sessions of linked machines on /sessions (ontic.web.shell.req.linked_sessions).

  `OnticWeb.Peer.SessionController` answers with `answer/2`, a page of the list there for the same
  filters, and `read/3` asks it from the other side. What comes back has the shape
  `OnticWeb.SessionsLive` gives its own rows, with the machine's name as `instance` and an id that
  names the machine too, so the same component draws both. Only what a row shows crosses.
  """
  import Ecto.Query, only: [from: 2]
  import OnticWeb.LinkedAsk, only: [struct_of: 3]

  alias Ontic.Agents
  alias Ontic.Agents.Agent
  alias Ontic.Domains
  alias Ontic.Fleet.Remote
  alias Ontic.Projects.Shared
  alias Ontic.Repo
  alias Ontic.Sessions.Session
  alias OnticWeb.{LinkedAsk, SessionComponents, SessionsLive}
  alias OnticWeb.Peer.Scope

  @path "/peer/v1/operator/sessions"
  @what "sessions"
  @filters ~w(agent harness why kind)

  @session ~w(kind ticket_ref harness title model effort profile domain mode status started_at
              inserted_at ended_at end_reason)a

  # A link with one domain can leave out most of a page, so it reads on for a full one, and
  # stops after these many reads: the asking page then asks again.
  @full 30
  @reads 5
  @salt "linked sessions cursor"

  ## The machine that answers

  @doc """
  A page of the sessions here for the link of `conn`, and the cursor of the next one. The focus
  goes by the login a session ran on, so for a link with one domain `shared/2` alone decides.
  """
  @spec answer(Plug.Conn.t(), map()) :: map()
  def answer(conn, params) do
    filters = for key <- @filters, into: %{}, do: {key, text(params[key]) || ""}

    case {Scope.one(conn), focus(params["focus"])} do
      {only, focus} when only != nil and focus not in [nil, only] ->
        %{"sessions" => [], "cursor" => nil}

      {only, focus} ->
        filters = Map.put(filters, :focus, if(only, do: nil, else: focus))

        {rows, cursor} =
          if closed?(only, filters["agent"]),
            do: {[], nil},
            else: rows(conn, filters, cursor(params["cursor"]), @reads)

        unnamed = Shared.unnamed(only, agents(rows))
        sessions = for row <- rows, do: row |> known(only, unnamed) |> json()
        %{"sessions" => sessions, "cursor" => cursor && cursor_json(cursor)}
    end
  end

  # Its rows have no name for this link, and asking for them by it would say whose they are.
  defp closed?(only, slug) do
    agent = only && slug != "" && Agents.get(slug)
    is_map(agent) and agent.id in Shared.unnamed(only, [agent.id])
  end

  defp agents(rows),
    do: for(row <- rows, %{id: id} <- [row.agent, row.parent], do: id)

  # An agent whose own project the link may not see can run a session that it sees, and so can a
  # login of the other domain. Neither has its name there.
  defp known(%{session: session} = row, only, unnamed) do
    session =
      if Domains.shown?(only, {session.harness, session.profile}),
        do: session,
        else: %{session | profile: nil, domain: nil}

    row = %{row | session: session, parent: named(row.parent, unnamed)}

    case named(row.agent, unnamed) do
      %{slug: nil} = agent -> %{row | agent: agent, version: nil}
      _known -> row
    end
  end

  defp named(%{id: id} = agent, unnamed) do
    if id in unnamed, do: %{agent | name: "Another agent", slug: nil}, else: agent
  end

  defp named(nil, _unnamed), do: nil

  defp rows(conn, filters, cursor, reads, before \\ []) do
    {found, next} = SessionsLive.page(filters, cursor)
    rows = before ++ shared(conn, found)

    if length(rows) < @full and next != nil and reads > 1,
      do: rows(conn, filters, next, reads - 1, rows),
      else: {rows, next}
  end

  # The domain rule goes by project, thread and worker, which a row does not hold. What came after
  # a session counts as well.
  defp shared(conn, rows) do
    ids = Enum.flat_map(rows, &[&1.id | List.wrap(&1.next && &1.next.id)])
    sessions = Repo.all(from s in Session, where: s.id in ^ids)
    seen = conn |> Scope.sessions(sessions) |> MapSet.new(& &1.id)

    for row <- rows, row.id in seen do
      if row.next && row.next.id in seen, do: row, else: %{row | next: nil}
    end
  end

  defp json(row) do
    %{
      "id" => row.id,
      "session" => Map.take(row.session, @session),
      "usage" => row.session.usage,
      "agent" => row.agent && Map.take(row.agent, [:slug, :name, :kind]),
      "version" => row.version,
      "title" => row.title,
      "parent" => row.parent && row.parent.name,
      "mark" => mark_json(Ontic.Agents.Icon.mark_for(row.pick || row.agent || row.session)),
      "after" => SessionComponents.recovery(row.session, row.next)
    }
  end

  defp mark_json(%{shape: shape, hue: hue}), do: %{"shape" => shape, "hue" => hue}
  defp mark_json(_tile), do: nil

  defp focus(name), do: Enum.find([:work, :personal], &(to_string(&1) == name))

  # The place in the list: the start and the record's time of the last row, and which rows with
  # that same time the page had already. That row can be one the link may not see, so the other
  # machine cannot open it.
  defp cursor_json(cursor), do: Phoenix.Token.encrypt(OnticWeb.Endpoint, @salt, cursor)

  defp cursor(text) when is_binary(text) do
    case Phoenix.Token.decrypt(OnticWeb.Endpoint, @salt, text, max_age: :infinity) do
      {:ok, cursor} -> cursor
      {:error, _unreadable} -> nil
    end
  end

  defp cursor(_none), do: nil

  ## The machine the owner looks from

  @doc "Every linked machine, with nil when it can list its sessions here now, else why not."
  @spec machines() :: [{String.t(), String.t() | nil}]
  def machines, do: LinkedAsk.machines("sessions", @what, @what)

  @doc """
  A page of the machine `name` for the filters of the page and its domain focus, after
  `cursor`, as rows and the next cursor. A machine that refused shows nothing any more.
  """
  @spec read(String.t(), map(), String.t() | nil) ::
          {:ok, {[map()], String.t() | nil}} | {:refused, String.t()} | {:error, String.t()}
  def read(name, filters, cursor \\ nil) do
    params =
      for {key, value} <- Map.take(filters, [:focus | @filters]),
          value not in ["", nil, :all],
          do: {key, value}

    case LinkedAsk.get(name, @path, if(cursor, do: [{:cursor, cursor} | params], else: params)) do
      {:ok, body} ->
        rows = for json <- List.wrap(body["sessions"]), row <- row(name, json), do: row
        {:ok, {rows, text(body["cursor"])}}

      {:error, {:refused, why}} ->
        {:refused, why}

      {:error, why} ->
        {:error, LinkedAsk.unread(name, why, @what)}
    end
  end

  defp row(name, %{"id" => "" <> _ = id, "session" => %{} = json} = sent) do
    session = struct_of(%Session{id: id}, json, @session)

    # A kind or a harness of a newer Ontic has no words here.
    if session.kind && session.harness && session.inserted_at do
      [
        %{
          id: Remote.key(name, id),
          instance: name,
          path: "/instances/#{URI.encode(name)}/sessions/#{id}",
          session: %{session | usage: usage(sent["usage"])},
          agent: agent(sent["agent"]),
          version: if(is_integer(sent["version"]), do: sent["version"]),
          title: text(sent["title"]),
          parent: if(parent = text(sent["parent"]), do: %{name: parent}),
          pick: Remote.mark_of(sent["mark"]),
          next: nil,
          after: if(sent["after"] in ["Resumed", "Handed off"], do: sent["after"])
        }
      ]
    else
      []
    end
  end

  defp row(_name, _not_whole), do: []

  defp agent(%{"name" => "" <> _ = name} = json),
    do: struct_of(%Agent{name: name}, json, [:slug, :kind])

  defp agent(_none), do: nil

  defp usage(%{} = usage), do: usage
  defp usage(_none), do: nil

  defp text("" <> _ = text) when text != "", do: text
  defp text(_none), do: nil
end
