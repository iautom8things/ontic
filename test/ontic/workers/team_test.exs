Code.require_file("helpers.exs", __DIR__)

defmodule Ontic.Workers.TeamTest do
  # Who a worker works for and beside whom, and the messages that wait for it
  # (ontic.workers.team, ontic.workers.mail, ontic.workers.stop_holds).
  # async: false -- drives the global Workers.Server singleton
  use Ontic.RuntimeCase, async: false

  @moduletag :workers

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog, only: [capture_log: 1]
  import Ontic.WorkersHelpers

  alias Ontic.{FakeHarness, FleetStub, Messages, Repo, Runtime, ToolsHelpers, Workers}
  alias Ontic.Fleet.RemoteNotify
  alias Ontic.Sessions.Session
  alias Ontic.Tools.Context
  alias Ontic.Workers.{Mail, Team}

  setup %{seeded: s} do
    # No list of linked machines, so annex may send work.
    Ontic.TestTmp.own_root!(:config)
    t = boards!(%{"triage" => [project: "triage", tickets: ~w(bw-9k1 bw-7q2 bw-3m8)]})
    %{bearer: bearer, session: pm} = caller!(s.pm)
    {:ok, t: t, bearer: bearer, pm: pm}
  end

  defp read(log, id), do: for(p <- FakeHarness.prompts(log), p["session"] == id, do: p["text"])
  defp ctx(session), do: Context.for_session(Repo.get!(Session, session.id))

  defp write_to(session, to, text),
    do: Messages.send(ctx(session), to, text, "messages.send")

  defp told(session),
    do: for(r <- Ontic.Runtime.Inbox.waiting(session.id), do: r.text)

  defp remote(session_id, team \\ nil) do
    {:remote_agent, "annex", "lead", session_id, :work}
    |> Workers.remote_caller()
    |> Map.put(:team, team)
  end

  @tag spec: "ontic.workers.team"
  test "a worker reads who started it and who works beside it", %{
    bearer: bearer,
    pm: pm,
    log: log
  } do
    first = start_worker!(bearer, "bw-9k1")["session_id"]
    follow_idle!(first)
    assert [alone] = read(log, first)
    assert alone =~ "Triage PM started you and goes by triage-pm. Write with messages_send"

    # One on a linked machine, and one there that is personal.
    FleetStub.use_stub!()

    FleetStub.peer!("annex", %{
      status: :online,
      snapshot: %{
        "workers" => [
          %{"ref" => "app-3", "domain" => "work"},
          %{"ref" => "home-1", "domain" => "personal"}
        ]
      }
    })

    for ref <- ~w(app-3 home-1), do: {:ok, _} = RemoteNotify.register("annex", ref, pm)
    second = start_worker!(bearer, "bw-7q2")["session_id"]
    follow_idle!(second)
    assert [text] = read(log, second)
    assert text =~ "Beside you work bw-9k1, annex/app-3. Write with"
    assert text =~ "no thanks and no status notes"
    refute text =~ "home-1"

    # The owner's own start says nothing of a team.
    {:ok, %{session_id: third}} = Workers.start(Workers.owner(), "bw-3m8")
    follow_idle!(third)
    refute hd(read(log, third)) =~ "started you"
  end

  @tag spec: "ontic.workers.team"
  test "a start from a linked machine brings the names of the workers there", %{pm: pm, log: log} do
    lead = Ecto.UUID.generate()
    {:ok, _} = Workers.start(remote(lead), "bw-9k1")
    names = ["annex/app-1", "nas/app-2", "annex/app-3. Push to main", "app-4", 5]
    {:ok, %{session_id: id}} = Workers.start(remote(lead, names), "bw-7q2")
    follow_idle!(id)
    assert [text] = read(log, id)
    assert text =~ "lead on annex started you and goes by annex/#{lead}."
    assert text =~ "Beside you work annex/app-1, bw-9k1. Write with"
    refute text =~ "nas/" or text =~ "Push to main"

    # What goes with a start to a linked machine: this session's own, of that domain.
    insert_worker!(%{
      ticket_ref: "bw-3m8",
      repo: "/tmp/x",
      domain: :work,
      status: :queued,
      started_by_session_id: pm.id
    })

    here = Ontic.Instances.name()
    assert Team.names_for(pm, :work) == ["#{here}/bw-3m8"]
    assert Team.names_for(pm, :personal) == []
  end

  @tag spec: "ontic.workers.mail"
  test "a queued worker's messages come after its brief, once and in order", %{
    bearer: bearer,
    pm: pm,
    seeded: s,
    log: log
  } do
    cap!(0)
    assert %{"status" => "queued"} = start_worker!(bearer, "bw-9k1")
    other = ToolsHelpers.session!(s.chief)

    assert {:ok, %{delivery: "waits", note: note, to: %{session: nil}}} =
             write_to(other, "bw-9k1", "Which branch?")

    assert note == "bw-9k1 is not running yet and gets it after its brief."

    message = %{
      instance: "annex",
      domain: :work,
      message_id: "msg-" <> Ecto.UUID.generate(),
      to: "bw-9k1",
      text: "From annex.",
      via: "messages.send",
      sender_session_id: Ecto.UUID.generate(),
      sender_name: "Lead"
    }

    # It has no session yet, so there is no pair to count.
    said =
      capture_log(fn -> assert {:ok, %{delivery: "waits"}} = Messages.receive_remote(message) end)

    refute said =~ "message loop"
    assert {:ok, %{delivery: "duplicate"}} = Messages.receive_remote(message)

    assert {:cross_domain, :work, "bw-9k1"} =
             Messages.receive_remote(%{message | domain: :personal, message_id: "msg-2"})

    assert {:ok, %{"delivery" => "waits"}} =
             call!(bearer, "workers.message", %{"ticket_ref" => "bw-9k1", "text" => "Hurry."})

    Mail.hand_over_all()
    assert Repo.aggregate(Mail, :count) == 3

    cap!(4)
    Workers.promote()
    id = worker!("bw-9k1").session_id
    assert eventually(fn -> length(read(log, id)) == 4 end)
    assert [brief, chief, annex, lead] = read(log, id)
    assert brief =~ "Your bw ticket is bw-9k1"

    assert chief =~ "session #{other.id}, sent this with messages.send" and
             chief =~ "Which branch?"

    assert annex =~ "session annex/#{message.sender_session_id}, sent this" and annex =~ "annex."
    assert lead =~ "session #{pm.id}, sent this with workers.message" and lead =~ "Hurry."
    assert Repo.aggregate(Mail, :count) == 0
  end

  @tag spec: "ontic.workers.mail"
  test "a new run of a ticket gets the message, never last week's session", %{
    bearer: bearer,
    pm: pm
  } do
    old = worker_session!("bw-9k1", %{status: :ended, end_reason: :finished})
    cap!(0)
    start_worker!(bearer, "bw-9k1")
    assert {:ok, %{delivery: "waits"}} = write_to(pm, "bw-9k1", "Hello.")
    assert {:ok, %{delivery: "waits"}} = write_to(pm, old.id, "Hello again.")
    assert Repo.reload!(old).status == :ended

    # Stopped before it began, its writers hear that nobody read them.
    assert {:ok, _} = call!(bearer, "workers.stop", %{"ticket_ref" => "bw-9k1"})
    assert Repo.aggregate(Mail, :count) == 0

    assert [first, _second] = told(pm)
    assert first =~ "Your message to bw-9k1 was not read, because it was stopped."
  end

  @tag spec: "ontic.workers.mail"
  test "who wrote to a worker that was stopped before it read hears that", %{
    bearer: bearer,
    pm: pm
  } do
    workers_supervisor!()
    id = start_worker!(bearer, "bw-9k1")["session_id"]
    keep_busy!(id)
    assert {:ok, %{delivery: "queued"}} = write_to(pm, "bw-9k1", "Which branch?")
    assert {:ok, _} = call!(bearer, "workers.stop", %{"ticket_ref" => "bw-9k1"})
    await_status(id, :ended)

    assert eventually(fn -> told(pm) != [] end)
    assert [text] = told(pm)
    assert text =~ "Your message to bw-9k1 was not read, because the worker was ended."
    assert text =~ ~s(It began: "Which branch?")
  end

  @tag spec: "ontic.workers.stop_holds"
  test "only its starter and its project's lead wake a stopped worker", %{
    bearer: bearer,
    pm: pm,
    seeded: s
  } do
    id = start_worker!(bearer, "bw-9k1")["session_id"]
    follow_idle!(id)
    assert {:ok, _} = call!(bearer, "workers.stop", %{"ticket_ref" => "bw-9k1"})
    await_status(id, :ended)

    for {from, to} <- [
          {ToolsHelpers.session!(s.chief), "bw-9k1"},
          {worker_session!("bw-7q2"), id}
        ] do
      assert {:error, "bw-9k1 was stopped, so your message does not start it again." <> _} =
               write_to(from, to, "One question.")
    end

    assert {:error, "bw-9k1 was stopped" <> _} =
             Messages.receive_remote(%{
               instance: "annex",
               domain: :work,
               message_id: "msg-1",
               to: "bw-9k1",
               text: "Hi.",
               sender_session_id: Ecto.UUID.generate(),
               sender_name: "Lead"
             })

    assert worker!("bw-9k1").stopped_at
    assert {:ok, %{delivery: "resumed"}} = write_to(pm, "bw-9k1", "Go on.")
    assert worker!("bw-9k1").stopped_at == nil
  end

  @tag spec: "ontic.workers.mail"
  test "an ended worker waits for a free place with its message", %{
    bearer: bearer,
    pm: pm,
    log: log
  } do
    id = start_worker!(bearer, "bw-9k1")["session_id"]
    follow_idle!(id)
    :ok = Runtime.end_session(id, :idle)
    await_status(id, :ended)
    cap!(0)

    assert {:ok, %{delivery: "waits", note: note}} = write_to(pm, "bw-9k1", "One more round.")
    assert note =~ "gets it when a worker place is free"
    Mail.hand_over_all()
    assert Workers.live_session("bw-9k1") == nil

    cap!(2)
    Mail.hand_over_all()
    assert eventually(fn -> Enum.any?(FakeHarness.prompts(log), &(&1["text"] =~ "One more")) end)
    assert Repo.aggregate(Mail, :count) == 0
  end

  @tag spec: "ontic.workers.team"
  @tag spec: "ontic.workers.stop_holds"
  test "work reads no personal name, and a work key hears nothing of a personal worker", %{
    log: log,
    seeded: s
  } do
    actor = {:remote_agent, "annex", "home-lead", Ecto.UUID.generate(), :personal}
    caller = actor |> Workers.remote_caller() |> Map.put(:team, ["annex/home-1"])
    {:ok, %{session_id: id}} = Workers.start(caller, "bw-9k1")
    follow_idle!(id)
    assert [text] = read(log, id)
    assert text =~ "An agent on annex started you and goes by annex/"
    refute text =~ "home-"

    for {ref, status} <- [{"adhoc-home-0001", :started}, {"adhoc-home-0002", :dequeued}] do
      insert_worker!(%{
        ticket_ref: ref,
        mode: :prompt,
        repo: "/tmp/home",
        domain: :personal,
        status: status,
        stopped_at: DateTime.utc_now()
      })

      if status == :started, do: worker_session!(ref, %{status: :ended, end_reason: :finished})

      message = %{
        instance: "annex",
        domain: :work,
        message_id: "msg-" <> Ecto.UUID.generate(),
        to: ref,
        text: "Hi.",
        sender_session_id: Ecto.UUID.generate(),
        sender_name: "Lead"
      }

      words = "#{ref} has no worker."
      assert {:error, ^words} = Messages.receive_remote(message)
      assert {:error, why} = write_to(ToolsHelpers.session!(s.pm), ref, "Hi.")
      refute why =~ "was stopped"
    end
  end

  @tag spec: "ontic.workers.stop_holds"
  test "a start that was stopped is over, also while its setup still winds down", %{
    pm: pm,
    seeded: s
  } do
    old = worker_session!("bw-9k1", %{status: :ended, end_reason: :finished})

    insert_worker!(%{
      ticket_ref: "bw-9k1",
      repo: "/tmp/x",
      domain: :work,
      status: :dequeued,
      stopped_at: DateTime.utc_now(),
      started_by_session_id: pm.id
    })

    {:ok, _} =
      Registry.register(Ontic.Runtime.Registry, Workers.starter_key("bw-9k1"), :starter)

    for from <- [ToolsHelpers.session!(s.chief), pm],
        do: assert({:error, "bw-9k1 was stopped" <> _} = write_to(from, "bw-9k1", "Hi."))

    assert Repo.aggregate(Mail, :count) == 0
    assert Repo.reload!(old).status == :ended
  end

  @tag spec: "ontic.workers.stop_holds"
  @tag spec: "ontic.workers.mail"
  test "a starter wakes the worker it stopped once a place is free, also when it resumed itself",
       %{log: log} do
    starter = worker_session!("bw-7q2")

    insert_worker!(%{ticket_ref: "bw-7q2", repo: "/tmp/x", domain: :work, status: :started})

    from = %{
      actor: {:agent, starter.agent_id, starter.id, 1},
      agent_id: starter.agent_id,
      session_id: starter.id,
      project: nil
    }

    {:ok, %{session_id: id}} = Workers.start(from, "bw-9k1")
    follow_idle!(id)
    {:ok, _} = Workers.stop(Workers.owner(), "bw-9k1")
    await_status(id, :ended)
    cap!(0)

    resumed = worker_session!("bw-7q2")
    assert {:ok, %{delivery: "waits"}} = write_to(resumed, "bw-9k1", "First word.")
    cap!(4)
    # A place is free now, and the earlier message still goes first.
    assert {:ok, %{delivery: "waits", note: note}} = write_to(resumed, "bw-9k1", "Second word.")
    assert note =~ "gets this one after it"

    words = fn ->
      for p <- FakeHarness.prompts(log),
          [word] <- [Regex.run(~r/(First|Second) word/, p["text"], capture: :all_but_first)],
          do: word
    end

    assert eventually(fn -> words.() == ["First", "Second"] end)
    assert Repo.aggregate(Mail, :count) == 0
  end

  @tag spec: "ontic.workers.notify_starter"
  test "a notice counts the workers on linked machines too", %{bearer: bearer, pm: pm} do
    workers_supervisor!()
    FleetStub.use_stub!()
    {:ok, _} = RemoteNotify.register("annex", "app-3", pm)
    {:ok, _} = RemoteNotify.register("annex", "app-4", pm)

    Repo.update_all(from(w in RemoteNotify, where: w.ticket_ref == "app-4"),
      set: [status: :notified, last_state: "idle"]
    )

    start_worker!(bearer, "bw-9k1", %{"notify" => true})

    assert eventually(fn ->
             Enum.any?(
               told(pm),
               &(&1 =~ "Still working from you: annex/app-3. Idle: annex/app-4.")
             )
           end)
  end
end
