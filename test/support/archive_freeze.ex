defmodule Ontic.Archive.Freeze.Recording do
  @moduledoc """
  The Freeze config/test.exs chooses (04b T18). It sets no flag, so there is
  no flag to clear when a test ends and the run's tmp root stays removable,
  and it tells the calling process and its callers (a LiveView's test
  process) each path it froze or thawed.
  """
  @behaviour Ontic.Archive.Freeze

  @impl Ontic.Archive.Freeze
  def freeze(path), do: tell({:frozen, path})

  @impl Ontic.Archive.Freeze
  def thaw(path), do: tell({:thawed, path})

  defp tell(message) do
    for pid <- Enum.uniq([self() | Process.get(:"$callers", [])]), do: send(pid, message)
    :ok
  end
end
