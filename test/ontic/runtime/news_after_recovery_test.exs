defmodule Ontic.Runtime.NewsAfterRecoveryTest do
  # What would wake a session while Recovery works at a boot waits for it. Else Recovery
  # takes that session for one the stopped app left, and the message dies with it.
  use Ontic.RuntimeCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :runtime

  alias Ontic.{FakeHarness, FleetStub, Repo}
  alias Ontic.Fleet.Outbox
  alias Ontic.Holds.Notify
  alias Ontic.Runtime.{Inbox, Recovery}
  alias Ontic.Sessions.Session

  @tag spec: "ontic.runtime.session.req.news_after_recovery"
  test "a notice for a sleeping session wakes it only after Recovery", %{seeded: s, log: log} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    :ok = Ontic.Runtime.end_session(id)
    assert eventually(fn -> Repo.get!(Session, id).status == :ended end)
    starts = length(FakeHarness.starts(log))

    put_env(Recovery, running: true)
    :ok = Notify.deliver_or_enqueue(id, "The worker is idle.", "workers.notify", "notice-1")
    assert [%{args: %{"message_id" => "notice-1"} = args}] = all_enqueued(worker: Notify)
    assert {:snooze, 5} = Notify.perform(%Oban.Job{args: args})
    assert length(FakeHarness.starts(log)) == starts

    put_env(Recovery, running: false)
    assert :ok = Notify.perform(%Oban.Job{args: args})
    assert eventually(fn -> length(FakeHarness.starts(log)) == starts + 1 end)
    assert Repo.get_by!(Inbox.Row, message_id: "notice-1")
  end

  @tag spec: "ontic.runtime.session.req.news_after_recovery"
  test "messages stay on the other machine until Recovery is done" do
    FleetStub.use_stub!()
    FleetStub.link!("annex")
    put_env(Recovery, running: true)
    # No stub answers, so a request would raise.
    assert {:error, "Ontic still starts here."} = Outbox.pull("annex", Req.new(url: "/"))
  end
end
