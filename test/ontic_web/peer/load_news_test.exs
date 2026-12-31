defmodule OnticWeb.Peer.LoadNewsTest do
  # Which load is worth waking the pages of a linked machine for.
  use ExUnit.Case, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.platform.load_news"

  alias Ontic.Ops.{Capacity, HostLoad, HostTelemetry}
  alias OnticWeb.Peer.LoadNews

  @reading %{cpu: 0.3, memory_total: 1000, memory_free: 600, disk_total: 1000, disk_free: 500}

  defp told(values \\ %{}, load \\ 3.0, capacity \\ %{}) do
    reading = HostTelemetry.unknown() |> Map.merge(@reading) |> Map.merge(values)
    capacity = Map.merge(%{Capacity.unknown() | cpu_free: 0.7}, capacity)
    LoadNews.new(HostLoad.snapshot({load, load, load}, 10), capacity, reading)
  end

  test "a figure that only trembles is none, and one that moved far enough is" do
    refute LoadNews.news?(told(), told())
    refute LoadNews.news?(told(), told(%{cpu: 0.8, memory_free: 570}, 3.5, %{cpu_free: 0.65}))
    assert LoadNews.news?(told(), told(%{memory_free: 540}))
    assert LoadNews.news?(told(), told(%{}, 4.5))
    assert LoadNews.news?(told(), told(%{}, 3.0, %{cpu_free: 0.5}))
    # Of a high load the same step says less.
    refute LoadNews.news?(told(%{}, 20.0), told(%{}, 23.0))
    assert LoadNews.news?(told(%{}, 20.0), told(%{}, 24.5))
  end

  test "another word is news however little moved, and so is a figure that comes or goes" do
    assert LoadNews.news?(told(%{}, 6.9), told(%{}, 7.0))
    hot = &told(%{}, 12.0, %{cpu_free: &1})
    assert LoadNews.news?(hot.(0.11), hot.(0.09))
    assert LoadNews.news?(told(), told(%{memory_level: :critical}))
    assert LoadNews.news?(told(), told(%{memory_total: nil}))
    assert LoadNews.news?(told(), told(%{}, 3.0, %{weight: :beefy}))
    # Without the mean of a minute the last reading has to do.
    alone = &told(%{cpu: &1}, 3.0, %{cpu_free: nil})
    assert LoadNews.news?(alone.(0.3), alone.(0.41))
    refute LoadNews.news?(alone.(0.3), alone.(0.35))
  end
end
