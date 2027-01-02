defmodule Ontic.Terminals.Backend.Tmux.Server do
  @moduledoc """
  The tmux server of this installation. Its name comes from the state folder, so a trial, a
  copy of a database or a development checkout never reaches the terminals of another Ontic.

  It starts with the first terminal, apart from Ontic (`Ontic.Terminals.Apart`), and ends with the
  last. The server and every command get the environment that `Apart` has for them.
  """
  alias Ontic.Ops.Cmd
  alias Ontic.Terminals.Apart

  @timeout 5_000

  # xterm is what draws the terminal in the end. tmux only keeps a copy of the screen.
  @options [
    ~w(-g default-terminal xterm-256color),
    ~w(-g history-limit 10000),
    ~w(-g remain-on-exit on),
    # New in 3.3. It writes a line on the screen of an ended program.
    ["-gq", "remain-on-exit-format", ""],
    ~w(-g status off),
    # A client hands over no variables of its own.
    ["-g", "update-environment", ""]
  ]

  @spec executable() :: Path.t() | nil
  def executable do
    System.find_executable("tmux") ||
      Enum.find(~w(/opt/homebrew/bin/tmux /usr/local/bin/tmux), &File.exists?/1)
  end

  @spec name() :: String.t()
  def name do
    hash = :crypto.hash(:sha256, Ontic.Paths.state_dir())
    "ontic-" <> (hash |> Base.encode16(case: :lower) |> binary_part(0, 12))
  end

  @doc "Whether the terminals go on when Ontic ends."
  @spec persistent?() :: boolean()
  defdelegate persistent?, to: Apart

  @doc "The whole command line of tmux with `args`, as a program and its arguments."
  @spec command([String.t()]) :: {String.t(), [String.t()]}
  def command(args) do
    variables = for {name, value} <- environment(), do: "#{name}=#{value}"
    tmux = [executable() || "tmux", "-L", name(), "-f", "/dev/null", "-u"]
    {"/usr/bin/env", ["-i" | variables] ++ tmux ++ args}
  end

  @doc "Runs a tmux command. It never starts a server: one started from here would end with Ontic."
  @spec run([String.t()]) :: {:ok, String.t()} | Ontic.Terminals.Backend.error()
  def run(args) do
    {program, args} = command(["-N" | args])

    case Cmd.run_leaf(program, args, timeout: @timeout, stderr_to_stdout: true) do
      {:ok, {out, 0}} -> {:ok, out}
      {:ok, {out, _failed}} -> {:error, reason(out)}
      {:error, _no_answer} -> {:error, :unavailable}
    end
  end

  @gone ["no server running", "No such file or directory", "can't find", "no sessions"]

  @doc false
  def reason(out) do
    if String.contains?(out, @gone) and not String.starts_with?(out, "/usr/bin/env"),
      do: :gone,
      else: out |> String.trim() |> String.replace_prefix("/usr/bin/env: ", "")
  end

  @doc "Starts the server. Two at once end up with one, since tmux takes a lock."
  @spec start() :: :ok | Ontic.Terminals.Backend.error()
  def start do
    # It stays without a session until the first terminal is there, which turns that off.
    options = [~w(-s exit-empty off) | @options]

    {program, args} =
      command(["start-server" | Enum.flat_map(options, &[";", "set-option" | &1])])

    {program, args} = Apart.command(program, args, name(), "Terminals of Ontic")

    case Cmd.run_leaf(program, args, timeout: 15_000, stderr_to_stdout: true) do
      {:ok, {_out, 0}} -> :ok
      {:ok, {out, _failed}} -> {:error, "tmux did not start: #{String.trim(out)}"}
      {:error, _no_answer} -> {:error, :unavailable}
    end
  end

  defdelegate environment, to: Apart
end
