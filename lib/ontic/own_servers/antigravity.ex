defmodule Ontic.OwnServers.Antigravity do
  @moduledoc """
  What an Antigravity session that loads its own MCP servers may call
  (ontic.runtime.own_servers.antigravity_start). It reads files and starts nothing.

  agy has no switch for one server. It starts those of the owner's settings and plugins, and
  those of the project's folder too, also in a folder nobody trusted. So the gate tells them
  apart, by the names agy gives them: a server of a plugin is `<plugin's folder>_<server>`.

    * One of the owner's settings file is local (`Ontic.OwnServers.local?/1`).
    * One of a plugin of the owner's is local when a command starts it, or when every URL it
      gives is http or https on 127.0.0.1, localhost or ::1. One with both a command and a URL
      is not local. Any other URL makes it a connector, which carries no source. So does one
      on the port of mcpd, which passes calls on to outside accounts. One the plugin calls
      slack, jira or mcpd-questions has no source either, nor does a name that two of them have.
    * One of the project stays out. agy keeps no approval of a single server, and it asks
      nobody before it starts them.
    * One with a key such as command or url in another spelling is not local. agy takes it
      in any case, and the last one counts. In env and headers any spelling is a name.
    * One nobody can place is the owner's with no source, so each call to it asks.

  agy gives a name to the owner's server first, then to the project's, and last to the one
  Ontic brings. So a server called `ontic` or like a mount of the agent would get the calls
  and the rights of Ontic's. With the switch on or off, `prepare/1` starts no session whose
  `ontic` is taken and leaves a taken mount out, and `taken/1` looks again before each turn,
  since agy reads the project's servers only then.

  A file that gives a key twice in one object counts as one nobody can read: Ontic and agy
  could each take another of the two.

  agy takes the key "mcpServers" in any case. A server under each spelling counts for
  `taken/1` and as one of the project. A file of the owner's with another spelling than
  "mcpServers" counts as one nobody can read.

  agy tells nobody which tools only read, so every tool counts as one that does more.

  Every call asks because of `Ontic.Harness.Antigravity.Hook`, and agy runs a call when that
  hook is gone. `guarded?/1` looks before each turn.
  """
  alias Jason.OrderedObject
  alias Ontic.Harness.Antigravity.Hook
  alias Ontic.Mcpd.{HTTP, Policy}
  alias Ontic.OwnServers.{Digest, SettingsFile}
  alias Ontic.Runtime.Gate.Normalize
  alias Ontic.Runtime.Launch

  # The folders agy takes a project's settings from.
  @project ~w(.agents .agent _agents _agent)
  @urls ~w(url serverUrl httpUrl)
  @loopback ~w(127.0.0.1 localhost ::1)
  # What agy reads of a server, folded as agy folds a key.
  @keys Map.new(Digest.keys() ++ ["disabled"], &{:string.casefold(&1), &1})
  @manifests ~w(plugin.json .antigravity-plugin/plugin.json .gemini-plugin/plugin.json)

  @type server :: %{name: String.t(), source: String.t() | nil}
  @type plan :: %{
          on?: boolean(),
          servers: [server()],
          project: [String.t()],
          note: String.t() | nil
        }

  @doc "The plan for a session on agy's `home` in folder `cwd`."
  @spec plan(Path.t(), Path.t()) :: plan()
  def plan(home, cwd) do
    with {:ok, own} <- found([Path.join(home, "config")], &exact/1),
         {:ok, project} <- cwd |> project_folders() |> found(&json/1) do
      own =
        own
        |> on()
        |> Enum.map(fn {name, all} -> %{name: name, source: placed(all)} end)

      # Each name once, since `--` takes away only one of two.
      project = (project |> Enum.map(& &1.name) |> Enum.uniq()) -- Enum.map(own, & &1.name)
      %{on?: true, servers: own, project: project, note: note(project)}
    else
      {:unreadable, path} ->
        off("Your MCP servers stay off in this session: Ontic could not read #{path}.")
    end
  end

  defp on(own), do: own |> Enum.filter(& &1.on?) |> Enum.group_by(& &1.name)

  defp placed([%{source: source}]), do: source
  defp placed(_several), do: nil

  @doc """
  How each local server of the owner's is set up (`Ontic.OwnServers.Digest`), by its name
  and source. With a file Ontic cannot read there is none.
  """
  @spec digests(Launch.t()) :: Ontic.OwnServers.Allowances.digests()
  def digests(%Launch{} = launch) do
    case found([Path.join(home(launch), "config")], &exact/1) do
      {:ok, own} ->
        for {name, [%{source: "" <> _ = source, definition: definition}]} <- on(own),
            digest = Digest.of(source, [definition]),
            into: %{},
            do: {{name, source}, digest}

      {:unreadable, _path} ->
        %{}
    end
  end

  defp off(note), do: %{on?: false, servers: [], project: [], note: note}

  @doc """
  `launch` without the mounts whose name another server took, or why it cannot start: with
  `ontic` taken, that server would get the calls Ontic lets through.
  """
  @spec prepare(Launch.t()) :: {:ok, Launch.t()} | {:error, {:refused, String.t()}}
  def prepare(%Launch{own_servers: own} = launch) do
    taken = taken(launch)
    names = Enum.map(taken, & &1.name)

    cond do
      taken == [] ->
        {:ok, launch}

      "ontic" in names ->
        {:error,
         {:refused,
          taken_text(taken) <> " This session did not start. Start it again after that."}}

      true ->
        rest = if match?(%{on?: true}, own), do: " Your own MCP servers stay off too.", else: ""
        out = " So this session runs without #{names |> Enum.uniq() |> Enum.join(", ")}." <> rest

        {:ok,
         %{
           launch
           | mcpd_mounts: launch.mcpd_mounts -- names,
             own_servers: off(taken_text(taken) <> out)
         }}
    end
  end

  @doc "The servers of the owner or the project that took a name `launch` brings, with their file."
  @spec taken(Launch.t()) :: [%{name: String.t(), path: Path.t()}]
  def taken(%Launch{} = launch) do
    ours = ["ontic" | launch.mcpd_mounts]

    for folder <- [Path.join(home(launch), "config") | project_folders(launch.cwd)],
        {path, prefix} <- server_files(folder),
        name <- ours,
        has?(path, prefix, name),
        do: %{name: name, path: path}
  end

  @doc "What the owner reads about `taken/1`."
  @spec taken_text([%{name: String.t(), path: Path.t()}]) :: String.t()
  def taken_text(taken) do
    Enum.map_join(taken, " ", fn %{name: name, path: path} ->
      "#{path} has a server called #{name}, and Antigravity would call it in place of the one " <>
        "Ontic brings. Rename that server in this file."
    end)
  end

  # The gate reads a name with "_" for its odd characters, so names count as it reads them.
  defp has?(path, prefix, name) do
    case object(path) do
      {:ok, %OrderedObject{values: values}} ->
        # Each name counts, also in a file that gives a key twice.
        names =
          for {key, %OrderedObject{values: servers}} <- values,
              servers_key?(key),
              {server, _definition} <- servers,
              do: Normalize.mcp_name(prefix <> server)

        Normalize.mcp_name(name) in names

      :error ->
        String.starts_with?(name, prefix) and
          written?(path, String.replace_prefix(name, prefix, ""))
    end
  end

  # agy also takes JSON with comments. There a quoted name counts, and one spelled another way.
  defp written?(path, name) do
    case File.read(path) do
      {:ok, text} -> String.contains?(text, [~s("#{name}"), "\\u"])
      {:error, _reason} -> false
    end
  end

  # A session in a clean room has a home of its own.
  defp home(%{room: %{}, profile_home: "" <> _ = home}), do: home
  defp home(_launch), do: Ontic.Harness.Antigravity.home()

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
  def guarded?(%Launch{hook: hook} = launch) do
    folders = [Path.join(home(launch), "config") | project_folders(launch.cwd)]

    files =
      Enum.flat_map(folders, fn folder ->
        [
          Path.join(folder, "hooks.json")
          | Enum.map(plugins(folder), &Path.join(&1, "hooks.json"))
        ]
      end)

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

  defp found(folders, read) do
    Enum.reduce_while(folders, {:ok, []}, fn folder, {:ok, found} ->
      case servers(folder, read) do
        {:ok, servers} -> {:cont, {:ok, found ++ servers}}
        unreadable -> {:halt, unreadable}
      end
    end)
  end

  defp servers(folder, read) do
    with {:ok, config} <- json(Path.join(folder, "config.json")) do
      folder
      |> server_files()
      |> Enum.reduce_while({:ok, []}, fn {path, prefix}, {:ok, found} ->
        case read.(path) do
          {:ok, file} -> {:cont, {:ok, found ++ named(file, path, prefix, config)}}
          unreadable -> {:halt, unreadable}
        end
      end)
    end
  end

  # The files that name servers in a settings folder, each with what agy puts before a name.
  defp server_files(folder) do
    [{Path.join(folder, "mcp_config.json"), ""}] ++
      for plugin <- plugins(folder),
          name <- ~w(mcp_config.json mcp.json),
          do: {Path.join(plugin, name), Path.basename(plugin) <> "_"}
  end

  defp named(file, path, prefix, config) do
    enabled? = prefix == "" or enabled?(config, Path.dirname(path))

    for {key, %{} = servers} <- file, servers_key?(key), {name, definition} <- servers do
      on? = enabled? and not match?(%{"disabled" => true}, definition)
      local? = spelled?(definition) and (prefix == "" or plugin_local?(name, definition))
      source = if local?, do: "user"
      %{name: prefix <> name, source: source, on?: on?, definition: definition}
    end
  end

  defp servers_key?(key), do: :string.casefold(key) == "mcpservers"

  # Whether each key agy reads is spelled as agy writes it. String.downcase/1 misses letters
  # that agy takes for another, such as the long s.
  defp spelled?(%{} = definition),
    do: Enum.all?(Map.keys(definition), &(Map.get(@keys, :string.casefold(&1), &1) == &1))

  defp spelled?(_definition), do: true

  # The gate knows an outbox server by its whole name, which a plugin's prefix hides.
  defp plugin_local?(name, %{} = definition) do
    here?(definition, definition |> Map.take(@urls) |> Map.values()) and
      not (name |> Normalize.mcp_name() |> Policy.outbox?())
  end

  defp plugin_local?(_name, _definition), do: false

  # A command starts it here, or it answers here at each of its URLs. One with both is neither.
  defp here?(%{"command" => command}, urls),
    do: urls == [] and is_binary(command) and command != ""

  defp here?(_no_command, urls), do: urls != [] and Enum.all?(urls, &loopback?/1)

  # Every loopback name reaches mcpd, so its port alone tells. While nobody can read its
  # address, any port could be its.
  defp loopback?(url) do
    with {host, port} when host in @loopback <- address(url),
         {_host, mcpd} <- address(HTTP.base_url()) do
      port != mcpd
    else
      _elsewhere -> false
    end
  end

  # The host and port of an http or https URL. URI.parse/1 reads "http://[::1].example.com" as
  # ::1 and drops a port it cannot read, so URI.new/1 has to take the URL first.
  defp address("" <> _ = url) do
    with {:ok, %URI{scheme: scheme, userinfo: nil}} when scheme in ~w(http https) <- URI.new(url),
         %URI{host: "" <> _ = host, port: port} when host != "" and port in 1..65_535 <-
           URI.parse(url) do
      {String.downcase(host), port}
    else
      _unread -> nil
    end
  end

  defp address(_no_text), do: nil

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

  defp plugins(folder) do
    plugins = Path.join(folder, "plugins")

    case File.ls(plugins) do
      {:ok, names} -> names |> Enum.sort() |> Enum.map(&Path.join(plugins, &1))
      {:error, _none} -> []
    end
  end

  # A file of the owner's, which has to spell "mcpServers" just so.
  defp exact(path) do
    with {:ok, file} <- json(path) do
      if Enum.any?(Map.keys(file), &(&1 != "mcpServers" and servers_key?(&1))),
        do: {:unreadable, path},
        else: {:ok, file}
    end
  end

  # Of a key given twice Jason keeps the first and other parsers the last, so such a file is
  # not read at all.
  defp json(path) do
    with {:ok, object} <- object(path), {:ok, file} <- SettingsFile.plain(object) do
      {:ok, file}
    else
      _unreadable -> {:unreadable, path}
    end
  end

  # agy leaves an empty file behind, and one it does not have is no error.
  defp object(path) do
    with {:ok, text} <- File.read(path),
         {:text, false} <- {:text, String.trim(text) == ""},
         {:ok, %OrderedObject{} = object} <- Jason.decode(text, objects: :ordered_objects) do
      {:ok, object}
    else
      {:text, true} -> {:ok, %OrderedObject{}}
      {:error, reason} when reason in [:enoent, :enotdir] -> {:ok, %OrderedObject{}}
      _unreadable -> :error
    end
  end
end
