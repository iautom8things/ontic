defmodule OnticWeb.ThreadLive.RemoteHealth do
  @moduledoc """
  How the session of a linked machine's thread does (ontic.web.threads.req.linked_health), both
  ends of it: how full its context is, whether it runs an older version of its agent, its MCP
  servers as the program last reported them, and the commands of its slash menu.

  The machine that runs the thread sends `json/3` and `commands_json/2` with the page and again
  when one changes. The one the owner looks from draws them with `decode/1` and `commands/1`.
  A word or a number it cannot read is left out.
  """
  alias Ontic.{Agents, Repo}
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Sessions.Session
  alias OnticWeb.Components.ThreadTrustComponents
  alias OnticWeb.ThreadLive.Thread

  @servers_max 100
  @commands_max 500
  @statuses ~w(connected needs_auth failed configured disabled error disconnected)a
  @kinds ~w(builtin skill command)a

  @type health :: %{
          usage: map() | nil,
          running: pos_integer() | nil,
          saved: pos_integer() | nil,
          mcp: map() | nil
        }

  ## The machine that runs the thread

  @doc """
  The health of `thread` with its newest `session`, for a link that serves `only` one domain or
  both for nil. The words of a server's error can name anything here, and a server that is off for
  this agent can be of the other domain, so they go to a link with both domains alone.
  """
  @spec json(Thread.t(), Session.t() | nil, atom()) :: map()
  def json(_thread, nil, _only), do: %{}

  def json(%Thread{} = thread, %Session{} = session, only) do
    context = ThreadTrustComponents.context_usage(session)
    version = saved(thread)
    mcp = if session.status != :ended, do: Rows.mcp_status(session.id)

    %{
      "context" => context && Map.take(context, [:used, :window]),
      "running" => running_version(session, version),
      "saved" => version && version.n,
      "mcp" => mcp && mcp_json(mcp, only)
    }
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
      "timed_out" => mcp[:refresh] == :timed_out
    }
  end

  @doc "The commands of session `id`, else the last ones that the agent of `thread` reported."
  @spec commands_json(Thread.t(), String.t() | nil) :: [map()]
  def commands_json(thread, id) do
    catalog = (id && Rows.commands(id)) || last_commands(thread)

    for command <- Enum.take((catalog && catalog.commands) || [], @commands_max),
        do: Map.take(command, [:name, :description, :hint, :aliases, :kind, :pinned?])
  end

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
      mcp: mcp(json["mcp"])
    }
  end

  def decode(_older), do: nil

  defp usage(%{"used" => used, "window" => window}) when is_integer(used) and is_integer(window),
    do: %{"context_tokens" => used, "context_window" => window}

  defp usage(_none), do: nil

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
      refresh: if(json["timed_out"] == true, do: :timed_out)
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
        aliases: for(alias <- List.wrap(command["aliases"]), is_binary(alias), do: alias),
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
  defp word(word, words), do: Enum.find(words, &(to_string(&1) == word))
end
