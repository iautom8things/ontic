defmodule Ontic.Terminals.Setup do
  @moduledoc """
  What a machine without a terminal program needs (ontic.terminals.setup). It reads the version of
  tmux, the name of the system and, on a Mac, whether Homebrew is there. Then `install/0` can
  install tmux. Elsewhere that takes a password, so the owner gets a command.
  """
  alias Ontic.CommandRoutines.Environment
  alias Ontic.Ops.Cmd
  alias Ontic.Terminals.Backend.Tmux

  require Logger

  @tasks Ontic.Terminals.Tasks
  # Homebrew updates itself first, and builds tmux where it has no finished one.
  @install_ms to_timeout(minute: 15)

  @typedoc """
  `command` is nil where the package manager is not known. With `install?` Ontic can run it
  (`install/0`).
  """
  @type card :: %{
          title: String.t(),
          body: String.t(),
          command: String.t() | nil,
          install?: boolean()
        }

  @typedoc """
  `release` is the text of /etc/os-release, empty where there is none. `brew` is the path of
  Homebrew on a Mac.
  """
  @type facts :: %{
          required(:tmux) => String.t() | nil,
          required(:os) => {atom(), atom()},
          required(:release) => String.t(),
          optional(:brew) => Path.t() | nil
        }

  # By the ID of the system in /etc/os-release, or what it says it is like.
  @installs [
    {~w(debian ubuntu), "sudo apt install tmux"},
    {~w(fedora rhel), "sudo dnf install tmux"},
    {~w(arch), "sudo pacman -S tmux"},
    {~w(opensuse suse), "sudo zypper install tmux"},
    {~w(alpine), "sudo apk add tmux"}
  ]

  @doc "What to tell the owner of `machine`, or nil when its tmux is fine and something else is wrong."
  @spec card(String.t(), facts()) :: card() | nil
  def card(machine, facts \\ facts())

  def card(machine, %{tmux: nil, brew: "/" <> _}) do
    %{
      title: "Terminals need tmux",
      body:
        "Ontic keeps terminals in tmux, so they go on when Ontic restarts. Install runs " <>
          "brew install tmux on #{machine}, then opens the terminal. It can take a few minutes.",
      command: "brew install tmux",
      install?: true
    }
  end

  def card(machine, %{tmux: nil} = facts) do
    command = install(facts)

    next =
      if command,
        do: "Install it on #{machine}, then check again.",
        else:
          "Install tmux 3.2 or newer with the package manager of #{machine}, then check again."

    %{
      title: "Terminals need tmux",
      body: "Ontic keeps terminals in tmux, so they go on when Ontic restarts. " <> next,
      command: command,
      install?: false
    }
  end

  def card(machine, %{tmux: version} = facts) do
    if not Tmux.new_enough?(version) do
      %{
        title: "tmux is too old",
        body: "#{machine} has tmux #{version}. Terminals need 3.2 or newer.",
        command: upgrade(install(facts)),
        install?: false
      }
    end
  end

  @doc "What to tell the owner of `machine` when Rex is installed there and did not start."
  @spec stopped(String.t(), String.t() | :app) :: card()
  def stopped(machine, why) do
    {body, command} =
      if why == :app,
        do: {"Open Rex on #{machine}, then check again.", nil},
        else: {"Start it on #{machine}, then check again.", "rex server start"}

    %{title: "Rex is not running", body: body, command: command, install?: false}
  end

  @doc "The same as a sentence, for an agent and for a linked machine."
  @spec stopped_words(String.t(), String.t() | :app) :: String.t()
  def stopped_words(machine, :app),
    do: "Rex is not running on #{machine}, and only its app can start it there."

  def stopped_words(machine, said), do: "Rex did not start on #{machine}. #{why(said)}"

  @doc """
  Installs tmux with Homebrew and answers once it is through. It goes on when the caller ends, as
  with a closed page, and a second call waits for the first. The error is a sentence for the card.
  """
  @spec install() :: :ok | {:error, String.t()}
  def install do
    @tasks
    |> Task.Supervisor.async_nolink(fn ->
      :global.trans({__MODULE__, self()}, fn -> brew(facts()) end, [node()])
    end)
    |> Task.await(:infinity)
  end

  defp brew(%{tmux: nil, brew: "/" <> _ = brew}) do
    env =
      [:clear | Environment.base()] ++ [{"NONINTERACTIVE", "1"}, {"HOMEBREW_NO_ENV_HINTS", "1"}]

    case Cmd.run_group(brew, ["install", "tmux"], env: env, timeout: @install_ms) do
      {:ok, {_said, 0}} ->
        :ok

      {:ok, {said, code}} ->
        Logger.warning("brew install tmux ended with #{inspect(code)}")
        {:error, "Homebrew did not install it. #{why(said)}"}

      {:error, :timeout} ->
        {:error, "Homebrew was not done after 15 minutes, so Ontic stopped it."}

      {:error, why} ->
        Logger.warning("brew install tmux did not run: #{inspect(why)}")
        {:error, "Ontic could not run Homebrew."}
    end
  end

  # Somebody else installed it meanwhile, or the next look says what is missing.
  defp brew(_facts), do: :ok

  defp why(said) do
    case Regex.run(~r/^Error: (.+)$/mi, said) do
      [_line, why] -> "It says: " <> String.slice(why, 0, 200)
      nil -> "Run the command in a terminal to see why."
    end
  end

  defp install(%{os: {:unix, :darwin}}), do: "brew install tmux"

  defp install(%{release: release}) do
    names = names(release)

    Enum.find_value(@installs, fn {known, command} ->
      if Enum.any?(known, &(&1 in names)), do: command
    end)
  end

  defp upgrade("sudo apt install tmux"), do: "sudo apt install --only-upgrade tmux"
  defp upgrade(_other), do: nil

  defp names(release) do
    for [_line, value] <- Regex.scan(~r/^ID(?:_LIKE)?=(.*)$/m, release),
        name <- value |> String.trim() |> String.trim("\"") |> String.split(),
        do: name
  end

  # `config :ontic, Ontic.Terminals.Setup, facts: facts` stands for this machine in a test.
  defp facts do
    Ontic.Env.get(__MODULE__, [])[:facts] ||
      %{tmux: Tmux.version(), os: :os.type(), release: release(), brew: homebrew(:os.type())}
  end

  defp homebrew({:unix, :darwin}) do
    System.find_executable("brew") ||
      Enum.find(~w(/opt/homebrew/bin/brew /usr/local/bin/brew), &File.exists?/1)
  end

  defp homebrew(_os), do: nil

  defp release do
    case File.read("/etc/os-release") do
      {:ok, text} -> text
      {:error, _none} -> ""
    end
  end
end
