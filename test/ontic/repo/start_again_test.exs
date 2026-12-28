defmodule Ontic.Repo.StartAgainTest do
  # When Ontic starts its own Postgres again, how often, and what it checks before. pg_ctl
  # is a script here, and no server runs.
  # async: false -- the watch keeps its answer in a persistent term of the whole VM
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Ontic.Repo.{StartAgain, Watch}

  @moduletag :ops
  @moduletag capture_log: true

  # Gone at once. The start and the report are this test's.
  defp watch!(opts \\ []) do
    on_exit(fn ->
      for key <- [:gone_since, :needs_hand], do: :persistent_term.erase({Watch, key})
      :persistent_term.erase(OnticWeb.Restarting)
    end)

    Phoenix.PubSub.subscribe(Ontic.PubSub, Watch.topic())
    test = self()

    run = fn ->
      send(test, {:run, self()})
      receive do: ({:ended, how} -> how)
    end

    defaults = [
      name: nil,
      gone_after: 5,
      start_after: 40,
      answers?: fn -> false end,
      ours?: fn -> true end,
      start: run,
      report: fn since, at -> send(test, {:report, since, at}) end
    ]

    start_supervised!({Watch, Keyword.merge(defaults, opts)})
  end

  @tag spec: "ontic.platform.database_started_again"
  test "one start for an outage, a report when it worked, and none when it goes again soon" do
    watch = watch!()
    assert_receive {:database, :gone}
    refute_received {:run, _}
    refute Watch.needs_hand?()

    assert_receive {:run, start}
    send(watch, {:connected, self()})
    assert_receive {:database, :back}
    send(start, {:ended, :ok})
    assert_receive {:report, %DateTime{}, %DateTime{}}

    send(watch, {:disconnected, self()})
    assert_receive {:database, :gone}
    assert_receive {:database, :gone}
    assert Watch.needs_hand?()
    refute_receive {:run, _}, 100

    send(watch, {:connected, self()})
    assert_receive {:database, :back}
    refute Watch.needs_hand?()
  end

  @tag spec: "ontic.platform.database_started_again"
  test "a start that fails is not tried again, and a much later outage gets its own" do
    watch = watch!(again_after: 0)
    assert_receive {:run, start}

    assert capture_log(fn ->
             send(start, {:ended, {:error, "a server runs on its folder"}})
             assert_receive {:database, :gone}
             assert_receive {:database, :gone}
           end) =~ "Ontic does not start its database again: a server runs on its folder"

    assert Watch.needs_hand?()
    refute_receive {:run, _}, 100
    refute_received {:report, _, _}

    send(watch, {:connected, self()})
    send(watch, {:disconnected, self()})
    assert_receive {:run, start}
    send(start, {:ended, :ok})
  end

  @tag spec: "ontic.platform.database_started_again"
  test "nothing starts once Ontic stops, for a database that is back, or for one that is not its own" do
    watch = watch!()
    assert_receive {:database, :gone}
    send(watch, {:connected, self()})
    refute_receive {:run, _}, 100

    send(watch, {:disconnected, self()})
    assert_receive {:database, :gone}
    :persistent_term.put(OnticWeb.Restarting, true)
    refute_receive {:run, _}, 100
    :persistent_term.erase(OnticWeb.Restarting)
    stop_supervised!(Watch)

    watch!(ours?: fn -> false end)
    assert_receive {:database, :gone}
    refute_receive {:run, _}, 100
    refute Watch.needs_hand?()
  end

  @tag spec: "ontic.platform.database_started_again"
  test "a stop waits for a start that runs, so bin/ontic finds the server" do
    watch = watch!()
    assert_receive {:run, start}
    ref = Process.monitor(watch)
    stop = Task.async(fn -> GenServer.stop(watch, :shutdown) end)
    refute_receive {:DOWN, ^ref, :process, _, _}, 50
    send(start, {:ended, :ok})
    assert_receive {:DOWN, ^ref, :process, _, :shutdown}
    Task.await(stop)
  end

  # An install as bin/ontic leaves it after a stop: a cluster, its conf and no socket folder.
  defp install!(status, fields \\ %{}) do
    root = Ontic.TestTmp.dir!("start-again")
    data = Path.join(root, "postgres17")
    socket = Path.join(root, "socket")
    File.mkdir_p!(data)
    File.write!(Path.join(data, "PG_VERSION"), "17\n")

    File.write!(Path.join(data, "ontic.conf"), """
    listen_addresses = ''
    unix_socket_directories = '#{socket}'
    port = 5999
    """)

    File.write!(
      Path.join(root, "install.json"),
      Jason.encode!(Map.merge(%{mode: "managed"}, fields))
    )

    bin = Path.join(root, "bin")
    File.mkdir_p!(bin)
    pg_ctl = Path.join(bin, "pg_ctl")

    File.write!(pg_ctl, """
    #!/bin/sh
    case "$*" in
      --version) echo "pg_ctl (PostgreSQL) 17.12"; exit 0;;
      *status) exit #{status};;
    esac
    echo "$PWD $* PG=$PGHOST$PGPORT$PGDATA" >> #{root}/started
    """)

    File.chmod!(pg_ctl, 0o755)
    [root: root, bin: bin, repo: [socket_dir: socket, port: 5999], stopping?: fn -> false end]
  end

  defp started(opts) do
    case File.read(Path.join(opts[:root], "started")) do
      {:ok, text} -> String.trim(text)
      {:error, :enoent} -> nil
    end
  end

  @tag spec: "ontic.platform.database_started_again"
  test "it starts the install's own cluster, with a private folder for the socket" do
    opts = install!(3)
    assert StartAgain.run(opts) == :ok
    assert started(opts) == "#{opts[:root]} -D postgres17 -l postgres.log -w start PG="
    assert Bitwise.band(File.stat!(opts[:repo][:socket_dir]).mode, 0o777) == 0o700
  end

  @tag spec: "ontic.platform.database_started_again"
  test "it leaves alone what runs, what is not its own and what does not fit" do
    running = install!(0)
    assert {:error, "a server runs on its folder and does not answer"} = StartAgain.run(running)

    for status <- [1, 4] do
      assert {:error, "pg_ctl status said" <> _} = StartAgain.run(install!(status))
    end

    external = install!(3, %{mode: "external"})
    refute StartAgain.ours?(external)
    assert {:error, _} = StartAgain.run(external)

    fits = install!(3)
    assert {:error, "ontic.conf" <> _} = StartAgain.run(put_in(fits, [:repo, :port], 5432))
    assert {:error, "Ontic stops"} = StartAgain.run(Keyword.put(fits, :stopping?, fn -> true end))

    File.write!(Path.join(fits[:root], "postgres17/PG_VERSION"), "16\n")
    assert {:error, "there is no pg_ctl" <> _} = StartAgain.run(fits)

    # bin/ontic ended alone, or `ontic stop` was run: nobody would stop the server again.
    orphan = Keyword.put(install!(3), :launcher, "1")
    assert {:error, "bin/ontic no longer runs"} = StartAgain.run(orphan)
    stopped = install!(3)
    File.write!(Path.join(stopped[:root], "stop"), "stop")
    assert {:error, "ontic stop was run"} = StartAgain.run(stopped)

    for opts <- [running, external, fits, orphan, stopped], do: assert(started(opts) == nil)
  end
end
