defmodule Ontic.Terminals.Setup do
  @moduledoc """
  What a machine without a terminal program needs (ontic.terminals.setup). It reads the version of
  tmux and the name of the system, and installs nothing.
  """
  alias Ontic.Terminals.Backend.Tmux

  @typedoc "`command` is nil where the package manager is not known."
  @type card :: %{title: String.t(), body: String.t(), command: String.t() | nil}

  @typedoc "`release` is the text of /etc/os-release, empty where there is none."
  @type facts :: %{tmux: String.t() | nil, os: {atom(), atom()}, release: String.t()}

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
      command: command
    }
  end

  def card(machine, %{tmux: version} = facts) do
    if not Tmux.new_enough?(version) do
      %{
        title: "tmux is too old",
        body: "#{machine} has tmux #{version}. Terminals need 3.2 or newer.",
        command: upgrade(install(facts))
      }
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
      %{tmux: Tmux.version(), os: :os.type(), release: release()}
  end

  defp release do
    case File.read("/etc/os-release") do
      {:ok, text} -> text
      {:error, _none} -> ""
    end
  end
end
