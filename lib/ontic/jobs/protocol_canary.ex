defmodule Ontic.Jobs.ProtocolCanary do
  @moduledoc """
  The nightly protocol canary (ontic.harness.claude.req.nightly_drift_item,
  ontic.harness.codex.protocol_canary). Oban's cron runs it once a night
  (config/runtime.exs) and calls `Ontic.Canary.run/2` for each harness the
  canary lists (`Ontic.Canary.harnesses/0`: Claude and Codex), which also
  refreshes what `/healthz` shows.

  A harness that fails gets one `protocol_drift` pending item, which says that
  it did not start or what it changed (`Ontic.Canary.Card`). A match settles
  that item and opens nothing. It never touches the recording or the pinned
  schema: a new one is a deliberate re-record.

  `config :ontic, Ontic.Jobs.ProtocolCanary, canary: module` swaps the probe
  in tests; a module with no `harnesses/0` probes Claude only.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    Enum.each(harnesses(canary()), &check/1)
  end

  @doc """
  Checks one harness now, stores the result for `/healthz` and keeps its card
  (`Ontic.Canary.Card.keep/1`). The owner's Check again runs this too.
  """
  @spec check(atom()) :: Ontic.Canary.result()
  def check(harness) do
    result = canary().run(harness, [])
    Ontic.Canary.store(result)
    Ontic.Canary.Card.keep(result)
    result
  end

  defp harnesses(canary) do
    if Code.ensure_loaded?(canary) and function_exported?(canary, :harnesses, 0),
      do: canary.harnesses(),
      else: [:claude]
  end

  defp canary do
    Ontic.Env.get(__MODULE__, []) |> Keyword.get(:canary, Ontic.Canary)
  end
end
