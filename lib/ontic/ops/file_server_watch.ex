defmodule Ontic.Ops.FileServerWatch do
  @interval 30_000
  @threshold 5_000

  @moduledoc """
  Watches the VM's file server, the one process every `File` call waits on,
  so a read stuck there stalls them all (ontic.platform.file_server_watchdog).

  Every `:interval` (#{@interval} ms) it times `File.stat/1` of a file of
  the running release, `:path` (the app's ontic.app by default). A stat
  with no answer within `:threshold` (#{@threshold} ms) opens an episode:
  one error line with the file server's stacktrace, as function names and
  arities, and the path of the request it is serving, and /healthz's
  `file_server` field reads degraded with that path. No stat starts while
  one waits, so an episode logs once. It ends, with one info line, when the
  stat answers.

  Each start and end of an episode also emits the telemetry events
  `[:ontic, :file_server, :stuck]` and `[:ontic, :file_server, :answered]`.

  This process never waits on the file server itself, so
  `health_field/1` answers while the file server is stuck.
  """
  use GenServer

  alias Ontic.Ops.Health

  require Logger

  # The request gen_server keeps on the file server's stack, such as
  # {read_file,<<"/a/b">>}: its name and its path term, nothing after it.
  @request ~r/^y\(\d+\)\s+\{([a-z_]+),(<<"(?:[^"\\]|\\.)*">>|<<[\d,]*>>|"(?:[^"\\]|\\.)*")/m

  @doc """
  Starts the watch. Options: `:interval`, `:threshold` and `:path`, and
  `:name` (this module by default).
  """
  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  /healthz's file_server field: "ok", "degraded: " with how long the file
  server has been stuck and on what, or "not installed" where no watch runs.
  """
  @spec health_field(GenServer.server()) :: String.t()
  def health_field(server \\ __MODULE__) do
    if GenServer.whereis(server), do: GenServer.call(server, :field), else: "not installed"
  end

  @impl GenServer
  def init(opts) do
    state = %{
      path:
        Keyword.get_lazy(opts, :path, fn -> Application.app_dir(:ontic, "ebin/ontic.app") end),
      interval: Keyword.get(opts, :interval, @interval),
      threshold: Keyword.get(opts, :threshold, @threshold),
      probe: nil,
      stuck: nil
    }

    {:ok, state, {:continue, :probe}}
  end

  @impl GenServer
  def handle_continue(:probe, state), do: {:noreply, probe(state)}

  @impl GenServer
  def handle_info(:probe, state), do: {:noreply, probe(state)}

  def handle_info({:slow, ref}, %{probe: {ref, started}} = state) do
    file_server = Process.whereis(:file_server_2)
    serving = serving(file_server)

    Logger.error(
      "Ontic.Ops.FileServerWatch: the VM's file server has not answered a File.stat " <>
        "in #{state.threshold} ms. It is serving #{serving}, at #{where(file_server)}"
    )

    :telemetry.execute([:ontic, :file_server, :stuck], %{}, %{serving: serving})
    {:noreply, %{state | stuck: %{since: started, serving: serving}}}
  end

  def handle_info({:slow, _ref}, state), do: {:noreply, state}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{probe: {ref, started}} = state) do
    if state.stuck do
      took = now() - started
      Logger.info("Ontic.Ops.FileServerWatch: the VM's file server answered after #{took} ms")
      :telemetry.execute([:ontic, :file_server, :answered], %{duration_ms: took}, %{})
    end

    Process.send_after(self(), :probe, state.interval)
    {:noreply, %{state | probe: nil, stuck: nil}}
  end

  @impl GenServer
  def handle_call(:field, _from, %{stuck: nil} = state), do: {:reply, "ok", state}

  def handle_call(:field, _from, %{stuck: stuck} = state) do
    seconds = div(now() - stuck.since, 1_000)
    {:reply, "degraded: stuck for #{seconds} s, serving #{stuck.serving}", state}
  end

  defp probe(%{probe: nil, path: path} = state) do
    {_pid, ref} = spawn_monitor(fn -> File.stat(path) end)
    Process.send_after(self(), {:slow, ref}, state.threshold)
    %{state | probe: {ref, now()}}
  end

  defp probe(state), do: state

  defp now, do: System.monotonic_time(:millisecond)

  defp where(nil), do: "nowhere: it is not running"
  defp where(pid), do: Health.where(pid)

  # The request's name and its path, read off the file server's stack: no
  # other argument, so no file contents reach the log.
  defp serving(nil), do: "nothing"

  defp serving(file_server) do
    with {:backtrace, trace} <- Process.info(file_server, :backtrace),
         [_line, request, term] <- Regex.run(@request, trace),
         {:ok, path} <- path(term) do
      "#{request} of #{path}"
    else
      _ -> "a request whose path its stack does not show"
    end
  end

  defp path(term) do
    with {:ok, tokens, _end} <- :erl_scan.string(String.to_charlist(term <> ".")),
         {:ok, path} when is_binary(path) or is_list(path) <- :erl_parse.parse_term(tokens) do
      {:ok, IO.chardata_to_string(path)}
    end
  rescue
    _error -> :error
  end
end
