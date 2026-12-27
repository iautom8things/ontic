defmodule Ontic.Evals.Room do
  @moduledoc """
  The folder a trial works in and what is kept of it. Its name says neither that it is a test
  nor which side it is.
  """

  alias Ontic.Ops.Cmd
  alias Ontic.Paths

  @doc "The folder of the experiment `id`: its texts, its tasks and the evidence of each trial."
  @spec experiment_dir(Ecto.UUID.t()) :: Path.t()
  def experiment_dir(id), do: Path.join([Paths.state_dir(), "evals", id])

  @doc "Makes the room of trial `id` with the task's files in it."
  @spec make!(Ecto.UUID.t(), %{Path.t() => String.t()}) :: Path.t()
  def make!(id, files) do
    room = Paths.helper_workdir("task", id)
    File.rm_rf!(room)
    put_files!(room, files)
    room
  end

  @doc """
  Keeps what a trial left behind in `folder`: `reply.md`, `calls.jsonl`, `changes.diff` and the
  room itself as `files`, so a corrected check can judge it again. Answers a digest of the first
  three.
  """
  @spec keep!(Path.t(), Path.t(), %{Path.t() => String.t()}, String.t(), [map()]) :: String.t()
  def keep!(folder, room, before, reply, calls) do
    File.rm_rf!(folder)
    put_files!(Path.join(folder, "before"), before)
    if File.dir?(room), do: File.cp_r!(room, Path.join(folder, "files"))

    evidence = [
      {"reply.md", reply},
      {"calls.jsonl", Enum.map_join(calls, &(Jason.encode!(&1) <> "\n"))},
      {"changes.diff", changes(folder)}
    ]

    for {name, text} <- evidence, do: File.write!(Path.join(folder, name), text)
    File.rm_rf!(Path.join(folder, "before"))

    evidence |> Enum.map(&elem(&1, 1)) |> digest()
  end

  @doc "Removes the room of a trial."
  @spec remove(Path.t()) :: :ok
  def remove(room) do
    _ = File.rm_rf(room)
    :ok
  end

  @doc "The sha256 of `text` in hex."
  @spec digest(iodata()) :: String.t()
  def digest(text), do: :sha256 |> :crypto.hash(text) |> Base.encode16(case: :lower)

  defp put_files!(folder, files) do
    File.mkdir_p!(folder)

    for {path, contents} <- files do
      {:ok, path} = Path.safe_relative(path)
      path = Path.join(folder, path)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, contents)
    end
  end

  # The room is the agent's, so git reads its files and none of its settings.
  defp changes(folder) do
    args = ~w(diff --no-index --no-color --no-ext-diff --no-textconv -- before files)

    case Cmd.run_group("git", args, cd: folder, timeout: to_timeout(second: 30)) do
      {:ok, {diff, code}} when code in [0, 1] and is_binary(diff) -> diff
      _no_git -> ""
    end
  end
end
