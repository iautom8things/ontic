defmodule Ontic.Cards.MoveThreadTest do
  # An answer that moves a thread to a linked machine: who offers it, what the card says, and the tap.
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :holds
  @moduletag spec: "ontic.attention.answer_acts"

  import Ontic.ToolsHelpers, only: [seed!: 0, session!: 2]

  alias Ontic.{FleetStub, Holds, Instances, Projects, Threads, Tools}
  alias Ontic.Fleet.Store
  alias Ontic.Holds.{Hold, Notify}
  alias Ontic.Jobs.{DecisionAnswer, ThreadAway}
  alias Ontic.Threads.Away

  setup do
    FleetStub.use_stub!()
    seed = seed!()

    {:ok, project} =
      Projects.create(:owner, %{name: "Payroll", domain: :work, repo_key: "acme/payroll"})

    there = %{"slug" => "pay", "name" => "Pay", "domain" => "work", "repo" => "acme/payroll"}
    FleetStub.peer!("annex", %{status: :online, snapshot: %{"leads" => [there]}})
    thread = thread!(project, "Count the ropes")
    session = session!(seed.pm, %{status: :waiting, thread_id: thread.id, project_id: project.id})
    {:ok, seed: seed, project: project, thread: thread, session: session}
  end

  defp thread!(project, title) do
    pick = %{title: title, harness: :claude, profile: "work", model: "opus"}
    {:ok, thread} = Threads.create(project, pick, by: :owner)
    thread
  end

  defp ask(session, act) do
    Tools.Decisions.call(
      "decisions.ask",
      %{
        "topic" => "Where this goes on",
        "question" => "May it go on there?",
        "options" => [
          Map.merge(%{"label" => "Move it", "does" => "move_thread"}, act),
          %{"label" => "Leave it"}
        ]
      },
      Tools.Context.for_session(session, DateTime.utc_now())
    )
  end

  defp card!(session, act \\ %{"machines" => ["annex"]}) do
    assert {:ok, %{hold_id: id}} = ask(session, act)
    Holds.get(id)
  end

  defp line(hold), do: hd(hold.payload["options"])["act"]["line"]
  defp move(hold), do: hd(hold.payload["options"])["act"]["move"]
  defp away(thread), do: Threads.get(thread.id).away

  defp begin!(hold) do
    assert {:ok, _kept} = Holds.answer_decision(hold.id, "Move it")
    later = DateTime.add(DateTime.utc_now(), 7)
    assert {:error, :acting} = Holds.send_answer(hold.id, later)
  end

  test "the tap moves the agent's own thread, and it hears once the thread is there", c do
    hold = card!(c.session)

    assert line(hold) =~
             "Ontic moves this thread from #{Instances.name()} to annex, into Pay there."

    assert line(hold) =~ "stops here once its turn is over"
    assert line(hold) =~ "not pushed stays here" and line(hold) =~ "You can move it back."
    assert away(c.thread) == nil
    refute_enqueued(worker: ThreadAway)

    begin!(hold)
    move = move(hold)
    assert %{"state" => "waiting", "move" => ^move, "instance" => "annex"} = away(c.thread)

    # The same job as a pick in the menu under the message field starts.
    assert [
             %{
               args: %{"move" => ^move, "from" => nil, "to" => "annex", "project" => "pay"} = args
             }
           ] =
             all_enqueued(worker: ThreadAway)

    assert args["add"] == nil and args["slug"] == c.thread.id
    assert {:snooze, 5} = perform_job(DecisionAnswer, %{hold_id: hold.id})
    refute_enqueued(worker: Notify)

    {:ok, _pack} = Away.pack(Threads.get(c.thread.id), move)
    {:ok, _gone} = Away.gone(Threads.get(c.thread.id), move, move)
    assert :ok = perform_job(DecisionAnswer, %{hold_id: hold.id})
    sent = Holds.get(hold.id)
    assert sent.status == :approved

    assert %{"did" => "It runs on annex now.", "path" => "/instances/annex/chat/" <> ^move} =
             sent.payload["decision"]

    assert [%{args: %{"text" => text}}] = all_enqueued(worker: Notify)
    assert text =~ "Ontic did it: It runs on annex now."
  end

  test "a move that failed or was taken back opens the card again", c do
    hold = card!(c.session)
    begin!(hold)
    {:ok, _stays} = Away.failed(Threads.get(c.thread.id), move(hold), "annex did not answer.")
    assert :ok = perform_job(DecisionAnswer, %{hold_id: hold.id})
    open = Holds.get(hold.id)
    assert Hold.asking?(open)
    assert open.answer["why"] == "The thread stays here. annex did not answer."

    # The same card can try again, and Stay here at the message field stops it.
    begin!(open)
    {:ok, _stays} = Away.stay(Threads.get(c.thread.id))
    assert :ok = perform_job(DecisionAnswer, %{hold_id: hold.id})
    assert Holds.get(hold.id).answer["why"] =~ "The move was taken back."
    refute_enqueued(worker: Notify)
  end

  test "the tap checks again and changes nothing when the machine is away", c do
    hold = card!(c.session)
    Store.update("annex", &%{&1 | status: :offline})

    assert {:error, {:refused, "annex: Cannot be reached now."}} =
             Holds.answer_decision(hold.id, "Move it")

    assert Hold.asking?(Holds.get(hold.id)) and away(c.thread) == nil

    # Another move began since.
    Store.update("annex", &%{&1 | status: :online})
    to = %{move: ThreadAway.id(), instance: "annex", project: "Pay"}
    {:ok, _left} = Away.leave(Threads.get(c.thread.id), to)

    assert {:error, {:refused, "It is moving to annex already."}} =
             Holds.answer_decision(hold.id, "Move it")
  end

  test "a machine without the project gets it first, and the card says so before the tap", c do
    FleetStub.online!("cabin", Map.put(FleetStub.snapshot(), "leads", []), fn conn ->
      Req.Test.json(conn, %{"state" => "can"})
    end)

    hold = card!(c.session, %{"machines" => ["cabin"]})
    assert line(hold) =~ "to cabin, into Payroll there. It adds Payroll there first."
    begin!(hold)
    assert %{"adds" => "project", "project" => "Payroll"} = away(c.thread)

    assert [%{args: %{"add" => %{"own" => slug}, "project" => nil, "to" => "cabin"}}] =
             all_enqueued(worker: ThreadAway)

    assert slug == c.project.slug
  end

  test "an agent offers its own thread, and the lead of a project the threads of it", c do
    other = thread!(c.project, "Paint the crane")
    act = %{"machines" => ["annex"], "thread" => other.id}
    assert {:error, "Opened no card. An agent can offer" <> _} = ask(c.session, act)

    {:ok, _led} = Projects.update(:owner, c.project, %{lead_thread_id: c.thread.id})
    hold = card!(c.session, act)
    assert line(hold) =~ "Ontic moves “Paint the crane” from"

    # Its own thread takes the lead of the project along.
    assert line(card!(c.session)) =~ "This thread is the PM of Payroll."

    # A thread of the personal domain is one that a work agent does not know.
    {:ok, private} =
      Threads.create_standalone(%{harness: :claude, profile: "personal", model: "opus"},
        by: :owner
      )

    act = %{act | "thread" => private.id}
    assert {:error, "Opened no card. There is no such thread" <> _} = ask(c.session, act)
    unknown = %{act | "thread" => Ecto.UUID.generate()}
    assert ask(c.session, unknown) == ask(c.session, act)
  end

  test "it is offered only for one linked machine that this one can reach", c do
    FleetStub.peer!("attic", %{they_connect: true, enabled: false})

    for {machines, why} <- [
          {["annex", "attic"], "Name the one machine"},
          {[Instances.name()], "It runs on #{Instances.name()} already."},
          {["oak"], "oak: no such machine."},
          {["attic"], "attic only connects to this machine."}
        ] do
      assert {:error, "Opened no card. " <> said} = ask(c.session, %{"machines" => machines})
      assert said =~ why
    end
  end
end
