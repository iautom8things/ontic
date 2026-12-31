defmodule Ontic.Sentry.StateTest do
  # The life of one watched Sentry issue (ontic.sentry.states), without a database or a clock.
  use ExUnit.Case, async: true

  @moduletag :tools
  @moduletag spec: "ontic.sentry.states"

  alias Ontic.Sentry.{Incident, State}

  @start ~U[2026-12-30 14:20:00.000000Z]
  @states Ecto.Enum.values(Incident, :state)

  @place %{
    resource: "41/production",
    wish_gen: 1,
    last_obs: 1,
    baseline: %{at: ~U[2026-12-30 12:00:00.000000Z], ids: ["7"], obs: 1}
  }

  defp at(hours), do: DateTime.add(@start, round(hours * 3600))
  defp text(hours), do: hours |> at() |> DateTime.to_iso8601()

  defp facts(more) do
    Map.merge(
      %{
        "id" => "551",
        "short_id" => "CHECKOUT-31",
        "url" => "https://acme.sentry.example/issues/551/",
        "level" => "error",
        "regressed" => false,
        "count" => 3,
        "users" => 1,
        "first_seen" => text(0),
        "last_seen" => text(0)
      },
      more
    )
  end

  defp proof(hours), do: %{"read_at" => text(hours)}

  defp opened(more \\ %{}) do
    {fields, [:follow]} = State.open(@place, facts(more), @start)
    struct!(Incident, fields)
  end

  # Applies the inputs one after the other and gives the row with the effects of the last one.
  defp go(row, inputs) do
    Enum.reduce(inputs, {row, []}, fn {name, hours, more}, {row, _} ->
      case State.next(row, {name, Map.put(Map.new(more), :at, at(hours))}) do
        :ignore -> {row, :ignore}
        {changes, effects} -> {struct!(row, changes), effects}
      end
    end)
  end

  defp row(row, inputs), do: row |> go(inputs) |> elem(0)

  defp seen(hours, count \\ 5),
    do: {:seen, hours, facts: facts(%{"count" => count, "last_seen" => text(hours)})}

  defp asked, do: {:asked, 0.1, ask_id: "q1"}

  defp have_it,
    do: {:answer, 1, answer: :have_it, by: "pm", pr_repo: "acme/shop", pr_number: 1160}

  defp live, do: {:deployed, 4, proof: :proven, release: "0.312.1"}
  defp quiet(hours), do: {:quiet, hours, proof: proof(hours)}
  defp verified(hours), do: {:verified, hours, proof: proof(hours)}
  defp bad(hours), do: {:bad, hours, proof: proof(hours), last: at(hours)}

  # One row in each state, by the way that leads there.
  defp in_state(:new), do: opened()
  defp in_state(:asked), do: row(opened(), [asked()])
  defp in_state(:being_fixed), do: row(in_state(:asked), [have_it()])
  defp in_state(:fix_deployed), do: row(in_state(:being_fixed), [live()])
  defp in_state(:watching), do: row(in_state(:fix_deployed), [quiet(5)])
  defp in_state(:closed), do: row(in_state(:watching), [verified(30)])

  defp in_state(:known_noise),
    do: row(in_state(:asked), [{:answer, 1, answer: :noise, by: "pm", days: 10}])

  describe "which issue gets a row" do
    test "three events or two users do, one event of one user does not" do
      refute State.opens?(@place, facts(%{"count" => 2, "users" => 1}))
      assert State.opens?(@place, facts(%{"count" => 3, "users" => 1}))
      assert State.opens?(@place, facts(%{"count" => 2, "users" => 2}))
    end

    test "a fatal one does at once, and is urgent" do
      fatal = %{"level" => "fatal", "count" => 1}
      assert State.opens?(@place, facts(fatal))
      assert opened(fatal).urgent
      refute opened().urgent
    end

    test "one from before the baseline does only when it came back in Sentry" do
      old = %{"id" => "7", "count" => 900}
      refute State.opens?(@place, facts(old))
      back = Map.put(old, "regressed", true)
      assert State.opens?(@place, facts(back))
      assert opened(back).reason == :regressed
    end

    test "none does before there is a baseline" do
      refute State.opens?(%{@place | baseline: nil}, facts(%{"regressed" => true}))
    end
  end

  # Where each input leads from each state. What is not named here is ignored.
  @table %{
    {:new, :asked} => :asked,
    {:new, :worker_found} => :being_fixed,
    {:asked, :answer} => :being_fixed,
    {:asked, :due} => :asked,
    {:asked, :overslept} => :asked,
    {:asked, :asks_anew} => :new,
    {:being_fixed, :overslept} => :being_fixed,
    {:new, :activated} => :closed,
    {:asked, :activated} => :closed,
    {:asked, :deployed} => :fix_deployed,
    {:being_fixed, :fix_stopped} => :new,
    {:being_fixed, :deployed} => :fix_deployed,
    {:fix_deployed, :quiet} => :watching,
    {:fix_deployed, :verified} => :watching,
    {:fix_deployed, :rolled_back} => :being_fixed,
    {:fix_deployed, :bad} => :new,
    {:watching, :quiet} => :watching,
    {:watching, :verified} => :closed,
    {:watching, :gap} => :watching,
    {:watching, :rolled_back} => :being_fixed,
    {:watching, :bad} => :new,
    {:closed, :quiet} => :closed,
    {:closed, :verified} => :closed,
    {:closed, :bad} => :new,
    {:known_noise, :over_limit} => :new
  }

  test "every input in every state" do
    late = 200

    inputs = [
      {:asked, late, ask_id: "q2"},
      {:worker_found, late, worker_ref: "w1"},
      {:answer, late, answer: :have_it, by: "owner", pr_number: 1},
      {:due, late, []},
      {:overslept, late, []},
      {:activated, late, []},
      {:asks_anew, late, []},
      {:start_failed, late, why: "No room."},
      {:release, late, version: "0.313.0"},
      {:fix_stopped, late, what: :pr},
      {:deployed, late, proof: :told},
      {:rolled_back, late, []},
      quiet(late),
      verified(late),
      {:gap, late, []},
      {:over_limit, late, []}
    ]

    for state <- @states do
      before = row(in_state(state), [seen(150)])
      assert before.state == state

      for {name, _, _} = input <- inputs do
        assert_table(state, name, go(before, [input]), before)
      end

      # One proof is not enough, and neither is a second one a minute later.
      once = go(before, [bad(late)])
      assert elem(once, 0).state == state
      assert elem(go(elem(once, 0), [bad(late + 1 / 60)]), 0).state == state
      assert_table(state, :bad, go(before, [bad(late), bad(late + 0.1)]), before)

      {after_close, effects} = go(before, [{:close, late, by: "owner"}])

      if state == :closed do
        assert effects == :ignore
      else
        assert {after_close.state, after_close.closed_reason, effects} ==
                 {:closed, :by_hand, [:ticket]}
      end
    end
  end

  defp assert_table(state, name, {row, effects}, before) do
    case @table[{state, name}] do
      nil ->
        assert {state, name, effects, row} == {state, name, :ignore, before}

      to ->
        assert {state, name, row.state} == {state, name, to}
        assert List.last(row.log)["to"] == to_string(to)
    end
  end

  test "a worker that could not be started brings the question back, with the reason" do
    fixing = row(in_state(:asked), [{:answer, 1, answer: :start_agent, by: "pm", start_id: "s1"}])
    {row, []} = go(fixing, [{:start_failed, 2, why: "No room."}])
    assert %{state: :new, start_id: nil, due_at: due, answer: %{"failed" => "No room."}} = row
    assert due == at(2)
    assert row.reason == fixing.reason
  end

  describe "after a sleep" do
    test "a deadline that passed gets an hour, and one that did not stays" do
      for state <- [:asked, :being_fixed] do
        before = in_state(state)
        assert {before, :ignore} == go(before, [{:overslept, 2, []}])
        after_sleep = row(before, [{:overslept, 90, []}])
        assert after_sleep.due_at == at(91)
        assert Map.drop(after_sleep, [:due_at, :log]) == Map.drop(before, [:due_at, :log])
        assert {after_sleep, :ignore} == go(after_sleep, [{:due, 90.5, []}])
      end
    end

    test "a pause that somebody asked for keeps its end, and no quiet time moves" do
      paused = row(in_state(:asked), [{:answer, 1, answer: :later, by: "pm", hours: 24}])
      after_sleep = row(paused, [{:overslept, 90, []}])
      assert {after_sleep.snoozed_until, after_sleep.due_at} == {at(25), at(91)}
      watching = in_state(:watching)
      assert {watching, :ignore} == go(watching, [{:overslept, 90, []}])
    end
  end

  describe "the end of the shadow" do
    defp shadow, do: [{:asked, 0.1, ask_id: "q1", by: "shadow"}, {:due, 4.1, by: "shadow"}]

    test "takes back what was only written down, and keeps what happened" do
      row = row(opened(), shadow() ++ [{:due, 6.1, by: "shadow"}, seen(20, 40)])
      assert {row.state, row.asked_count} == {:asked, 3}

      begun = row(%{row | ticket_want: :open}, [{:activated, 30, []}])
      assert %{state: :new, asked_count: 0, ask_id: nil, asked_at: nil, ticket_want: nil} = begun
      assert {begun.urgent, begun.due_at} == {false, at(30)}
      assert {begun.count, begun.last_seen, begun.first_seen} == {40, at(20), at(0)}
      assert Enum.map(begun.log, & &1["to"]) == ["new", "new"]
      refute inspect(begun.log) =~ "shadow"
    end

    test "closes one without an event in the last day" do
      row = row(opened(), shadow() ++ [seen(5)])
      closed = row(row, [{:activated, 30, []}])
      assert {closed.state, closed.closed_reason} == {:closed, :shadow}
    end

    test "leaves one alone that a real worker is on" do
      row = row(opened(), [{:worker_found, 1, worker_ref: "w1"}])
      assert {row, :ignore} == go(row, [{:activated, 30, []}])
      wished = row(%{row | ticket_want: :open}, [{:activated, 30, []}])
      assert {wished.state, wished.ticket_want, wished.log} == {:being_fixed, nil, row.log}
    end

    test "tells a ticket from an earlier watch how its incident stands" do
      row = %{row(opened(), [asked()]) | ticket_id: "chk-9", ticket_want: :open}
      assert {%{state: :closed, ticket_want: :open}, [:ticket]} = go(row, [{:activated, 30, []}])
    end
  end

  describe "the question" do
    test "brings one reminder, then a ticket, then silence" do
      {row, effects} = go(in_state(:asked), [{:due, 4.1, []}])
      assert {row.asked_count, effects} == {2, [:remind]}
      assert {row, :ignore} == go(row, [{:due, 5, []}])

      {row, effects} = go(row, [{:due, 6.1, []}])
      assert {row.state, row.asked_count, row.due_at, effects} == {:asked, 3, nil, [:ticket]}
      assert {row, :ignore} == go(row, [{:due, 99, []}])

      # A late answer still counts.
      assert {%{state: :being_fixed}, [:ticket]} = go(row, [have_it()])
    end

    test "is shorter when it is urgent" do
      row = row(opened(%{"level" => "fatal"}), [asked()])
      assert row.due_at == at(1.1)
      assert row(row, [{:due, 1.1, []}]).due_at == at(2.1)
    end

    test "start_agent files a ticket and starts a worker" do
      answer = {:answer, 1, answer: :start_agent, by: "pm", start_id: "s1", note: "Empty cart."}
      {row, effects} = go(in_state(:asked), [answer])
      assert {row.state, row.start_id, effects} == {:being_fixed, "s1", [:ticket, :worker]}
      assert %{"answer" => "start_agent", "by" => "pm", "ask_id" => "q1"} = row.answer
    end

    test "have_it with a fix that is live waits for the quiet time at once" do
      answer = {:answer, 1, answer: :have_it, by: "pm", pr_number: 9, deployed: true}
      {row, _} = go(in_state(:asked), [answer])
      assert {row.state, row.deploy_proof, row.grace_until} == {:fix_deployed, :told, at(1.5)}
    end

    test "later asks again only when new events came" do
      row = row(in_state(:asked), [{:answer, 1, answer: :later, by: "pm", hours: 24}])
      assert {row, :ignore} == go(row, [{:due, 24, []}])

      silent = row(row, [{:due, 25, []}])
      assert {silent.state, silent.due_at} == {:asked, at(25 + 7 * 24)}

      again = row(row, [seen(20), {:due, 25, []}])
      assert {again.state, again.reason, again.ask_id} == {:new, :created, nil}
    end

    test "later can wait for the next release" do
      later = {:answer, 1, answer: :later, by: "pm", release: "0.312.0"}
      row = row(in_state(:asked), [later, seen(2)])
      assert {row, :ignore} == go(row, [{:due, 99, []}])
      assert {row, :ignore} == go(row, [{:release, 3, version: "0.312.0"}])
      assert row(row, [{:release, 3, version: "0.313.0"}]).state == :new
    end
  end

  describe "the fix" do
    test "without a pull request for 72 hours it is asked about again, once events came" do
      ticket = {:answer, 1, answer: :have_it, by: "pm", ticket_id: "chk-1", ticket_board: "b"}
      row = row(in_state(:asked), [ticket])
      assert {row, :ignore} == go(row, [{:due, 72, []}])
      assert %{state: :being_fixed} = quiet = row(row, [{:due, 73, []}])
      assert quiet.due_at == at(97)

      again = row(row, [seen(40), {:due, 73, []}])
      assert {again.state, again.reason} == {:new, :fix_stalled}
    end

    test "a pull request keeps it, also when the worker is over" do
      row = %{in_state(:being_fixed) | worker_ref: "w1"}
      {row, effects} = go(row, [seen(2), {:fix_stopped, 3, what: :worker}])
      assert {row.state, row.pr_number, effects} == {:being_fixed, 1160, []}
      assert {row, :ignore} == go(row, [{:due, 99, []}])
    end

    test "that failed is named, and urgent" do
      row = row(in_state(:watching), [bad(6), bad(6.1)])

      assert {row.reason, row.urgent, row.pr_number, row.fix_release} ==
               {:fix_failed, true, 1160, "0.312.1"}

      # The next one starts clean.
      next = row(row, [{:asked, 7, ask_id: "q2"}, {:answer, 8, answer: :have_it, by: "pm"}])
      assert {next.pr_number, next.fix_release, next.deployed_at} == {nil, nil, nil}
    end

    test "a quiet proof between two bad ones starts the count again" do
      row = row(in_state(:watching), [bad(6), quiet(7), bad(8)])
      assert {row.state, row.bad_proofs} == {:watching, 1}
    end

    test "no proof from the time after a deploy counts" do
      row = in_state(:fix_deployed)
      assert {row, :ignore} == go(row, [quiet(4.4)])
      assert {row, :ignore} == go(row, [bad(4.4)])
    end
  end

  describe "the quiet time" do
    test "runs a day from the first proof after the deploy, and a proof after it closes" do
      row = in_state(:watching)
      assert {row.quiet_from, row.watch_until} == {at(5), at(29)}

      assert row(row, [verified(29)]).state == :watching
      {row, effects} = go(row, [verified(29.1)])
      assert {row.state, row.closed_reason, effects} == {:closed, :fixed, [:ticket]}
      assert row.snapshot == proof(29.1)
    end

    test "starts again after a gap" do
      row = row(in_state(:watching), [{:gap, 20, []}])
      assert {row.quiet_from, row.quiet_restarts} == {nil, 1}
      assert row(row, [verified(29.1)]).watch_until == at(53.1)
    end
  end

  describe "a closed one" do
    test "comes back as the next episode, with the first one kept" do
      {row, effects} = go(in_state(:closed), [bad(500), bad(500.1)])

      assert {row.state, row.reason, row.urgent, row.episode} == {:new, :recurred, true, 2}
      assert {row.closed_at, row.pr_number, row.ask_id} == {nil, nil, nil}
      assert effects == [:follow, :ticket]
      assert [%{"episode" => 1, "pr_number" => 1160, "fix_release" => "0.312.1"}] = row.history
    end

    test "closed by hand it stays closed until a day was quiet" do
      row = row(in_state(:asked), [{:close, 10, by: "owner"}])
      noisy = row(row, [seen(20), seen(40), bad(60), bad(60.1)])
      assert {noisy.state, noisy.quiet_from} == {:closed, at(60.1)}

      assert row(noisy, [bad(90), bad(90.1)]).state == :new
    end
  end

  describe "noise" do
    test "is silent until its end, and asks with the first event after it" do
      row = in_state(:known_noise)
      assert row.noise == %{"most_per_hour" => 50, "until" => text(241)}
      assert row(row, [seen(200)]).state == :known_noise

      again = row(row, [seen(242)])
      assert {again.state, again.reason, again.noise} == {:new, :over_limit, nil}
    end
  end

  describe "what Sentry says" do
    test "changes the numbers and no state, and the newest event never goes back" do
      row = row(in_state(:asked), [seen(3, 40)])
      lines = length(row.log)
      row = row(row, [seen(2, 12)])
      assert {row.state, row.count, row.last_seen, length(row.log)} == {:asked, 12, at(3), lines}
      assert {row, :ignore} == go(row, [seen(2, 12)])
    end

    test "the log keeps its last hundred lines" do
      row = %{in_state(:closed) | log: List.duplicate(%{"to" => "closed"}, 100)}
      row = row(row, [quiet(40)])
      assert length(row.log) == 100
      assert %{"actor" => "ontic", "at" => _} = List.last(row.log)
    end
  end
end
