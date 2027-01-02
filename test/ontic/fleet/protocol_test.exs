defmodule Ontic.Fleet.ProtocolTest do
  use ExUnit.Case, async: true

  alias Ontic.Fleet.{Line, Protocol}

  @moduletag :web_platform
  @moduletag spec: "ontic.access.req.peer_protocol_version"

  defp peer(snapshot), do: %{name: "annex", snapshot: snapshot}

  test "the steps count up from 1 with no gap, and the last one is the version" do
    steps = Protocol.steps()
    assert Enum.map(steps, &elem(&1, 0)) == Enum.to_list(1..Protocol.version())
    names = Enum.map(steps, &elem(&1, 1))
    assert names == Enum.uniq(names)
    for {_number, _name, what} <- steps, do: assert(String.length(what) > 10)
  end

  test "a machine has a step from its number on, and one without a number has none" do
    for {number, name, _what} <- Protocol.steps() do
      assert Protocol.knows?(peer(%{"protocol_version" => number}), name)
      assert Protocol.knows?(peer(%{"protocol_version" => number + 1}), name)
      refute Protocol.knows?(peer(%{"protocol_version" => number - 1}), name)
    end

    for older <- [
          peer(%{"capabilities" => %{"start_host" => true}}),
          peer(%{"protocol_version" => "9"}),
          peer(nil),
          nil
        ],
        do: refute(Protocol.knows?(older, :one_number))
  end

  test "a machine is too old when it sends no number, whatever else it says" do
    assert Protocol.too_old?(peer(%{"capabilities" => %{"usage" => true}}))
    assert Protocol.too_old?(peer(%{}))
    assert Protocol.too_old?(peer(%{"capabilities" => %{"start_host" => true}}))
    refute Protocol.too_old?(peer(%{"protocol_version" => 1}))
    # Nothing is known of these yet.
    refute Protocol.too_old?(peer(nil))
    refute Protocol.too_old?(nil)
  end

  test "a machine that is only read takes no act, however new it is" do
    old = peer(%{"capabilities" => %{}})
    new = peer(%{"protocol_version" => Protocol.version()})
    refute Protocol.takes_acts?(old)
    assert Protocol.takes_acts?(new)

    refute Protocol.takes_acts?(Map.put(new, :line, true))
    refute Protocol.too_old?(Map.put(new, :line, true))
  end

  test "a machine that only connects here says its number with its stream" do
    Ontic.FleetStub.use_stub!()
    # Not heard from at all, and then by its snapshot.
    assert Protocol.has?("annex", :ask_first) == nil
    Ontic.FleetStub.peer!("annex", %{snapshot: %{"protocol_version" => 26}})
    refute Protocol.has?("annex", :ask_first)
    Ontic.FleetStub.peer!("annex", %{snapshot: %{"protocol_version" => 27}})
    assert Protocol.has?("annex", :ask_first)

    # What it answers over the stream proves nothing about it.
    :ok = Line.open("attic", Line.kinds())
    assert Line.answers?("attic", "swarm")
    refute Protocol.has?("attic", :ask_first)
    :ok = Line.close("attic")
    :ok = Line.open("attic", [], protocol: 27)
    assert Protocol.has?("attic", :ask_first)
  end

  test "a name that is no step raises, so a misspelled one cannot read as an older machine" do
    assert_raise KeyError, fn ->
      Protocol.knows?(peer(%{"protocol_version" => 1}), :one_nubmer)
    end
  end
end
