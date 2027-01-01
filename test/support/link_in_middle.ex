defmodule Ontic.LinkInMiddle do
  @moduledoc """
  A link between two installations of a test that can stall and break, as one over ssh does. It
  passes what comes on loopback on to the port of the other machine. `stall/1` keeps what goes
  there, and `cut/1` breaks every connection and drops what it kept. After
  `down/1` it takes no new one until `up/1`.
  """
  @local [ip: {127, 0, 0, 1}, mode: :binary, active: false]

  @doc "Starts one to `port`, and answers it with the `port` to connect to."
  def start!(port) do
    test = self()

    pid =
      ExUnit.Callbacks.start_supervised!(
        {Task,
         fn ->
           {:ok, listen} = :gen_tcp.listen(0, @local)
           {:ok, here} = :inet.port(listen)
           {:ok, lines} = Agent.start_link(fn -> %{up?: true, pids: []} end)
           send(test, {__MODULE__, self(), here, lines})
           accept(listen, port, lines)
         end}
      )

    receive do
      {__MODULE__, ^pid, here, lines} -> %{port: here, lines: lines}
    end
  end

  def stall(link), do: each(link, :stall)
  def cut(link), do: each(link, :cut)

  def down(link) do
    Agent.update(link.lines, &%{&1 | up?: false})
    cut(link)
  end

  def up(link), do: Agent.update(link.lines, &%{&1 | up?: true})

  @doc "How many bytes a stalled link keeps back."
  def held(link), do: link |> each(:held) |> Enum.sum()

  defp each(%{lines: lines}, ask) do
    for pid <- Agent.get(lines, & &1.pids), Process.alive?(pid) do
      ref = Process.monitor(pid)
      send(pid, {ask, self(), ref})

      receive do
        {^ref, held} ->
          Process.demonitor(ref, [:flush])
          held

        {:DOWN, ^ref, :process, _pid, _why} ->
          0
      end
    end
  end

  defp accept(listen, port, lines) do
    {:ok, near} = :gen_tcp.accept(listen)

    line =
      spawn_link(fn ->
        receive do
          :yours -> open(near, port)
        end
      end)

    if Agent.get(lines, & &1.up?) do
      Agent.update(lines, &%{&1 | pids: [line | &1.pids]})
      :ok = :gen_tcp.controlling_process(near, line)
      send(line, :yours)
    else
      :gen_tcp.close(near)
    end

    accept(listen, port, lines)
  end

  defp open(near, port) do
    {:ok, far} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: true, nodelay: true])
    :ok = :inet.setopts(near, active: true, nodelay: true)
    pass(near, far, nil)
  end

  # `held` is nil while it flows, and then how much it keeps back.
  defp pass(near, far, held) do
    receive do
      {:tcp, ^near, data} when held != nil ->
        pass(near, far, held + byte_size(data))

      {:tcp, ^near, data} ->
        :gen_tcp.send(far, data)
        pass(near, far, held)

      {:tcp, ^far, data} ->
        :gen_tcp.send(near, data)
        pass(near, far, held)

      {:stall, from, ref} ->
        send(from, {ref, 0})
        pass(near, far, held || 0)

      {:held, from, ref} ->
        send(from, {ref, held || 0})
        pass(near, far, held)

      {:cut, from, ref} ->
        for socket <- [near, far], do: :gen_tcp.close(socket)
        send(from, {ref, 0})

      _closed ->
        for socket <- [near, far], do: :gen_tcp.close(socket)
    end
  end
end
