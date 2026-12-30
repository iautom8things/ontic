defmodule Ontic.Ontology.Sync.Digests do
  @moduledoc """
  Keeps the marks of a project's facts in memory until one of them changes, so that a run
  with nothing new reads nothing. They are kept as text, 52 bytes for a fact, so 20,000 facts
  take a megabyte.

  Each committed change to a fact, a source or a derivation bumps the project's number. An
  entry counts only while the number is the one from before it was read. After an hour an
  entry is read again, for what no fact change tells, such as a node that moved to another
  domain, and a sweep forgets what nobody asked for since. Without this process every call
  reads the database.
  """
  use GenServer

  alias Ontic.Ontology.Sync.{Refused, Rows}
  alias Ontic.Projects.Project

  @table __MODULE__
  @keep_ms :timer.hours(1)
  @sweep_ms :timer.minutes(15)
  @topics ~w(facts:global fact_sources:global fact_derivations:global)

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  The marks of the project's facts in their buckets, and one digest for each bucket. With
  `machine`, a fact this one refused to take from it shows the mark it has there
  (`Ontic.Ontology.Sync.Refused`).
  """
  @spec get(Project.t(), String.t() | nil) :: %{
          marks: %{(0..255) => binary()},
          digests: %{(0..255) => String.t()}
        }
  def get(project, machine \\ nil)
  def get(%Project{} = project, nil), do: kept(project.id, nil, fn -> read(project) end)

  def get(%Project{} = project, machine) do
    kept(project.id, machine, fn ->
      project |> get() |> towards(Refused.towards(project.id, machine))
    end)
  end

  defp kept(id, machine, read) do
    if :ets.whereis(@table) == :undefined do
      read.()
    else
      now = System.monotonic_time(:millisecond)
      number = number(id)
      key = {id, machine}

      case :ets.lookup(@table, key) do
        [{^key, ^number, until, entry}] when now < until ->
          entry

        _old ->
          entry = read.()
          :ets.insert(@table, {key, number, now + @keep_ms, entry})
          entry
      end
    end
  end

  # A refusal counts while the fact here is still what it was then.
  defp towards(entry, refusals) do
    refusals
    |> Enum.group_by(fn {id, _mark, _here} -> bucket(id) end)
    |> Enum.reduce(entry, fn {bucket, refusals}, entry ->
      marks = entry.marks |> Map.get(bucket, "") |> split()

      marks =
        for {id, mark, here} <- refusals, marks[id] == here, into: marks, do: {id, mark}

      if marks == %{},
        do: entry,
        else: %{
          marks: Map.put(entry.marks, bucket, join(marks)),
          digests: Map.put(entry.digests, bucket, digest(join(marks)))
        }
    end)
  end

  @doc "A fact of the project changed."
  @spec changed(String.t() | :all) :: :ok
  def changed(id) do
    if :ets.whereis(@table) != :undefined,
      do: :ets.update_counter(@table, {:number, id}, 1, {{:number, id}, 0})

    :ok
  end

  @doc "Forgets the entries that are over at `now`, in monotonic milliseconds. Answers how many."
  @spec sweep(integer()) :: non_neg_integer()
  def sweep(now),
    do: :ets.select_delete(@table, [{{:_, :_, :"$1", :_}, [{:"=<", :"$1", now}], [true]}])

  @doc "The marks of one bucket by the fact's id."
  @spec split(binary()) :: %{String.t() => String.t()}
  def split(bucket) do
    for <<id::binary-size(36), mark::binary-size(16) <- bucket>>, into: %{}, do: {id, mark}
  end

  defp number(id) do
    for key <- [:all, id] do
      case :ets.lookup(@table, {:number, key}) do
        [{_key, number}] -> number
        [] -> 0
      end
    end
  end

  defp read(project) do
    marks =
      project
      |> Rows.marks()
      |> Enum.group_by(fn {id, _mark} -> bucket(id) end)
      |> Map.new(fn {bucket, marks} -> {bucket, join(marks)} end)

    %{marks: marks, digests: Map.new(marks, fn {bucket, marks} -> {bucket, digest(marks)} end)}
  end

  defp bucket(<<_id::binary-size(34), bucket::binary>>), do: String.to_integer(bucket, 16)

  # Sorted, so that both sides join the same bytes.
  defp join(marks),
    do: marks |> Enum.map(fn {id, mark} -> id <> mark end) |> Enum.sort() |> IO.iodata_to_binary()

  defp digest(marks),
    do: :sha256 |> :crypto.hash(marks) |> binary_part(0, 8) |> Base.encode16(case: :lower)

  @impl GenServer
  def init(_opts) do
    :ets.new(@table, [:named_table, :public, read_concurrency: true])
    Enum.each(@topics, &Phoenix.PubSub.subscribe(Ontic.PubSub, &1))
    Process.send_after(self(), :sweep, @sweep_ms)
    {:ok, nil}
  end

  # A derivation has no project.
  @impl GenServer
  def handle_info({:ledger_changed, %{project_ids: ids, tables: tables}}, state) do
    if ids == [] or "fact_derivations" in tables,
      do: changed(:all),
      else: Enum.each(ids, &changed/1)

    {:noreply, state}
  end

  def handle_info(:sweep, state) do
    sweep(System.monotonic_time(:millisecond))
    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}
end
