defmodule Ontic.Ops.LastChildrenTest do
  # async: false -- it stops every outside command of this VM
  use ExUnit.Case, async: false

  alias Ontic.Ops.LastChildren

  @moduletag :ops
  @moduletag spec: "ontic.platform.stop_in_seconds"

  # A command that ends only when it is killed.
  defp stubborn! do
    {:ok, pid, os_pid} =
      :exec.run(~c"trap 'echo asked' TERM; echo ready; while :; do sleep 0.1; done", [
        {:group, 0},
        :kill_group,
        {:kill_timeout, 1},
        :monitor,
        :stdout
      ])

    assert_receive {:stdout, ^os_pid, "ready\n"}, 5_000
    {pid, os_pid}
  end

  test "returns once a command that ignores the stop is gone" do
    {pid, _os_pid} = stubborn!()
    assert LastChildren.stop() == :ok
    assert :exec.which_children() == []
    refute Process.alive?(pid)
  end

  test "a command that the first round missed is stopped too" do
    {first, os_pid} = stubborn!()
    stop = Task.async(fn -> LastChildren.stop() end)
    # The first round is over for the first one, which still has its second.
    assert_receive {:stdout, ^os_pid, "asked\n"}, 5_000
    {second, _os_pid} = stubborn!()
    assert Task.await(stop, 10_000) == :ok
    assert :exec.which_children() == []
    refute Process.alive?(first) or Process.alive?(second)
  end

  test "both servers give open connections two seconds" do
    for endpoint <- [OnticWeb.Endpoint, OnticWeb.AgentEndpoint] do
      assert endpoint.config(:http)[:thousand_island_options][:shutdown_timeout] == 2_000
    end
  end
end
