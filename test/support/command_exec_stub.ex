defmodule Ontic.CommandRoutines.Exec.Stub do
  @moduledoc """
  The test stand-in for `Ontic.CommandRoutines.Exec`. It touches no process and no
  file, and a launch no test asked for raises. A test gives its own functions by
  callback name, and `Ontic.TestEnv.put/2` keeps them to that test:

      put_env(Ontic.CommandRoutines.Exec.Stub,
        launch: fn _run, _env -> {:ok, 4711} end,
        look: fn _run -> %{file: {:running, 4711}, process: :alive} end
      )
  """
  @behaviour Ontic.CommandRoutines.Exec

  @impl true
  def launch(run, env) do
    answer(:launch, [run, env], fn _run, _env ->
      raise "a test started a command without giving #{inspect(__MODULE__)} a launch"
    end)
  end

  @impl true
  def look(run), do: answer(:look, [run], fn _run -> %{file: :none, process: :none} end)

  @impl true
  def group(pid), do: answer(:group, [pid], fn pid -> pid end)

  @impl true
  def ask_stop(pid), do: answer(:ask_stop, [pid], fn _pid -> :ok end)

  @impl true
  def kill_leftovers(run), do: answer(:kill_leftovers, [run], fn _run -> :ok end)

  @impl true
  def drop(run), do: answer(:drop, [run], fn _run -> :dropped end)

  @impl true
  def boot_id, do: answer(:boot_id, [], fn -> "test-boot" end)

  @impl true
  def remove(run_id), do: answer(:remove, [run_id], fn _run_id -> :ok end)

  @impl true
  def orphans(now), do: answer(:orphans, [now], fn _now -> [] end)

  defp answer(name, args, default),
    do: __MODULE__ |> Ontic.Env.get([]) |> Keyword.get(name, default) |> apply(args)
end
