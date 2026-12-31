defmodule OnticWeb.Peer.SnapshotNews do
  @moduledoc """
  Writes one line an hour into the log about the snapshots that linked machines read
  (ontic.access.req.peer_snapshot_reads): how many, how many of them in full and how many bytes,
  and what had changed for a full one. That is the name of a list, or of a field in its rows when
  it holds the same rows as before. It ends with the largest fields of the last full one, in KiB
  and rows. The line has names of fields and numbers, and nothing of what
  is in them. It also comes when Ontic stops, so no hour is lost.

  Options, for tests: `:name`, which
  `config :ontic, OnticWeb.Peer.SnapshotNews, name: name` calls.
  """
  use GenServer

  require Logger

  @hour_ms to_timeout(hour: 1)
  @ids ~w(key ref id slug)
  @none %{reads: 0, full: 0, bytes: 0, changed: %{}, last: %{}}
  @largest 6

  @type size :: {bytes :: non_neg_integer(), rows :: non_neg_integer()}
  @type parts :: %{String.t() => {integer(), %{String.t() => integer()}, size()}}

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  What `snapshot` holds as hashes: of each field, and in a list of rows of each of theirs. With
  the size of each field.
  """
  @spec parts(map()) :: parts()
  def parts(snapshot), do: Map.new(snapshot, fn {field, value} -> {field, part(value)} end)

  defp part([%{} | _] = list) do
    rows = for row <- list, do: {Enum.find_value(@ids, &row[&1]), row}
    fields = for {id, row} <- rows, {field, value} <- row, do: {field, {id, value}}

    {:erlang.phash2(Enum.map(rows, &elem(&1, 0))),
     fields |> Enum.group_by(&elem(&1, 0), &elem(&1, 1)) |> Map.new(&hashed/1),
     {bytes(list), length(list)}}
  end

  defp part(value), do: {:erlang.phash2(value), %{}, {bytes(value), 0}}

  defp bytes(value), do: value |> Jason.encode_to_iodata!() |> IO.iodata_length()

  defp hashed({field, values}), do: {field, :erlang.phash2(values)}

  @doc "Counts a read by the machine `peer`: `:same`, or the parts and the bytes it got."
  @spec read(String.t() | nil, :same | {parts(), non_neg_integer()}) :: :ok
  def read(peer, answer), do: GenServer.cast(server(), {:read, peer, answer})

  defp server, do: Ontic.Env.get(__MODULE__, [])[:name] || __MODULE__

  @impl GenServer
  def init(_opts) do
    Process.flag(:trap_exit, true)
    Process.send_after(self(), :hour, @hour_ms)
    {:ok, %{had: %{}, seen: @none}}
  end

  @impl GenServer
  def handle_cast({:read, _peer, :same}, state),
    do: {:noreply, update_in(state.seen.reads, &(&1 + 1))}

  def handle_cast({:read, peer, {parts, bytes}}, %{had: had, seen: seen} = state) do
    changed =
      for name <- changed(had[peer], parts), reduce: seen.changed do
        counts -> Map.update(counts, name, 1, &(&1 + 1))
      end

    seen = %{
      reads: seen.reads + 1,
      full: seen.full + 1,
      bytes: seen.bytes + bytes,
      changed: changed,
      last: parts
    }

    {:noreply, %{state | had: Map.put(had, peer, parts), seen: seen}}
  end

  @impl GenServer
  def handle_info(:hour, state) do
    Process.send_after(self(), :hour, @hour_ms)
    tell(state.seen)
    {:noreply, %{state | seen: @none}}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_why, state), do: tell(state.seen)

  defp changed(nil, _parts), do: ["first read"]

  # A read in full of what it had already, as with no tag, counts as "nothing".
  defp changed(before, parts) do
    names =
      Enum.flat_map(differ(before, parts), fn field ->
        case {before[field], parts[field]} do
          {{rows, had, _}, {rows, has, _}} when had != has ->
            for name <- differ(had, has), do: "#{field}.#{name}"

          _other_rows ->
            [field]
        end
      end)

    if names == [], do: ["nothing"], else: names
  end

  defp differ(had, has),
    do: for({name, _} <- Map.merge(had, has), had[name] != has[name], do: name)

  defp tell(%{reads: 0}), do: :ok

  defp tell(seen) do
    changed =
      seen.changed
      |> Enum.sort_by(fn {name, count} -> {-count, name} end)
      |> Enum.map_join(", ", fn {name, count} -> "#{name} #{count}" end)

    Logger.info(
      "Linked machines read the snapshot #{seen.reads} times, #{seen.full} in full, " <>
        "#{div(seen.bytes, 1024)} KiB. Changed: #{changed}. Largest: #{largest(seen.last)}"
    )
  end

  defp largest(parts) do
    parts
    |> Enum.map(fn {field, {_hash, _fields, size}} -> {size, field} end)
    |> Enum.sort(:desc)
    |> Enum.take(@largest)
    |> Enum.map_join(", ", fn {{bytes, rows}, field} ->
      "#{field} #{Float.round(bytes / 1024, 1)}" <> if(rows > 0, do: " in #{rows} rows", else: "")
    end)
  end
end
