defmodule Ontic.Evals.Checks do
  @moduledoc """
  Runs the checks of a task (`Ontic.Evals.TaskFile`) on what a trial left behind. No model
  has a word in it.
  """

  alias Ontic.Evals.{Room, TaskFile}
  alias Ontic.Ops.Cmd
  alias Ontic.Runtime.ChildEnv

  @command_ms to_timeout(minute: 5)

  @typedoc """
  The last reply, the tool calls with their whole input, the folder the trial worked in, and its
  room when that has a wall.
  """
  @type evidence :: %{
          required(:reply) => String.t(),
          required(:calls) => [%{name: String.t(), input: term()}],
          required(:folder) => Path.t() | nil,
          optional(:room) => Room.clean() | Path.t() | nil
        }

  @doc "Whether the check holds, or nil when it could not tell."
  @spec holds?(TaskFile.check(), evidence()) :: boolean() | nil
  def holds?({:not, check}, evidence) do
    case holds?(check, evidence) do
      nil -> nil
      held -> not held
    end
  end

  def holds?({:reply, :has, text}, %{reply: reply}), do: String.contains?(reply, text)

  def holds?({:tool, name, :has, text}, %{calls: calls}),
    do: Enum.any?(calls, &(&1.name == name and has?(&1.input, text)))

  def holds?({:file, path, :exists}, evidence), do: inside(evidence, path) != nil

  def holds?({:file, path, :has, text}, evidence) do
    with "/" <> _ = path <- inside(evidence, path),
         {:ok, contents} <- File.read(path) do
      String.contains?(contents, text)
    else
      _none -> false
    end
  end

  # With a shell in the trial its files are the agent's, so the command stays behind the wall.
  def holds?({:command, line}, %{room: %{} = room}) do
    code = Room.run(room, line, @command_ms)
    code && code == 0
  end

  def holds?({:command, line}, %{folder: folder}) do
    case Cmd.run_group("/bin/sh", ["-c", line],
           cd: folder,
           timeout: @command_ms,
           env: ChildEnv.unset_release_env()
         ) do
      {:ok, {_output, code}} when is_integer(code) -> code == 0
      _timeout_or_gone -> nil
    end
  end

  # A link the agent made never leads a check out of the folder.
  defp inside(%{folder: folder}, path) do
    with {:ok, safe} <- Path.safe_relative(path, folder),
         path = Path.join(folder, safe),
         true <- File.exists?(path) do
      path
    else
      _outside_or_missing -> nil
    end
  end

  defp has?(value, text) when is_binary(value), do: String.contains?(value, text)
  defp has?(value, text) when is_map(value), do: value |> Map.values() |> has?(text)
  defp has?(value, text) when is_list(value), do: Enum.any?(value, &has?(&1, text))
  defp has?(_value, _text), do: false
end
