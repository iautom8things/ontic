defmodule Ontic.Cards.UpdateCallersTest do
  # A card that updates machines which only connect here. One of them does it, once the owner tapped
  # the card there. Both ends are here: the tests for the machine of the card ask what its peer
  # asks, and those for the other one answer as the machine of the card does.
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :holds
  @moduletag spec: ["ontic.attention.answer_acts", "ontic.web.shell.req.update_from_card"]

  import Ecto.Query, only: [from: 2]
  import Ontic.ToolsHelpers, only: [seed!: 0, session!: 2]

  alias Ontic.{FleetStub, Holds, Instances, Projects, Repo, Threads, Tools}
  alias Ontic.Cards.Act
  alias Ontic.Cards.Act.UpdateMachines
  alias Ontic.Fleet.{Remote, Store}
  alias Ontic.Holds.{Hold, Notify}
  alias Ontic.Jobs.{DecisionAnswer, UpdateHere}
  alias Ontic.Updates.Wish
  alias OnticWeb.Components.ThreadTrustComponents

  @annex {:owner, "peer:annex"}
  @annex_id "0197a000-0000-7000-8000-00000000000a"
  @barn_id "0197a000-0000-7000-8000-00000000000b"

  # Update in the sidebar: it shows what the test put and keeps what it was asked.
  defmodule Updater do
    use GenServer

    def start_link(shows), do: GenServer.start_link(__MODULE__, shows)
    def init(shows), do: {:ok, {shows, []}}
    def handle_call(:state, _from, {shows, _asked} = state), do: {:reply, shows, state}
    def handle_call(:asked, _from, {_shows, asked} = state), do: {:reply, asked, state}

    def handle_call({:shows, machines}, _from, {shows, asked}),
      do: {:reply, :ok, {%{shows | machines: machines}, asked}}

    def handle_call({:update_all, seen}, _from, {shows, asked}),
      do: {:reply, {:ok, seen}, {shows, [Enum.map(seen.machines, & &1.name) | asked]}}
  end

  setup do
    FleetStub.use_stub!()
    seed = seed!()

    shows = %{
      show: :offer,
      version: "0.2.51",
      done: 0,
      total: 1,
      machines: [line(Instances.name(), "0.2.50", :behind)],
      changes: [],
      news: []
    }

    updater = start_supervised!({Updater, shows})
    Ontic.TestEnv.put(:updates_everywhere, updater)
    lead = session!(seed.pm, %{status: :ended})
    project = Projects.get(lead.project_id, as: :owner)
    {:ok, thread} = Threads.create(project, pick(), by: :owner)
    session = session!(seed.pm, %{status: :waiting, thread_id: thread.id})
    {:ok, updater: updater, thread: thread, session: session}
  end

  defp pick, do: %{title: "Updates", harness: :claude, profile: "work", model: "opus"}

  defp line(name, runs, stage) do
    peer = if name != Instances.name(), do: name
    %{name: name, peer: peer, runs: runs, stage: stage, asked?: false, quiet?: false, why: nil}
  end

  defp me, do: Instances.local!().id
  defp shows(c, machines), do: GenServer.call(c.updater, {:shows, machines})
  defp asked(c), do: GenServer.call(c.updater, :asked)
  defp later, do: DateTime.add(DateTime.utc_now(), 7)

  # A machine that only connects here, and the machines that its Update covers.
  defp caller!(name, id, reaches, more \\ %{}) do
    everywhere = if reaches, do: %{"reaches" => reaches}, else: %{}

    updates =
      Map.merge(
        %{
          "runs" => %{"version" => "0.2.50", "commit" => "b"},
          "automatic" => "on",
          "everywhere" => everywhere
        },
        more
      )

    FleetStub.peer!(name, %{
      they_connect: true,
      line: true,
      status: :online,
      snapshot: %{"instance_id" => id, "updates" => updates}
    })
  end

  defp ask(c, machines) do
    Tools.Decisions.call(
      "decisions.ask",
      %{
        "topic" => "Update",
        "question" => "Now?",
        "options" => [
          %{"label" => "Update them", "does" => "update_machines", "machines" => machines},
          %{"label" => "Later"}
        ]
      },
      Tools.Context.for_session(c.session, DateTime.utc_now())
    )
  end

  defp card!(c) do
    caller!("annex", @annex_id, [@annex_id, @barn_id, me()])
    caller!("barn", @barn_id, [@barn_id, me()])
    assert {:ok, %{hold_id: id}} = ask(c, [Instances.name(), "annex", "barn"])
    Holds.get(id)
  end

  defp tap(hold, actor, runs),
    do: Holds.answer_decision(hold.id, "Update them", nil, actor: actor, runs: runs)

  # What the job of the tap `run` says here, and hears.
  defp heard(c, hold, run, told \\ %{}) do
    {:ok, %{"state" => state}} =
      UpdateHere.asked(c.thread, Map.merge(%{"hold" => hold.ref, "run" => run}, told))

    state
  end

  defp silent!(hold, seconds) do
    hold = Holds.get(hold.id)
    old = DateTime.utc_now() |> DateTime.add(-seconds) |> DateTime.to_iso8601()
    answer = Map.put(hold.answer, "heard", old)

    {:ok, _change} =
      Ontic.Ledger.transact(:owner, "Time passes", fn _change ->
        {:ok, hold |> Ecto.Changeset.change(answer: answer) |> Repo.update!()}
      end)
  end

  defp begun!(c) do
    hold = card!(c)
    {:ok, _kept} = tap(hold, @annex, "r-1")
    {:error, :acting} = Holds.send_answer(hold.id, later())
    hold
  end

  describe "the machine of the card" do
    test "names the machine to tap, takes that tap alone and updates nothing itself", c do
      hold = card!(c)
      act = hd(hold.payload["options"])["act"]
      assert act["line"] =~ "annex and barn to 0.2.51"
      assert act["line"] =~ "Tap this on annex, which can update all of them."

      # Here, on a machine that does not cover all, and by one that does not say that it does it.
      for {actor, runs} <- [{:owner, nil}, {{:owner, "peer:barn"}, "r-1"}, {@annex, nil}] do
        assert {:error, {:refused, "Open this card on annex and tap it there."}} =
                 tap(hold, actor, runs)
      end

      assert Hold.asking?(Holds.get(hold.id))
      # Nor is it kept: the card shows on annex too.
      assert Holds.get(hold.id).answer == nil

      assert {:ok, _kept} = tap(hold, @annex, "r-1")
      assert {:error, :decided} = tap(hold, @annex, "r-2")
      assert {heard(c, hold, "r-1"), heard(c, hold, "r-2")} == {"soon", "none"}
      assert {:error, :acting} = Holds.send_answer(hold.id, later())
      assert heard(c, hold, "r-1", %{"began" => true}) == "go"
      assert {:snooze, 5} = perform_job(DecisionAnswer, %{hold_id: hold.id})

      assert heard(c, hold, "r-1", %{"ended" => "annex runs 0.2.51."}) == "go"
      assert :ok = perform_job(DecisionAnswer, %{hold_id: hold.id})
      assert %{"did" => "annex runs 0.2.51."} = Holds.get(hold.id).payload["decision"]
      assert [_told] = all_enqueued(worker: Notify)
      assert heard(c, hold, "r-1") == "none"
      assert asked(c) == []
    end

    test "its button is off here, and the card says where it works", c do
      hold = card!(c)
      [update, later] = ThreadTrustComponents.normalize_decision_options(hold.payload["options"])
      assert update.act.off == "Tap this on annex."
      refute update.act.line =~ "Tap this"
      assert ThreadTrustComponents.option_off?(update)
      refute ThreadTrustComponents.option_off?(later)
    end

    test "settles itself once all of them run that build or a newer one, as no word of the owner",
         c do
      hold = card!(c)
      new = %{"runs" => %{"version" => "0.2.51", "commit" => "c"}}
      caller!("annex", @annex_id, [@annex_id], new)
      caller!("barn", @barn_id, [@barn_id], new)
      assert Holds.settle_done() == []

      shows(c, [line(Instances.name(), "0.2.52", :current)])
      # One that is out of reach can have gone back since.
      Store.update("barn", &%{&1 | status: :offline})
      assert Holds.settle_done() == []
      Store.update("barn", &%{&1 | status: :online})

      assert [settled] = Holds.settle_done()
      assert settled.id == hold.id
      assert Hold.by_ontic?(settled)
      assert settled.result =~ "They run 0.2.51 or newer already."
      assert settled.payload["decision"] == nil
      assert Ontic.Pending.open_for(:hold, "hold_id", hold.id) == []
      refute Enum.any?(Ontic.Attention.state(agents: false).rows, &(&1.data[:hold] != nil))

      assert [%{args: %{"text" => text}}] = all_enqueued(worker: Notify)
      assert text =~ "was settled by Ontic, not by"
      assert Holds.settle_done() == []
    end

    test "stays open while an answer is on its way, and with an answer that does something else",
         c do
      hold = card!(c)
      new = %{"runs" => %{"version" => "0.2.51", "commit" => "c"}}
      {:ok, _kept} = tap(hold, @annex, "r-1")
      caller!("annex", @annex_id, [@annex_id], new)
      caller!("barn", @barn_id, [@barn_id], new)
      shows(c, [line(Instances.name(), "0.2.51", :current)])
      assert Holds.settle_done() == []

      other = %{"label" => "Move it", "act" => %{"do" => "move_thread", "machine" => "annex"}}
      options = hold.payload["options"]
      assert {:done, "They run 0.2.51 already."} = Act.done(hold)
      assert Act.done(%{hold | payload: %{"options" => [other | options]}}) == :open
      assert Act.done(%{hold | payload: %{"options" => [%{"label" => "Later"}]}}) == :open
    end

    test "Undo ends the tap", c do
      hold = card!(c)
      {:ok, _kept} = tap(hold, @annex, "r-1")
      {:ok, _open} = Holds.take_back_answer(@annex, hold.id)
      assert heard(c, hold, "r-1") == "none"
    end

    test "a minute without a word before it began opens the card again", c do
      hold = begun!(c)
      assert {:snooze, 5} = perform_job(DecisionAnswer, %{hold_id: hold.id})
      silent!(hold, 61)
      assert :ok = perform_job(DecisionAnswer, %{hold_id: hold.id})
      open = Holds.get(hold.id)
      assert Hold.asking?(open)
      assert open.answer["why"] == "annex went away before the update began."
      assert heard(c, hold, "r-1") == "none"
      refute_enqueued(worker: Notify)
    end

    test "once it began a restart is no silence, and what failed opens the card again", c do
      hold = begun!(c)
      assert heard(c, hold, "r-1", %{"began" => true}) == "go"
      silent!(hold, 30 * 60)
      assert {:snooze, 5} = perform_job(DecisionAnswer, %{hold_id: hold.id})
      # What is not new is not written, so History has no line for each question.
      kept = Holds.get(hold.id)
      assert heard(c, hold, "r-1", %{"began" => true}) == "go"
      assert Holds.get(hold.id) == kept
      assert heard(c, hold, "r-1", %{"failed" => "barn: No room."}) == "go"
      assert :ok = perform_job(DecisionAnswer, %{hold_id: hold.id})
      assert Holds.get(hold.id).answer["why"] == "barn: No room."
    end

    test "says why it cannot offer one, and calls no linked machine unknown", c do
      both = ["annex", "barn"]
      caller!("annex", @annex_id, [@annex_id])
      caller!("barn", @barn_id, [@barn_id])
      assert {:error, "Opened no card. No machine updates annex and barn" <> _} = ask(c, both)
      assert {:ok, _card} = ask(c, ["barn"])

      caller!("annex", @annex_id, nil)
      assert {:error, "Opened no card. annex needs a newer Ontic" <> _} = ask(c, both)

      Store.update("annex", &%{&1 | status: :offline})
      assert {:error, "Opened no card. annex cannot be reached now." <> _} = ask(c, both)

      name = Instances.name()

      assert ask(c, ["oak"]) ==
               {:error,
                "Opened no card. oak: no such machine. There are #{Enum.join([name | both], ", ")}."}

      caller!("barn", @barn_id, [@barn_id], %{
        "runs" => %{"version" => "0.2.51", "commit" => "c"}
      })

      assert {:error, "Opened no card. barn already runs the newest build."} = ask(c, ["barn"])
    end
  end

  describe "the machine that was tapped" do
    # `quay` has the card and calls this machine "shed" and the machine pine "fir".
    defp quay!(says) do
      test = self()
      {:ok, answers} = Agent.start_link(fn -> says end)

      act = %{
        "do" => "update_machines",
        "there" => ["shed"],
        "thread" => "a-thread",
        "machines" => ["quay", "shed", "fir"],
        "version" => "0.2.51",
        "line" => "Ontic updates them.",
        "doing" => "Updating them"
      }

      payload = %{
        "topic" => "Update",
        "question" => "Now?",
        "options" => [%{"label" => "Update them", "act" => act}, %{"label" => "Later"}]
      }

      waiting = %{
        "id" => "decision-h-7",
        "kind" => "decision_ask",
        "title" => "Update",
        "group" => "decide",
        "detail" => %{"hold" => %{"ref" => "h-7", "kind" => "decision_ask", "payload" => payload}}
      }

      snapshot =
        FleetStub.snapshot()
        |> Map.put("waiting", [waiting])
        |> Map.put("instance_id", @annex_id)
        |> Map.put("machines", %{"quay" => @annex_id, "shed" => me(), "fir" => @barn_id})

      FleetStub.peer!("pine", %{status: :online, snapshot: %{"instance_id" => @barn_id}})

      FleetStub.online!("quay", snapshot, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        name = List.last(conn.path_info)
        send(test, {:asked, name, if(body != "", do: Jason.decode!(body))})

        case Agent.get(answers, & &1[name]) do
          nil -> conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{})
          answer -> Req.Test.json(conn, answer)
        end
      end)

      answers
    end

    test "has the button, and says nothing of where to tap it" do
      quay!(%{})
      words = "Tap this on shed, which can update all of them."

      act =
        Act.tap_at(%{"there" => ["shed"], "line" => "It updates.", "doing" => "Updating"}, words)

      draw =
        &ThreadTrustComponents.normalize_decision_options(
          [%{"label" => "Go", "act" => &1}],
          "quay"
        )

      assert [%{act: %{line: "It updates.", off: nil}}] = draw.(act)
      # Pine is the one that quay calls fir, so its button is off here.
      assert [%{act: %{off: "Tap this on fir."}}] = draw.(%{act | "there" => ["fir"]})
      # A name that this machine cannot place may be tapped, and quay decides.
      assert [%{act: %{off: nil}}] = draw.(%{act | "there" => ["oak"]})
    end

    defp decide do
      Remote.decide_approval("quay", {:decision_ask, "decision-h-7"},
        decision: "decide",
        choice: "Update them"
      )
    end

    defp says(answers, state),
      do: Agent.update(answers, fn _ -> %{"card_run" => %{"state" => state}} end)

    defp job!, do: hd(all_enqueued(worker: UpdateHere))

    defp all(runs, stage),
      do: for(name <- [Instances.name(), "quay", "pine"], do: line(name, runs, stage))

    test "an answer that was lost ends the job, and nothing is updated", c do
      # The request for the answer fails, so nobody knows whether it arrived.
      answers = quay!(%{})
      shows(c, all("0.2.50", :behind))
      assert {:error, _lost} = decide()
      assert_received {:asked, "decision-h-7", %{"runs" => run}}
      assert %{"run" => ^run, "hold" => "h-7", "from" => "quay"} = job!().args

      says(answers, "none")
      assert {:cancel, _does_not_count} = perform_job(UpdateHere, job!().args)
      assert asked(c) == []
    end

    test "it waits for the answer to begin, updates once and says how it went", c do
      answers = quay!(%{"decision-h-7" => %{"outcome" => "kept"}})
      shows(c, all("0.2.50", :behind))
      {:ok, "kept"} = decide()
      args = job!().args

      says(answers, "soon")
      assert {:snooze, _seconds} = perform_job(UpdateHere, args)
      assert asked(c) == []

      says(answers, "go")
      job!() |> Ecto.Changeset.change(state: "executing") |> Repo.update!()
      assert :ok = perform_job(UpdateHere, args)
      assert [names] = asked(c)
      assert Enum.sort(names) == Enum.sort([Instances.name(), "quay", "pine"])

      shows(c, all("0.2.50", :updating))
      looks = job!().args
      assert {:snooze, _seconds} = perform_job(UpdateHere, looks)
      assert_received {:asked, "card_run", %{"began" => true, "hold" => "h-7"}}

      # The machine of the card restarts too, and is asked again.
      Agent.update(answers, fn _ -> %{} end)
      assert {:snooze, _seconds} = perform_job(UpdateHere, looks)

      says(answers, "go")
      shows(c, all("0.2.51", :done))
      assert :ok = perform_job(UpdateHere, looks)
      assert_received {:asked, "card_run", %{"ended" => words}}
      assert words =~ "shed runs 0.2.51." and words =~ "fir runs 0.2.51."
      assert [_once] = asked(c)
    end

    test "after a restart it waits until all the machines are known again", c do
      answers = quay!(%{"decision-h-7" => %{"outcome" => "kept"}})
      shows(c, all("0.2.50", :behind))
      {:ok, "kept"} = decide()
      says(answers, "go")
      first = job!()
      first |> Ecto.Changeset.change(state: "executing") |> Repo.update!()
      assert :ok = perform_job(UpdateHere, first.args)
      looks = job!().args

      # What the tap left in the database, which a restart keeps.
      names = [Instances.name(), "quay", "pine"]
      fields = %{version: "0.2.51", machines: Map.new(names, &{&1, %{"stage" => "updating"}})}
      {:ok, wish} = Wish.put(:owner, nil, fields)

      # First this machine knows itself alone, then one more.
      [mine, quay, pine] = all("0.2.51", :done)

      for known <- [[mine], [mine, quay]] do
        shows(c, known)
        assert {:snooze, _seconds} = perform_job(UpdateHere, looks)
        assert_received {:asked, "card_run", %{"began" => true} = told}
        refute is_map_key(told, "ended") or is_map_key(told, "failed")
      end

      # A card for linked machines alone does not call them unlinked meanwhile.
      act = %{"machines" => ["quay", "pine"], "version" => "0.2.51"}
      shows(c, [mine])
      assert UpdateMachines.stand(act, %{}) == :going

      shows(c, [mine, quay, pine])
      assert :ok = perform_job(UpdateHere, looks)
      assert_received {:asked, "card_run", %{"ended" => words}}
      assert words =~ "shed runs" and words =~ "quay runs" and words =~ "fir runs"

      # One that never comes back holds the card for an hour at most.
      old = DateTime.add(DateTime.utc_now(), -61, :minute)
      Repo.update_all(from(w in Wish, where: w.id == ^wish.id), set: [inserted_at: old])
      shows(c, [mine])
      assert {:error, "quay and pine: not linked any more."} = UpdateMachines.stand(act, %{})
    end

    test "what cannot be done here is said on the card", c do
      answers = quay!(%{"decision-h-7" => %{"outcome" => "kept"}})
      shows(c, all("0.2.51", :current))
      {:ok, "kept"} = decide()
      says(answers, "go")
      assert :ok = perform_job(UpdateHere, job!().args)
      assert_received {:asked, "card_run", %{"failed" => words}}
      assert words =~ "already run the newest build."
      assert asked(c) == []
    end
  end
end
