defmodule Ontic.Ops.LastChildrenTest do
  # async: false -- it stops every outside command of this VM
  use ExUnit.Case, async: false

  alias Ontic.Ops.LastChildren

  @moduletag :ops
  @moduletag spec: "ontic.platform.stop_in_seconds"

  test "returns once a command that ignores the stop is gone" do
    {:ok, pid, _os_pid} =
      :exec.run(~c"trap '' TERM; echo ready; while :; do sleep 0.1; done", [
        {:group, 0},
        :kill_group,
        {:kill_timeout, 1},
        :monitor,
        :stdout
      ])

    assert_receive {:stdout, _os_pid, "ready\n"}, 5_000
    assert LastChildren.stop() == :ok
    assert :exec.which_children() == []
    refute Process.alive?(pid)
  end

  test "both servers give open connections two seconds" do
    for endpoint <- [OnticWeb.Endpoint, OnticWeb.AgentEndpoint] do
      assert endpoint.config(:http)[:thousand_island_options][:shutdown_timeout] == 2_000
    end
  end
end
