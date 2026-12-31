defmodule OnticWeb.Peer.LoadNews do
  @moduledoc """
  Whether the load of this machine is news for a linked one (ontic.platform.load_news).

  Each load that goes out wakes every open page there. A page that looks closely asks for
  readings of its own (`OnticWeb.Peer.TelemetryController`), so the others need a new one only
  when it reads otherwise: another word, or a figure that moved far enough to see.
  """
  alias Ontic.Ops.{Capacity, HostLoad, HostTelemetry}

  # What counts as moved: a tenth of the CPU, a fifth of the load, a twentieth of what fills up.
  @cpu 0.1
  @load 0.2
  @full 0.05

  @type t :: %{words: list(), cpu: float() | nil, load: float() | nil, full: [float() | nil]}

  @doc "What there is to tell now."
  @spec now() :: t()
  def now, do: new(HostLoad.current(), Capacity.current(), HostTelemetry.current())

  @doc "What `load`, `capacity` and `reading` tell."
  @spec new(HostLoad.t(), Capacity.t(), HostTelemetry.t()) :: t()
  def new(load, capacity, reading) do
    # The mean of the last minute, where it is known: one reading jumps with every command.
    cpu = if capacity.cpu_free, do: 1.0 - capacity.cpu_free, else: reading.cpu
    waits? = HostTelemetry.tone(%{reading | cpu: cpu}, :cpu, load.band) == :stuck
    tones = for part <- [:memory, :swap, :disk], do: HostTelemetry.tone(reading, part)
    fixed = Map.take(capacity, [:cores, :speed, :weight, :memory_total, :memory_level])

    %{
      words: [load.band, load.cores, waits?, fixed | tones],
      cpu: cpu,
      load: load.ratio,
      full: [
        share(reading.memory_free, reading.memory_total),
        share(reading.swap_used, reading.swap_total),
        share(reading.disk_free, reading.disk_total),
        share(capacity.memory_free, capacity.memory_total)
      ]
    }
  end

  defp share(part, all) when is_integer(part) and is_integer(all) and all > 0, do: part / all
  defp share(_part, _all), do: nil

  @doc "Whether `now` tells something that `before`, the last that went out, did not."
  @spec news?(t(), t()) :: boolean()
  def news?(before, now) do
    before.words != now.words or moved?(before.cpu, now.cpu, @cpu) or
      moved?(before.load, now.load, max(@cpu, @load * (before.load || 0.0))) or
      Enum.any?(Enum.zip_with(before.full, now.full, &moved?(&1, &2, @full)))
  end

  defp moved?(before, now, least) when is_float(before) and is_float(now),
    do: abs(before - now) >= least

  defp moved?(before, now, _least), do: before != now
end
