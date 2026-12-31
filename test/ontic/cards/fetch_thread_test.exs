defmodule Ontic.Cards.FetchThreadTest do
  # A card whose thread goes to a machine that only connects here. That machine fetches it, once
  # the owner tapped the card there. Both ends are here: the tests for the machine of the thread
  # ask what its peer asks, and those for the other one answer as the machine of the thread does.
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :holds
  @moduletag spec: ["ontic.attention.answer_acts", "ontic.runtime.session.req.thread_fetched"]

  import Ontic.ToolsHelpers, only: [seed!: 0, session!: 2]

  alias Ontic.{FleetStub, Holds, Instances, Projects, Repo, Threads, Tools}
  alias Ontic.Fleet.{Protocol, Remote, Store}
  alias Ontic.Holds.{Hold, Notify}
  alias Ontic.Jobs.{DecisionAnswer, ThreadAway}
  alias Ontic.Threads.Away

  @annex {:owner, "peer:annex"}

  setup do
    FleetStub.use_stub!()
    seed = seed!()

    {:ok, project} =
      Projects.create(:owner, %{name: "Payroll", domain: :work, repo_key: "acme/payroll"})

    there = %{"slug" => "pay", "name" => "Pay", "domain" => "work", "repo" => "acme/payroll"}

    FleetStub.peer!("annex", %{
      they_connect: true,
      enabled: true,
      line: true,
      status: :online,
      snapshot: %{"leads" => [there]}
    })

    pick = %{title: "Count the ropes", harness: :claude, profile: "work", model: "opus"}
    {:ok, thread} = Threads.create(project, pick, by: :owner)
    session = session!(seed.pm, %{status: :waiting, thread_id: thread.id, project_id: project.id})
    {:ok, project: project, thread: thread, session: session}
  end

  defp ask(c) do
    Tools.Decisions.call(
      "decisions.ask",
      %{
        "topic" => "Where this goes on",
        "question" => "May it go on there?",
        "options" => [
          %{"label" => "Move it", "does" => "move_thread", "machines" => ["annex"]},
          %{"label" => "Leave it"}
        ]
      },
      Tools.Context.for_session(c.session, DateTime.utc_now())
    )
  end

  defp card!(c) do
    assert {:ok, %{hold_id: id}} = ask(c)
    Holds.get(id)
  end

  defp act(hold), do: hd(hold.payload["options"])["act"]
  defp away(c), do: Threads.get(c.thread.id).away
  defp later, do: DateTime.add(DateTime.utc_now(), 7)

  defp tap(hold, actor, runs),
    do: Holds.answer_decision(hold.id, "Move it", nil, actor: actor, runs: runs)

  # What the job of the tap `run` hears when it asks.
  defp heard(c, hold, run) do
    asks = %{"move" => act(hold)["move"], "hold" => hold.ref, "run" => run}
    {:ok, %{"state" => state} = told} = ThreadAway.step(Threads.get(c.thread.id), "run", asks)
    if state == "go", do: {"go", told["project"]["name"], told["domain"]}, else: state
  end

  defp silent!(c) do
    old = DateTime.add(DateTime.utc_now(), -61)
    thread = Threads.get(c.thread.id)
    away = Map.put(thread.away, "heard", old)
    thread |> Ecto.Changeset.change(away: away) |> Repo.update!()
  end

  describe "the machine of the thread" do
    test "offers it, takes the tap of that machine alone and sends that machine nothing", c do
      hold = card!(c)
      assert act(hold)["line"] =~ "to annex, into Pay there."
      assert act(hold)["line"] =~ "Tap this on annex, which fetches the thread."

      # Here, on a third machine, and by one that does not say that it runs the move.
      for {actor, runs} <- [{:owner, nil}, {{:owner, "peer:barn"}, "r-1"}, {@annex, nil}] do
        assert {:error, {:refused, "Open this card on annex and tap it there."}} =
                 tap(hold, actor, runs)
      end

      assert Hold.asking?(Holds.get(hold.id)) and away(c) == nil

      assert {:ok, _kept} = tap(hold, @annex, "r-1")
      assert heard(c, hold, "r-1") == "soon"
      assert {:error, :acting} = Holds.send_answer(hold.id, later())
      assert heard(c, hold, "r-1") == {"go", "Payroll", "work"}
      assert %{"state" => "waiting", "instance" => "annex"} = away(c)
      assert {:snooze, 5} = perform_job(DecisionAnswer, %{hold_id: hold.id})
      refute_enqueued(worker: ThreadAway)

      move = act(hold)["move"]
      {:ok, _pack} = Away.pack(Threads.get(c.thread.id), move)
      {:ok, _gone} = Away.gone(Threads.get(c.thread.id), move, move)
      assert :ok = perform_job(DecisionAnswer, %{hold_id: hold.id})
      assert %{"did" => "It runs on annex now."} = Holds.get(hold.id).payload["decision"]
      assert [_told] = all_enqueued(worker: Notify)
      assert heard(c, hold, "r-1") == "none"
    end

    test "a second tap in the same seconds moves nothing, and Undo ends the first", c do
      hold = card!(c)
      assert {:ok, _kept} = tap(hold, @annex, "r-1")
      assert {:error, :decided} = tap(hold, @annex, "r-2")
      assert heard(c, hold, "r-2") == "none"
      assert heard(c, hold, "r-1") == "soon"

      {:ok, _open} = Holds.take_back_answer(@annex, hold.id)
      assert heard(c, hold, "r-1") == "none"

      # A tap after Undo is one of its own.
      assert {:ok, _kept} = tap(hold, @annex, "r-3")
      assert {heard(c, hold, "r-1"), heard(c, hold, "r-3")} == {"none", "soon"}
    end

    test "after a minute without a word the thread stays, and a late job moves nothing", c do
      hold = card!(c)
      {:ok, _kept} = tap(hold, @annex, "r-1")
      {:error, :acting} = Holds.send_answer(hold.id, later())

      # A long turn or a clone is no silence, since the job asks again.
      silent!(c)
      assert {"go", _project, _domain} = heard(c, hold, "r-1")
      assert {:snooze, 5} = perform_job(DecisionAnswer, %{hold_id: hold.id})

      silent!(c)
      assert :ok = perform_job(DecisionAnswer, %{hold_id: hold.id})
      open = Holds.get(hold.id)
      assert Hold.asking?(open)

      assert open.answer["why"] ==
               "The thread stays here. annex went away before the move began."

      assert heard(c, hold, "r-1") == "none"
      assert {:error, _taken_back} = Away.pack(Threads.get(c.thread.id), act(hold)["move"])
      refute_enqueued(worker: Notify)
    end

    test "one that is on its way is not taken back for its silence", c do
      hold = card!(c)
      {:ok, _kept} = tap(hold, @annex, "r-1")
      {:error, :acting} = Holds.send_answer(hold.id, later())
      {:ok, _pack} = Away.pack(Threads.get(c.thread.id), act(hold)["move"])
      silent!(c)
      assert {:snooze, 5} = perform_job(DecisionAnswer, %{hold_id: hold.id})
    end

    test "a machine that is away or on an older Ontic is not offered", c do
      Store.update("annex", &put_in(&1.snapshot["protocol_version"], Protocol.version() - 1))
      assert {:error, "Opened no card. annex needs a newer Ontic for that."} = ask(c)
      Store.update("annex", &%{&1 | status: :offline})
      assert {:error, "Opened no card. annex: Cannot be reached now."} = ask(c)
    end
  end

  describe "the machine that was tapped" do
    # `quay` has the card of its thread. Each request to it goes to the test, and `says` answers.
    defp quay!(says) do
      test = self()
      {:ok, answers} = Agent.start_link(fn -> says end)

      act = %{
        "do" => "move_thread",
        "there" => true,
        "thread" => "a-thread",
        "machine" => Instances.name(),
        "move" => ThreadAway.id(),
        "line" => "Ontic moves it.",
        "doing" => "Moving it"
      }

      payload = %{
        "topic" => "Move",
        "question" => "Now?",
        "options" => [%{"label" => "Move it", "act" => act}, %{"label" => "Leave it"}]
      }

      waiting = %{
        "id" => "decision-h-7",
        "kind" => "decision_ask",
        "title" => "Move",
        "group" => "decide",
        "detail" => %{"hold" => %{"ref" => "h-7", "kind" => "decision_ask", "payload" => payload}}
      }

      snapshot =
        FleetStub.snapshot()
        |> Map.put("waiting", [waiting])
        |> Map.put("leads", [
          %{"slug" => "pay", "name" => "Pay", "domain" => "work", "repo" => "acme/payroll"}
        ])

      FleetStub.online!("quay", snapshot, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        name = List.last(conn.path_info)
        send(test, {:asked, name, if(body != "", do: Jason.decode!(body))})

        case Agent.get(answers, & &1[name]) do
          nil -> conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{})
          answer -> Req.Test.json(conn, answer)
        end
      end)

      {act, answers}
    end

    defp decide(choice),
      do:
        Remote.decide_approval("quay", {:decision_ask, "decision-h-7"},
          decision: "decide",
          choice: choice
        )

    defp job!, do: hd(all_enqueued(worker: ThreadAway))

    test "puts its job first and names the tap in the answer" do
      {act, _answers} = quay!(%{"decision-h-7" => %{"outcome" => "kept"}})
      assert {:ok, "kept"} = decide("Leave it")
      assert_received {:asked, "decision-h-7", body}
      refute is_map_key(body, "runs")
      refute_enqueued(worker: ThreadAway)

      assert {:ok, "kept"} = decide("Move it")
      assert_received {:asked, "decision-h-7", %{"runs" => run}}

      assert %{"run" => ^run, "hold" => "h-7", "from" => "quay", "slug" => "a-thread"} =
               job!().args

      assert job!().args["move"] == act["move"]
    end

    test "an answer that was lost or refused ends the job, and nothing is moved or said there" do
      # The request for the answer fails, so nobody knows whether it arrived.
      {_act, answers} = quay!(%{})
      assert {:error, _lost} = decide("Move it")
      args = job!().args

      Agent.update(answers, fn _ -> %{"place_run" => %{"state" => "none"}} end)
      assert {:cancel, _taken_back} = perform_job(ThreadAway, args)
      assert_received {:asked, "place_run", %{"hold" => "h-7"}}
      refute_received {:asked, "place_pack", _body}
      refute_received {:asked, "place_failed", _body}
    end

    test "it waits for the answer to begin, then finds its own project", c do
      {_act, answers} = quay!(%{"decision-h-7" => %{"outcome" => "kept"}})
      {:ok, "kept"} = decide("Move it")
      args = job!().args
      Agent.update(answers, fn _ -> %{"place_run" => %{"state" => "soon"}} end)
      assert {:snooze, _seconds} = perform_job(ThreadAway, args)
      refute_received {:asked, "place_pack", _body}

      go = %{
        "state" => "go",
        "project" => %{"slug" => "pay", "name" => "Pay"},
        "domain" => "work"
      }

      Agent.update(answers, fn _ -> %{"place_run" => go, "place_pack" => %{"busy" => true}} end)
      job!() |> Ecto.Changeset.change(state: "executing") |> Repo.update!()
      assert :ok = perform_job(ThreadAway, args)
      slug = c.project.slug
      assert %{"found" => true, "project" => ^slug, "add" => nil, "to" => nil} = job!().args

      # Each further look asks about the answer first, so that machine hears from this one.
      assert {:snooze, _seconds} = perform_job(ThreadAway, job!().args)
      assert_received {:asked, "place_pack", _body}

      Agent.update(answers, fn _ -> %{"place_run" => %{"state" => "none"}} end)
      assert {:cancel, _taken_back} = perform_job(ThreadAway, job!().args)
      refute_received {:asked, "place_failed", _body}
    end
  end
end
