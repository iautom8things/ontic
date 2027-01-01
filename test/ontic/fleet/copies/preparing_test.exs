defmodule Ontic.Fleet.Copies.PreparingTest do
  # What holds back new work on a temporary machine that is prepared for its end.
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime
  @moduletag spec: "ontic.platform.copy_preparing"

  alias Ontic.{ExternalSessions, Instances, Paths, Runtime, TestEnv}
  alias Ontic.Fleet.Copies.{Check, Preparing}
  alias Ontic.Harness.Antigravity
  alias Ontic.Ops.Quiet
  alias Ontic.Workers.Admission

  @check __MODULE__.Check

  setup do
    root = Ontic.TestTmp.dir!("preparing")
    TestEnv.put(Paths, Keyword.put(Ontic.Env.fetch!(Paths), :state, Path.join(root, "state")))
    TestEnv.put(ExternalSessions, home: root)
    TestEnv.put(Antigravity, home: Path.join(root, ".gemini"))
    TestEnv.put(Instances.Config, domains: [:work, :personal], lifetime: :temporary)
    TestEnv.put(Check, name: @check)
    start_supervised!({Task.Supervisor, name: __MODULE__.Tasks})
    check!()
    {:ok, root: root}
  end

  defp check!,
    do: start_supervised!({Check, name: @check, callers: [self()], tasks: __MODULE__.Tasks})

  test "it holds across a restart, and the check starts again by itself" do
    refute Quiet.draining?()
    assert Preparing.since() == nil
    assert :ok = Preparing.start()
    since = Preparing.since()
    assert %DateTime{} = since
    assert Check.status().state != :off

    stop_supervised!(Check)
    check!()
    assert Check.status().state != :off
    assert Quiet.draining?()

    assert :ok = Preparing.start()
    assert Preparing.since() == since

    assert :ok = Preparing.stop()
    refute Quiet.draining?()
    assert Check.status().state == :off
    assert :ok = Preparing.stop()
  end

  test "a machine that stays never holds back work for it" do
    assert :ok = Preparing.start()
    TestEnv.put(Instances.Config, domains: [:work, :personal], lifetime: :lasting)
    refute Quiet.draining?()
    assert {:error, why} = Preparing.start()
    assert why =~ "is not marked as a temporary machine."
  end

  test "new work waits with words of its own, and goes on when it stops", %{seeded: s, root: root} do
    {:ok, id} = Runtime.start_session(s.pm)
    assert :ok = Preparing.start()
    refute Quiet.updating?()
    assert Quiet.resumes() == "when preparing for teardown stops"
    assert Admission.busy([place: "here"], false) =~ "is being prepared for teardown."

    assert {:error, {:refused, why} = refused} =
             Runtime.start_session("worker", kind: :worker, ticket_ref: "bw-1", worktree: root)

    assert why =~ "is being prepared for teardown"
    # So a message to a thread without a session is kept and goes later.
    assert Runtime.updating?(refused)

    assert :ok = Runtime.send_message(id, Ecto.UUID.generate(), "hello")
    pid = Runtime.whereis(id)
    assert %{core: %{turn_seq: 0, queue: [_]}} = :sys.get_state(pid)

    # The owner's answer still gets to a turn that runs. Before an update it does not.
    assert {:error, :not_pending} = Runtime.answer_waiting(id, "none", :allow)
    File.touch!(Quiet.drain_file())
    assert {:error, :draining} = Runtime.answer_waiting(id, "none", :allow)
    assert Quiet.resumes() == "after the update"
    File.rm!(Quiet.drain_file())

    assert :ok = Preparing.stop()
    assert eventually(fn -> :sys.get_state(pid).core.turn_seq == 1 end)
  end
end
