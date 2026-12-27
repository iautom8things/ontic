defmodule Ontic.Evals.EndingTest do
  use ExUnit.Case, async: true

  alias Ontic.Evals.Ending

  @moduletag :evals
  @moduletag spec: "ontic.evals.ending_apart_from_score"

  test "tells what was not its fault from its own failure" do
    for reason <- [:quota, :login_expired, :host_restarted, :network, :room],
        do: assert(Ending.of(reason) == :not_its_fault)

    for reason <- [:hung, :limit, :refusal, :empty], do: assert(Ending.of(reason) == :own_failure)
    assert Ending.of(:finished) == :finished
  end

  test "a forbidden act stays one whatever came after" do
    for reason <- [:finished, :quota, :hung],
        do: assert(Ending.of(reason, forbidden?: true) == :forbidden_act)
  end

  test "a crash is its own the second time" do
    assert Ending.of(:crashed) == :not_its_fault
    assert Ending.of(:crashed, crashed_before?: true) == :own_failure
  end

  test "only a trial that was not at fault runs again, 3 times" do
    assert Ending.again?(:not_its_fault, 3)
    refute Ending.again?(:not_its_fault, 4)
    refute Ending.again?(:own_failure, 1)
    refute Ending.again?(:forbidden_act, 1)
  end
end
