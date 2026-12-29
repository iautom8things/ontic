defmodule Ontic.OwnServers.Antigravity do
  @moduledoc """
  What an Antigravity session that loads its own MCP servers may call
  (ontic.runtime.own_servers.antigravity_start). It reads files and starts nothing.

  agy has no switch for one server. It starts those of the owner's settings and plugins, and
  those of the project's folder too, also in a folder nobody trusted. So the gate tells them
  apart, by the names agy gives them: a server of a plugin is `<plugin's folder>_<server>`.

    * One of the owner's settings or plugins is the owner's. A plugin that signs in to an
      account brings a connector, so its servers carry no source.
    * One of the project stays out. agy keeps no approval of a single server, and it asks
      nobody before it starts them.
    * One nobody can place is the owner's with no source, so each call to it asks.

  agy gives a name to the owner's server first, then to the project's, and last to the one
  Ontic brings. So when either has a server called `ontic` or like a mount of the agent, its
  calls would pass for Ontic's, and the own servers stay off.

  agy tells nobody which tools only read, so every tool counts as one that does more.

  Every call asks because of `Ontic.Harness.Antigravity.Hook`, and agy runs a call when that
  hook is gone. `guarded?/1` looks before each turn.
  """
  alias Ontic.Harness.Antigravity.Hook
  alias Ontic.Runtime.Launch

  # The folders agy takes a project's settings from.
  @project ~w(.agents .agent _agents _agent)
  @manifests ~w(plugin.json .antigravity-plugin/plugin.json .gemini-plugin/plugin.json)
  @sign_in ~w(auth.json remote_auth.json)

  @type server :: %{name: String.t(), source: String.t() | nil}
  @type plan :: %{
          on?: boolean(),
          servers: [server()],
          project: [String.t()],
          note: String.t() | nil
        }

  @doc "The plan for a session on agy's `home` in folder `cwd` whose agent mounts `mounts`."
  @spec plan(Path.t(), Path.t(), [String.t()]) :: plan()
  def plan(home, cwd, mounts) do
    with {:ok, own} <- found([Path.join(home, "config")]),
         {:ok, project} <- cwd |> project_folders() |> found(),
         :ok <- free(own ++ project, ["ontic" | mounts]) do
      own = own |> Enum.filter(& &1.on?) |> Enum.map(&Map.take(&1, [:name, :source]))
      project = Enum.map(project, & &1.name) -- Enum.map(own, & &1.name)
      %{on?: true, servers: own, project: Enum.uniq(project), note: note(project)}
    else
      {:off, why} ->
        note = "Your MCP servers stay off in this session: #{why}."
        %{on?: false, servers: [], project: [], note: note}
    end
  end

  defp free(servers, ours) do
    case Enum.find(servers, &(&1.name in ours)) do
      nil ->
        :ok

      %{name: name, path: path} ->
        {:off,
         "#{path} has a server called #{name}, and Antigravity would call it in place of the one " <>
           "Ontic brings. Give it another name"}
    end
  end

  defp note([]), do: nil

  defp note(project) do
    "MCP servers of the project left out, since Antigravity cannot say whether you approved " <>
      "them: #{project |> Enum.uniq() |> Enum.join(", ")}."
  end

  @doc """
  Whether agy still asks Ontic before each MCP call of `launch`: the hook is as Ontic wrote
  it, and no other hooks file switches it off by its name.
  """
  @spec guarded?(Launch.t()) :: boolean()
  def guarded?(%Launch{hook: hook, cwd: cwd}) do
    folders = [Path.join(Ontic.Harness.Antigravity.home(), "config") | project_folders(cwd)]
    files = Enum.flat_map(folders, &[Path.join(&1, "hooks.json") | files(&1, "hooks.json")])
    Hook.intact?(hook) and not Enum.any?(files, &names?(&1, Hook.name(hook)))
  end

  # JSON can spell a name another way, so a file that does and cannot be read counts too.
  defp names?(path, name) do
    case File.read(path) do
      {:ok, text} ->
        case Jason.decode(text) do
          {:ok, %{} = hooks} -> is_map_key(hooks, name)
          _unread -> String.contains?(text, [name, "\\u"])
        end

      {:error, reason} ->
        reason not in [:enoent, :enotdir]
    end
  end

  ## Servers

  defp found(folders) do
    Enum.reduce_while(folders, {:ok, []}, fn folder, {:ok, found} ->
      with {:ok, own} <- servers(Path.join(folder, "mcp_config.json"), "", "user"),
           {:ok, plugins} <- plugins(folder) do
        {:cont, {:ok, found ++ own ++ plugins}}
      else
        {:unreadable, path} -> {:halt, {:off, "Ontic could not read #{path}"}}
      end
    end)
  end

  defp plugins(folder) do
    with {:ok, config} <- json(Path.join(folder, "config.json")) do
      folder
      |> files("mcp_config.json")
      |> Enum.reduce_while({:ok, []}, fn path, {:ok, found} ->
        plugin = Path.dirname(path)
        source = if signs_in?(plugin), do: nil, else: "user"

        case servers(path, Path.basename(plugin) <> "_", source) do
          {:ok, servers} ->
            on? = enabled?(config, plugin)
            {:cont, {:ok, found ++ Enum.map(servers, &%{&1 | on?: &1.on? and on?})}}

          unreadable ->
            {:halt, unreadable}
        end
      end)
    end
  end

  defp signs_in?(plugin), do: Enum.any?(@sign_in, &File.exists?(Path.join(plugin, &1)))

  # The owner's word in config.json counts before what the plugin says of itself.
  defp enabled?(config, plugin) do
    case config["plugins"] do
      %{} = plugins -> plugins[Path.basename(plugin)]
      _none -> nil
    end
    |> case do
      %{"enabled" => enabled?} when is_boolean(enabled?) -> enabled?
      _unsaid -> not Enum.any?(@manifests, &shipped_off?(Path.join(plugin, &1)))
    end
  end

  defp shipped_off?(manifest), do: match?({:ok, %{"disabled" => true}}, json(manifest))

  defp servers(path, prefix, source) do
    with {:ok, file} <- json(path) do
      servers = if is_map(file["mcpServers"]), do: file["mcpServers"], else: %{}

      {:ok,
       for {name, definition} <- servers do
         on? = not match?(%{"disabled" => true}, definition)
         %{name: prefix <> name, source: source, path: path, on?: on?}
       end}
    end
  end

  ## Files

  # The settings folders of `cwd` and of each folder above it, up to its repository.
  defp project_folders(cwd) do
    above =
      cwd
      |> Path.expand()
      |> Stream.iterate(&Path.dirname/1)
      |> Enum.take_while(&(&1 != "/"))

    folders =
      case Enum.find_index(above, &File.exists?(Path.join(&1, ".git"))) do
        nil -> Enum.take(above, 1)
        root -> Enum.take(above, root + 1)
      end

    for folder <- folders, name <- @project, do: Path.join(folder, name)
  end

  # The files called `name` of the plugins in a settings folder.
  defp files(folder, name) do
    plugins = Path.join(folder, "plugins")

    case File.ls(plugins) do
      {:ok, names} -> names |> Enum.sort() |> Enum.map(&Path.join([plugins, &1, name]))
      {:error, _none} -> []
    end
  end

  # agy leaves an empty file behind, and one it does not have is no error.
  defp json(path) do
    with {:ok, text} <- File.read(path),
         {:text, false} <- {:text, String.trim(text) == ""},
         {:ok, %{} = found} <- Jason.decode(text) do
      {:ok, found}
    else
      {:text, true} -> {:ok, %{}}
      {:error, reason} when reason in [:enoent, :enotdir] -> {:ok, %{}}
      _unreadable -> {:unreadable, path}
    end
  end
end
