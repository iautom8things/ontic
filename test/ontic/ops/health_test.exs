defmodule Ontic.Ops.HealthTest do
  # Lifts Ecto's query logger to :debug for the whole VM, so it runs alone.
  # async: false -- exercises global Ops.Health probes and Logger configuration
  use Ontic.DataCase, async: false

  @moduletag :ops

  import ExUnit.CaptureLog

  alias Ontic.Ops.Health

  @tag spec: "ontic.deploy.req.healthz_fields"
  test "health report silences Ecto debug logs, surfaces readiness flags, and detects restart storms" do
    on_exit(fn ->
      Logger.delete_module_level(Ecto.Adapters.SQL)
      :persistent_term.erase({Ontic.Runtime.Recovery, :ready})
    end)

    Logger.put_module_level(Ecto.Adapters.SQL, :debug)

    log =
      capture_log([level: :debug], fn ->
        assert {_status, %{database: "ok", pending_migrations: "ok"}} = Health.report([])
        Repo.query!("SELECT 'a logged control query'")
      end)

    Logger.delete_module_level(Ecto.Adapters.SQL)
    assert log =~ "a logged control query"
    refute log =~ "schema_migrations"
    refute log =~ "SELECT 1"

    Ontic.TestEnv.put(Ontic.Watches, ready: false)
    :persistent_term.erase({Ontic.Runtime.Recovery, :ready})

    assert {200,
            %{
              status: "ok",
              failing: [],
              recovery_ready: false,
              watches_ready: false,
              restart_storm: "ok"
            }} = Health.report([])

    Ontic.TestEnv.put(Ontic.Watches, ready: true)
    :persistent_term.put({Ontic.Runtime.Recovery, :ready}, Ontic.Application.boot_id())

    assert {200,
            %{
              status: "ok",
              failing: [],
              recovery_ready: true,
              watches_ready: true
            }} = Health.report([])

    state_dir = Ontic.TestTmp.dir!("restart-storm")
    base = 1_700_000_000
    test_pid = self()
    handler_id = "restart-storm-test-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:ontic, :ops, :restart_storm],
        fn event, measurements, metadata, _cfg ->
          send(test_pid, {:telemetry, event, measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    log_ok =
      capture_log([level: :error], fn ->
        # The build that ran a day before, then two starts of it.
        for {at, i} <- [{-86_400, 0}, {10, 1}, {20, 2}, {25, 2}] do
          assert {:ok, _} =
                   Health.record_boot(
                     state_dir: state_dir,
                     now: base + at,
                     boot_id: "boot-#{i}",
                     build: "a"
                   )
        end
      end)

    assert log_ok == ""
    refute_received {:telemetry, [:ontic, :ops, :restart_storm], _, _}
    assert Health.restart_storm_status(state_dir: state_dir, now: base + 50) == "ok"

    log_storm =
      capture_log([level: :error], fn ->
        assert {:storm, %{count: 3, threshold: 3, window_seconds: 600}} =
                 Health.record_boot(
                   state_dir: state_dir,
                   now: base + 60,
                   boot_id: "boot-3",
                   build: "a"
                 )
      end)

    assert log_storm =~ "Restart storm detected: Ontic restarted 3 times within 10m"

    assert_received {:telemetry, [:ontic, :ops, :restart_storm],
                     %{restarts: 3, window_seconds: 600}, %{threshold: 3, boot_id: "boot-3"}}

    poll_log =
      capture_log([level: :warning], fn ->
        assert {200, %{status: "ok", failing: [], restart_storm: storm}} =
                 Health.report(state_dir: state_dir, now: base + 70)

        assert storm == "degraded: restart storm (3 restarts in 10m)"
      end)

    assert poll_log == ""
    assert Health.restart_storm_status(state_dir: state_dir, now: base + 700) == "ok"
  end

  @tag spec: "ontic.platform.restart_storm"
  test "a deploy, an update, a rollback and a development server never make a storm" do
    boots = fn boots ->
      dir = Ontic.TestTmp.dir!("restart-builds")

      for {{at, build}, i} <- Enum.with_index(boots) do
        {kind, _} =
          Health.record_boot(
            state_dir: dir,
            now: 1_700_000_000 + at,
            boot_id: "b#{i}",
            build: build
          )

        kind
      end
    end

    capture_log(fn ->
      # Three updates in a row, and one that goes back.
      assert boots.([{0, "a"}, {60, "b"}, {120, "c"}, {180, "d"}, {240, "c"}]) ==
               [:ok, :ok, :ok, :ok, :ok]

      # A new build that fails twice while the deploy checks it, then the old one again.
      assert boots.([{0, "a"}, {5000, "b"}, {5010, "b"}, {5020, "b"}, {5140, "a"}]) ==
               [:ok, :ok, :ok, :ok, :ok]

      # The update is long over, and the build still starts again and again.
      assert List.last(boots.([{0, "a"}, {5000, "b"}, {5700, "b"}, {5710, "b"}, {5720, "b"}])) ==
               :storm

      # The first start of all, and a server with no build.
      assert boots.([{0, "a"}, {10, "a"}, {20, "a"}]) == [:ok, :ok, :ok]
      assert boots.([{0, nil}, {5000, nil}, {5010, nil}, {5020, nil}]) == [:ok, :ok, :ok, :ok]
    end)
  end

  @tag skip: only(:sqlite)
  @tag spec: "ontic.platform.sqlite_writer_health"
  test "the report fails once no write has had its turn for the limit, and not before" do
    test = self()

    holder =
      Task.async(fn ->
        Repo.transaction(fn ->
          send(test, :held)
          receive do: (:go_on -> :ok)
        end)
      end)

    assert_receive :held

    # A write that runs long is no failure.
    assert {200, %{database: "ok"}} = Health.report(writer_wait: to_timeout(minute: 1))

    assert {503, %{database: "fail: no write has had its turn for " <> _, failing: [:database]}} =
             Health.report(writer_wait: 50)

    send(holder.pid, :go_on)
    assert {:ok, :ok} = Task.await(holder)
    assert {200, %{database: "ok"}} = Health.report(writer_wait: 5_000)
  end
end
