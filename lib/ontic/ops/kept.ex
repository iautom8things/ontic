defmodule Ontic.Ops.Kept do
  @moduledoc """
  What Ontic keeps on this machine's disk (ontic.platform.kept_on_disk): the sizes of the database,
  of the transcripts of its sessions and of the backups, and the space that is free.

  Reading them asks for the size of every transcript, so nothing reads on a clock. The first
  who asks starts a reading in the background, and its answer holds for an hour. `current/1` never waits,
  for a linked machine's snapshot. `read/1` waits, for the page that shows them.

  A transcript is the file of an agent's own program. It counts once, however many sessions went on in it, and
  one that is gone is not counted. A part that cannot be read is nil, which means unknown.
  """
  use GenServer

  import Ecto.Query, only: [from: 2]

  alias Ontic.Harness.History.Search
  alias Ontic.Jobs.Backup
  alias Ontic.Ops.Capacity.Readings
  alias Ontic.Ops.Disk
  alias Ontic.Repo
  alias Ontic.Repo.Dialect
  alias Ontic.Sessions.Session

  @fresh_ms to_timeout(hour: 1)
  @df_ms to_timeout(second: 5)
  @most 2 ** 60
  @numbers ~w(database transcripts conversations backups nights keep free)a
  @times ~w(oldest newest_backup)a
  @unknown Map.new(@numbers ++ @times, &{&1, nil})

  @typedoc """
  Sizes are bytes. `conversations` is how many transcripts there are and `oldest` when the
  first of them began. `nights` is how many nightly backups there are, and Ontic deletes the older ones
  past `keep`.
  """
  @type t :: %{
          database: non_neg_integer() | nil,
          transcripts: non_neg_integer() | nil,
          conversations: non_neg_integer() | nil,
          oldest: DateTime.t() | nil,
          backups: non_neg_integer() | nil,
          newest_backup: DateTime.t() | nil,
          nights: non_neg_integer() | nil,
          keep: pos_integer() | nil,
          free: non_neg_integer() | nil
        }

  @doc "Options: `:name`, and `:read`, what reads, or false for a server that never does."
  def start_link(opts \\ []) do
    opts = Keyword.put_new(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: opts[:name])
  end

  @doc "The last reading, all unknown before the first one, which this starts."
  @spec current(GenServer.server()) :: t()
  def current(server \\ server()), do: ask(server, :current)

  @doc "The last reading, or a new one once that is an hour old."
  @spec read(GenServer.server()) :: t()
  def read(server \\ server()), do: ask(server, :read)

  defp server, do: Ontic.Env.get(__MODULE__, [])[:server] || __MODULE__

  defp ask(server, what) do
    GenServer.call(server, what, :infinity)
  catch
    :exit, _down -> @unknown
  end

  @impl GenServer
  def init(opts) do
    read = Keyword.get(opts, :read, &measure/0)
    {:ok, %{read: read, last: @unknown, at: nil, task: nil, waiting: []}}
  end

  @impl GenServer
  def handle_call(what, from, state) do
    state = refresh(state)

    if what == :current or state.task == nil,
      do: {:reply, state.last, state},
      else: {:noreply, %{state | waiting: [from | state.waiting]}}
  end

  @impl GenServer
  def handle_info({ref, kept}, %{task: ref} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, done(state, kept)}
  end

  # A reading that failed counts as one, so it is not tried again at once.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{task: ref} = state),
    do: {:noreply, done(state, @unknown)}

  def handle_info(_message, state), do: {:noreply, state}

  defp done(state, kept) do
    for from <- state.waiting, do: GenServer.reply(from, kept)
    %{state | last: kept, at: System.monotonic_time(:millisecond), task: nil, waiting: []}
  end

  defp refresh(%{read: false} = state), do: state
  defp refresh(%{task: task} = state) when task != nil, do: state

  defp refresh(%{at: at, read: read} = state) do
    if at != nil and System.monotonic_time(:millisecond) - at < @fresh_ms do
      state
    else
      task =
        Task.Supervisor.async_nolink(Disk.Tasks, fn ->
          Process.flag(:priority, :low)
          read.()
        end)

      %{state | task: task.ref}
    end
  end

  ## The reading

  @doc "Reads all of it now."
  @spec measure() :: t()
  def measure do
    @unknown
    |> Map.put(:database, Dialect.database_size(Repo))
    |> Map.merge(transcripts())
    |> Map.merge(Backup.kept())
    |> Map.put(:free, free())
  end

  defp transcripts do
    sessions =
      Repo.all(
        from s in Session,
          where: not is_nil(s.pointer),
          order_by: coalesce(s.started_at, s.inserted_at),
          select: %{
            harness: s.harness,
            pointer: s.pointer,
            external_path: s.external_path,
            at: coalesce(s.started_at, s.inserted_at)
          }
      )

    found =
      sessions
      |> Enum.uniq_by(&{&1.harness, &1.pointer, &1.external_path})
      |> Enum.flat_map(fn session ->
        with {:ok, path} <- Search.locate(session), do: [{path, session.at}], else: (_ -> [])
      end)
      |> Enum.uniq_by(&elem(&1, 0))
      |> Enum.flat_map(fn {path, at} ->
        if bytes = size(path), do: [{bytes, at}], else: []
      end)

    %{
      transcripts: found |> Enum.map(&elem(&1, 0)) |> Enum.sum(),
      conversations: length(found),
      oldest: with([{_bytes, at} | _] <- found, do: at, else: (_ -> nil))
    }
  end

  defp size(path) do
    with {:ok, %{type: :regular, size: bytes}} <- Disk.stat(path), do: bytes, else: (_ -> nil)
  end

  # The disk the database and the backups lie on.
  defp free, do: [Ontic.Paths.state_dir()] |> Readings.df(@df_ms) |> Readings.parse_df()

  ## Between machines

  @doc "What a linked machine reads: the known values alone, or nil with none."
  @spec to_json(t()) :: map() | nil
  def to_json(kept) do
    known = for {key, value} <- kept, value != nil, into: %{}, do: {Atom.to_string(key), value}
    if known != %{}, do: known
  end

  @doc "The values in a linked machine's `json`, or nil. An older release sends none."
  @spec from_json(term()) :: t() | nil
  def from_json(%{} = json) do
    @unknown
    |> Map.merge(Map.new(@numbers, &{&1, number(json[Atom.to_string(&1)])}))
    |> Map.merge(Map.new(@times, &{&1, time(json[Atom.to_string(&1)])}))
  end

  def from_json(_none), do: nil

  defp number(n) when is_integer(n) and n in 0..@most//1, do: n
  defp number(_odd), do: nil

  defp time("" <> text) do
    with {:ok, at, _offset} <- DateTime.from_iso8601(text), do: at, else: (_ -> nil)
  end

  defp time(_odd), do: nil
end
