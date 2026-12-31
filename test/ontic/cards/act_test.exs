defmodule Ontic.Cards.ActTest do
  # An answer that does the steps itself: offered by a lead, checked at the tap, told once it ended.
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :holds
  @moduletag spec: "ontic.attention.answer_acts"

  import Ontic.ToolsHelpers, only: [seed!: 0, session!: 2]
  import Phoenix.LiveViewTest, only: [render_component: 2, rendered_to_string: 1]

  alias Ontic.{Holds, Tools}
  alias Ontic.Holds.{Hold, Notify}
  alias Ontic.Jobs.DecisionAnswer

  # The updater of this test: it says what the test put and keeps what it was asked.
  defmodule Updater do
    use GenServer

    def start_link(state), do: GenServer.start_link(__MODULE__, state)
    def init(state), do: {:ok, state}
    def handle_call(:state, _from, state), do: {:reply, state.shows, state}

    def handle_call({:update_all, seen}, _from, state),
      do: {:reply, {:ok, seen}, Map.update(state, :asked, [seen], &[seen | &1])}

    def handle_call(:asked, _from, state), do: {:reply, state[:asked] || [], state}
    def handle_call({:shows, shows}, _from, state), do: {:reply, :ok, %{state | shows: shows}}
  end

  setup do
    seed = seed!()
    updater = start_supervised!({Updater, %{shows: shows("0.2.50", :behind)}})
    Ontic.TestEnv.put(:updates_everywhere, updater)
    session = session!(seed.pm, %{status: :waiting})
    {:ok, updater: updater, session: session, seed: seed}
  end

  defp shows(runs, stage, more \\ %{}) do
    machine = %{name: "pine", peer: "pine", asked?: false, quiet?: false, why: nil}

    machines = [
      Map.merge(machine, %{runs: runs, stage: stage}),
      Map.merge(machine, %{name: "cedar", peer: "cedar", runs: "0.2.51", stage: :current})
    ]

    Map.merge(
      %{
        show: :offer,
        version: "0.2.51",
        done: 0,
        total: 1,
        machines: machines,
        changes: [],
        news: []
      },
      more
    )
  end

  defp says(c, shows), do: GenServer.call(c.updater, {:shows, shows})
  defp asked(c), do: GenServer.call(c.updater, :asked)
  defp later, do: DateTime.add(DateTime.utc_now(), 7)

  defp ask(c, machines, session \\ nil) do
    Tools.Decisions.call(
      "decisions.ask",
      %{
        "topic" => "Update pine",
        "question" => "Now?",
        "options" => [
          %{"label" => "Update it", "does" => "update_machines", "machines" => machines},
          %{"label" => "Later"}
        ]
      },
      Tools.Context.for_session(session || c.session, DateTime.utc_now())
    )
  end

  defp card!(c) do
    assert {:ok, %{hold_id: id}} = ask(c, ["pine"])
    Holds.get(id)
  end

  defp drawn(hold) do
    rendered_to_string(
      OnticWeb.ObjectComponents.decision_ask_object(%{
        __changed__: nil,
        hold: hold,
        who: "Lead",
        pick: nil,
        fold: nil,
        prefix: "",
        pinned: false,
        down: false,
        remote: nil,
        instance: nil,
        thread: nil,
        project: nil,
        note: nil,
        events_to: nil,
        takes_words: true,
        snooze: true,
        chat: nil
      })
    )
  end

  # Home draws the card with code of its own.
  defp on_home(ref) do
    state = Ontic.Attention.state(cards: [], agents: false, fleet: false)
    row = Enum.find(state.rows, &(&1.data[:hold] && &1.data.hold.ref == ref))
    render_component(&OnticWeb.ObjectComponents.home_object/1, row: row)
  end

  test "each place that has the button has the line that says what it does", c do
    hold = card!(c)
    assert on_home(hold.ref) =~ "Ontic updates pine to 0.2.51"
    says(c, shows("0.2.51", :current))
    assert {:error, {:refused, why}} = Holds.answer_decision(hold.id, "Update it")
    assert on_home(hold.ref) =~ why
  end

  test "the tap updates the machine, and the agent hears once it ended", c do
    hold = card!(c)
    assert [%{"act" => %{"line" => line}}, later] = hold.payload["options"]
    assert line =~ "Ontic updates pine to 0.2.51"
    assert line =~ "they are stopped" and line =~ "Go back"
    refute is_map_key(later, "act")
    assert drawn(hold) =~ "Ontic updates pine to 0.2.51"

    assert {:ok, _kept} = Holds.answer_decision(hold.id, "Update it", "At last")
    assert asked(c) == []

    # It begins when the time to take it back is over, for this machine alone.
    assert {:error, :acting} = Holds.send_answer(hold.id, later())
    assert [%{machines: [%{name: "pine"}]}] = asked(c)
    says(c, shows("0.2.50", :updating))
    assert {:snooze, 5} = perform_job(DecisionAnswer, %{hold_id: hold.id})
    assert {:error, :decided} = Holds.take_back_answer(:owner, hold.id)
    assert drawn(Holds.get(hold.id)) =~ "Updating pine."
    refute_enqueued(worker: Notify)

    says(c, shows("0.2.51", :done))
    assert :ok = perform_job(DecisionAnswer, %{hold_id: hold.id})
    assert [_once] = asked(c)
    sent = Holds.get(hold.id)
    assert sent.status == :approved
    assert %{"did" => "pine runs 0.2.51.", "note" => "At last"} = sent.payload["decision"]
    assert drawn(sent) =~ "pine runs 0.2.51."
    assert [%{args: %{"text" => text}}] = all_enqueued(worker: Notify)
    assert text =~ "Ontic did it: pine runs 0.2.51."
  end

  test "what cannot be done any more changes nothing, and the card says why", c do
    hold = card!(c)
    says(c, shows("0.2.51", :current))
    assert {:error, {:refused, why}} = Holds.answer_decision(hold.id, "Update it", "Now")
    assert why == "pine already runs the newest build."
    open = Holds.get(hold.id)
    assert Hold.asking?(open) and open.answer == %{"note" => "Now", "why" => why}
    assert drawn(open) =~ why

    # Release files that came with a newer build are not on the card.
    files = [%{commit: "c", files: ["bin/ontic"], compare: nil}]
    says(c, shows("0.2.50", :behind, %{changes: files}))

    assert {:error, {:refused, "The new build changes files" <> _}} =
             Holds.answer_decision(hold.id, "Update it")

    assert asked(c) == []

    # The other answer, and the same words as their own answer, do nothing but answer.
    assert {:ok, _} = Holds.answer_decision(hold.id, "", "Update it")
    assert {:ok, %{hold: %{status: :approved}}} = Holds.send_answer(hold.id, later())
    assert asked(c) == []
  end

  test "one that failed asks again and wakes nobody", c do
    hold = card!(c)
    {:ok, _} = Holds.answer_decision(hold.id, "Update it")
    assert {:error, :acting} = Holds.send_answer(hold.id, later())

    says(
      c,
      put_in(shows("0.2.50", :failed).machines, [
        %{hd(shows("0.2.50", :failed).machines) | why: "No room."}
      ])
    )

    assert :ok = perform_job(DecisionAnswer, %{hold_id: hold.id})
    open = Holds.get(hold.id)
    assert Hold.asking?(open)
    assert open.answer["why"] == "The update did not go through. pine: No room."
    refute_enqueued(worker: Notify)
  end

  test "only a lead and the Chief of staff offer it, for a machine there is", c do
    assert {:error, "Opened no card. oak: no such machine. There are pine, cedar."} =
             ask(c, ["oak"])

    assert {:error, "Opened no card. cedar already runs the newest build."} = ask(c, ["cedar"])
    assert {:error, "Opened no card. Name the machines" <> _} = ask(c, nil)

    worker = session!(c.seed.pm, %{status: :waiting, kind: :worker})
    assert {:error, "Opened no card. Only the lead" <> _} = ask(c, ["pine"], worker)
  end
end
