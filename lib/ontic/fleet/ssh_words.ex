defmodule Ontic.Fleet.SshWords do
  @moduledoc """
  What ssh says when a tunnel fails, in plain words (ontic.platform.fleet_reason).

  ssh knows only what the network told it. A Mac that keeps Ontic off the local
  network, and a machine that is off, both read "No route to host", so on a Mac
  the words name both. An agent's tool uses this, so it reads no peer.
  """

  @doc "What `line`, the last that ssh wrote, says about `name`. Other lines stay as they are."
  @spec words(String.t(), String.t()) :: String.t()
  def words("ssh: Could not resolve hostname " <> rest = line, name) do
    # Names that end in .local are looked up on the local network.
    if mac?() and rest =~ ~r/^\S+\.local\.?:/i,
      do: kept_off(name),
      else: said(line, name)
  end

  def words("ssh: connect to host " <> _ = line, name) do
    if mac?() and line =~ ~r/no route to host/i, do: kept_off(name), else: said(line, name)
  end

  def words(line, _name), do: line

  defp kept_off(name),
    do:
      "#{name} may be off, or macOS does not let Ontic reach the local network. " <>
        "You can allow it in System Settings, Privacy & Security, Local Network."

  defp said(line, name) do
    cond do
      line =~ ~r/could not resolve/i ->
        "The network knows no address for #{name}."

      line =~ ~r/connection refused/i ->
        "#{name} answers, but takes no SSH connection."

      line =~ ~r/timed out/i ->
        "#{name} did not answer in time."

      line =~ ~r/no route to host|host is down/i ->
        "The network finds no way to #{name}."

      line =~ ~r/network is (unreachable|down)/i ->
        "The network is down or has no way to #{name}."

      true ->
        line
    end
  end

  defp mac? do
    fleet = Ontic.Env.get(Ontic.Fleet, [])
    Keyword.get_lazy(fleet, :os_type, &:os.type/0) == {:unix, :darwin}
  end
end
