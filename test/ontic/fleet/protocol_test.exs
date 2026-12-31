defmodule Ontic.Fleet.ProtocolTest do
  use ExUnit.Case, async: true

  alias Ontic.Fleet.Protocol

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

  test "a machine is too old with no number and without the last capability that was needed" do
    assert Protocol.too_old?(peer(%{"capabilities" => %{"usage" => true}}))
    assert Protocol.too_old?(peer(%{}))
    refute Protocol.too_old?(peer(%{"capabilities" => %{"start_host" => true}}))
    refute Protocol.too_old?(peer(%{"protocol_version" => 1}))
    # Nothing is known of these yet.
    refute Protocol.too_old?(peer(nil))
    refute Protocol.too_old?(nil)
  end

  test "a machine that is only read is never too old, and takes no act however new it is" do
    old = peer(%{"capabilities" => %{}})
    new = peer(%{"protocol_version" => Protocol.version()})
    refute Protocol.takes_acts?(old)
    assert Protocol.takes_acts?(new)

    for peer <- [old, new], read = Map.put(peer, :line, true) do
      refute Protocol.too_old?(read)
      refute Protocol.takes_acts?(read)
    end
  end

  test "the two capabilities from just before the number count until all send it" do
    for capability <- ~w(project_autonomy repos) do
      between = %{"capabilities" => %{"start_host" => true}}
      refute Protocol.had?(peer(between), capability)
      assert Protocol.had?(peer(put_in(between, ["capabilities", capability], true)), capability)
      assert Protocol.had?(peer(%{"protocol_version" => 1}), capability)
    end
  end

  test "a name that is no step raises, so a misspelled one cannot read as an older machine" do
    assert_raise KeyError, fn ->
      Protocol.knows?(peer(%{"protocol_version" => 1}), :one_nubmer)
    end
  end
end
