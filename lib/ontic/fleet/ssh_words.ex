defmodule Ontic.Fleet.SshWords do
  @moduledoc """
  What ssh says when a tunnel fails, in plain words (ontic.platform.fleet_reason).

  ssh knows only what the network told it. A Mac that keeps Ontic off the local
  network, and a machine that is off, both read "No route to host", so on a Mac
  the words name both. An agent's tool uses this, so it reads no peer.
  """
  alias Ontic.Fleet.Transport

  @sentences [:unknown, :refused, :late, :no_way, :network, :no_ontic, :broke, :silent]

  @doc """
  What `line`, the last that ssh wrote, says about `name`. A sentence of Ontic's own stays as it
  is, and so does what ssh says of a key, since the owner has to mend that.
  """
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

  def words(line, name), do: said(line, name)

  @doc """
  Whether `text` is a sentence from here. What ssh wrote itself can hold an address or a path, so
  it stays on its machine.
  """
  @spec own?(String.t(), String.t()) :: boolean()
  def own?(text, name) do
    text == kept_off(name) or
      Enum.any?(@sentences, &(sentence(&1, name) == text))
  end

  defp kept_off(name),
    do:
      "#{name} may be off, or macOS does not let Ontic reach the local network. " <>
        "You can allow it in System Settings, Privacy & Security, Local Network."

  defp said(line, name) do
    cond do
      line =~ ~r/\bopen failed\b.*connection refused/i ->
        sentence(:no_ontic, name)

      line =~ ~r/could not resolve/i ->
        sentence(:unknown, name)

      line =~ ~r/connection refused/i ->
        sentence(:refused, name)

      line =~ ~r/timed out|^timeout/i ->
        sentence(:late, name)

      line =~ ~r/no route to host|host is down/i ->
        sentence(:no_way, name)

      line =~ ~r/network is (unreachable|down)/i ->
        sentence(:network, name)

      line =~ ~r/connection (closed|reset)|closed by remote host|broken pipe/i ->
        sentence(:broke, name)

      String.ends_with?(line, ".") or Transport.classify(line) == :auth_error ->
        line

      true ->
        sentence(:silent, name)
    end
  end

  defp sentence(:unknown, name), do: "The network knows no address for #{name}."
  defp sentence(:refused, name), do: "#{name} answers, but takes no SSH connection."
  defp sentence(:late, name), do: "#{name} did not answer in time."
  defp sentence(:no_way, name), do: "The network finds no way to #{name}."
  defp sentence(:network, name), do: "The network is down or has no way to #{name}."
  defp sentence(:no_ontic, name), do: "#{name} answers, but its Ontic does not."
  defp sentence(:broke, name), do: "The connection to #{name} broke off."
  defp sentence(:silent, name), do: "#{name} does not answer."

  defp mac? do
    fleet = Ontic.Env.get(Ontic.Fleet, [])
    Keyword.get_lazy(fleet, :os_type, &:os.type/0) == {:unix, :darwin}
  end
end
