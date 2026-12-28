defmodule Ontic.Runtime.OwnPlacesTest do
  # Reads config/runtime.exs as a release that bin/ontic started, then starts agents.
  # async: false -- it changes the OS environment and restarts erlexec, whose helper every command inherits from
  use Ontic.RuntimeCase, async: false

  @moduletag :runtime
  @moduletag spec: "ontic.runtime.session.req.own_places"

  alias Ontic.{FakeHarness, InstanceFixture, Runtime, TestTmp}
  alias Ontic.Ops.Cmd
  alias Ontic.Runtime.ChildEnv

  @folders ~w(XDG_CONFIG_HOME XDG_STATE_HOME XDG_DATA_HOME)
  @database ~w(PGHOST PGPORT PGREQUIREPEER PGCONNECT_TIMEOUT ONTIC_LOCAL_DATABASE
               ONTIC_STARTER_ROOT ONTIC_UPDATE_KEY BROWSER_PORT AGENT_PORT)

  setup do
    # The clean-up takes every PG*, also the ones this run connects with.
    set = for {"PG" <> _ = name, _} <- System.get_env(), do: name
    names = Enum.uniq(["HOME", "PHX_SERVER" | @folders ++ @database ++ set])
    before = Map.new(names, &{&1, System.get_env(&1)})

    on_exit(fn ->
      put_os(before)
      restart_erlexec()
    end)

    home = TestTmp.dir!("own-places")
    InstanceFixture.write!(home, %{"seed_set" => "starter", "enabled_harnesses" => ["claude"]})
    config = Path.join(home, ".config/ontic")
    File.write!(Path.join(config, "ontic_app.password"), "starter-app-pw\n")
    File.write!(Path.join(config, "secret_key_base"), String.duplicate("a", 64) <> "\n")

    {:ok, home: home, own_home: before["HOME"]}
  end

  defp put_os(vars) do
    Enum.each(vars, fn
      {name, nil} -> System.delete_env(name)
      {name, value} -> System.put_env(name, value)
    end)
  end

  @socket if Application.compile_env(:ontic, :db, :postgres) == :postgres, do: "/tmp/ontic-socket"

  # What bin/ontic sets. A SQLite build refuses a PGHOST, since only an old launcher sets one.
  defp as_launched(home) do
    %{
      "HOME" => home,
      "PHX_SERVER" => "1",
      "ONTIC_LOCAL_DATABASE" => "ontic_local",
      "ONTIC_STARTER_ROOT" => Path.join(home, ".local/state/ontic/local"),
      "ONTIC_UPDATE_KEY" => "/opt/ontic/share/update.pem",
      "BROWSER_PORT" => "5848",
      "AGENT_PORT" => "5849",
      "XDG_CONFIG_HOME" => Path.join(home, ".config"),
      "XDG_STATE_HOME" => Path.join(home, ".local/state"),
      "XDG_DATA_HOME" => Path.join(home, ".local/share"),
      "PGHOST" => @socket,
      "PGPORT" => "6543",
      "PGREQUIREPEER" => "robin",
      "PGCONNECT_TIMEOUT" => "5"
    }
  end

  # erlexec's helper takes the environment of the moment it starts, which in a release is
  # after config/runtime.exs.
  defp restart_erlexec do
    :ok = Application.stop(:erlexec)
    {:ok, _} = Application.ensure_all_started(:erlexec)
  end

  defp boot(own_home) do
    config = InstanceFixture.read_runtime()[:ontic]
    System.put_env("HOME", own_home)
    restart_erlexec()
    config
  end

  defp command_names do
    {:ok, {out, 0}} = Cmd.run_group("/usr/bin/env", [], [])
    for line <- String.split(out, "\n", trim: true), do: line |> String.split("=") |> hd()
  end

  defp own(names), do: Enum.filter(names, &(&1 in @folders or &1 in @database))

  test "an agent, a worker's command and Ontic's own commands get none of Ontic's places", %{
    seeded: s,
    log: log,
    home: home,
    own_home: own_home
  } do
    put_os(as_launched(home))
    restart_erlexec()
    # Without the clean-up at boot they would, so this test can fail.
    assert "PGPORT" in command_names() and "XDG_STATE_HOME" in command_names()

    config = boot(own_home)
    assert config[:own_folders]["XDG_CONFIG_HOME"] == Path.join(home, ".config")
    # The server still knows its ports and where its updates come from.
    assert config[OnticWeb.Endpoint][:http][:port] == 5848
    assert config[OnticWeb.AgentEndpoint][:http][:port] == 5849
    put_env(Ontic.Updates.Starter, config[Ontic.Updates.Starter])
    assert Ontic.Updates.Starter.root() == Path.join(home, ".local/state/ontic/local")
    assert config[Ontic.Updates.Starter][:key] == "/opt/ontic/share/update.pem"
    # The nightly backup reaches the database the server itself uses.
    backup = config[Ontic.Jobs.Backup]

    assert {backup[:port], backup[:require_peer], backup[:connect_timeout]} ==
             {6543, "robin", "5"}

    if @socket, do: assert({@socket, 6543} == {backup[:host], config[Ontic.Repo][:port]})
    assert config[Ontic.Paths][:state] == Path.join(home, ".local/state/ontic")

    chat = start!(s.pm)

    worker =
      start!(s.worker, kind: :worker, ticket_ref: "OWN-1", worktree: TestTmp.dir!("own-wt"))

    :ok = Runtime.send_system(worker, "!command_env", "test")
    assert eventually(fn -> length(FakeHarness.starts(log)) == 2 end)
    assert eventually(fn -> FakeHarness.entries(log, "command_env") != [] end)

    started = FakeHarness.starts(log)
    assert Enum.sort(Enum.map(started, & &1["session"])) == Enum.sort([chat, worker])
    for %{"names" => names} <- started, do: assert({own(names), "HOME" in names} == {[], true})
    assert [%{"session" => ^worker, "names" => names}] = FakeHarness.entries(log, "command_env")
    assert own(names) == []

    # Hooks, setup commands and git go this way, and the backup the other.
    assert own(command_names()) == []
    assert {:ok, {out, 0}} = Cmd.run_leaf("env", [], [])
    refute out =~ ~r/^(PG|XDG_(CONFIG|STATE|DATA)_HOME|ONTIC_LOCAL_DATABASE)/m
    assert own(Enum.map(Ontic.CommandRoutines.Environment.base(), &elem(&1, 0))) == []
  end

  test "folders the owner chose stay", %{home: home, own_home: own_home} do
    put_os(%{as_launched(home) | "XDG_DATA_HOME" => "/srv/robin/data"})
    boot(own_home)
    assert own(command_names()) == ["XDG_DATA_HOME"]
    assert System.get_env("XDG_DATA_HOME") == "/srv/robin/data"
  end

  test "a command of bin/ontic that serves no pages keeps them", %{home: home, own_home: own_home} do
    put_os(%{as_launched(home) | "PHX_SERVER" => nil})
    boot(own_home)
    assert System.get_env("ONTIC_LOCAL_DATABASE") == "ontic_local"
  end

  test "a login whose folder names one of them is still found", %{fake: fake} do
    put_env(:own_folders, %{"XDG_CONFIG_HOME" => "/home/example/.config"})
    path = Path.join([fake.registry, "claude-profiles", "config.json"])
    profile = %{"config_dir" => "$XDG_CONFIG_HOME/claude-work", "env" => %{}}
    File.write!(path, Jason.encode!(%{"profiles" => %{"work" => profile}}))
    before = System.get_env("XDG_CONFIG_HOME")
    on_exit(fn -> put_os(%{"XDG_CONFIG_HOME" => before}) end)
    System.delete_env("XDG_CONFIG_HOME")

    assert {:ok, %{home: "/home/example/.config/claude-work"}} =
             Ontic.Runtime.Profiles.fetch(:claude, "work")
  end

  test "an Ontic that bin/ontic did not start, and a Mac, keep the owner's own" do
    launched = as_launched("/home/example")
    assert ChildEnv.own_places(Map.delete(launched, "ONTIC_LOCAL_DATABASE"), true) == %{}

    assert launched |> ChildEnv.own_places(false) |> Map.keys() |> Enum.reject(&(&1 in @database)) ==
             []
  end
end
