defmodule OnticWeb.ThreadLive.RemoteHealth do
  @moduledoc """
  How the session of a linked machine's thread does (ontic.web.threads.req.linked_health), both
  ends of it: how full its context is, whether it runs an older version of its agent, its MCP
  servers as the program last reported them, the commands of its slash menu, and what Session
  info says of it: when it started, which one it went on from, its usage and its skills.

  The machine that runs the thread sends `json/3` and `commands_json/2` with the page and again
  when one changes. The one the owner looks from draws them with `decode/1` and `commands/1`.
  A word or a number it cannot read is left out.
  """
  alias Ontic.{Agents, Repo}
  alias Ontic.Projects.Shared
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Runtime.Launch
  alias Ontic.Sessions.{Compactions, Fill, Session}
  alias OnticWeb.{DiffDrawer, ThreadComponents}
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ThreadLive.{Remote, Thread}

  @servers_max 100
  @commands_max 500
  @statuses ~w(connected needs_auth failed configured disabled error disconnected)a
  @kinds ~w(builtin skill command)a
  @usage ~w(input cache_read cache_write output thinking)

  @type health :: %{
          fill: Fill.stored() | nil,
          compactions: Compactions.t() | nil,
          running: pos_integer() | nil,
          saved: pos_integer() | nil,
          mcp: map() | nil,
          worktree: String.t() | nil,
          skills: %{pins: [String.t()], missing: [String.t()]} | nil,
          session: map() | nil
        }

  ## The machine that runs the thread

  @doc """
  The health of `thread` with its newest `session`, for a link that reads by `reach`
  (`t:OnticWeb.Peer.Scope.reach/0`): one domain, both for nil, or an opened thread. The words of a server's error can name anything here, and a server that is off for
  this agent can be of the other domain, so they go to a link with both domains alone. So do the
  skills of an agent, a worktree and an earlier session that the link may not see.
  """
  @spec json(Thread.t(), Session.t() | nil, Scope.reach()) :: map()
  def json(%Thread{} = thread, session, reach) do
    %{
      "worktree" => worktree(thread, session, reach),
      "skills" => skills_json(thread, session, one(reach))
    }
    |> Map.merge(session_json(thread, session, reach))
  end

  defp one({:opened, only}), do: only
  defp one(only), do: only

  # An empty fill says that this Ontic knows of fills, which an older one does not.
  defp session_json(_thread, nil, _reach), do: %{"context" => Fill.json(nil)}

  defp session_json(thread, %Session{} = session, reach) do
    version = saved(thread)
    mcp = if session.status != :ended, do: Rows.mcp_status(session.id)

    %{
      "context" => Fill.json(session),
      "compactions" => compactions_json(thread, session, reach),
      "running" => running_version(session, version),
      "saved" => version && version.n,
      "mcp" => mcp && mcp_json(mcp, one(reach)),
      "session" => %{
        "started_at" => session.started_at,
        "previous" => previous(session, reach),
        "continued" => continued?(session, reach),
        "no_plan" => if(session.plan_tool == false, do: session.binary_version),
        "words" => ThreadComponents.usage_line(session),
        "usage" => session.usage && Map.take(session.usage, @usage)
      }
    }
  end

  # How many there were, for the chip that opens the list. An opened thread sends no Context.
  defp compactions_json(_thread, _session, {:opened, _only}), do: nil

  defp compactions_json(thread, session, only) do
    rows = Remote.compactions(thread, session, only)
    shown = Compactions.json(rows, session.harness, :read)

    %{
      "count" => shown["count"],
      "last_at" => with([newest | _older] <- shown["rows"], do: newest.at, else: (_none -> nil))
    }
  end

  # A link with both domains sees them all, so they are read on the tap alone.
  defp continued?(session, reach),
    do: ThreadComponents.continued?(session) and (reach == nil or counted(session, reach) != nil)

  defp previous(%{handoff_from_id: nil}, _reach), do: nil
  defp previous(%{handoff_from_id: id}, reach), do: if(Scope.session?(reach, id), do: id)

  defp worktree(thread, session, reach) do
    name = ThreadComponents.worktree_name(thread)
    if name && (reach == nil or reads?(thread, reach, DiffDrawer.root(thread, session))), do: name
  end

  defp reads?(_thread, _reach, nil), do: false
  defp reads?(thread, {:opened, only}, root), do: Scope.thread_folder?(thread, only, root)
  defp reads?(_thread, only, root), do: Scope.folder?(only, root)

  # The skills the agent pins, and those of them its program did not load.
  defp skills_json(%Thread{version: %{skills: pins}, agent: %{id: id}} = thread, session, only) do
    if id not in Shared.unnamed(only, [id]) do
      catalog = catalog(thread, session && session.id)

      %{
        "pins" => (pins || []) -- Launch.hidden_skills(),
        "missing" => (catalog && catalog.missing_pinned_skills) || []
      }
    end
  end

  defp skills_json(_thread, _session, _only), do: nil

  @doc """
  The usage of the whole thread up to `session`, for the act `whole_usage` of a link that reads by
  `reach`. Nil when the link may not see each session it counts.
  """
  @spec whole_json(Session.t() | nil, Scope.reach() | :none) :: map() | nil
  def whole_json(nil, _reach), do: nil

  def whole_json(%Session{} = session, reach) do
    with [_ | _] = sessions <- counted(session, reach) do
      %{usage: usage, sessions: count} = Thread.sum_usage(sessions)
      %{"usage" => usage, "sessions" => count}
    end
  end

  defp counted(session, reach) do
    sessions = Thread.usage_chain(session)
    if length(Scope.known(:session, sessions, reach)) == length(sessions), do: sessions
  end

  # Read again each time, since the agent can be saved while a page follows the thread.
  defp saved(%Thread{kind: :chat, agent: %{id: id}}),
    do: with(%{} = agent <- Agents.get(id), do: Agents.current_version(agent))

  defp saved(_thread), do: nil

  @doc "The older version of its agent that a live chat `session` runs, or nil when it runs `saved`."
  @spec running_version(map() | nil, map() | nil) :: pos_integer() | nil
  def running_version(
        %{kind: :chat, status: status, agent_version_id: id, agent_id: agent},
        %{agent_id: agent, n: saved, id: current}
      )
      when status != :ended and id != current do
    case Repo.get(Agents.Version, id) do
      %{n: n, agent_id: ^agent} when n < saved -> n
      _ -> nil
    end
  end

  def running_version(_session, _saved), do: nil

  defp mcp_json(mcp, only) do
    servers =
      for server <- Enum.take(mcp[:servers] || [], @servers_max),
          only == nil or server[:foreign?] != true do
        %{
          "name" => server.name,
          "status" => server[:status],
          "tools" => server[:tools],
          "off" => server[:foreign?] == true,
          "own" => server[:own?] == true,
          "error" => if(only == nil, do: server[:error])
        }
      end

    %{
      "servers" => servers,
      "at" => mcp[:updated_at],
      "error" => if(only == nil, do: mcp[:error]),
      "timed_out" => mcp[:refresh] == :timed_out,
      "desktop" => mcp[:desktop?] == true
    }
  end

  @doc "The commands of session `id`, else the last ones that the agent of `thread` reported."
  @spec commands_json(Thread.t(), String.t() | nil) :: [map()]
  def commands_json(thread, id) do
    catalog = catalog(thread, id)

    for command <- Enum.take((catalog && catalog.commands) || [], @commands_max),
        do: Map.take(command, [:name, :description, :hint, :aliases, :kind, :pinned?])
  end

  defp catalog(thread, id), do: (id && Rows.commands(id)) || last_commands(thread)

  defp last_commands(%{agent: %{id: id}}), do: Rows.last_commands(id)
  defp last_commands(_thread), do: nil

  ## The machine the owner looks from

  @doc "What another machine sent as the health of a session, or nil from an older Ontic."
  @spec decode(term()) :: health() | nil
  def decode(%{} = json) do
    %{
      fill: Fill.decode(json["context"]),
      compactions: Compactions.decode(json["compactions"]),
      running: count(json["running"]),
      saved: count(json["saved"]),
      mcp: mcp(json["mcp"]),
      worktree: text(json["worktree"]),
      skills: skills(json["skills"]),
      session: session(json["session"])
    }
  end

  def decode(_older), do: nil

  defp skills(%{"pins" => pins} = json),
    do: %{pins: texts(pins), missing: texts(json["missing"])}

  defp skills(_none), do: nil

  defp session(%{"words" => "" <> _ = words} = json) do
    %{
      started_at: time(json["started_at"]),
      previous: text(json["previous"]),
      continued?: json["continued"] == true,
      no_plan: text(json["no_plan"]),
      words: words,
      usage: numbers(json["usage"])
    }
  end

  defp session(_none), do: nil

  @doc "The whole thread's usage another machine counted, or nil."
  @spec whole(term()) :: %{usage: map(), sessions: pos_integer()} | nil
  def whole(%{"usage" => %{} = usage, "sessions" => sessions})
      when is_integer(sessions) and sessions > 0,
      do: %{usage: numbers(usage), sessions: sessions}

  def whole(_none), do: nil

  defp numbers(%{} = usage),
    do:
      for({key, n} <- usage, key in ["cost_usd" | @usage], is_number(n), into: %{}, do: {key, n})

  defp numbers(_none), do: %{}

  defp mcp(%{"servers" => servers} = json) when is_list(servers) do
    servers =
      for %{"name" => name} = server <- servers, is_binary(name) do
        %{
          name: name,
          status: word(server["status"], @statuses),
          tools: count(server["tools"]),
          foreign?: server["off"] == true,
          own?: server["own"] == true,
          error: text(server["error"])
        }
      end

    %{
      servers: servers,
      error: text(json["error"]),
      refresh: if(json["timed_out"] == true, do: :timed_out),
      desktop?: json["desktop"] == true
    }
  end

  defp mcp(_none), do: nil

  @doc "The commands another machine sent, as `OnticWeb.ThreadLive.slash_options/2` takes them."
  @spec commands(term()) :: [map()]
  def commands(commands) when is_list(commands) do
    for %{"name" => name} = command <- commands, is_binary(name) do
      %{
        name: name,
        description: text(command["description"]) || "",
        hint: text(command["hint"]),
        aliases: texts(command["aliases"]),
        kind: word(command["kind"], @kinds) || :command,
        pinned?: command["pinned?"] == true
      }
    end
  end

  def commands(_none), do: []

  defp count(n) when is_integer(n) and n >= 0, do: n
  defp count(_none), do: nil
  defp text("" <> _ = text), do: text
  defp text(_none), do: nil
  defp texts(words), do: for(word <- List.wrap(words), is_binary(word), do: word)

  defp time("" <> _ = at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} -> at
      _error -> nil
    end
  end

  defp time(_none), do: nil
  defp word(word, words), do: Enum.find(words, &(to_string(&1) == word))
end
