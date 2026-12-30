defmodule Ontic.Canary.Card do
  @moduledoc """
  The card on Home for a program that failed its protocol check, one open
  `protocol_drift` item for each harness
  (ontic.harness.claude.req.nightly_drift_item). Its text says which of two
  things happened: the program did not start, or it changed how it talks to
  Ontic.

  `keep/1` makes the card agree with a result, and `check_again/1` is the
  owner's tap on it. That check runs under `Ontic.Harness.Models.Tasks`, so it
  goes on when the page closes, and holds its harness's key in
  `Ontic.Canary.Checking` until it is done, so a second tap starts no other.
  """

  alias Ontic.{Attention, Canary, Ledger, Pending}
  alias Ontic.Pending.Item

  @actor {:system, :protocol_canary}
  @running Ontic.Canary.Checking

  @doc """
  Makes the open card agree with `result`. A match settles it. Anything else
  leaves one open card with this result's text.
  """
  @spec keep(map()) :: :ok
  def keep(%{status: :match, harness: harness}) do
    for item <- open(harness),
        do: Pending.settle(@actor, item.id, "#{Ontic.Harness.label(harness)} works again.")

    :ok
  end

  def keep(%{harness: harness, status: status} = result) do
    summary = summary(result)
    items = open(harness)

    unless Enum.any?(items, &(&1.summary == summary)) do
      refs = %{
        "harness" => to_string(harness),
        "status" => to_string(status),
        "differences" => result.differences
      }

      refs = if result.version, do: Map.put(refs, "version", result.version), else: refs

      {:ok, _item} =
        Ledger.transact(@actor, "#{Ontic.Harness.label(harness)} failed its check", fn change ->
          Enum.each(items, &Pending.settle!(change, &1, "A newer check says it differently."))
          {:ok, Pending.open!(@actor, %{kind: :protocol_drift, summary: summary, refs: refs})}
        end)
    end

    :ok
  end

  defp open(harness), do: Pending.open_for(:protocol_drift, "harness", harness)

  @doc "What the card of a failed check says."
  @spec summary(map()) :: String.t()
  def summary(%{harness: harness, status: :no_answer, version: nil, differences: diffs}) do
    why = Enum.join(diffs, "; ")
    "#{Ontic.Harness.label(harness)} did not start: #{why}. #{advice(harness, why)}"
  end

  def summary(%{harness: harness, status: :no_answer} = result) do
    "#{Ontic.Harness.label(harness)} #{result.version} started but did not finish Ontic's check: " <>
      Enum.join(result.differences, "; ") <> "."
  end

  def summary(%{harness: harness, version: version, differences: diffs}) do
    label = Ontic.Harness.label(harness)

    Enum.join([label | List.wrap(version)], " ") <>
      " changed how it talks to Ontic, so #{label} sessions may fail until Ontic is updated " <>
      "for it. Changes: #{Enum.join(diffs, "; ")}."
  end

  defp advice(harness, why) do
    command = Ontic.Runtime.Executables.name(harness)

    cond do
      String.ends_with?(why, "is set up here") ->
        "Install #{command} on this machine, then check again."

      :os.type() == {:unix, :darwin} ->
        "Run #{command} --version in a terminal to see if it opens. If it does not, macOS may " <>
          "be blocking it: look in System Settings under Privacy & Security."

      true ->
        "Run #{command} --version in a terminal to see if it opens."
    end
  end

  @doc """
  What the card of `item` needs for Check again: its harness, whether a check
  runs now and when the last one ended. Nil when the owner turned the program
  off. One that is not found any more can still be checked.
  """
  @spec check(Item.t()) :: %{harness: atom(), running?: boolean(), at: DateTime.t() | nil} | nil
  def check(%Item{kind: :protocol_drift, refs: refs}) do
    harness = Enum.find([:claude, :codex], &(to_string(&1) == refs["harness"]))

    if harness && not Ontic.Instances.Harnesses.off?(harness) do
      %{
        harness: harness,
        running?: Registry.lookup(@running, harness) != [],
        at: Canary.latest(harness)[:at]
      }
    end
  end

  @doc """
  Checks `harness` now and keeps its card. Waits for the result, and answers
  `:running` at once when a check of it already runs.
  """
  @spec check_again(atom()) :: Canary.result() | :running
  def check_again(harness) do
    Ontic.Harness.Models.Tasks
    |> Task.Supervisor.async_nolink(fn -> run(harness) end)
    |> Task.await(:infinity)
  end

  defp run(harness) do
    case Registry.register(@running, harness, nil) do
      {:ok, _owner} ->
        Ontic.Harness.Probe.retry()
        Attention.broadcast()

        try do
          Ontic.Jobs.ProtocolCanary.check(harness)
        after
          Registry.unregister(@running, harness)
          Attention.broadcast()
        end

      {:error, {:already_registered, _pid}} ->
        :running
    end
  end
end
