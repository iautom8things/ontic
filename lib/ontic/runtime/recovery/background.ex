defmodule Ontic.Runtime.Recovery.Background do
  @moduledoc """
  What still ran in the background of a session: subagents, commands and timers
  of its own program. A restart stops them, and the program does not start them
  again, so Recovery tells the agent what was cut.

  `Ontic.Runtime.Session` keeps the names while there are any. They live in one
  small file per session in Ontic's state folder, which needs no migration and
  survives a kill.
  """
  alias Ontic.Runtime.Session.Core

  @max_name 200

  @doc "The names of what runs in the background of `core`."
  @spec names(Core.t()) :: [String.t()]
  def names(core) do
    subagents =
      for w <- Core.live_subagents(core), do: "the subagent " <> (w.name || "with no name")

    {named, plain} = core.jobs |> Map.values() |> Enum.split_with(&is_binary(&1[:name]))

    subagents ++
      Enum.sort(for job <- named, do: job.name) ++
      count(length(plain), "background command") ++
      count(core.crons.once + core.crons.recurring, "timer")
  end

  defp count(0, _word), do: []
  defp count(1, word), do: ["a #{word}"]
  defp count(n, word), do: ["#{n} #{word}s"]

  @doc "Keeps `names` for session `id`, or forgets it when nothing runs."
  @spec keep(String.t(), [String.t()]) :: :ok
  def keep(id, []) do
    _ = File.rm(path(id))
    :ok
  end

  def keep(id, names) do
    part = path(id) <> ".part"

    with :ok <- File.mkdir_p(Path.dirname(part)),
         :ok <- File.write(part, Jason.encode!(Enum.map(names, &String.slice(&1, 0, @max_name)))),
         :ok <- File.chmod(part, 0o600),
         do: File.rename(part, path(id))

    :ok
  end

  @doc "What ran in the background of session `id` when Ontic stopped."
  @spec cut(String.t()) :: [String.t()]
  def cut(id) do
    with {:ok, bytes} <- File.read(path(id)),
         {:ok, names} when is_list(names) <- Jason.decode(bytes) do
      Enum.filter(names, &is_binary/1)
    else
      _none -> []
    end
  end

  @doc "The sentence that tells an agent about `names`."
  @spec line([String.t()]) :: String.t()
  # copy: agent
  def line(names) do
    "This still ran in the background and was stopped: #{Enum.join(names, "; ")}. " <>
      "Start again what you still need."
  end

  defp path(id), do: Path.join([Ontic.Paths.state_dir(), "background", id <> ".json"])
end
