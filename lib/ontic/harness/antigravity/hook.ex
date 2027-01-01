defmodule Ontic.Harness.Antigravity.Hook do
  @moduledoc """
  The hook that makes agy ask before every MCP call (ontic.harness.acp.req.agy_mcp_asks).

  agy loads the owner's own MCP servers, those of plugins and those of the project folder, and
  has no switch to leave them out. With an allow rule such as `mcp(*)` or the Turbo preset in
  the owner's settings it runs their calls without a permission request, and then the gate
  never hears of them. A `PreToolUse` hook that answers `force_ask` goes before both, so each
  call reaches Ontic as a request and the gate decides.

  agy lets a call through when a hook fails. So this hook is one `echo` of the shell with a
  fixed answer: no program, no network and no call to Ontic.

  agy takes hooks from the `.agents` folder of each folder it works in, and `--add-dir` names
  one more. Each session gets a folder of its own under the state root, readable and not
  writable. The hook carries the session's id in its name, because a hooks file of a project
  can switch off a hook it knows by name. agy reads the file again on each turn, so it stays
  until the session ends. A session with the owner's own servers on looks at it before each
  turn (`Ontic.OwnServers.Antigravity.guarded?/1`).
  """

  # On a Mac with the desktop driver a second hook asks Ontic about a shell command that names
  # a raw screen or control program (ontic.runtime.floor.desktop_pointer), since agy's answer to
  # a permission request has no room for a reason. It answers nothing when Ontic does not
  # answer, and then the command goes on.
  @desktop """
  i=$(cat)
  case "$i" in
  *screencapture*|*cliclick*|*osascript*)
  printf '%s' "$i" | curl -qfsS --max-time 5 --noproxy '*' -H 'Content-Type: application/json' -H @/dev/fd/3 --data-binary @- "$ONTIC_GATE_URL/desktop?session=$ONTIC_SESSION" 3<<END 2>/dev/null || true
  Authorization: Bearer $ONTIC_MCP_TOKEN
  END
  ;;
  esac
  """

  @tools "call_mcp_tool|mcp_.*|list_resources|read_resource"
  @answer ~s({"decision":"force_ask","reason":"Ontic checks this call."})

  @type t :: %{name: String.t(), dir: Path.t(), contents: String.t()}

  @doc "The hook of session `id`. Writes nothing."
  @spec new(String.t()) :: t()
  def new(id), do: named("ontic-#{id}", dir(id))

  @doc "`hook` under a name no hooks file has yet, for one that was changed or switched off."
  @spec renew(t()) :: t()
  def renew(%{name: name, dir: dir}), do: named("#{name}-#{Ecto.UUID.generate()}", dir)

  defp named(name, dir) do
    hooks = [hook(@tools, "echo '#{@answer}'") | desktop()]
    contents = Jason.encode!(%{name => %{"PreToolUse" => hooks}})

    %{name: name, dir: dir, contents: contents}
  end

  defp desktop, do: if(Ontic.Desktop.driver(), do: [hook("run_command", @desktop)], else: [])

  defp hook(tools, command) do
    handler = %{"type" => "command", "command" => command, "timeout" => 10}
    %{"matcher" => tools, "hooks" => [handler]}
  end

  @doc "The name agy knows `hook` by."
  @spec name(t()) :: String.t()
  def name(%{name: name}), do: name

  @doc """
  Whether `hook` lies there as `write/1` left it, with nothing beside it and no link in its
  place: agy would take servers and hooks from any other file in its folder.
  """
  @spec intact?(t()) :: boolean()
  def intact?(%{dir: dir, contents: contents}) do
    kinds = for path <- [dir, agents(dir), file(dir)], do: kind(path)

    kinds == [{:directory, 0o500}, {:directory, 0o500}, {:regular, 0o400}] and
      File.ls(dir) == {:ok, [".agents"]} and File.ls(agents(dir)) == {:ok, ["hooks.json"]} and
      File.read(file(dir)) == {:ok, contents}
  end

  defp kind(path) do
    with {:ok, %{type: type, mode: mode}} <- File.lstat(path),
         do: {type, Bitwise.band(mode, 0o777)}
  end

  @doc "The folders and the file of `hook`, outermost first."
  @spec paths(t()) :: [Path.t()]
  def paths(%{dir: dir}), do: [dir, agents(dir), file(dir)]

  @doc "Writes `hook`, over what an earlier start of the same session left."
  @spec write(t() | nil) :: :ok | {:error, File.posix()}
  def write(nil), do: :ok

  def write(%{dir: dir, contents: contents} = hook) do
    remove(dir)

    # Each part is made new, so none is a link to somewhere else.
    with :ok <- File.mkdir_p(Path.dirname(dir)),
         :ok <- File.mkdir(dir),
         :ok <- File.mkdir(agents(dir)),
         :ok <- File.write(file(dir), contents, [:exclusive]),
         :ok <- File.chmod(file(dir), 0o400),
         :ok <- File.chmod(agents(dir), 0o500),
         :ok <- File.chmod(dir, 0o500) do
      if intact?(hook), do: :ok, else: {:error, :eio}
    end
  end

  @doc "Removes the hook of session `id`. None is fine."
  @spec delete(String.t()) :: :ok
  def delete(id), do: id |> dir() |> remove()

  # An agent may have put a link here. chmod would change what it points to, so a link goes
  # by itself and only a real folder is opened.
  defp remove(path) do
    case File.lstat(path) do
      {:ok, %{type: :directory}} ->
        _ = File.chmod(path, 0o700)
        with {:ok, names} <- File.ls(path), do: Enum.each(names, &remove(Path.join(path, &1)))
        _ = File.rmdir(path)
        :ok

      {:ok, _file_or_link} ->
        _ = File.rm(path)
        :ok

      {:error, _none} ->
        :ok
    end
  end

  defp dir(id), do: Path.join([Ontic.Paths.state_dir(), "mcp", "ontic-agy-#{id}"])
  defp agents(dir), do: Path.join(dir, ".agents")
  defp file(dir), do: Path.join(agents(dir), "hooks.json")
end
