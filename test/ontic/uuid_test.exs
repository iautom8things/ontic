defmodule Ontic.UUIDTest do
  use ExUnit.Case, async: true

  @moduletag :ops

  test "the floor of a time lies below each id made then and above each older one" do
    now = DateTime.utc_now()
    id = Ecto.UUID.generate(version: 7)
    floor = Ontic.UUID.floor(now)
    assert {:ok, ^floor} = Ecto.UUID.cast(floor)
    assert Ontic.UUID.floor(DateTime.add(now, -1, :second)) < id
    assert floor <= id
    assert id < Ontic.UUID.floor(DateTime.add(now, 60, :second))
  end
end
