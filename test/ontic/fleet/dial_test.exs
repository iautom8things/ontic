defmodule Ontic.Fleet.DialTest do
  use Ontic.DataCase, async: true

  alias Ontic.Fleet.{Dial, Store}
  alias Ontic.FleetStub

  @moduletag :ops
  @moduletag spec: "ontic.access.req.linked_socket"

  defmodule OneWay do
    @moduledoc "The stub, with a name for an address, as `Ontic.Fleet.Transport.Line` has it."
    @behaviour Ontic.Fleet.Transport

    @impl true
    defdelegate open(peer, gen), to: FleetStub
    @impl true
    defdelegate close(handle), to: FleetStub
    @impl true
    defdelegate handle_message(handle, message), to: FleetStub
    @impl true
    def req_options(_handle, _kind), do: [base_url: "http://barn"]
  end

  test "a machine that only connects here answers requests, and no WebSocket gets to it" do
    # Its channel is the stream that it holds open here, which has no address to dial.
    FleetStub.use_stub!(transport: OneWay)
    FleetStub.online!("barn", %{})
    Store.update("barn", &Map.merge(&1, %{they_connect: true, enabled: false}))

    assert Dial.way("barn") == :one_way
    assert Dial.open("barn", "/any") == :one_way
    refute Dial.carries?("barn")

    # While it is away it is offline first, as any other.
    stop_supervised!({Ontic.Fleet.Peer, "barn"})
    assert Dial.way("barn") == :offline
    assert Dial.open("barn", "/any") == :offline
    assert Dial.carries?("barn")
  end
end
