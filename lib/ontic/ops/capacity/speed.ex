defmodule Ontic.Ops.Capacity.Speed do
  @moduledoc """
  How fast one core is (ontic.platform.machine_capacity): how often a second it
  does one fixed piece of work, made of the hashing, sorting and map lookups a
  build does. The fastest run counts, so other work on the machine hardly
  changes the number.

  The test takes about a second and runs once. The number is kept in
  `core_speed.json` in the state directory with a digest of the hardware, and is
  tested again when the hardware or the test changes. No processor is known by name.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Paths, Repo}
  alias Ontic.Ops.Capacity.Readings
  alias Ontic.Runtime
  alias Ontic.Sessions.Session

  # Two speeds compare only when they come from the same test.
  @version 1
  @test_ns 1_000_000_000

  @doc "The version of the test."
  @spec version() :: pos_integer()
  def version, do: @version

  @doc "The stored speed while the hardware and the test are the same, or nil."
  @spec known(keyword()) :: float() | nil
  def known(opts \\ []) do
    hardware = hardware(opts)

    with {:ok, body} <- File.read(path(opts)),
         {:ok, %{"hardware" => ^hardware, "test" => @version, "speed" => speed}}
         when is_number(speed) and speed > 0 <- Jason.decode(body) do
      speed / 1
    else
      _none -> nil
    end
  end

  @doc """
  Tests and stores the speed: `{:speed, speed}`, or `:busy` while an agent runs a
  command, which may be a build or its tests.
  """
  @spec test(keyword()) :: {:speed, float()} | :busy
  def test(opts \\ []) do
    if Keyword.get(opts, :busy?, &command_runs?/0).() do
      :busy
    else
      speed = opts |> Keyword.get(:for_ns, @test_ns) |> measure()
      said = %{"hardware" => hardware(opts), "test" => @version, "speed" => speed}
      path = path(opts)

      # Without the file the number holds until the next boot.
      with :ok <- File.write(path <> ".new", Jason.encode!(said)),
           do: File.rename(path <> ".new", path)

      {:speed, speed}
    end
  end

  defp path(opts),
    do: Keyword.get_lazy(opts, :path, fn -> Path.join(Paths.state_dir(), "core_speed.json") end)

  defp hardware(opts), do: Keyword.get_lazy(opts, :hardware, &Readings.hardware/0)

  @doc "Runs the work again and again for `for_ns` and answers how often a second the fastest run fits."
  @spec measure(pos_integer()) :: float()
  def measure(for_ns \\ @test_ns), do: Float.round(1.0e9 / fastest(now() + for_ns, nil), 2)

  defp fastest(until, best) do
    started = now()
    _ = work()
    ended = now()
    best = min(best || ended - started, ended - started)
    if ended < until, do: fastest(until, best), else: max(best, 1)
  end

  defp now, do: System.monotonic_time(:nanosecond)

  defp work do
    numbers = for n <- 1..4_000, do: :erlang.phash2({n, :core})
    index = Map.new(numbers, &{&1, &1 + 1})

    numbers
    |> :lists.sort()
    |> Enum.reduce(0, fn n, sum -> rem(sum * 31 + Map.fetch!(index, n), 1_000_000_007) end)
  end

  defp command_runs? do
    ids = Repo.all(from s in Session, where: s.status == :running, select: s.id)

    Enum.any?(
      ids,
      &(Runtime.Session.running_call(&1, "", fn input -> input["command"] != nil end) != nil)
    )
  end
end
