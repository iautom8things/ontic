defmodule Ontic.Fleet.Copies.RunnerTest do
  # When the machine that keeps the copies takes what is new.
  # It has a name of its own here, since links that other tests open tell the one of the application.
  use Ontic.DataCase, async: true, group: :copies_runner

  @moduletag :web_platform
  @runner __MODULE__.Runner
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

    run = fn name, held ->
      send(test, {:run, name, self()})
      if held != [], do: send(test, {:held, held})

      receive do
        {:result, result} -> result
      end
    end

    TestEnv.put(Runner, Keyword.merge([run: run, settle_ms: 0, again_ms: 1], opts))
    start_supervised!({Task.Supervisor, name: Runner.Tasks})
    start_supervised!({Runner, name: @runner, callers: [self()]})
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

  @tag spec: "ontic.usage.linked"
  test "a machine that only connects here is due once it tells what it used" do
    for {name, number} <- [{"attic", 16}, {"annex", 17}] do
      online!(name, number)
      Store.update(name, &Map.merge(&1, %{line: true, they_connect: true}))
    end

    start!()
    assert_receive {:run, "annex", run}
    send(run, {:result, {:ok, :done}})
    :sys.get_state(@runner)
    refute_received {:run, "attic", _run}
  end

  test "one run goes at a time, and what came meanwhile makes one more" do
    start!()
    Runner.told("annex", @runner)
    assert_receive {:run, "annex", first}
    Runner.told("annex", @runner)
    Runner.told("annex", @runner)
    Runner.told("desk", @runner)
    :sys.get_state(@runner)
    refute_received {:run, _name, _run}

    send(first, {:result, {:ok, 1}})
    assert_receive {:run, one, run}
    refute_received {:run, _name, _run}
    send(run, {:result, {:error, :skipped}})
    assert_receive {:run, other, run}
    assert Enum.sort([one, other]) == ["annex", "desk"]
    send(run, {:result, {:ok, 0}})
    :sys.get_state(@runner)
    refute_received {:run, _name, _run}
  end

  test "a run that fails or stops starts again" do
    start!()

    log =
      capture_log(fn ->
        Runner.told("annex", @runner)
        assert_receive {:run, "annex", run}
        send(run, {:result, {:error, "annex went offline."}})
        assert_receive {:run, "annex", run}
        Process.exit(run, :kill)
        assert_receive {:run, "annex", run}
        send(run, {:result, {:ok, 2}})
        :sys.get_state(@runner)
      end)

    assert log =~ "Could not take the copies of annex: annex went offline."
    assert log =~ "it stopped: killed"
  end

  test "a run with more to take starts again, without what could not be copied" do
    start!()

    log =
      capture_log(fn ->
        Runner.told("annex", @runner)
        assert_receive {:run, "annex", run}
        send(run, {:result, {:ok, :more}})
        assert_receive {:run, "annex", run}
        refute_received {:held, _keys}
        send(run, {:result, {:held, "claude:a", "It is gone."}})
        assert_receive {:run, "annex", run}
        assert_receive {:held, ["claude:a"]}
        send(run, {:result, {:ok, :done}})
        :sys.get_state(@runner)
        refute_received {:run, _name, _run}

        # The link opens again.
        Runner.opened("annex", @runner)
        assert_receive {:run, "annex", run}
        refute_received {:held, _keys}
        send(run, {:result, {:ok, :done}})
        :sys.get_state(@runner)
      end)

    assert log =~ "Could not copy the file claude:a of annex: It is gone."
  end

  test "twenty that could not be copied end it until the hour" do
    start!()

    capture_log(fn ->
      Runner.told("annex", @runner)

      for n <- 1..20 do
        assert_receive {:run, "annex", run}
        send(run, {:result, {:held, "claude:#{n}", "No."}})
      end

      :sys.get_state(@runner)
      refute_received {:run, _name, _run}
      send(@runner, :hourly)
      :sys.get_state(@runner)
    end)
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
