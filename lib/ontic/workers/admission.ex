defmodule Ontic.Workers.Admission do
  @moduledoc """
  Whether this machine takes a start that a linked one sends without the owner
  having named this machine (ontic.workers.admission,
  ontic.decision.where_work_starts). `place` says how it came: "auto" moved by
  itself, "spread" was sent out on purpose and "host" came because the owner saved this
  machine as the Host for workers there (ontic.workers.host). A start with no `place` was asked
  for by this machine's name and queues here as ever.

  It answers one of four words before it prepares anything: accepted, existing,
  busy when the work would have to wait, and ineligible with the reason. The
  `:starting` row that `Ontic.Workers` writes under its lock holds the place, so
  `busy/2` runs under that lock too. A reading that is unknown never says busy.

  `in_turn/2` keeps worktree setups to two at a time, for every start here.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{HostCatalog, Instances, Ops, Repo}
  alias Ontic.Workers.Worker

  @places ~w(auto spread host)
  # The ways that also need the owner's switch for work that comes by itself. Take
  # "spread" out and one sent out on purpose needs only `may_start_here`, as "host" does.
  @by_itself ~w(auto spread)
  @setups 2
  @poll_ms 250
  # A setup that hangs must not hold up the others for good.
  @patience_ms to_timeout(minute: 10)

  # First guesses, to be set once real choices are on record.
  @cpu_free 0.15
  @memory_free 0.1
  @memory_stall 20
  @disk_free 10 * 2 ** 30

  @doc "The ways a start comes without this machine's name."
  @spec places() :: [String.t()]
  def places, do: @places

  @doc """
  Whether a linked machine's agent may start work here this way: when asked by
  name, or by itself, which the owner turns on for each machine. The owner on a
  linked machine starts work here by name always, and by itself as its agents do.
  """
  @spec allowed(Ontic.Ledger.actor(), String.t() | nil) :: :ok | {:error, String.t()}
  def allowed({:remote_agent, peer, _agent, _session, _domain}, place) do
    cond do
      not Instances.may_start_here?(peer) ->
        {:error, Instances.refusal(peer, :start)}

      place in @by_itself and not Instances.spillover_here?(peer) ->
        {:error, "#{Instances.name()} takes no work from #{peer} by itself."}

      true ->
        :ok
    end
  end

  def allowed({:owner, "peer:" <> peer}, place) when place in @by_itself,
    do: allowed({:remote_agent, peer, nil, nil, nil}, place)

  def allowed(_actor, _place), do: :ok

  @doc "Why the login a start would run on does not work here, or :ok. An unknown one passes."
  @spec login(%{harness: atom(), profile: String.t()}, String.t() | nil) ::
          :ok | {:error, String.t()}
  def login(_run, nil), do: :ok

  def login(%{harness: harness, profile: profile}, _place) do
    snapshot = HostCatalog.snapshot()
    label = Ontic.Harness.label(harness)

    cond do
      off = Instances.Harnesses.refusal(harness) ->
        {:error, "On #{Instances.name()}: #{off}"}

      harness not in Instances.enabled_harnesses() ->
        {:error, "#{Instances.name()} does not run #{label}."}

      HostCatalog.installed?(snapshot, harness, profile) == false ->
        {:error, "#{Instances.name()} has no #{label} login for this work."}

      HostCatalog.signed_out?(snapshot, harness, profile) ->
        {:error, "#{label} is signed out on #{Instances.name()}."}

      true ->
        :ok
    end
  end

  @doc """
  Why a start with a `:place` would have to wait here, or nil. `queue?` says
  whether it would queue. `:work` "light" needs a free place and a disk that is not low,
  since it mostly waits for a model. Call it under the workers lock.
  """
  @spec busy(keyword() | map(), boolean()) :: String.t() | nil
  def busy(opts, queue?) do
    cond do
      opts[:place] == nil -> nil
      queue? -> "#{Instances.name()} has no free place for a worker."
      Ops.Quiet.updating?() -> "#{Instances.name()} waits to restart for an update."
      Ops.Quiet.draining?() -> "#{Instances.name()} is being prepared for teardown."
      setups() >= @setups -> "#{Instances.name()} is still setting up #{@setups} workers."
      low_disks() != [] -> "A disk of #{Instances.name()} is almost full."
      opts[:work] == "light" -> nil
      short = short(capacity()) -> "#{Instances.name()} is short of #{short}."
      true -> nil
    end
  end

  defp setups, do: Repo.one(from w in Worker, where: w.status == :starting, select: count(w.id))

  # The disks of Ontic and its database too, while `short/1` knows that of the worktrees.
  defp low_disks do
    read = Ontic.Env.get(__MODULE__, [])[:low_disks] || (&Ops.DiskWatch.low/0)
    read.()
  end

  defp capacity do
    read = Ontic.Env.get(__MODULE__, [])[:capacity] || (&Ops.Capacity.current/0)
    read.()
  end

  @doc "What a heavy worker would lack on a machine with `capacity`, or nil."
  @spec short(Ops.Capacity.t()) :: String.t() | nil
  def short(%{memory_total: total, memory_free: free} = capacity) do
    cond do
      below?(capacity.cpu_free, @cpu_free) -> "free CPU"
      capacity.memory_level == :critical -> "memory"
      total != nil and below?(free, total * @memory_free) -> "memory"
      capacity.memory_stall != nil and capacity.memory_stall > @memory_stall -> "memory"
      below?(capacity.disk_free, @disk_free) -> "disk space"
      true -> nil
    end
  end

  defp below?(nil, _least), do: false
  defp below?(value, least), do: value < least

  @doc "The answer to a start with a `place`: what kept it from running is a word, not an error."
  @spec answer({:ok, map()} | {:error, String.t()}, String.t() | nil) ::
          {:ok, map()} | {:error, String.t()}
  def answer(result, nil), do: result
  def answer({:ok, answer}, _place), do: {:ok, Map.put_new(answer, :admission, "existing")}
  def answer({:error, why}, _place), do: {:ok, %{admission: "ineligible", message: why}}

  @doc """
  Runs `setup` when fewer than two others run here, and waits until then. The
  turn ends with the process that has it. `cancelled?` is asked while it waits;
  then the answer is `:cancelled`.
  """
  @spec in_turn((-> result), (-> boolean())) :: result | :cancelled when result: var
  def in_turn(setup, cancelled?) do
    in_turn(setup, cancelled?, System.monotonic_time(:millisecond) + @patience_ms)
  end

  defp in_turn(setup, cancelled?, until) do
    turn = Enum.find(1..@setups, &:global.set_lock(turn(&1), [node()], 0))

    cond do
      turn ->
        try do
          setup.()
        after
          :global.del_lock(turn(turn), [node()])
        end

      System.monotonic_time(:millisecond) > until ->
        setup.()

      cancelled?.() ->
        :cancelled

      true ->
        Process.sleep(@poll_ms)
        in_turn(setup, cancelled?, until)
    end
  end

  # Tests that run side by side each have turns of their own.
  defp turn(n), do: {{__MODULE__, Ontic.Env.async_owner(), n}, self()}
end
