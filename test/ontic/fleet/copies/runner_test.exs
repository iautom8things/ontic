defmodule Ontic.Fleet.Copies.RunnerTest do
  # When the machine that keeps the copies takes what is new.
  # There is one process with one name, so no two tests of it run at once.
  use Ontic.DataCase, async: true, group: :copies_runner

  @moduletag :web_platform
  @moduletag spec: "ontic.platform.copy_runs"

  import ExUnit.CaptureLog

  alias Ontic.Fleet.{Copies, Protocol, Store}
  alias Ontic.Fleet.Copies.Runner
  alias Ontic.{FleetStub, Instances, TestEnv}

  setup do
    FleetStub.use_stub!()
    :ok
  end

  # Each run tells the test and waits for its result.
  defp start!(opts \\ []) do
    test = self()

    run = fn name ->
      send(test, {:run, name, self()})

      receive do
        {:result, result} -> result
      end
    end

    TestEnv.put(Runner, Keyword.merge([run: run, settle_ms: 0, again_ms: 1], opts))
    start_supervised!({Task.Supervisor, name: Runner.Tasks})
    start_supervised!({Runner, callers: [self()]})
  end

  defp online!(name, number \\ Protocol.version()) do
    FleetStub.peer!(name, %{status: :online})
    Store.update(name, &Map.put(&1, :snapshot, %{"protocol_version" => number}))
  end

  test "a link that opens is due, and an older machine is not" do
    online!("attic", 11)
    online!("annex")
    start!()
    assert_receive {:run, "annex", run}
    send(run, {:result, {:ok, 0}})
    refute_received {:run, "attic", _run}
  end

  test "one run goes at a time, and what came meanwhile makes one more" do
    start!()
    Runner.told("annex")
    assert_receive {:run, "annex", first}
    Runner.told("annex")
    Runner.told("annex")
    Runner.told("desk")
    :sys.get_state(Runner)
    refute_received {:run, _name, _run}

    send(first, {:result, {:ok, 1}})
    assert_receive {:run, one, run}
    refute_received {:run, _name, _run}
    send(run, {:result, {:error, :skipped}})
    assert_receive {:run, other, run}
    assert Enum.sort([one, other]) == ["annex", "desk"]
    send(run, {:result, {:ok, 0}})
    :sys.get_state(Runner)
    refute_received {:run, _name, _run}
  end

  test "a run that fails or stops starts again" do
    start!()

    log =
      capture_log(fn ->
        Runner.told("annex")
        assert_receive {:run, "annex", run}
        send(run, {:result, {:error, "annex went offline."}})
        assert_receive {:run, "annex", run}
        Process.exit(run, :kill)
        assert_receive {:run, "annex", run}
        send(run, {:result, {:ok, 2}})
        :sys.get_state(Runner)
      end)

    assert log =~ "Could not take the copies of annex: annex went offline."
    assert log =~ "it stopped: killed"
  end

  test "only a temporary machine says that something is new" do
    Phoenix.PubSub.subscribe(Ontic.PubSub, Copies.topic())
    Copies.changed()
    refute_received :copies_changed

    TestEnv.put(Instances.Config, domains: [:work], lifetime: :temporary)
    Copies.changed()
    assert_received :copies_changed
  end
end
