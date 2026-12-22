defmodule Ontic.ShipGateFormatter do
  @moduledoc false
  use GenServer

  @impl GenServer
  def init(opts) do
    # Nested gates must never inherit the outer partition's report or manifests.
    report = System.fetch_env!("ONTIC_GATE_REPORT")
    System.delete_env("ONTIC_GATE_REPORT")

    {:ok,
     %{
       report: report,
       seed: opts[:seed],
       failed: [],
       passed: [],
       invalid: false,
       single: opts[:only_test_ids] != nil
     }}
  end

  @impl GenServer
  def handle_cast({:test_finished, %{state: {:failed, _}} = test}, state) do
    if length(state.failed) < 5 do
      manifest = state.report <> ".#{length(state.failed)}"

      ExUnit.FailuresManifest.new()
      |> ExUnit.FailuresManifest.put_test(test)
      |> ExUnit.FailuresManifest.write!(manifest)
    end

    {:noreply, %{state | failed: [identity(test) | state.failed]}}
  end

  def handle_cast({:test_finished, %{state: nil} = test}, state) do
    # Only a rerun needs proof of which test passed.
    if state.single do
      {:noreply, %{state | passed: [identity(test) | state.passed]}}
    else
      {:noreply, state}
    end
  end

  def handle_cast({event, %{state: {kind, _}}}, state)
      when event in [:test_finished, :module_finished] and kind in [:failed, :invalid] do
    {:noreply, %{state | invalid: true}}
  end

  def handle_cast(:max_failures_reached, state), do: {:noreply, %{state | invalid: true}}

  def handle_cast({:suite_finished, _}, state) do
    report = Map.drop(%{state | failed: Enum.reverse(state.failed)}, [:single, :report])
    File.write!(state.report, Jason.encode!(report))
    {:noreply, state}
  end

  def handle_cast(_, state), do: {:noreply, state}

  defp identity(test) do
    file = Path.relative_to_cwd(test.tags.file)

    %{
      at: "#{file}:#{test.tags.line}",
      module: inspect(test.module),
      name: Atom.to_string(test.name)
    }
  end
end
