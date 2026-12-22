defmodule Ontic.Ops.LaneTest do
  # async: false -- reads runtime.exs with process-wide lane settings
  use ExUnit.Case, async: false

  @moduletag :ops
  @moduletag spec: "ontic.deploy.req.lanes"

  defp env(name, value) do
    previous = System.get_env(name)
    set(name, value)
    on_exit(fn -> set(name, previous) end)
  end

  defp set(name, nil), do: System.delete_env(name)
  defp set(name, value), do: System.put_env(name, value)

  defp read(file, mode),
    do: Config.Reader.read!("config/#{file}.exs", env: mode, target: :host)[:ontic]

  test "lanes reject invalid identifiers, isolate partitioned test DBs, and keep dev paths private" do
    home = Ontic.TestTmp.dir!("lane")

    for bad <-
          ~w(prod dev test main live postgres ontic_x) ++
            ["", "a", "a.b", "ab-c", "aB", "123", String.duplicate("x", 33)] do
      env("ONTIC_LANE", bad)
      assert_raise RuntimeError, ~r/invalid ONTIC_LANE/, fn -> read("test", :test) end
      assert_raise RuntimeError, ~r/invalid ONTIC_LANE/, fn -> read("dev", :dev) end

      assert {_, 2} =
               System.cmd(Path.expand("bin/ontic-lane"), ["up", bad],
                 env: [{"ONTIC_LANE_HOME", home}],
                 stderr_to_stdout: true
               )
    end

    assert File.ls!(home) == []

    env("ONTIC_LANE", nil)
    env("MIX_TEST_PARTITION", nil)
    env("ONTIC_TEST_POOL_SIZE", nil)
    assert read("test", :test)[Ontic.Repo][:database] == "ontic_test"
    assert read("dev", :dev)[Ontic.Repo][:database] == "ontic_dev"
    env("MIX_TEST_PARTITION", "3")
    assert read("test", :test)[Ontic.Repo][:database] == "ontic_test3"
    env("ONTIC_LANE", "abc_12")
    env("MIX_TEST_PARTITION", nil)
    assert read("test", :test)[Ontic.Repo][:database] == "ontic_test_abc_12_1"
    assert read("test", :test)[Ontic.Repo][:pool_size] == 8
    env("ONTIC_TEST_POOL_SIZE", "6")
    assert read("test", :test)[Ontic.Repo][:pool_size] == 6

    for i <- 1..4 do
      env("MIX_TEST_PARTITION", to_string(i))
      assert read("test", :test)[Ontic.Repo][:database] == "ontic_test_abc_12_#{i}"
    end

    env("MIX_TEST_PARTITION", "5")
    assert_raise RuntimeError, ~r/partition/, fn -> read("test", :test) end
    env("ONTIC_DEV_DATABASE", "override")
    assert_raise RuntimeError, ~r/conflict/, fn -> read("dev", :dev) end
    env("ONTIC_DEV_DATABASE", nil)
    env("MIX_TEST_PARTITION", nil)

    root = Ontic.TestTmp.dir!("dev")
    env("ONTIC_LANE", "dev_a")
    env("ONTIC_LANE_ROOT", root)
    env("PORT", "4100")
    env("AGENT_PORT", "4101")
    assert read("dev", :dev)[Ontic.Repo][:database] == "ontic_dev_dev_a"
    config = read("runtime", :dev)

    for key <- ~w(lib state config logs downloads vault)a do
      assert config[Ontic.Paths][key] == Path.join(root, Atom.to_string(key))
    end

    assert config[Ontic.Repos][:roots] == []
    assert config[:start_background] == false
    assert config[Oban][:queues] == false
    assert config[Oban][:plugins] == false
    assert config[Ontic.House][:enabled] == false
    assert config[:github_accounts] == %{}
    assert config[Ontic.Bw][:boards] == []
    assert config[OnticWeb.Plugs.TailnetUser][:login] == ""
    assert {:error, {:failing, "Refused mcpd on port 7425" <> _}} = Ontic.Mcpd.HTTP.list_cards([])

    assert Ontic.Application.children(:stage) ==
             Ontic.Application.children(false) ++
               [Ontic.Runtime.Recovery, Ontic.Ops.FileServerWatch]
  end
end
