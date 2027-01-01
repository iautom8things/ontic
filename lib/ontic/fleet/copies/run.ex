defmodule Ontic.Fleet.Copies.Run do
  @moduledoc """
  One run with a linked machine, for `Ontic.Fleet.Copies.Runner`. With every one it first takes
  what was used there (`Ontic.Usage.Linked`). The rest is for a temporary one: all records that
  wait (`Ontic.Fleet.Copies.Pull`), then its files one at a time: the
  transcripts, the one used last first, then artifacts and attachments
  (ontic.platform.copy_files_run). When nothing waits, it says what this machine has, if the
  other one checks that (`Ontic.Fleet.Copies.KeptCheck`).

  A run ends after about 10 seconds with `:more`, so that the records of new turns come before
  the older files. One file that cannot be copied ends it with `:held`, and the
  runner leaves that one out for a while.
  """
  alias Ontic.Fleet.{Protocol, Store}
  alias Ontic.Fleet.Copies.{FilePull, KeptCheck, Pull, Retire, Room}
  alias Ontic.Instances
  alias Ontic.Usage.Linked

  @long_ms to_timeout(second: 10)

  @type result ::
          {:ok, :done | :more} | {:held, String.t(), String.t()} | {:error, :skipped | String.t()}

  @doc "One run with `machine`, without the files in `held`."
  @spec run(String.t(), [String.t()]) :: result()
  def run(machine, held) do
    if Instances.temporary_machines?(), do: with_copies(machine, held), else: only_used(machine)
  end

  # Temporary machines are off, so nothing is asked of their copies.
  defp only_used(machine) do
    with {:ok, _count} <- used(machine), do: {:ok, :done}
  end

  defp with_copies(machine, held) do
    :ok = Retire.undo(machine)
    used = used(machine)

    case copies(machine, held, used) do
      done when done in [{:ok, :done}, {:error, :skipped}] ->
        if match?({:error, "" <> _}, used), do: used, else: done

      more_or_failed ->
        more_or_failed
    end
  end

  defp used(machine) do
    Linked.run(machine)
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp copies(machine, held, used) do
    until = now() + @long_ms

    with {:ok, _count} <- Pull.run(machine),
         true <- knows?(machine, :copy_next),
         {:ok, :done} <- files(machine, held, until),
         true <- knows?(machine, :copy_check) do
      KeptCheck.run(machine, until, read_to(machine, used))
    else
      false -> {:ok, :done}
      ended -> ended
    end
  end

  # How far what was used there is here now, for the check there.
  defp read_to(machine, {:ok, _count}), do: Linked.read_to(machine)
  defp read_to(_machine, {:error, :skipped}), do: %{skipped: true}
  defp read_to(_machine, _failed), do: nil

  defp knows?(machine, step), do: Protocol.knows?(Store.get(machine), step)

  defp files(machine, skip, until) do
    with true <- Room.left?(),
         {:ok, next} <- FilePull.next(machine, skip),
         {:taken, skip} <- take(machine, next, skip) do
      if now() < until, do: files(machine, skip, until), else: {:ok, :more}
    else
      false -> {:ok, :done}
      ended -> ended
    end
  end

  defp take(_machine, %{key: nil, more: false}, _skip), do: {:ok, :done}
  defp take(_machine, %{key: nil}, skip), do: {:taken, skip}

  # Once a run, so that one that is written to all the time does not keep the others waiting.
  defp take(machine, %{key: key, whole: whole?}, skip) do
    case pull(machine, key, whole?) do
      {:ok, _bytes} ->
        {:taken, [key | skip]}

      {:error, :skipped} ->
        {:error, :skipped}

      {:error, why} ->
        if online?(machine) do
          # So that a check there can name it.
          if knows?(machine, :copy_check),
            do: Pull.ask(machine, "failed", %{key: key, why: words(why)})

          {:held, key, words(why)}
        else
          {:error, words(why)}
        end
    end
  end

  # What breaks with one file does not stop the others.
  defp pull(machine, key, whole?) do
    FilePull.run(machine, key, whole?)
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp words(:gone), do: "It is gone."
  defp words(:changed), do: "It was changed meanwhile."
  defp words(why), do: why

  defp online?(machine), do: match?(%{status: :online}, Store.get(machine))

  defp now, do: System.monotonic_time(:millisecond)
end
