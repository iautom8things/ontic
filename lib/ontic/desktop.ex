defmodule Ontic.Desktop do
  @moduledoc """
  How agents reach desktop apps on a Mac (ontic.runtime.floor.desktop_pointer): through
  cua-driver, the desktop driver the owner installed and gave its permissions.

  Programs such as `screencapture` run inside Ontic's own process tree, so macOS asks the
  owner to give Ontic control of the machine. The house lines name the driver
  (`Ontic.Agents.HouseLines`), and `Ontic.Runtime.Gate` answers the first such command with
  `pointer/1`. Both only where the driver is installed. It is a pointer and no ban.

  Config, `config :ontic, Ontic.Desktop`: `:driver`, the path of the driver or nil for a
  machine without one. Without the key Ontic looks for it, on macOS alone.
  """

  @mark "[Ontic: desktop]"

  @doc "The path of cua-driver on this Mac, or nil."
  @spec driver() :: Path.t() | nil
  def driver do
    case Keyword.fetch(Ontic.Env.get(__MODULE__, []), :driver) do
      {:ok, path} -> path
      :error -> if :os.type() == {:unix, :darwin}, do: Enum.find(places(), &executable?/1)
    end
  end

  defp places do
    [
      Path.join(Ontic.Paths.home(), ".local/bin/cua-driver"),
      "/opt/homebrew/bin/cua-driver",
      "/usr/local/bin/cua-driver",
      "/Applications/CuaDriver.app/Contents/MacOS/cua-driver"
    ]
  end

  defp executable?(path) do
    case File.stat(path) do
      {:ok, %{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o111) != 0
      _none -> false
    end
  end

  @doc """
  Whether this Mac has the driver and none of a session's `servers` gives it as a tool, so that
  its agent uses the command line.
  """
  @spec by_command?([map()]) :: boolean()
  def by_command?(servers) do
    driver() != nil and
      not Enum.any?(servers, &(&1[:foreign?] != true and &1.name =~ ~r/cua[-_ ]?driver/i))
  end

  @doc "What an agent reads in place of its first raw command, with the `driver` to use."
  @spec pointer(Path.t()) :: String.t()
  def pointer(driver) do
    "#{@mark} This command did not run. For a desktop app use cua-driver: its tools, or `#{driver}` in a shell. " <>
      "A raw command makes macOS ask the owner to give Ontic control of the machine. " <>
      "If cua-driver lacks a permission, stop and tell the owner. Repeat the command only if the owner asked for exactly this one."
  end

  @doc "Whether `reason` is `pointer/1`."
  @spec pointer?(term()) :: boolean()
  def pointer?(reason), do: is_binary(reason) and String.starts_with?(reason, @mark)
end
