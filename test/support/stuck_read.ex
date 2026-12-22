defmodule Ontic.StuckRead do
  @moduledoc """
  A read that never answers, the way macOS holds a read of a folder it
  guards: a FIFO no process writes. `hold!/2` reads one through
  `Ontic.Ops.Disk` until the read is left stuck past its deadline, so every
  Disk read in that folder answers stalled. `release!/1` lets it finish and
  waits until Disk has let the folder go, so the next read there is free.
  """
  import ExUnit.Assertions

  alias Ontic.Ops.Disk
  alias Ontic.RuntimeCase

  @doc "A FIFO at `dir/name`, opened for the test's exit so nothing stays stuck."
  def fifo!(dir, name) do
    File.mkdir_p!(dir)
    fifo = Path.join(dir, name)
    {_out, 0} = System.cmd("mkfifo", [fifo])
    ExUnit.Callbacks.on_exit(fn -> unblock(fifo) end)
    fifo
  end

  @doc "A Disk read of a new FIFO in `dir`, left stuck. Returns the FIFO."
  def hold!(dir, name \\ "held.md") do
    fifo = fifo!(dir, name)

    {result, _log} = ExUnit.CaptureLog.with_log(fn -> Disk.read(fifo, timeout: 100) end)
    assert result == {:error, {:stalled, 100}}
    fifo
  end

  @doc "Lets the stuck read of `fifo` finish and waits until Disk forgets it."
  def release!(fifo) do
    assert RuntimeCase.eventually(fn ->
             if Enum.any?(Disk.stuck(), &(&1.path == fifo)) do
               unblock(fifo)
               false
             else
               true
             end
           end)

    File.rm!(fifo)
  end

  @doc "Opens `fifo` read-write and closes it, which ends a read waiting on it."
  def unblock(fifo) do
    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :exit_status,
        args: ["-c", ~s([ -p "$0" ] && : 1<>"$0" || true), fifo]
      ])

    receive do
      {^port, {:exit_status, _status}} -> :ok
    after
      5_000 -> flunk("opening #{fifo} took over 5 s")
    end
  end
end
