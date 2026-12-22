defmodule Ontic.Jobs.ProtocolCanary do
  @moduledoc """
  The nightly protocol canary (ontic.harness.claude.req.nightly_drift_item,
  ontic.harness.codex.protocol_canary). Oban's cron runs it once a night
  (config/runtime.exs) and calls `Ontic.Canary.run/2` for each harness the
  canary lists (`Ontic.Canary.harnesses/0`: Claude and Codex), which also
  refreshes what `/healthz` shows.

  On drift it opens one `protocol_drift` pending item naming the harness,
  the installed version and what differed (for Codex, the methods and
  fields Ontic relies on that the installed schema dropped or changed),
  unless one for that harness is still open (req.drift_item_once).
  On a match it opens nothing. It never touches the recording or the pinned
  schema: a new one is a deliberate re-record.

  `config :ontic, Ontic.Jobs.ProtocolCanary, canary: module` swaps the probe
  in tests; a module with no `harnesses/0` probes Claude only.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias Ontic.{Ledger, Pending}

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    canary = canary()

    for harness <- harnesses(canary) do
      result = canary.run(harness, [])
      Ontic.Canary.store(result)

      case result do
        %{status: :drift} = drift -> open_item(harness, drift)
        _match -> :ok
      end
    end

    :ok
  end

  defp harnesses(canary) do
    if Code.ensure_loaded?(canary) and function_exported?(canary, :harnesses, 0),
      do: canary.harnesses(),
      else: [:claude]
  end

  defp open_item(harness, drift) do
    name = to_string(harness)
    label = Ontic.Harness.label(harness)

    if Pending.open_for(:protocol_drift, "harness", name) == [] do
      version = drift.version || "unknown"

      summary =
        "#{label} #{version} changed how it talks to Ontic, so #{label} sessions may fail " <>
          "until Ontic is updated for it. Changes: " <> Enum.join(drift.differences, "; ") <> "."

      {:ok, _} =
        Ledger.transact({:system, :protocol_canary}, "#{label}'s protocol drifted", fn _change ->
          {:ok,
           Pending.open!({:system, :protocol_canary}, %{
             kind: :protocol_drift,
             summary: summary,
             refs: %{
               "harness" => name,
               "version" => version,
               "differences" => drift.differences
             }
           })}
        end)
    end

    :ok
  end

  defp canary do
    Ontic.Env.get(__MODULE__, []) |> Keyword.get(:canary, Ontic.Canary)
  end
end
