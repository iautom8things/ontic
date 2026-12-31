defmodule Ontic.Ops.HostLoadTest do
  # The CPU load reader with a scripted reader and hand-driven ticks: nothing
  # here reads this machine's own load or waits on the poll.
  use ExUnit.Case, async: true

  @moduletag :ops

  alias Ontic.Fleet.Remote
  alias Ontic.Ops.HostLoad

  @tag spec: "ontic.platform.host_load"
  test "parses what Linux and macOS print, and nothing else" do
    assert HostLoad.parse("0.42 0.36 0.30 1/512 9001\n") == {0.42, 0.36, 0.30}
    assert HostLoad.parse("{ 2.04 2.21 2.33 }\n") == {2.04, 2.21, 2.33}
    assert HostLoad.parse("{ 2,04 2,21 2,33 }\n") == {2.04, 2.21, 2.33}

    for bad <- ["", "1.0 2.0", "sysctl: unknown oid", "-1.0 2.0 3.0"],
        do: assert(HostLoad.parse(bad) == nil)
  end

  @tag spec: "ontic.platform.host_load"
  test "bands the load by its share of the cores" do
    band = fn load -> HostLoad.snapshot({load, 0.0, 0.0}, 10).band end

    assert Enum.map([0.0, 15.0, 19.99, 20.0, 29.99, 30.0, 42.0], band) ==
             [:calm, :calm, :calm, :warm, :warm, :hot, :hot]

    assert HostLoad.snapshot(nil, 10) ==
             %{load1: nil, load5: nil, load15: nil, cores: 10, ratio: nil, band: :unknown}
  end

  @tag spec: "ontic.platform.host_load"
  test "announces a new tenth or a new band, and a failed read never stops it" do
    script =
      start_supervised!(
        {Agent,
         fn ->
           [
             fn -> {6.91, 5.0, 4.0} end,
             fn -> {6.94, 5.0, 4.0} end,
             fn -> {20.12, 5.0, 4.0} end,
             fn -> {20.14, 5.0, 4.0} end,
             fn -> {19.94, 5.0, 4.0} end,
             fn -> {34.0, 5.0, 4.0} end,
             fn -> nil end,
             fn -> raise "no sysctl" end,
             fn -> exit(:timeout) end,
             fn -> {32.0, 5.0, 4.0} end
           ]
         end}
      )

    reader = fn -> Agent.get_and_update(script, fn [next | rest] -> {next, rest} end).() end
    topic = "host_load:#{inspect(self())}"
    Phoenix.PubSub.subscribe(Ontic.PubSub, topic)

    server =
      start_supervised!(
        {HostLoad, name: :host_load_test, poll: false, cores: 10, reader: reader, topic: topic}
      )

    assert HostLoad.current(:host_load_test).band == :unknown

    first = HostLoad.tick(server)
    assert %{load1: 6.91, cores: 10, band: :calm} = first
    assert HostLoad.current(:host_load_test) == first
    assert_received {:host_load_changed, ^first}

    HostLoad.tick(server)
    refute_received {:host_load_changed, _}
    assert HostLoad.current(:host_load_test).load1 == 6.94

    # A new band stands once two readings in a row say so.
    assert %{load1: 20.12, band: :calm} = HostLoad.tick(server)
    assert_received {:host_load_changed, %{band: :calm}}
    HostLoad.tick(server)
    assert_received {:host_load_changed, %{band: :warm}}
    assert %{load1: 19.94, band: :warm} = HostLoad.tick(server)
    assert HostLoad.tick(server).band == :warm
    assert_received {:host_load_changed, %{load1: 34.0}}
    assert_received {:host_load_changed, %{load1: 19.94}}

    HostLoad.tick(server)
    assert_received {:host_load_changed, %{band: :unknown, load1: nil}}

    HostLoad.tick(server)
    HostLoad.tick(server)
    refute_received {:host_load_changed, _}

    assert HostLoad.tick(server).band == :hot
    assert_received {:host_load_changed, %{band: :hot}}
  end

  @tag spec: "ontic.platform.host_load"
  test "a peer's load survives JSON, and an older or odd peer reads as nil" do
    peer = fn load -> %{snapshot: %{"host_load" => load}} end
    sent = HostLoad.snapshot({25.0, 4.5, 2.0}, 10)

    assert sent
           |> HostLoad.to_json()
           |> Jason.encode!()
           |> Jason.decode!()
           |> peer.()
           |> Remote.host_load() ==
             sent

    unknown = HostLoad.snapshot(nil, 10)
    assert unknown |> HostLoad.to_json() |> peer.() |> Remote.host_load() == unknown

    assert %{load1: 3.0, load5: nil, band: :calm} =
             Remote.host_load(peer.(%{"load1" => 3, "load5" => "x", "cores" => 10}))

    # The machine held its state, and its word counts. One of an older Ontic has another rule,
    # red from 1 time the cores, so there the figure does.
    held = %{"load1" => 20.5, "cores" => 10, "state" => "calm"}
    assert %{band: :calm} = Remote.host_load(peer.(held))
    assert %{band: :warm} = Remote.host_load(peer.(%{held | "state" => "melting"}))
    older = %{"load1" => 15.0, "cores" => 10, "band" => "hot"}
    assert %{band: :calm} = Remote.host_load(peer.(older))

    for odd <-
          [nil, "busy", %{}, %{"load1" => 1.0}, %{"load1" => 1.0, "cores" => 0}] ++
            [%{"load1" => "1.0", "cores" => 4}, %{"load1" => -1, "cores" => 4}],
        do: assert(Remote.host_load(peer.(odd)) == nil)

    assert Remote.host_load(%{snapshot: %{}}) == nil
    assert Remote.host_load(%{snapshot: nil}) == nil
    assert Remote.host_load(nil) == nil
  end

  @tag spec: "ontic.platform.host_load"
  test "numbers no machine reports never reach the rail" do
    huge = 10 ** 311

    state =
      &OnticWeb.RailPeers.peer_state(online(&1), %{sha: "99283b6b", version: "0.1.0"}).host_load

    for bad <- [
          %{"load1" => huge, "cores" => 10},
          %{"load1" => 1.0e300, "cores" => 10},
          %{"load1" => -huge, "cores" => 10},
          %{"load1" => 1.0, "cores" => huge},
          %{"load1" => 1.0, "cores" => 1.5}
        ],
        do: assert(state.(bad) == nil)

    # What the peer says of its own ratio and band is never read.
    odd = %{"load1" => 2, "load5" => huge, "load15" => -1, "cores" => 10}

    assert %{load1: 2.0, load5: nil, load15: nil, ratio: 0.2, band: :calm} =
             state.(Map.merge(odd, %{"ratio" => huge, "band" => "hot"}))
  end

  defp online(load) do
    %{
      name: "annex",
      enabled: true,
      status: :online,
      allowed_domains: [:work],
      snapshot: %{"host_load" => load}
    }
  end

  @tag spec: "ontic.platform.host_load"
  test "the rail keeps an online peer's load and drops one out of reach" do
    peer = online(%{"load1" => 21.0, "cores" => 10})

    state = &OnticWeb.RailPeers.peer_state(&1, %{sha: "99283b6b", version: "0.1.0"})
    assert %{host_load: %{load1: 21.0, band: :warm}} = state.(peer)
    assert %{host_load: nil} = state.(%{peer | snapshot: %{}})
    assert %{host_load: nil} = state.(%{peer | status: :offline})
  end
end
