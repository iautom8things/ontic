defmodule Ontic.Lint.TestChildrenTest do
  use ExUnit.Case, async: true

  @moduletag :lint

  # The stages that build these start them only when :start_background is true.
  @background [Ontic.Profiles.Watcher, Ontic.Mcpd.Poller, Ontic.Runtime.Recovery]

  @tag spec: "ontic.platform.test_children_off"
  test "the test env starts no background children and Oban runs manual with no cron" do
    assert Application.fetch_env!(:ontic, :start_background) == false

    children =
      for {id, _pid, _type, _modules} <- Supervisor.which_children(Ontic.Supervisor), do: id

    for module <- @background do
      refute module in children
      refute Process.whereis(module)
    end

    assert Oban in children

    conf = Oban.config()
    assert conf.testing == :manual
    assert conf.queues == []
    refute Enum.any?(conf.plugins, fn {plugin, _opts} -> plugin == Oban.Plugins.Cron end)
  end
end
