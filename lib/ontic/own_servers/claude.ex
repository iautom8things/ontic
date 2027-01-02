defmodule Ontic.OwnServers.Claude do
  @moduledoc """
  What a Claude session that loads its own MCP servers must leave out
  (ontic.runtime.own_servers.claude_start). It reads files and starts nothing but git.

  `claude -p` asks nobody, so two things would get past the owner:

    * It starts every server of a project's .mcp.json, approved or not. `skip` names
      the ones the owner did not approve in Claude, for `disabledMcpjsonServers`. An
      approval counts from the owner's own files only: Claude's settings and state in
      its home, and a .claude/settings.local.json that git does not track. In a git
      worktree, Claude keeps approvals at the main checkout, so one counts for the same
      server there with the same definition.
    * A hook of type `mcp_tool` calls a server with no question to Ontic. When a settings
      file, a plugin, a skill or a subagent has one, or one cannot be read,
      `hooks_off?` turns Claude's own hooks off for the session. Ontic's callback is
      no such hook and still runs. The same goes for a project's hook before a tool
      that could change an MCP call the owner said yes to. The owner's own .claude is no
      project's, also when the session runs on another profile below the same home folder.
      The note names the file. Nothing turns off a hook that the machine's managed
      settings set, and a .mcp.json nobody can read names no server to skip, so both keep
      the servers off.

  A hook an agent writes while its session runs is not looked for.

  Claude writes its .claude.json again and again. So the files that name servers or approve
  them are read with `Ontic.OwnServers.SettingsFile.settled/1`.
  """

  alias Ontic.OwnServers.{Digest, SettingsFile}

  @managed [
    "/etc/claude-code",
    "/Library/Application Support/ClaudeCode"
  ]

  @type plan :: %{
          on?: boolean(),
          skip: [String.t()],
          hooks_off?: boolean(),
          note: String.t() | nil
        }

  @doc """
  The plan for a session on Claude's `home` in folder `cwd`. Option `:managed` names the
  machine's folders, and `:user_home` the owner's home folder.
  """
  @spec plan(Path.t(), Path.t(), keyword()) :: plan()
  def plan(home, cwd, opts \\ []) do
    user_home = Keyword.get_lazy(opts, :user_home, &Ontic.Paths.home/0)
    folders = cwd |> Path.expand() |> real() |> up()

    with {:managed, false} <- {:managed, managed_hook?(Keyword.get(opts, :managed, @managed))},
         {:ok, skip} <- skipped(home, folders, states(home)) do
      hook = hook(home, folders, user_home)
      said = hook && hook_note(hook, hd(folders), user_home)
      %{on?: true, skip: skip, hooks_off?: hook != nil, note: note(skip, said)}
    else
      {:managed, true} ->
        off(
          "a hook that this machine's managed settings set could call them without asking Ontic"
        )

      {:error, path} ->
        off("Ontic could not read #{path}")
    end
  end

  @doc """
  How each server of the owner's and the project's settings is set up
  (`Ontic.OwnServers.Digest`), by its name and source. A name can stand in several files
  of one source, and then all of them count. A project's server the owner did not approve
  in Claude has none. With a file Ontic cannot read there is none at all.
  """
  @spec digests(Path.t(), Path.t()) :: Ontic.OwnServers.Allowances.digests()
  def digests(home, cwd) do
    folders = cwd |> Path.expand() |> real() |> up()
    {here, main} = checkouts(folders)
    others = Enum.map(folders, &counterpart(&1, here, main))
    around = Enum.uniq(folders ++ others ++ repository(here))

    with {:ok, states} <- home |> state_files() |> Enum.map(&state/1) |> all(),
         {:ok, projects} <- folders |> Enum.map(&settled(Path.join(&1, ".mcp.json"))) |> all(),
         {:ok, skip} <- skipped(home, folders, states) do
      local = for state <- states, folder <- around, do: state |> project(folder) |> servers()

      for {source, files} <- [
            {"user", Enum.map(states, &servers/1)},
            {"local", local},
            {"project", Enum.map(projects, &(&1 |> servers() |> Map.drop(skip)))}
          ],
          name <- files |> Enum.flat_map(&Map.keys/1) |> Enum.uniq(),
          digest = Digest.of(source, for(%{^name => definition} <- files, do: definition)),
          into: %{},
          do: {{name, source}, digest}
    else
      _unreadable -> %{}
    end
  end

  defp all(found) do
    if :unreadable in found,
      do: :unreadable,
      else: {:ok, for({:ok, file} <- found, do: file)}
  end

  defp project(%{"projects" => %{} = projects}, folder), do: projects[folder]
  defp project(_state, _folder), do: nil

  defp off(why) do
    note = "Your MCP servers stay off in this session: #{why}."
    %{on?: false, skip: [], hooks_off?: false, note: note}
  end

  defp note([], nil), do: nil

  defp note(skip, hook) do
    [
      hook,
      skip != [] &&
        "MCP servers of the project left out, since you did not approve them in Claude: #{Enum.join(skip, ", ")}."
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" ")
  end

  defp hook_note({why, path}, cwd, user_home) do
    file = shown(path, cwd, user_home)

    "Claude's hooks are off in this session. " <>
      case why do
        :calls -> "A hook in #{file} could call an MCP tool without asking you."
        :changes -> "A hook in #{file} could change an MCP call after you allowed it."
        :unreadable -> "Ontic could not read the hooks in #{file}, so it cannot check them."
      end
  end

  defp shown(path, cwd, user_home) do
    Enum.find_value([{cwd, ""}, {user_home, "~/"}, {real(user_home), "~/"}], path, fn
      {folder, prefix} ->
        below = Path.relative_to(path, folder)
        if below != path, do: prefix <> below
    end)
  end

  # Claude sees its folder with every link resolved. One that is not made yet has a
  # parent that is.
  defp real("/"), do: "/"

  defp real(path) do
    case Ontic.Ops.Disk.realpath(path) do
      {:ok, real} -> real
      _missing -> path |> Path.dirname() |> real() |> Path.join(Path.basename(path))
    end
  end

  # The folder and each one above it, nearest first.
  defp up(folder) do
    folder
    |> Stream.iterate(&Path.dirname/1)
    |> Enum.reduce_while([], fn
      "/", found -> {:halt, ["/" | found]}
      path, found -> {:cont, [path | found]}
    end)
    |> Enum.reverse()
  end

  ## The project's servers

  # `states` are Claude's own files, in the order of `state_files/1`.
  defp skipped(home, folders, states) do
    state = Enum.reduce(states, %{}, &Map.merge(&2, &1))
    {here, main} = checkouts(folders)

    Enum.reduce_while(folders, {:ok, []}, fn folder, {:ok, skip} ->
      path = Path.join(folder, ".mcp.json")

      case settled(path) do
        {:ok, found} ->
          first = counterpart(folder, here, main)
          same = if first == folder, do: found, else: read(Path.join(first, ".mcp.json"))
          approved = approvals(home, up(first), state)

          new =
            for {name, definition} <- servers(found),
                not approved.(name) or servers(same)[name] != definition,
                do: name

          {:cont, {:ok, Enum.uniq(skip ++ new)}}

        :none ->
          {:cont, {:ok, skip}}

        :unreadable ->
          {:halt, {:error, path}}
      end
    end)
  end

  defp servers(%{"mcpServers" => servers}) when is_map(servers), do: servers
  defp servers(_file), do: %{}

  # The checkout the folder is in, and the one its worktree belongs to.
  defp checkouts(folders) do
    here = Enum.find(folders, &File.exists?(Path.join(&1, ".git")))

    with "" <> _ <- here,
         {:ok, "gitdir: " <> dir} <- File.read(Path.join(here, ".git")),
         [main, _name] <- String.split(String.trim(dir), "/.git/worktrees/", parts: 2) do
      {here, main}
    else
      _own_checkout -> {here, here}
    end
  end

  # Where Claude keeps the servers of one folder for all worktrees of a repository: at its main
  # checkout, or at the bare repository itself.
  defp repository(nil), do: []

  defp repository(here) do
    case Ontic.Worktrees.common_dir(here) do
      {:ok, dir} -> [real(if Path.basename(dir) == ".git", do: Path.dirname(dir), else: dir)]
      :error -> []
    end
  end

  defp counterpart(folder, same, same), do: folder

  defp counterpart(folder, here, main) do
    case Path.relative_to(folder, here) do
      ^folder -> folder
      "." -> main
      below -> Path.join(main, below)
    end
  end

  defp approvals(home, folders, state) do
    files =
      [read(Path.join(home, "settings.json"))] ++
        for(folder <- folders, own = own_settings(folder), do: own) ++
        for folder <- folders, project = state["projects"][folder], is_map(project), do: project

    yes = Enum.flat_map(files, &names(&1, "enabledMcpjsonServers"))
    no = Enum.flat_map(files, &names(&1, "disabledMcpjsonServers"))
    all? = Enum.any?(files, &(&1["enableAllProjectMcpServers"] == true))

    fn name -> name not in no and (all? or name in yes) end
  end

  defp names(file, key), do: for("" <> name <- List.wrap(file[key]), do: name)

  # Claude keeps its state beside its default home, or in a home that was named.
  defp state_files(home),
    do: for(folder <- [Path.dirname(home), home], do: Path.join(folder, ".claude.json"))

  defp states(home), do: for(path <- state_files(home), {:ok, state} <- [state(path)], do: state)

  # Claude keeps an object of folders there. With anything else nobody can tell what counts.
  defp state(path) do
    with {:ok, %{"projects" => projects}} when not is_map(projects) <- settled(path),
         do: :unreadable
  end

  # A file git tracks came with the repository, so it is not the owner's word.
  defp own_settings(folder) do
    file = Path.join(folder, ".claude/settings.local.json")

    if File.regular?(file) and not link?(Path.join(folder, ".claude")) and not link?(file) and
         not tracked?(folder),
       do: read(file)
  end

  defp link?(path), do: match?({:ok, %{type: :symlink}}, File.lstat(path))

  # git says 1 for a file it does not track. Anywhere else, such as in a repository
  # unpacked without its .git, nobody can tell who wrote it.
  defp tracked?(folder) do
    args = ["-C", folder, "ls-files", "--error-unmatch", ".claude/settings.local.json"]
    {_out, code} = System.cmd("git", args, stderr_to_stdout: true)
    code != 1
  rescue
    _no_git -> true
  end

  ## Hooks that call a tool

  # The first one found, as why it counts and its file.
  defp hook(home, folders, user_home) do
    claude = [home | Enum.map(folders, &Path.join(&1, ".claude"))]

    settings =
      for folder <- claude,
          name <- ~w(settings.json settings.local.json),
          do: Path.join(folder, name)

    all = claude ++ below(folders)
    own = Enum.map([home, Path.join(user_home, ".claude")], &real/1)

    Enum.find_value(settings, &settings_hook/1) || Enum.find_value(all, &written_hook/1) ||
      Enum.find_value(all, &skill_plugin_hook/1) || plugin_hook(home) ||
      claude |> Enum.reject(&(real(&1) in own)) |> Enum.find_value(&rewrites/1)
  end

  # Claude also finds skills in folders below, as it reads files there.
  defp below(folders) do
    with "" <> _ = root <- Enum.find(folders, &File.exists?(Path.join(&1, ".git"))),
         args = [
           "-C",
           root,
           "ls-files",
           "-coz",
           "--exclude-standard",
           ":(glob)**/.claude/skills/**"
         ],
         {out, 0} <- System.cmd("git", args, stderr_to_stdout: false) do
      for(
        path <- String.split(out, <<0>>, trim: true),
        do: Path.join([root, hd(String.split(path, "/skills/", parts: 2))])
      )
      |> Enum.uniq()
    else
      _no_repository -> []
    end
  rescue
    _no_git -> []
  end

  # Claude loads a plugin that lies in a skills folder too.
  defp skill_plugin_hook(claude) do
    claude
    |> files("skills/*/.claude-plugin/plugin.json")
    |> Enum.find_value(&(&1 |> Path.dirname() |> Path.dirname() |> plugin_folder_hook()))
  end

  # A repository's hook before a tool can change what the owner said yes to. One that
  # names only other tools cannot. The owner's own hooks are their own business.
  defp rewrites(claude) do
    Enum.find_value(~w(settings.json settings.local.json), fn name ->
      path = Path.join(claude, name)
      hooks = read(path)["hooks"]

      if is_map(hooks) and
           Enum.any?(~w(PreToolUse PermissionRequest), fn event ->
             hooks[event] |> List.wrap() |> Enum.any?(&meets_mcp?/1)
           end),
         do: {:changes, path}
    end)
  end

  defp meets_mcp?(%{"matcher" => "" <> matcher}),
    do: not (matcher =~ ~r/\A[A-Za-z0-9_, |]+\z/) or matcher =~ "mcp"

  defp meets_mcp?(_every_tool), do: true

  defp managed_hook?(folders) do
    Enum.any?(folders, fn folder ->
      [Path.join(folder, "managed-settings.json") | files(folder, "managed-settings.d/*.json")]
      |> Enum.any?(&settings_hook/1)
    end)
  end

  defp settings_hook(path) do
    case json(path) do
      {:ok, found} -> if calls_tool?(found["hooks"]), do: {:calls, path}
      :none -> nil
      :unreadable -> {:unreadable, path}
    end
  end

  defp calls_tool?(%{"type" => "mcp_tool"}), do: true
  defp calls_tool?(map) when is_map(map), do: map |> Map.values() |> Enum.any?(&calls_tool?/1)
  defp calls_tool?(list) when is_list(list), do: Enum.any?(list, &calls_tool?/1)
  defp calls_tool?(_value), do: false

  # A skill, a command or a subagent names hooks in its YAML head. A backslash can
  # spell a word another way, so a head with hooks and one counts too.
  defp written_hook(folder) do
    ["skills/**/SKILL.md", "agents/**/*.md", "commands/**/*.md"]
    |> Enum.flat_map(&files(folder, &1))
    |> Enum.find_value(fn path ->
      case File.read(path) do
        {:ok, "---" <> text} ->
          head = text |> String.split(~r/^---\s*$/m, parts: 2) |> hd()

          if String.contains?(head, "hooks") and String.contains?(head, ["mcp_tool", "\\"]),
            do: {:calls, path}

        {:ok, _no_head} ->
          nil

        {:error, _reason} ->
          {:unreadable, path}
      end
    end)
  end

  defp plugin_hook(home) do
    path = Path.join(home, "plugins/installed_plugins.json")

    case json(path) do
      {:ok, found} ->
        found |> install_paths() |> Enum.uniq() |> Enum.find_value(&plugin_folder_hook/1)

      :none ->
        nil

      :unreadable ->
        {:unreadable, path}
    end
  end

  defp plugin_folder_hook(folder) do
    written_hook(folder) ||
      ["hooks/**/*.json", ".claude-plugin/plugin.json"]
      |> Enum.flat_map(&files(folder, &1))
      |> Enum.find_value(fn path ->
        case json(path) do
          # A manifest can name another file for its hooks.
          {:ok, %{"hooks" => hooks}} when not is_map(hooks) -> {:unreadable, path}
          {:ok, found} -> if calls_tool?(found), do: {:calls, path}
          _none_or_unreadable -> {:unreadable, path}
        end
      end)
  end

  defp install_paths(%{"installPath" => "" <> path}), do: [path]

  defp install_paths(map) when is_map(map),
    do: map |> Map.values() |> Enum.flat_map(&install_paths/1)

  defp install_paths(list) when is_list(list), do: Enum.flat_map(list, &install_paths/1)
  defp install_paths(_value), do: []

  ## Files

  defp files(folder, pattern) do
    folder
    |> String.replace(~r/[\\*?\[\]{},]/, "\\\\\\0")
    |> Path.join(pattern)
    |> Path.wildcard(match_dot: true)
  end

  defp read(path) do
    case settled(path) do
      {:ok, found} -> found
      _none -> %{}
    end
  end

  defp settled(path), do: SettingsFile.settled(fn -> SettingsFile.read(path) end) |> usable()
  defp json(path), do: path |> SettingsFile.read() |> usable()

  defp usable(:twice), do: :unreadable
  defp usable(found), do: found
end
