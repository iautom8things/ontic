Code.require_file("../workers/helpers.exs", __DIR__)

defmodule Ontic.Threads.OnwardTest do
  # A thread that moved from this machine, homebox, to annex: what still comes for it here
  # goes on there (ontic.runtime.session.req.wake_follows).
  use Ontic.RuntimeCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :runtime

  import Ecto.Query, only: [from: 2]

  alias Ontic.{FakeHarness, FleetStub, Instances, Messages, Repo, Threads, ToolsHelpers, Watches}
  alias Ontic.Fleet.Outbox
  alias Ontic.Holds.Notify
  alias Ontic.Jobs.WatchTick
  alias Ontic.Threads.Away
  alias Ontic.Tools.Context
  alias Ontic.Watches.Deliver

  setup %{seeded: s} do
    FleetStub.use_stub!()
    put_env(Ontic.Instances.Config, name: "homebox")
    FleetStub.write_key!("annex", "work-key", :agent_work)
    FleetStub.write_key!("annex", "personal-key", :agent_personal)
    link!(["annex"])

    {:ok, thread} =
      Threads.create_standalone(%{agent: s.pm, title: "Fix the invoice"}, by: :owner)

    old =
      ToolsHelpers.session!(s.pm,
        thread_id: thread.id,
        status: :ended,
        end_reason: :idle,
        harness_session_id: "before",
        pointer: %{"id" => "before"}
      )

    %{thread: thread, old: old, move: Ecto.UUID.generate(version: 7)}
  end

  defp link!(names, domains \\ ["work", "personal"]) do
    entries =
      for name <- names,
          do: %{
            "name" => name,
            "ssh_target" => "me@" <> name,
            "allowed_domains" => domains
          }

    File.mkdir_p!(Path.dirname(Instances.peers_path()))
    File.write!(Instances.peers_path(), Jason.encode!(entries))
    File.chmod!(Instances.peers_path(), 0o600)
  end

  defp away!(thread, move, state, machine \\ "annex", at \\ DateTime.utc_now()) do
    away = %{
      "move" => move,
      "state" => state,
      "instance" => machine,
      "slug" => move,
      "at" => DateTime.to_iso8601(at)
    }

    thread |> Ecto.Changeset.change(away: away) |> Repo.update!()
  end

  defp outbox, do: Repo.all(from o in Outbox, order_by: [asc: o.inserted_at])

  @tag spec: "ontic.runtime.session.req.wake_follows"
  test "a timer, a notice and a message go on to the machine the thread went to", %{
    log: log,
    seeded: s,
    thread: thread,
    old: old,
    move: move
  } do
    old = old |> Ecto.Changeset.change(status: :idle, end_reason: nil) |> Repo.update!()
    {:ok, watch} = Watches.create(old, %{"label" => "Look at CI", "delay_seconds" => 60})
    old |> Ecto.Changeset.change(status: :ended, end_reason: :idle) |> Repo.update!()
    away!(thread, move, "gone")

    due = DateTime.add(DateTime.utc_now(), 61)
    assert :delivered = WatchTick.run(watch.id, due)
    assert [timer] = outbox()
    assert {timer.target_instance, timer.target_ref, timer.via} == {"annex", move, "watches"}
    assert timer.body =~ "Look at CI"
    assert timer.sender_session_id == old.id

    # A wake that is tried again is the same wake.
    from = %{via: "watches", session_id: old.id}
    assert :ok = Deliver.to_target({:thread, thread.id}, "x", from, "watch-#{watch.id}-1")
    assert [_one] = outbox()

    assert :ok = Notify.attempt(old.id, "It was approved.", "hold decision", "sys-1")
    assert [_timer, %{via: "hold decision", target_ref: ^move}] = outbox()

    sender = ToolsHelpers.session!(s.chief)

    for to <- [thread.id, old.id, "Fix the invoice"] do
      assert {:ok, %{delivery: "queued", to: %{agent: ^move, machine: "annex"}}} =
               Messages.send(Context.for_session(sender), to, "Hello", "messages.send")
    end

    assert Enum.count(outbox(), &(&1.sender_session_id == sender.id)) == 3

    # An agent elsewhere is told where to write.
    elsewhere = %{
      instance: "annex",
      domain: :work,
      message_id: "msg-1",
      to: thread.id,
      text: "Hi.",
      sender_session_id: Ecto.UUID.generate(),
      sender_name: "PM"
    }

    words = "That thread moved to your machine. Write to #{move}."
    assert {:error, ^words} = Messages.receive_remote(elsewhere)

    # A wake of its own goes on again, and again under its id.
    wake = %{elsewhere | message_id: "msg-wake-abc", instance: "attic", text: "Timer."}
    assert {:ok, %{session_id: nil}} = Messages.receive_remote(wake)
    assert {:ok, _} = Messages.receive_remote(wake)

    assert [%{target_ref: ^move, body: "Timer."}] =
             Enum.filter(outbox(), &(&1.message_id == "msg-wake-abc"))

    assert FakeHarness.starts(log) == []
  end

  @tag spec: "ontic.runtime.session.req.wake_follows"
  test "a watch has one run waiting for a machine that sleeps, and a move is no failure of it", %{
    thread: thread,
    old: old,
    move: move
  } do
    old = old |> Ecto.Changeset.change(status: :idle, end_reason: nil) |> Repo.update!()
    {:ok, watch} = Watches.create(old, %{"label" => "CI", "interval_seconds" => 300})
    away!(thread, move, "moving")

    now = DateTime.add(DateTime.utc_now(), 301)
    late = for n <- 0..5, do: DateTime.add(now, n * 61)
    for at <- late, do: assert(:deferred = WatchTick.run(watch.id, at))

    assert %{status: :active, consecutive_errors: 0, reserved: false, runs_count: 0} =
             Repo.reload!(watch)

    away!(thread, move, "gone")
    assert :delivered = WatchTick.run(watch.id, DateTime.add(now, 600))
    assert :delivered = WatchTick.run(watch.id, DateTime.add(now, 1200))
    assert [%{status: :failed, body: nil}, %{status: :queued}] = outbox()
  end

  @tag spec: "ontic.runtime.session.req.wake_follows"
  test "a personal wake never goes to a machine that takes only work", %{
    thread: thread,
    move: move
  } do
    {:ok, project} = Ontic.Projects.create(:owner, %{name: "Taxes", domain: :personal})
    {:ok, thread} = Threads.attach_project(thread, project)
    assert Threads.domain(thread) == :personal
    away!(thread, move, "gone")
    link!(["annex"], ["work"])

    assert {:error, "The link to annex is for work only" <> _} =
             Deliver.to_target({:thread, thread.id}, "x", %{via: "watches"}, "w-1")

    assert outbox() == []
  end

  @tag spec: "ontic.runtime.session.req.wake_follows"
  test "a notice for a session that lost its process starts the next one", %{
    seeded: s,
    log: log
  } do
    put_env(Ontic.Runtime.Recovery, ready: true)
    row = ToolsHelpers.session!(s.chief, status: :running, turn: 0)
    assert :ok = Notify.attempt(row.id, "It was approved.", "hold decision", "sys-9")
    assert eventually(fn -> FakeHarness.prompts(log) != [] end)
    assert Repo.reload!(row).status == :ended
  end

  @tag spec: "ontic.runtime.session.req.wake_follows"
  test "nothing wakes a thread on its way, and the wake waits", %{
    log: log,
    seeded: s,
    thread: thread,
    old: old,
    move: move
  } do
    away!(thread, move, "moving")
    from = %{via: "watches"}
    assert {:error, :moving} = Deliver.to_target({:thread, thread.id}, "x", from, "w-1")

    args = %{session_id: old.id, text: "x", via: "hold decision", message_id: "sys-1"}
    assert {:snooze, 60} = perform_job(Notify, args)

    sender = s.chief |> ToolsHelpers.session!() |> Context.for_session()

    assert {:error, "That thread is moving to annex. Send it again in a few minutes."} =
             Messages.send(sender, thread.id, "Hello", "messages.send")

    assert outbox() == [] and FakeHarness.starts(log) == []
  end

  @tag spec: "ontic.runtime.session.req.wake_follows"
  test "Ontic's own wake waits as long as the link is there, an agent's message for a day", %{
    seeded: s,
    thread: thread,
    move: move
  } do
    away!(thread, move, "gone")
    :ok = Deliver.to_target({:thread, thread.id}, "x", %{via: "watches"}, "w-1")
    sender = s.chief |> ToolsHelpers.session!() |> Context.for_session()
    {:ok, _} = Messages.send(sender, thread.id, "Hello", "messages.send")

    later = DateTime.add(DateTime.utc_now(), 25, :hour)
    Outbox.expire!(later)
    assert [%{status: :queued}, %{status: :expired}] = outbox()

    # A week is the most, and what is dropped leaves a line.
    week = fn days -> DateTime.add(DateTime.utc_now(), days * 24 + 1, :hour) end
    Outbox.expire!(week.(6))
    assert [%{status: :queued} = wake, _] = outbox()

    log = ExUnit.CaptureLog.capture_log(fn -> Outbox.expire_and_notify!(week.(8)) end)
    assert [%{status: :expired, body: nil}, _] = outbox()
    assert log =~ "A watches wake for #{wake.target_ref} on annex expired: it waited since"
    row = from o in Outbox, where: o.id == ^wake.id
    Repo.update_all(row, set: [status: :queued, expires_at: later])

    link!([])
    File.rm(Ontic.Fleet.Peer.key_path("annex"))
    Outbox.expire!(DateTime.add(later, 25, :hour))
    assert [%{status: :expired}, _] = outbox()

    away!(thread, move, "gone", "attic")

    assert {:error, "This machine has no link to attic."} =
             Deliver.to_target({:thread, thread.id}, "x", %{via: "watches"}, "w-2")

    assert {:error, "That thread moved to attic, and this machine has no link to it."} =
             Messages.send(sender, thread.id, "Hello", "messages.send")
  end

  @tag spec: "ontic.runtime.session.req.wake_follows"
  test "a move whose job was lost is linked when it arrived, and else stays here", %{
    thread: thread,
    move: move
  } do
    now = DateTime.utc_now()
    state = fn -> Threads.get(thread.id).away["state"] end
    away!(thread, move, "moving")

    assert Away.settle(now, fn "annex", ^move -> {:error, :offline} end) == 0
    # Its job may still be bringing it over.
    assert Away.settle(now, fn "annex", ^move -> {:error, :not_found} end) == 0
    assert state.() == "moving"
    assert Away.settle(now, fn "annex", ^move -> {:ok, %{}} end) == 1
    assert state.() == "gone"

    long_ago = DateTime.add(now, -21, :minute)
    away!(thread, move, "moving", "annex", long_ago)
    assert Away.settle(now, fn "annex", ^move -> {:error, :offline} end) == 0
    assert Away.settle(now, fn "annex", ^move -> {:error, :not_found} end) == 1
    assert state.() == "failed"

    # Its job came back while the other machine was asked.
    away!(thread, move, "moving", "annex", long_ago)

    late = fn "annex", ^move ->
      away!(thread, move, "gone")
      {:error, :not_found}
    end

    assert Away.settle(now, late) == 0
    assert state.() == "gone"

    # The owner took it back, and it had arrived all the same.
    away!(thread, move, "back", "annex", long_ago)
    assert Away.settle(DateTime.add(now, 1, :day), fn _, _ -> {:ok, %{}} end) == 0
    assert Away.settle(now, fn "annex", ^move -> {:ok, %{}} end) == 1
    assert state.() == "gone"
  end

  @tag spec: "ontic.tools.remote_messages"
  test "a later message to the same recipient waits for the one that failed, others pass", %{
    seeded: s
  } do
    sender = s.pm |> ToolsHelpers.session!() |> Context.for_session()
    other = s.chief |> ToolsHelpers.session!() |> Context.for_session()
    test = self()

    Req.Test.stub(Ontic.Req, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      %{"text" => text} = Jason.decode!(body)
      send(test, {:deliver, text})

      if text == "One",
        do: Plug.Conn.send_resp(conn, 500, ""),
        else: Req.Test.json(conn, %{"session_id" => Ecto.UUID.generate(), "target_name" => "PM"})
    end)

    {:ok, _} = Messages.send(sender, "annex/env-pm", "One", "messages.send")
    {:ok, _} = Messages.send(sender, "annex/env-pm", "Two", "messages.send")
    {:ok, _} = Messages.send(sender, "annex/triage-pm", "Other recipient", "messages.send")
    {:ok, _} = Messages.send(other, "annex/env-pm", "Other sender", "messages.send")

    assert %DateTime{} = Outbox.push("annex")
    assert_received {:deliver, "One"}
    assert_received {:deliver, "Other recipient"}
    assert_received {:deliver, "Other sender"}
    refute_received {:deliver, "Two"}

    {:ok, _} = Messages.send(sender, "annex/env-pm", "Three", "messages.send")
    assert %DateTime{} = Outbox.push("annex")
    refute_received {:deliver, _}

    assert [first, second, third] =
             for(%{sender_session_id: id} = row <- outbox(), id == sender.session.id, do: row)
             |> Enum.reject(&(&1.status == :delivered))

    assert first.next_attempt_at == second.next_attempt_at
    assert first.next_attempt_at == third.next_attempt_at
    assert Enum.map([first, second, third], & &1.body) == ["One", "Two", "Three"]
  end
end
