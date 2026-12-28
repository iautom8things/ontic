defmodule Ontic.Harness.Antigravity.Hook do
  @moduledoc """
  The hook that makes agy ask before every MCP call (ontic.harness.acp.req.agy_mcp_asks).

  agy loads the owner's own MCP servers, those of plugins and those of the project folder, and
  has no switch to leave them out. With an allow rule such as `mcp(*)` or the Turbo preset in
  the owner's settings it runs their calls without a permission request, and then the gate
  never hears of them. A `PreToolUse` hook that answers `force_ask` goes before both, so each
  call reaches Ontic as a request and the gate decides.

  agy lets a call through when a hook fails. So the hook is one `echo` of the shell with a
  fixed answer: no program, no network and no call to Ontic.

  agy takes hooks from the `.agents` folder of each folder it works in, and `--add-dir` names
  one more. Each session gets a folder of its own under the state root, readable and not
  writable. The hook carries the session's id in its name, because a hooks file of a project
  can switch off a hook it knows by name. agy reads the file again on each turn, so it stays
  until the session ends.
  """

  @tools "call_mcp_tool|mcp_.*|list_resources|read_resource"
  @answer ~s({"decision":"force_ask","reason":"Ontic checks this call."})

  @type t :: %{dir: Path.t(), contents: String.t()}

  @doc "The hook of session `id`. Writes nothing."
  @spec new(String.t()) :: t()
  def new(id) do
    handler = %{"type" => "command", "command" => "echo '#{@answer}'", "timeout" => 10}

    contents =
      Jason.encode!(%{
        "ontic-#{id}" => %{"PreToolUse" => [%{"matcher" => @tools, "hooks" => [handler]}]}
      })

    %{dir: dir(id), contents: contents}
  end

  @doc "The folders and the file of `hook`, outermost first."
  @spec paths(t()) :: [Path.t()]
  def paths(%{dir: dir}), do: [dir, agents(dir), file(dir)]

  @doc "Writes `hook`, over what an earlier start of the same session left."
  @spec write(t() | nil) :: :ok | {:error, File.posix()}
  def write(nil), do: :ok

  def write(%{dir: dir, contents: contents}) do
    remove(dir)

    with :ok <- File.mkdir_p(agents(dir)),
         :ok <- File.write(file(dir), contents),
         :ok <- File.chmod(file(dir), 0o400),
         :ok <- File.chmod(agents(dir), 0o500) do
      File.chmod(dir, 0o500)
    end
  end

  @doc "Removes the hook of session `id`. None is fine."
  @spec delete(String.t()) :: :ok
  def delete(id), do: id |> dir() |> remove()

  defp remove(dir) do
    Enum.each([dir, agents(dir)], &File.chmod(&1, 0o700))
    _ = File.rm_rf(dir)
    :ok
  end

  defp dir(id), do: Path.join([Ontic.Paths.state_dir(), "mcp", "ontic-agy-#{id}"])
  defp agents(dir), do: Path.join(dir, ".agents")
  defp file(dir), do: Path.join(agents(dir), "hooks.json")
end
