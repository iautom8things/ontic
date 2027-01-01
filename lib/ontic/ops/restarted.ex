defmodule Ontic.Ops.Restarted do
  @moduledoc """
  Whether somebody restarted Ontic or its machine, and Ontic still catches up
  (ontic.attention.restarted).

  A stop in order leaves a file with its time (`stopped/0`). The next start takes it away. Without
  one the last Ontic crashed or lost its power, and then nothing here says a word. A stop for an
  update is not told either, since the pages say what the update does.

  After such a stop `at/0` has the time of the start until the first round of reads went well, at
  most 10 minutes. Home shows one calm line for it, and what Ontic tries again by itself is no
  failure meanwhile (`Ontic.PrWatcher.Poller`).
  """
  use GenServer, restart: :transient

  import Ecto.Query, only: [from: 2]
  import Ontic.Repo.Dialect, only: [query_error: 0]

  alias Ontic.{Attention, Paths, Repo}
  alias Ontic.Ops.Quiet
  alias Ontic.PrWatcher.Watch
  alias Ontic.Runtime.Recovery

  @limit_s 10 * 60
  @look_ms to_timeout(second: 5)
  # A disk that hangs must not hold up the stop.
  @write_ms 1_000

  @doc "Leaves the mark of a stop in order. Takes a second at most and never fails."
  @spec stopped(pos_integer()) :: :ok
  def stopped(limit_ms \\ @write_ms) do
    path = path()
    callers = [self() | Process.get(:"$callers", [])]

    {pid, ref} =
      spawn_monitor(fn ->
        Process.put(:"$callers", callers)
        mark = %{"at" => DateTime.utc_now(), "update" => Quiet.draining?()}
        File.write(path, Jason.encode!(mark))
      end)

    receive do
      {:DOWN, ^ref, _, _, _} -> :ok
    after
      limit_ms ->
        Process.demonitor(ref, [:flush])
        Process.exit(pid, :kill)
        :ok
    end
  end

  @doc "When Ontic started after such a stop, while it still catches up, or nil."
  @spec at() :: DateTime.t() | nil
  def at, do: :persistent_term.get(key(), nil)

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl GenServer
  def init(opts) do
    Ontic.Env.adopt_callers(opts[:callers])

    if on_purpose?(take()) do
      now = DateTime.utc_now()
      :persistent_term.put(key(), now)
      Process.send_after(self(), :look, @look_ms)
      {:ok, now}
    else
      # This server itself can have started again.
      :persistent_term.erase(key())
      :ignore
    end
  end

  @impl GenServer
  def handle_info(:look, since) do
    if over?(since, DateTime.utc_now()) do
      {:stop, :normal, since}
    else
      Process.send_after(self(), :look, @look_ms)
      {:noreply, since}
    end
  end

  @impl GenServer
  def terminate(_reason, _since) do
    :persistent_term.erase(key())
    Attention.broadcast()
  end

  @doc false
  # The mark of the last stop, or nil. It counts for one start.
  def take do
    path = path()

    with {:ok, text} <- File.read(path),
         :ok <- File.rm(path),
         {:ok, %{} = mark} <- Jason.decode(text) do
      mark
    else
      _none_or_unreadable -> nil
    end
  end

  @doc false
  def on_purpose?(mark), do: match?(%{"at" => _, "update" => false}, mark)

  @doc false
  # Every source that Ontic reads by itself answered since `since`, or the time is up.
  def over?(since, now) do
    DateTime.diff(now, since) >= @limit_s or
      (Recovery.ready?() and Attention.read?() and not unread_pr?(since))
  rescue
    # A database that is not there yet has not caught up.
    _error in [query_error(), DBConnection.ConnectionError] -> false
  end

  defp unread_pr?(since) do
    Repo.exists?(
      from w in Watch,
        where: w.status == :active,
        where: is_nil(w.last_succeeded_at) or w.last_succeeded_at < ^since
    )
  end

  # A test has a key of its own.
  defp key, do: {__MODULE__, Ontic.Env.test_topic("restarted")}
  defp path, do: Path.join(Paths.state_dir(), "stopped-in-order.json")
end
