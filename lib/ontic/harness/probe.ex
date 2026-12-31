defmodule Ontic.Harness.Probe do
  @moduledoc """
  Runs a harness's program for a moment to ask it something, with no session and
  no model (ontic.harness.probe.req.no_leftovers).

  `run/3` starts the program, lets the caller talk to it and stops it with its
  whole process group. A watcher does so when the caller is killed first, as a
  scan's task is at its deadline: an `after` never runs then, and a program that
  waits for something, such as a security check of the system, would stay for good.

  `background/4` is for the probes Ontic starts by itself. After two failed starts
  in a row it asks the program again only after a wait, 5 minutes first and twice
  as long each time, up to an hour. A probe that gets an answer, a changed program
  file and `retry/0` each end the wait. A session never waits: it uses `run/3`.
  """

  alias Ontic.Ops.Cmd

  @options [:stdin, :stdout, :stderr, :monitor, :kill_group, {:group, 0}, {:kill_timeout, 1}]
  @leave_ms 2_000
  @first_wait to_timeout(minute: 5) * 1_000
  @longest_wait to_timeout(hour: 1) * 1_000

  @doc """
  Starts `argv` with `options` (`:cd` and `:env`) and returns what `talk` returns for
  its OS process id. The program's output comes to the caller as erlexec's messages.
  `{:error, {:not_started, reason}}` when it cannot start.
  """
  @spec run([String.t()], list(), (pos_integer() -> result)) ::
          result | {:error, {:not_started, term()}}
        when result: term()
  def run(argv, options, talk) do
    case :exec.run(argv, options ++ @options) do
      {:ok, pid, os_pid} ->
        watcher = watch(self(), os_pid)

        try do
          result = talk.(os_pid)
          # A program that did not answer gets no time to leave by itself.
          if match?({:error, _}, result), do: stop(pid, os_pid, 0), else: stop(pid, os_pid)
          result
        catch
          kind, reason ->
            stop(pid, os_pid, 0)
            :erlang.raise(kind, reason, __STACKTRACE__)
        after
          send(watcher, :done)
        end

      {:error, reason} ->
        {:error, {:not_started, reason}}
    end
  end

  defp watch(caller, os_pid) do
    spawn(fn ->
      ref = Process.monitor(caller)

      receive do
        :done -> :ok
        {:DOWN, ^ref, :process, _pid, _reason} -> Cmd.stop(os_pid)
      end
    end)
  end

  # Closes stdin, waits a moment for the program to exit, then stops it.
  defp stop(pid, os_pid, leave_ms \\ @leave_ms) do
    _ = :exec.send(os_pid, :eof)

    receive do
      {:DOWN, ^os_pid, :process, ^pid, _reason} -> :ok
    after
      leave_ms ->
        Cmd.stop(os_pid)

        receive do
          {:DOWN, ^os_pid, :process, ^pid, _reason} -> :ok
        after
          5_000 -> :ok
        end
    end

    flush(os_pid)
  catch
    _kind, _reason -> :ok
  end

  defp flush(os_pid) do
    receive do
      {stream, ^os_pid, _chunk} when stream in [:stdout, :stderr] -> flush(os_pid)
    after
      0 -> :ok
    end
  end

  @doc """
  Runs `probe` for the program `exe`, or answers `:waiting` without a start while the
  wait after its last failed starts runs. `started?` says of the probe's result
  whether the program answered at all. `now` is in microseconds, so two probes in a row
  never fall together. A test passes one, and the probe then takes no time.
  """
  @spec background(Path.t(), (-> result), (result -> boolean()), integer() | nil) ::
          result | :waiting
        when result: term()
  def background(exe, probe, started?, now \\ nil) do
    began = now || clock()

    if waiting?(waits()[exe], exe, began) do
      :waiting
    else
      result = probe.()
      if started?.(result), do: passed(exe), else: failed(exe, began, now || clock())
      result
    end
  end

  defp clock, do: System.monotonic_time(:microsecond)

  @doc "Ends every wait, so the next probe asks at once: the owner tapped a check."
  @spec retry() :: :ok
  def retry do
    :persistent_term.erase(__MODULE__)
    :ok
  end

  defp waiting?(%{until: until, file: file}, exe, now),
    do: now < until and file == Ontic.Canary.identity(exe)

  defp waiting?(nil, _exe, _now), do: false

  # The profiles of one harness are asked side by side, so a probe that began before the
  # last failure was known is part of the same failure.
  defp failed(exe, began, ended) do
    file = Ontic.Canary.identity(exe)

    case waits()[exe] do
      %{file: ^file, failed_at: at} when began < at -> :ok
      %{file: ^file, failures: failures} -> wait(exe, file, failures + 1, ended)
      _first_or_changed -> wait(exe, file, 1, ended)
    end
  end

  defp wait(exe, file, failures, now) do
    wait = %{file: file, failures: failures, failed_at: now, until: until(failures, now)}
    waits() |> Map.put(exe, wait) |> put()
  end

  defp until(1, now), do: now
  defp until(n, now), do: now + min(@first_wait * 2 ** min(n - 2, 10), @longest_wait)

  defp passed(exe) do
    if is_map_key(waits(), exe), do: waits() |> Map.delete(exe) |> put()
    :ok
  end

  defp waits, do: :persistent_term.get(__MODULE__, %{})
  defp put(waits), do: :persistent_term.put(__MODULE__, waits)
end
