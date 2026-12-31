defmodule OnticWeb.ThreadLive.RemoteWorkers do
  @moduledoc """
  The cards of the workers that a thread on another machine started and that broke, at their place
  in its page here, as a thread of this machine has them (ontic.web.threads.req.linked_lines).

  That machine sends a line with the words and the worker's ref (`RemoteLines.started/1`). What
  the card shows comes from its snapshot, so it changes here as the worker does: it goes once the
  worker runs again. The words stand for a worker that the snapshot does not hold.
  """
  alias Ontic.Fleet.Remote
  alias OnticWeb.WorkerComponents

  @doc "`entries` with the worker of each line that names one."
  @spec fill([map()], map(), atom()) :: [map()]
  def fill(entries, %{instance: instance}, focus),
    do: Enum.map(entries, &if(names?(&1), do: filled(&1, instance, focus), else: &1))

  @doc "Adds the lines among `entries` that name a worker to those of the page, by id."
  @spec keep(%{String.t() => map()}, [map()]) :: %{String.t() => map()}
  def keep(lines, entries), do: for(e <- entries, names?(e), into: lines, do: {e.id, e})

  @doc "Those of the page's lines whose worker moved on."
  @spec changed(map(), atom()) :: [map()]
  def changed(%{lines: lines, instance: instance}, focus) do
    for {_id, line} <- lines, now = filled(line, instance, focus), now != line, do: now
  end

  @doc "The worker `ref` of `instance` as its snapshot has it, or nil for one the page may not show."
  @spec worker(String.t(), String.t(), atom()) :: map() | nil
  def worker(instance, ref, focus) do
    worker = Remote.worker(instance, ref)
    if worker && Remote.in_focus?(worker.domain, focus), do: worker
  end

  # `:gone` once it no longer waits for the owner here.
  defp filled(%{worker_ref: ref} = line, instance, focus) do
    worker = worker(instance, ref, focus)
    broke? = worker && WorkerComponents.remote_state(worker) in [:failed, :ended_early]
    %{line | worker: if(worker && !broke?, do: :gone, else: worker)}
  end

  defp names?(entry), do: is_binary(entry[:worker_ref])
end
