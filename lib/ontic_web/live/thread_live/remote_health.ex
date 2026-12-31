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
  alias Ontic.Sessions.Session
  alias OnticWeb.Components.ThreadTrustComponents
  alias OnticWeb.{DiffDrawer, ThreadComponents}
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ThreadLive.Thread

  @servers_max 100
  @commands_max 500
  @statuses ~w(connected needs_auth failed configured disabled error disconnected)a
  @kinds ~w(builtin skill command)a
  @usage ~w(input cache_read cache_write output)

  @type health :: %{
          usage: map() | nil,
          running: pos_integer() | nil,
          saved: pos_integer() | nil,
          mcp: map() | nil,
          worktree: String.t() | nil,
          skills: %{pins: [String.t()], missing: [String.t()]} | nil,
          session: map() | nil
        }

  ## The machine that runs the thread

  @doc """
  The health of `thread` with its newest `session`, for a link that serves `only` one domain or
  both for nil. The words of a server's error can name anything here, and a server that is off for
  this agent can be of the other domain, so they go to a link with both domains alone. So do the
  skills of an agent, a worktree and an earlier session that the link may not see.
  """
  @spec json(Thread.t(), Session.t() | nil, atom()) :: map()
  def json(%Thread{} = thread, session, only) do
    %{
      "worktree" => worktree(thread, session, only),
      "skills" => skills_json(thread, session, only)
    }
    |> Map.merge(session_json(thread, session, only))
  end

  defp session_json(_thread, nil, _only), do: %{}

  defp session_json(thread, %Session{} = session, only) do
    context = ThreadTrustComponents.context_usage(session)
    version = saved(thread)

    %{
      "context" => context && Map.take(context, [:used, :window]),
      "running" => running_version(session, version),
      "saved" => version && version.n,
      "mcp" => servers_json(session, only),
      "session" => %{
        "started_at" => session.started_at,
        "previous" => previous(session, only),
        "continued" => continued?(session, only),
        "no_plan" => if(session.plan_tool == false, do: session.binary_version),
        "words" => ThreadComponents.usage_line(session),
        "usage" => session.usage && Map.take(session.usage, @usage)
      }
    }
  end

  # A link with both domains sees them all, so they are read on the tap alone.
  defp continued?(session, only),
    do: ThreadComponents.continued?(session) and (only == nil or counted(session, only) != nil)

  defp previous(%{handoff_from_id: nil}, _only), do: nil
  defp previous(%{handoff_from_id: id}, only), do: if(Scope.session?(only, id), do: id)

  defp worktree(thread, session, only) do
    name = ThreadComponents.worktree_name(thread)
    if name && (only == nil or reads?(only, DiffDrawer.root(thread, session))), do: name
  end

  defp reads?(only, root), do: root != nil and Scope.folder?(only, root)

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
  The usage of the whole thread up to `session`, for the act `whole_usage` of a link that serves
  `only` one domain or both for nil. Nil when the link may not see each session it counts.
  """
  @spec whole_json(Session.t() | nil, atom()) :: map() | nil
  def whole_json(nil, _only), do: nil

  def whole_json(%Session{} = session, only) do
    with [_ | _] = sessions <- counted(session, only) do
      %{usage: usage, sessions: count} = Thread.sum_usage(sessions)
      %{"usage" => usage, "sessions" => count}
    end
  end

  defp counted(session, only) do
    sessions = Thread.usage_chain(session)
    seen? = only == nil or length(Scope.of_domain(sessions, only)) == length(sessions)
    if seen?, do: sessions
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

  @doc "What a session that runs last said of its MCP servers, or nil."
  @spec servers_json(Session.t(), atom() | nil) :: map() | nil
  def servers_json(%Session{status: :ended}, _only), do: nil

  def servers_json(session, only) do
    if mcp = Rows.mcp_status(session.id), do: mcp_json(mcp, only)
  end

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
      "timed_out" => mcp[:refresh] == :timed_out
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
      usage: usage(json["context"]),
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

  defp usage(%{"used" => used, "window" => window}) when is_integer(used) and is_integer(window),
    do: %{"context_tokens" => used, "context_window" => window}

  defp usage(_none), do: nil

  @doc "The servers of `servers_json/2` as `OnticWeb.SessionComponents.mcp_servers/1` takes them."
  @spec mcp(term()) :: map() | nil
  def mcp(%{"servers" => servers} = json) when is_list(servers) do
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
      refresh: if(json["timed_out"] == true, do: :timed_out)
    }
  end

  def mcp(_none), do: nil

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
