defmodule Ontic.Ops.Cmd do
  @moduledoc """
  Runs bounded OS commands in an unlinked process that watches its caller.
  Use a leaf for a binary that starts no children, and a group for a command
  that can start children. Neither runner logs the command or its output.

  A quiet boot (`Ontic.Application.quiet?/0`) runs only the commands in `@quiet`,
  which read files or screen text on this machine. Any other gives
  `{:error, :quiet}`, since it could reach an outside service.
  """

  require Logger

  @timeout to_timeout(second: 30)
  @cleanup_ms 500
  @stop_every_ms 1_000
  @stop_rounds 30
  @leaf_max_bytes 16 * 1024 * 1024
  @input_chunk 64_000
  @quiet ~w(sqlite3 secret-scan)
  @setpgid_eperm "Cannot set effective group to 0: Operation not permitted"

  @doc "Runs a single executable. Options include :timeout, :max_bytes and :stderr_to_stdout."
  def run_leaf(executable, args, opts) do
    isolated(executable, fn caller ->
      case System.find_executable(executable) do
        nil ->
          {:error, :enoent}

        exe ->
          port_opts = [:binary, :exit_status, :use_stdio, :in, args: args]

          port_opts =
            if opts[:stderr_to_stdout], do: [:stderr_to_stdout | port_opts], else: port_opts

          port = Port.open({:spawn_executable, exe}, port_opts)
          leaf(port, caller, deadline(opts), Keyword.get(opts, :max_bytes, @leaf_max_bytes), [])
      end
    end)
  end

  @doc """
  Runs an executable, given by its whole path, in its own process group. A bare name is not
  looked up and ends with code 1. Accepts :timeout, :env and :cd.
  Pass a binary as :input to send it on stdin followed by EOF. If the command
  exits while input is still being sent, returns {:error, :stdin_closed}.
  Output is combined unless :separate_stderr? is true, in which case output
  is {stdout, stderr}. A signal is reported as {:signal, name}.
  Set :retry_sighup? only when the command is safe to repeat.
  """
  def run_group(executable, args, opts) do
    isolated(executable, fn caller -> group(executable, args, opts, caller, deadline(opts)) end)
  end

  @doc """
  Run a command without input under an absolute monotonic millisecond deadline.
  A late erlexec reply can only start a waiting shell. It needs a signal from
  the live owner before it can exec the command, and dies with that owner.
  Tests put another program in the place of that shell with :shell.
  """
  def run_guarded(executable, args, deadline, opts) do
    # Reserve part of the absolute budget to reap descendants after exit.
    run_until = deadline - min(@cleanup_ms, div(remaining(deadline), 4))

    isolated(executable, fn caller ->
      Process.flag(:trap_exit, true)
      gate = ~S(printf . && IFS= read -r line && [ "$line" = start ] && exec "$@" </dev/null)
      shell = Keyword.get(opts, :shell, "/bin/sh")
      command = [shell, "-c", gate, "guard", executable | args]

      options =
        [{:group, 0}, :kill_group, {:kill_timeout, 1}, :stdin, :stdout, :stderr] ++
          Keyword.take(opts, [:env, :cd])

      guarded(command, options, caller, run_until, deadline, true)
    end)
  end

  defp guarded(command, options, caller, run_until, deadline, retry?) do
    with ms when ms > 0 <- remaining(run_until),
         {:ok, pid, os_pid} <-
           :exec.run_link(command, [{:timeout, remaining(deadline)} | options], ms) do
      result = group_output(pid, os_pid, caller, run_until, :waiting, {[], []})

      # erlexec reports leader exit before its group cleanup completes.
      cleanup = min(deadline, System.monotonic_time(:millisecond) + @cleanup_ms)

      with :ok <- reap_group(os_pid, cleanup) do
        case result do
          {:started, reply} ->
            reply

          {:ok, {@setpgid_eperm <> "\n", 1}} when retry? ->
            if caller_down?(caller),
              do: {:error, :caller_down},
              else: guarded(command, options, caller, run_until, deadline, false)

          other ->
            other
        end
      end
    else
      0 -> {:error, :timeout}
      error -> error
    end
  end

  defp start_guarded(pid, os_pid, caller, deadline) do
    if caller_down?(caller) do
      {:error, :caller_down}
    else
      # Keep the deadline active even if the erlexec server stops responding.
      spawn(fn ->
        if remaining(deadline) > 0, do: safely(fn -> :exec.send(pid, "start\n") end)
      end)

      {:started, group_output(pid, os_pid, caller, deadline, false, {[], []})}
    end
  end

  defp caller_down?(caller) do
    receive do
      {:DOWN, ^caller, :process, _, _} -> true
    after
      0 -> false
    end
  end

  defp reap_group(pid, deadline) when pid > 1 do
    case group_signal(pid, "-KILL") do
      :gone -> :ok
      :sent -> await_group_exit(pid, deadline)
      :unknown -> {:error, :group_cleanup_failed}
    end
  end

  defp await_group_exit(pid, deadline) do
    case group_signal(pid, "-0") do
      :gone ->
        :ok

      :sent ->
        case remaining(deadline) do
          0 ->
            {:error, :group_cleanup_failed}

          ms ->
            receive do
            after
              min(ms, 5) -> await_group_exit(pid, deadline)
            end
        end

      :unknown ->
        {:error, :group_cleanup_failed}
    end
  end

  @doc """
  Kills every process in the group `os_pid` leads. The `--` matters: without
  it, the kill most Linux systems ship reads only the first digit of a negative
  id, so -1234 becomes -1, every process the user owns.
  """
  def kill_group(os_pid) when is_integer(os_pid) and os_pid > 1,
    do: System.cmd("/bin/kill", ["-KILL", "--", "-#{os_pid}"], stderr_to_stdout: true)

  @doc """
  Stops a command that `:exec.run/2` started, and returns at once. erlexec asks it to end
  and kills it after its `:kill_timeout`.

  A process of its own then asks again every second until the command is gone
  (ontic.platform.stopped_commands_end). erlexec's helper forgets the kill when it wakes in
  the very microsecond of the deadline, up to version 2.7.0. That is rare, but the command
  then lives for good. A stop after the deadline kills, and one before it changes nothing.
  """
  @spec stop(pos_integer()) :: :ok
  def stop(os_pid) when is_integer(os_pid) do
    exec_pid = :exec.pid(os_pid)
    _ = :exec.stop(os_pid)
    spawn(fn -> safely(fn -> stop_again(os_pid, exec_pid, @stop_rounds) end) end)
    :ok
  catch
    # Without erlexec none of its commands is left.
    :exit, _reason -> :ok
  end

  defp stop_again(os_pid, _exec_pid, 0),
    do: Logger.warning("The command with process id #{os_pid} did not end when it was stopped.")

  defp stop_again(os_pid, exec_pid, rounds) do
    Process.sleep(@stop_every_ms)

    if os_pid in :exec.which_children() and :exec.pid(os_pid) in [exec_pid, :undefined] do
      _ = :exec.stop(os_pid)
      stop_again(os_pid, exec_pid, rounds - 1)
    else
      :ok
    end
  end

  defp group_signal(pid, signal) do
    case System.cmd("/bin/kill", [signal, "--", "-#{pid}"],
           env: [{"LC_ALL", "C"}],
           stderr_to_stdout: true
         ) do
      {_, 0} -> :sent
      {message, _} -> if String.contains?(message, "No such process"), do: :gone, else: :unknown
    end
  end

  defp isolated(executable, fun) do
    if Ontic.Application.quiet?() and Path.basename(executable) not in @quiet,
      do: {:error, :quiet},
      else: isolated(fun)
  end

  defp isolated(fun) do
    owner = self()
    reply = make_ref()

    {helper, monitor} =
      spawn_monitor(fn ->
        caller = Process.monitor(owner)
        send(owner, {reply, safely(fn -> fun.(caller) end)})
      end)

    receive do
      {^reply, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^helper, _reason} ->
        {:error, :runner_stopped}
    end
  end

  defp safely(fun) do
    fun.()
  rescue
    error in ErlangError -> {:error, error.original}
    ArgumentError -> {:error, :badarg}
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _reason -> {:error, :runner_stopped}
  end

  defp leaf(port, caller, deadline, bytes_left, out) do
    wait = remaining(deadline)

    if wait == 0 do
      stop_leaf(port, :timeout)
    else
      receive do
        {^port, {:data, chunk}} when byte_size(chunk) <= bytes_left ->
          leaf(port, caller, deadline, bytes_left - byte_size(chunk), [chunk | out])

        {^port, {:data, _chunk}} ->
          stop_leaf(port, :max_bytes)

        {^port, {:exit_status, code}} ->
          {:ok, {joined(out), code}}

        {:DOWN, ^caller, :process, _pid, _reason} ->
          stop_leaf(port, :caller_down)
      after
        wait -> stop_leaf(port, :timeout)
      end
    end
  end

  defp stop_leaf(port, reason) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} ->
        System.cmd("/bin/kill", ["-KILL", Integer.to_string(pid)], stderr_to_stdout: true)

      nil ->
        :ok
    end

    {:error, reason}
  end

  defp group(executable, args, opts, caller, deadline) do
    input = opts[:input]
    stdin = if is_binary(input), do: [:stdin], else: []

    exec_opts =
      [{:group, 0}, :kill_group, {:kill_timeout, 1}, :monitor, :stdout, :stderr] ++
        stdin ++
        Keyword.take(opts, [:env, :cd])

    with {:ok, pid, os_pid} <- :exec.run([executable | args], exec_opts) do
      case group_io(pid, os_pid, caller, deadline, opts[:separate_stderr?], input) do
        {:ok, {_, {:signal, :sighup}}} = result ->
          if opts[:retry_sighup?] == true and remaining(deadline) > 0 do
            group(executable, args, Keyword.delete(opts, :retry_sighup?), caller, deadline)
          else
            result
          end

        :retry_setpgid ->
          if Keyword.get(opts, :retry_setpgid?, true) and remaining(deadline) > 0 do
            group(executable, args, Keyword.put(opts, :retry_setpgid?, false), caller, deadline)
          else
            {:ok, {setpgid_error_output(opts[:separate_stderr?]), 1}}
          end

        result ->
          result
      end
    end
  end

  defp group_io(pid, os_pid, caller, deadline, separate?, input) do
    case feed(pid, caller, deadline, input) do
      {:error, reason} when reason in [:timeout, :caller_down] ->
        stop_group(os_pid, reason)

      fed ->
        case group_output(pid, os_pid, caller, deadline, separate?, {[], []}) do
          result when elem(result, 0) == :ok ->
            cond do
              pre_exec_setpgid_race?(result, separate?) ->
                :retry_setpgid

              fed == :stdin_closed and is_integer(elem(elem(result, 1), 1)) ->
                {:error, :stdin_closed}

              true ->
                result
            end

          {:error, reason} when is_binary(input) and reason not in [:timeout, :caller_down] ->
            {:error, :runner_stopped}

          result ->
            result
        end
    end
  end

  defp pre_exec_setpgid_race?({:ok, {{"", stderr}, 1}}, true),
    do: String.contains?(stderr, @setpgid_eperm)

  defp pre_exec_setpgid_race?({:ok, {output, 1}}, sep) when sep != true,
    do: String.trim(output) == @setpgid_eperm

  defp pre_exec_setpgid_race?(_result, _sep), do: false

  defp setpgid_error_output(true), do: {"", @setpgid_eperm <> "\n"}
  defp setpgid_error_output(_), do: @setpgid_eperm <> "\n"

  defp feed(_pid, _caller, _deadline, nil), do: :ok

  defp feed(pid, caller, deadline, input) do
    receive do
      {:DOWN, ^caller, :process, _pid, _reason} -> {:error, :caller_down}
    after
      0 ->
        if remaining(deadline) == 0,
          do: {:error, :timeout},
          else: feed_chunk(pid, caller, deadline, input)
    end
  end

  # Stay below erlexec's packet limit. Its own split expects every send to
  # succeed, even if the command exits between chunks.
  defp feed_chunk(pid, caller, deadline, <<chunk::binary-size(@input_chunk), rest::binary>>) do
    with :ok <- send_input(pid, chunk), do: feed(pid, caller, deadline, rest)
  end

  defp feed_chunk(pid, _caller, _deadline, ""), do: send_input(pid, :eof)

  defp feed_chunk(pid, caller, deadline, input) do
    with :ok <- send_input(pid, input), do: feed(pid, caller, deadline, "")
  end

  defp send_input(pid, data) do
    case :exec.send(pid, data) do
      :ok -> :ok
      {:error, _reason} -> :stdin_closed
    end
  end

  defp group_output(pid, os_pid, caller, deadline, separate?, {out, err} = output) do
    wait = remaining(deadline)

    if wait == 0 do
      stop_group(os_pid, :timeout)
    else
      receive do
        # Only the waiting shell can emit this byte. Once it starts, even
        # identical EPERM output from a command must never replay a checkout.
        {:stdout, ^os_pid, "."} when separate? == :waiting ->
          start_guarded(pid, os_pid, caller, deadline)

        {:stderr, ^os_pid, chunk} when separate? == true ->
          group_output(pid, os_pid, caller, deadline, separate?, {out, [chunk | err]})

        {stream, ^os_pid, chunk} when stream in [:stdout, :stderr] ->
          group_output(pid, os_pid, caller, deadline, separate?, {[chunk | out], err})

        {:EXIT, ^pid, :normal} ->
          {:ok, {group_result(output, separate?), 0}}

        {:EXIT, ^pid, {:exit_status, status}} ->
          {:ok, {group_result(output, separate?), exit_code(status)}}

        {:EXIT, ^pid, reason} ->
          {:error, reason}

        {:DOWN, ^os_pid, :process, ^pid, :normal} ->
          {:ok, {group_result(output, separate?), 0}}

        {:DOWN, ^os_pid, :process, ^pid, {:exit_status, status}} ->
          {:ok, {group_result(output, separate?), exit_code(status)}}

        {:DOWN, ^os_pid, :process, ^pid, reason} ->
          {:error, reason}

        {:DOWN, ^caller, :process, _pid, _reason} ->
          stop_group(os_pid, :caller_down)
      after
        wait -> stop_group(os_pid, :timeout)
      end
    end
  end

  defp stop_group(os_pid, reason) do
    kill_group(os_pid)
    {:error, reason}
  end

  defp group_result({out, err}, true), do: {joined(out), joined(err)}
  defp group_result({out, _err}, _separate?), do: joined(out)

  defp exit_code(status) do
    case :exec.status(status) do
      {:status, code} -> code
      {:signal, signal, _core} -> {:signal, signal}
    end
  end

  defp joined(chunks), do: chunks |> Enum.reverse() |> IO.iodata_to_binary()

  defp deadline(opts),
    do: System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout, @timeout)

  defp remaining(deadline), do: max(0, deadline - System.monotonic_time(:millisecond))
end
