defmodule Ontic.Runtime.Session.CoreTest do
  # Session.Core as tables and properties: no process, clock, file or
  # database, the time passed in with each input.
  use ExUnit.Case, async: true

  @moduletag :runtime

  alias Ontic.Harness.{Command, Event}
  alias Ontic.Runtime.Session.Core

  setup do: Ontic.TestEnv.mark_async()

  @t0 ~U[2026-12-04 09:00:00Z]

  defp at(minutes), do: DateTime.add(@t0, round(minutes * 60), :second)
  defp at(h, m), do: DateTime.new!(~D[2026-12-04], Time.new!(h, m, 0), "Etc/UTC")

  defp msg(id, text \\ "hi", by \\ :owner),
    do: %{id: "row-" <> id, message_id: id, by: by, text: text}

  # Runs inputs in order; returns the last state and every effect.
  defp run(state, inputs) do
    Enum.reduce(inputs, {state, []}, fn input, {s, effects} ->
      {s, new} = Core.handle(s, input)
      {s, effects ++ new}
    end)
  end

  defp started(opts \\ []) do
    {s, _} = Core.handle(Core.new(Keyword.merge([id: "s1"], opts)), {:started, @t0})
    s
  end

  defp running(opts \\ []) do
    {s, _} = Core.handle(started(opts), {:message, msg("m-1"), @t0})
    s
  end

  defp token(effects, name) do
    Enum.reduce(effects, nil, fn
      {:arm, ^name, _ms, token}, _ -> token
      _, acc -> acc
    end)
  end

  defp steered(effects), do: for({:steer, msg, _turn} <- effects, do: msg.message_id)

  defp arms(effects, name), do: for({:arm, ^name, ms, _} <- effects, do: ms)
  defp statuses(effects), do: for({:record, {:status, status, _}} <- effects, do: status)
  defp records(effects), do: for({:record, _} = r <- effects, do: r)
  defp prompts(effects), do: for({:harness, {:prompt, p}} <- effects, do: p.message_id)
  defp broadcast(effects), do: for({:broadcast, {:event, stamped}} <- effects, do: stamped)
  defp cancels(effects), do: for({:harness, :cancel} <- effects, do: :cancel)

  defp ended(s), do: {s.status, s.end_reason}

  @tag spec: "ontic.runtime.session.req.message_ids"
  test "finishing turns caps remembered ids and preserves queued prompts" do
    queued = Enum.map(1..300, &msg("m-#{&1}"))
    s = started(queue: queued, seen: Enum.map(1..300, &"old-#{&1}"))
    end_turn = {:event, {:turn_done, %{stop: :end_turn}}, @t0}
    assert MapSet.size(s.seen) == 256 + 300
    assert {^s, []} = Core.handle(s, {:message, List.last(queued), @t0})

    s =
      Enum.reduce(2..300, s, fn n, s ->
        {s, effects} = Core.handle(s, end_turn)
        assert prompts(effects) == ["m-#{n}"]
        s
      end)

    {s, _} = Core.handle(s, end_turn)
    assert MapSet.size(s.seen) == 256
    refute MapSet.member?(s.seen, "m-1")
    assert {^s, []} = Core.handle(s, {:message, List.last(queued), @t0})
  end

  describe "notices that wait together" do
    @describetag spec: "ontic.runtime.session.req.notices_together"

    defp notice(id, more \\ %{}) do
      msg(id, "[Ontic: A worker]\n\nWorker notice: #{id}.", :peer)
      |> Map.merge(%{via: "workers.notify", sender_session_id: "from-" <> id})
      |> Map.merge(more)
    end

    defp asked(effects), do: for({:authorize_notices, msgs, _} <- effects, do: msgs)

    test "they ask for one turn, and the ones it may not read fall out" do
      notices = for id <- ["a", "b", "c"], do: notice(id)
      {s, _} = run(running(), for(m <- notices ++ [msg("m-2")], do: {:message, m, at(1)}))
      {s, effects} = Core.handle(s, {:event, {:turn_done, %{stop: :end_turn}}, at(2)})
      assert asked(effects) == [notices]
      assert prompts(effects) == []

      [a, b, c] = notices
      {s, effects} = Core.handle(s, {:notices_access, [a, c], [b], at(2)})
      assert [{:harness, {:prompt, prompt}}] = for({:harness, _} = e <- effects, do: e)
      assert prompt.message_id == "a"
      assert prompt.text =~ "2 notices in one turn"
      assert prompt.text =~ "notice: a." and prompt.text =~ "notice: c."
      refute prompt.text =~ "notice: b."
      assert Enum.map(s.turn.senders, & &1.session_id) == ["from-a", "from-c"]

      # None of them runs again, and the owner's message is next.
      assert {^s, []} = Core.handle(s, {:message, c, at(3)})
      {_s, effects} = Core.handle(s, {:event, {:turn_done, %{stop: :end_turn}}, at(3)})
      assert prompts(effects) == ["m-2"]
    end

    test "one that is left goes as it is, and none starts no turn" do
      notices = [a, b] = [notice("a"), notice("b")]
      {s, effects} = Core.handle(Core.new(id: "s1", queue: notices), {:started, at(1)})
      assert {asked(effects), s.turn} == {[notices], nil}

      {_s, effects} = Core.handle(s, {:notices_access, [b], [a], at(1)})

      assert [{:harness, {:prompt, %{message_id: "b", text: text}}}] =
               for({:harness, _} = e <- effects, do: e)

      assert text == b.text

      {s, effects} = Core.handle(s, {:notices_access, [], notices, at(1)})
      assert {prompts(effects), s.turn, s.queue} == {[], nil, []}
    end

    test "a single one asks alone, and one behind an owner's message waits its turn" do
      a = notice("a")
      {_s, effects} = Core.handle(started(), {:message, a, at(1)})
      assert [{:authorize_inbox, ^a, _}] = for({:authorize_inbox, _, _} = e <- effects, do: e)

      {s, _} = run(running(), for(m <- [msg("m-2"), a, notice("b")], do: {:message, m, at(1)}))
      {_s, effects} = Core.handle(s, {:event, {:turn_done, %{stop: :end_turn}}, at(2)})
      assert {prompts(effects), asked(effects)} == {["m-2"], []}
    end
  end

  describe "live permission" do
    @tag spec: "ontic.runtime.floor.live_permission"
    @tag spec: "ontic.runtime.floor.hello_or_ask_him"
    test "a run-free first prompt never waits for the hello; Run free from ask hands the waiting asks to the gate" do
      s = started(mode: :run_free)
      {s, effects} = Core.handle(s, {:message, msg("m-1"), @t0})
      assert prompts(effects) == ["m-1"]

      {s, effects} = Core.handle(s, {:command, {:permission, :ask}, @t0})
      assert s.mode == :ask
      assert {:harness, {:permission_mode, :ask}} in effects
      assert {:record, {:mode, :ask}} in effects
      assert {:broadcast, {:mode, :ask}} in effects

      request = %{request_id: "r1", call_id: "c1", tool: "Bash"}
      {s, _} = Core.handle(s, {:event, {:approval_requested, request}, @t0})
      assert s.status == :waiting

      {s, effects} = Core.handle(s, {:command, {:permission, :run_free}, @t0})
      assert s.mode == :gate_answered
      assert {:harness, {:permission_mode, :gate_answered}} in effects
      assert List.last(effects) == {:answer_asks, ["r1"]}

      {s, effects} = Core.handle(s, {:command, {:gate_answers, [{"r1", :allow, nil}]}, @t0})
      assert {:harness, {:approval, "r1", :allow, nil}} in effects

      assert [%{event: {:approval_resolved, %{by: :gate, decision: :allow}}}] =
               for({:broadcast, {:event, stamped}} <- effects, do: stamped)

      assert s.approvals == %{} and s.status == :running

      # A pick that matches the mode changes nothing but the line.
      {s, effects} = Core.handle(s, {:command, {:permission, :run_free}, @t0})
      assert s.mode == :gate_answered
      refute Enum.any?(effects, &match?({:record, {:mode, _}}, &1))

      assert [%{event: {:notice, _}}] =
               for({:broadcast, {:event, stamped}} <- effects, do: stamped)
    end
  end

  describe "core_deterministic" do
    @tag spec: "ontic.runtime.session.req.core_deterministic"
    @tag spec: "ontic.runtime.session.scenario.equal_input_equal_output"
    test "equal state and input give equal state and effects, whatever the clock" do
      {s, _} =
        run(Core.new(id: "s1", last_seq: 36, last_turn: 1, limits: %{pace: false}), [
          {:started, @t0},
          {:event, {:turn_started, %{by: :owner}}, @t0},
          {:event, {:text_delta, %{message_id: "msg-8", text: "a"}}, @t0},
          {:event, {:tool_started, %{call_id: "c1", name: "Bash", kind: :tool, summary: ""}},
           @t0},
          {:event, {:text_delta, %{message_id: "msg-8", text: "b"}}, @t0}
        ])

      assert s.turn.seq == 2
      assert s.seq == 40

      input =
        {:event, {:text_delta, %{message_id: "msg-9", text: "ok"}}, ~U[2026-12-04 09:00:00Z]}

      first = Core.handle(s, input)
      second = Core.handle(s, input)
      assert first == second

      {s1, effects} = first
      assert s1.seq == 41

      assert [%{seq: 41, at: ~U[2026-12-04 09:00:00Z]}] =
               for({:broadcast, {:event, e}} <- effects, do: e)

      refute_received {:timer, _, _}
    end
  end

  describe "status_transitions" do
    @tag spec: "ontic.runtime.session.req.status_transitions"
    @tag spec: "ontic.runtime.session.scenario.turn_walks_statuses"
    test "a turn walks starting, running, waiting, running, idle, one record write each" do
      s = started()
      assert s.status == :starting

      steps = [
        {{:event, {:turn_started, %{turn: 1, by: :owner}}, at(1)}, :running},
        {{:event,
          {:approval_requested,
           %{request_id: "r1", call_id: "c1", tool: "Bash", input_summary: ""}}, at(2)},
         :waiting},
        {{:event, {:approval_resolved, %{request_id: "r1", decision: :allow, by: :owner}}, at(3)},
         :running},
        {{:event, {:turn_done, %{turn: 1, stop: :end_turn}}, at(4)}, :idle}
      ]

      Enum.reduce(steps, s, fn {input, status}, s ->
        {s, effects} = Core.handle(s, input)
        assert s.status == status
        assert statuses(effects) == [status]
        s
      end)
    end

    @tag spec: "ontic.runtime.session.req.status_transitions"
    @tag spec: "ontic.runtime.session.req.one_end_reason"
    @tag spec: "ontic.runtime.session.scenario.late_inputs_after_end"
    test "after a hang end, an exit, the idle timer and End session change nothing" do
      s = running(kind: :extractor)
      {s, effects} = Core.handle(s, {:timer, :hang, token_of(s, :hang), at(10, 5)})
      assert ended(s) == {:ended, :hung}
      assert s.ended_at == at(10, 5)

      assert [{:record, {:status, :ended, %{end_reason: :hung}}}] =
               Enum.filter(records(effects), &match?({:record, {:status, _, _}}, &1))

      {late, effects} =
        run(s, [
          {:exit, %{status: 137, reason: :crashed}, at(10, 6)},
          {:timer, :idle, 1, at(10, 30)},
          {:command, :end, at(10, 31)}
        ])

      assert late == s
      assert records(effects) == []
    end
  end

  defp token_of(s, name), do: Map.fetch!(s.timers, name)

  describe "one_end_reason" do
    @tag spec: "ontic.runtime.session.req.one_end_reason"
    @tag spec: "ontic.runtime.session.scenario.each_path_one_reason"
    test "each path ends with its own reason" do
      reset = ~U[2026-12-04 14:00:00Z]
      idle = started()
      mid = running()

      paths = [
        {idle, {:command, :end, at(1)}, :ended_by_owner},
        {idle, {:timer, :idle, token_of(idle, :idle), at(30)}, :idle},
        {mid, :hang_then_wait, :hung},
        {mid, {:exit, %{status: 1, reason: :crashed}, at(1)}, :crashed},
        {mid, {:event, {:turn_failed, %{reason: :quota, reset_at: reset, detail: ""}}, at(1)},
         :quota},
        {mid,
         {:event, {:turn_failed, %{reason: :login_expired, reset_at: nil, detail: ""}}, at(1)},
         :login_expired},
        {idle, {:command, :switch_harness, at(1)}, :harness_switched},
        {mid, {:command, {:end, :host_restarted}, at(1)}, :host_restarted},
        {started(kind: :worker), {:command, :close, at(1)}, :finished}
      ]

      for {s, input, reason} <- paths do
        {s, _} =
          case input do
            :hang_then_wait ->
              {s, _} = Core.handle(s, {:timer, :hang, token_of(s, :hang), at(20)})
              Core.handle(s, {:timer, :cancel_wait, token_of(s, :cancel_wait), at(20.5)})

            input ->
              Core.handle(s, input)
          end

        assert ended(s) == {:ended, reason}
      end

      {quota, _} =
        Core.handle(
          mid,
          {:event, {:turn_failed, %{reason: :quota, reset_at: reset, detail: ""}}, at(1)}
        )

      assert quota.reset_at == reset
    end

    @tag spec: "ontic.runtime.session.req.one_end_reason"
    @tag spec: "ontic.runtime.session.scenario.property_one_end"
    test "property: every generated run ends exactly once and keeps its reason" do
      for seed <- 1..300 do
        :rand.seed(:exsss, {seed, 7, 11})

        inputs =
          generated(Enum.random(5..40)) ++ [{:exit, %{status: 1, reason: :crashed}, at(500)}]

        {_s, transitions, reasons} =
          Enum.reduce(
            inputs,
            {Core.new(id: "p", kind: Enum.random([:chat, :worker, :extractor])), 0, []},
            fn input, {s, n, reasons} ->
              input = with_live_token(s, input)
              {s2, effects} = Core.handle(s, input)
              ended = Enum.count(effects, &match?({:record, {:status, :ended, _}}, &1))
              {s2, n + ended, if(s2.end_reason, do: [s2.end_reason | reasons], else: reasons)}
            end
          )

        assert transitions == 1, "seed #{seed} ended #{transitions} times"
        assert reasons |> Enum.uniq() |> length() == 1
      end
    end
  end

  # Inputs drawn at random: events, commands and timer firings.
  defp generated(n) do
    for i <- 1..n do
      now = at(i)

      case Enum.random(1..12) do
        1 ->
          {:started, now}

        2 ->
          {:message, msg("g-#{Enum.random(1..6)}"), now}

        3 ->
          {:event, {:turn_started, %{by: :agent}}, now}

        4 ->
          {:event, {:text_delta, %{message_id: "x", text: "t"}}, now}

        5 ->
          {:event, {:tool_started, %{call_id: "c#{i}", name: "Bash", kind: :tool, summary: ""}},
           now}

        6 ->
          {:event, {:turn_done, %{stop: :end_turn}}, now}

        7 ->
          {:event,
           {:approval_requested,
            %{request_id: "r", call_id: "c", tool: "Bash", input_summary: ""}}, now}

        8 ->
          {:command, Enum.random([:stop, {:approval, "r", :allow}, {:send_now, "g-1"}]), now}

        9 ->
          {:timer, Enum.random([:idle, :hang, :cancel_wait]), :live, now}

        10 ->
          {:command, Enum.random([:end, :close, :switch_harness]), now}

        11 ->
          {:event, {:usage, %{input: 3, output: 1}}, now}

        12 ->
          {:timer, :idle, 999, now}
      end
    end
  end

  defp with_live_token(s, {:timer, name, :live, now}),
    do: {:timer, name, Map.get(s.timers, name, 0), now}

  defp with_live_token(_s, input), do: input

  describe "turn_tools" do
    @tag spec: "ontic.runtime.session.req.turn_tools"
    test "a turn counts what each tool did and how long it waited for the owner, and holds no text" do
      call = fn id, name ->
        {:tool_started, %{call_id: id, name: name, kind: :other, summary: ""}}
      end

      done = fn id, status ->
        {:tool_updated, %{call_id: id, status: status, summary: "secret"}}
      end

      ask =
        {:approval_requested, %{request_id: "r1", call_id: "c1", tool: "Bash", input_summary: ""}}

      inputs = [
        {:event, call.("c1", "Bash"), at(1)},
        {:event, ask, at(1)},
        {:command, {:approval, "r1", :allow}, at(4)},
        {:event, done.("c1", :completed), at(5)},
        # Its end arrives twice.
        {:event, done.("c1", :completed), at(5)},
        {:event, call.("c2", "Bash"), at(5)},
        {:event, done.("c2", :failed), at(6)},
        {:event, call.("c3", "Edit"), at(6)},
        {:event, {:tool_updated, %{call_id: "c3", status: :failed, summary: "", declined: true}},
         at(6)},
        # Still running when the turn ends.
        {:event, call.("c4", "Read"), at(6)}
      ]

      minute = 60_000

      expected = %{
        "Bash" => %{
          "calls" => 2,
          "failed" => 1,
          "ms" => 2 * minute,
          "asked" => 1,
          "waited_ms" => 3 * minute
        },
        "Edit" => %{"calls" => 1, "denied" => 1, "ms" => 0}
      }

      {s, _} = run(running(), inputs)
      tools = &for({:record, {:turn_ended, turn}} <- &1, do: turn.tools)

      {next, effects} = Core.handle(s, {:event, {:turn_done, %{stop: :end_turn}}, at(7)})
      assert tools.(effects) == [expected]

      {_s, effects} =
        run(next, [
          {:message, msg("m-2"), at(8)},
          {:event, {:turn_done, %{stop: :end_turn}}, at(9)}
        ])

      assert tools.(effects) == [%{}]

      failed = {:turn_failed, %{reason: :crashed, reset_at: nil, detail: ""}}
      {_s, effects} = Core.handle(s, {:event, failed, at(7)})
      assert tools.(effects) == [expected]
    end
  end

  describe "turn_model" do
    @tag spec: "ontic.runtime.session.req.turn_model"
    test "a confirmed name replaces the one asked for, and a turn that names none has no such key" do
      now = ~U[2026-12-27 12:00:00Z]
      asked = Map.merge(%{input: 3}, Event.answered_by(nil, "grok-4.5"))
      used = %{"grok-b" => %{"outputTokens" => 9}, "grok-a" => %{"outputTokens" => 2}}
      said = Event.answered_by(used, "grok-4.5")

      usage = fn events ->
        {s, _} = Core.handle(Core.new(id: "s1"), {:started, now})
        prompt = %{id: "row-1", message_id: "m-1", by: :owner, text: "go"}
        {s, _} = Core.handle(s, {:message, prompt, now})
        events = Enum.map(events, &{:usage, &1}) ++ [{:turn_done, %{stop: :end_turn}}]

        {effects, _s} =
          Enum.flat_map_reduce(events, s, fn event, s ->
            {s, effects} = Core.handle(s, {:event, event, now})
            {effects, s}
          end)

        Enum.find_value(effects, fn
          {:record, {:turn_ended, turn}} -> turn.usage
          _other -> nil
        end)
      end

      confirmed = %{
        "input" => 3,
        "model" => "grok-b",
        "models" => ["grok-b", "grok-a"],
        "model_confirmed" => true
      }

      assert usage.([asked, said]) == confirmed
      assert usage.([said, asked]) == confirmed

      assert usage.([asked]) ==
               %{"input" => 3, "model" => "grok-4.5", "model_confirmed" => false}

      assert usage.([%{input: 3}]) == %{"input" => 3}
      assert usage.([Map.merge(%{input: 3}, Event.answered_by(nil, nil))]) == %{"input" => 3}
    end
  end

  describe "seq_strictly_increases" do
    @tag spec: "ontic.runtime.session.req.seq_strictly_increases"
    @tag spec: "ontic.runtime.session.scenario.property_seq_and_ring"
    test "property: seqs strictly increase and the ring holds exactly the running turn" do
      for seed <- 1..200 do
        :rand.seed(:exsss, {seed, 3, 5})

        inputs =
          for i <- 1..Enum.random(10..60) do
            case Enum.random(1..6) do
              1 -> {:message, msg("m#{i}"), at(i)}
              2 -> {:event, {:turn_done, %{stop: :end_turn}}, at(i)}
              _ -> {:event, {:text_delta, %{message_id: "x", text: "t"}}, at(i)}
            end
          end

        Enum.reduce(inputs, {started(), [], 0}, fn input, {s, turn_events, last} ->
          mark = s.seq_mark
          {s, effects} = Core.handle(s, input)
          stamped = for {:broadcast, {:event, e}} <- effects, do: e
          seqs = Enum.map(stamped, & &1.seq)
          assert seqs == Enum.sort(Enum.uniq(seqs))
          assert Enum.all?(seqs, &(&1 > last))

          # The row's last_seq is saved at or past each seq before it goes out.
          Enum.reduce(effects, mark, fn
            {:record, {:last_seq, n}}, _mark -> n
            {:broadcast, {:event, e}}, mark -> tap(mark, fn m -> assert e.seq <= m end)
            _effect, mark -> mark
          end)

          turn_events =
            cond do
              match?({:event, {:turn_done, _}, _}, input) -> []
              s.turn -> turn_events ++ stamped
              true -> []
            end

          assert Core.ring(s) == turn_events
          if s.turn == nil, do: assert(Core.ring(s) == [])
          {s, turn_events, List.last(seqs) || last}
        end)
      end
    end
  end

  describe "session_records" do
    # Ontic.Runtime.Session carries the effects out in this order, so a
    # reader that acts on the broadcast finds the row already written.
    @tag spec: "ontic.runtime.session.req.session_records"
    test "what the harness reports about its session is recorded before its event goes out" do
      info = %{
        harness_session_id: "thr-1",
        version: "0.173.0",
        mcp: %{servers: ["ontic"], foreign: []}
      }

      for s <- [started(), running()],
          {event, record} <- [
            {{:session_started, info}, {:pointer, info}},
            {{:foreign_servers, %{servers: ["linear"]}}, {:foreign_servers, ["linear"]}}
          ] do
        {_s, effects} = Core.handle(s, {:event, event, @t0})
        written = Enum.find_index(effects, &(&1 == {:record, record}))
        sent = Enum.find_index(effects, &match?({:broadcast, {:event, %{event: ^event}}}, &1))
        assert written && sent && written < sent, "#{inspect(event)}: #{inspect(effects)}"
      end
    end
  end

  describe "idle_timer" do
    @tag spec: "ontic.runtime.session.req.idle_timer"
    @tag spec: "ontic.runtime.session.scenario.idle_rearmed_after_turn"
    test "each turn end re-arms the idle timer, and an earlier arming ends nothing" do
      {s, _} =
        run(running(limits: %{idle_ms: 1_800_000}), [
          {:event, {:turn_done, %{stop: :end_turn}}, at(9, 0)}
        ])

      armed_at_9 = token_of(s, :idle)

      {s, effects} =
        run(s, [
          {:message, msg("m-2"), at(9, 20)},
          {:event, {:turn_done, %{stop: :end_turn}}, at(9, 25)}
        ])

      assert arms(effects, :idle) == [30 * 60_000]
      armed_at_925 = token(effects, :idle)

      {s, _} = Core.handle(s, {:timer, :idle, armed_at_9, at(9, 30)})
      assert s.status == :idle

      {s, _} = Core.handle(s, {:timer, :idle, armed_at_925, at(9, 55)})
      assert ended(s) == {:ended, :idle}
      assert s.ended_at == at(9, 55)
    end

    @tag spec: "ontic.runtime.session.req.idle_timer"
    @tag spec: "ontic.runtime.session.scenario.idle_before_first_turn"
    test "a session with no prompt idles out 30 minutes after it starts" do
      {s, effects} =
        Core.handle(Core.new(id: "s1", limits: %{idle_ms: 1_800_000}), {:started, at(9, 0)})

      assert [{:arm, :idle, 1_800_000, token}] = effects
      {s, _} = Core.handle(s, {:timer, :idle, token, at(9, 30)})
      assert ended(s) == {:ended, :idle}
    end
  end

  defp finish_turn(s, now) do
    Core.handle(s, {:event, {:turn_done, %{stop: :end_turn}}, now})
  end

  defp fire_idle(s, now, busy? \\ false) do
    Core.handle(s, {:timer, :idle, token_of(s, :idle), now, busy?})
  end

  defp start_tool(s, id, name, input) do
    event = {:tool_started, %{call_id: id, name: name, kind: :other, summary: "", input: input}}
    {s, _} = Core.handle(s, {:event, event, at(0)})
    s
  end

  defp finish_tool(s, id, status) do
    event = {:tool_updated, %{call_id: id, status: status, summary: ""}}
    {s, _} = Core.handle(s, {:event, event, at(0)})
    s
  end

  describe "idle holds" do
    @tag spec: "ontic.runtime.session.req.idle_holds"
    test "a job shows, holds the session, and its end starts an hour" do
      start = {:job_started, %{job_id: "j1", kind: "local_bash"}}
      done = {:job_done, %{job_id: "j1"}}
      running = running()

      {working, effects} = Core.handle(running, {:event, start, at(9, 0)})
      assert [%{event: {:job_started, %{job_id: "j1"}}}] = broadcast(effects)
      assert arms(effects, :hang) == []
      assert %{"j1" => %{started_at: _}} = working.jobs
      {over, effects} = Core.handle(working, {:event, done, at(9, 0)})
      assert [%{event: {:job_done, %{job_id: "j1", status: :completed}}}] = broadcast(effects)
      assert over.jobs == %{}

      {idle, _} = finish_turn(running, at(9, 0))
      {s, _} = Core.handle(idle, {:event, start, at(9, 1)})
      assert s.status == :idle

      {s, effects} = fire_idle(s, at(10, 0), true)
      assert s.status == :idle
      assert [{:arm, :idle, 3_600_000, _}] = effects

      {released, effects} = Core.handle(s, {:event, done, at(10, 20)})
      assert arms(effects, :idle) == [3_600_000]
      token = token(effects, :idle)
      assert released.status == s.status
      assert released.jobs == %{}

      {s, _} = Core.handle(released, {:timer, :idle, token, at(11, 20)})
      assert ended(s) == {:ended, :idle}
    end

    @tag spec: "ontic.runtime.session.req.idle_holds"
    test "a recurring cron holds through idle until deletion, and failed or denied creates count nothing" do
      s =
        running()
        |> start_tool("failed", "CronCreate", %{})
        |> finish_tool("failed", :failed)
        |> start_tool("denied", "CronCreate", %{})

      denied = {:tool_updated, %{call_id: "denied", status: :completed, declined: true}}
      {s, _} = Core.handle(s, {:event, denied, at(9, 0)})
      assert s.crons == %{recurring: 0, once: 0}

      s =
        s
        |> start_tool("create", "CronCreate", %{})
        |> finish_tool("create", :completed)
        |> finish_tool("create", :completed)

      assert s.crons == %{recurring: 1, once: 0}
      {s, _} = finish_turn(s, at(9, 0))
      {s, effects} = fire_idle(s, at(10, 0))
      assert arms(effects, :idle) == [3_600_000]

      s =
        s
        |> start_tool("delete", "CronDelete", %{})
        |> finish_tool("delete", :completed)

      {s, _} = fire_idle(s, at(11, 0))
      assert ended(s) == {:ended, :idle}
    end
  end

  describe "hang_timer" do
    @tag spec: "ontic.runtime.session.req.hang_timer"
    @tag spec: "ontic.runtime.session.scenario.hang_twenty_and_sixty"
    test "20 minutes after a text delta, 60 with a tool open; the turn stops as hung and the session stays" do
      {text, e1} =
        run(running(), [{:event, {:text_delta, %{message_id: "a", text: "x"}}, at(10, 0)}])

      assert List.last(arms(e1, :hang)) == 20 * 60_000

      {tool, e2} =
        run(running(), [
          {:event, {:tool_started, %{call_id: "c1", name: "Bash", kind: :tool, summary: ""}},
           at(10, 0)}
        ])

      assert List.last(arms(e2, :hang)) == 60 * 60_000

      for {s, fire_at} <- [{text, at(10, 20)}, {tool, at(11, 0)}] do
        {s, effects} = Core.handle(s, {:timer, :hang, token_of(s, :hang), fire_at})
        assert cancels(effects) == [:cancel]
        assert arms(effects, :cancel_wait) == [30_000]

        {s, effects} = Core.handle(s, {:event, {:turn_done, %{stop: :cancelled}}, fire_at})
        assert [%{stop_reason: "hung"}] = for({:record, {:turn_ended, t}} <- effects, do: t)
        assert s.status == :idle
        assert s.end_reason == nil
      end
    end

    @tag spec: "ontic.runtime.session.req.hang_timer"
    test "a reply that waits for a call its harness hides has the 60 minutes, until the next one starts" do
      {s, effects} =
        run(running(), [
          {:event, {:text_delta, %{message_id: "a", text: "x"}}, at(10, 0)},
          {:next_step, true, at(10, 1)}
        ])

      assert List.last(arms(effects, :hang)) == 60 * 60_000

      # A call it does show can end while the hidden one goes on.
      {s, effects} =
        run(s, [
          {:event, {:tool_started, %{call_id: "c1", name: "Bash", kind: :tool, summary: ""}},
           at(10, 2)},
          {:event, {:tool_updated, %{call_id: "c1", status: :completed, summary: ""}}, at(10, 3)}
        ])

      assert List.last(arms(effects, :hang)) == 60 * 60_000

      {_s, effects} = Core.handle(s, {:next_step, false, at(10, 4)})
      assert arms(effects, :hang) == [20 * 60_000]
    end

    @tag spec: "ontic.runtime.session.req.hang_timer"
    test "a silent turn whose command still runs goes on for 2 hours, and the next prompt says who stopped it" do
      {s, _} =
        run(running(), [
          {:event, {:text_delta, %{message_id: "a", text: "x"}}, at(10, 0)}
        ])

      look = fn s, now, found ->
        Core.handle(s, {:timer, :hang, token_of(s, :hang), now, found})
      end

      s =
        for n <- 0..19, reduce: s do
          s ->
            first = token_of(s, :hang)
            {s, effects} = look.(s, at(10, 20 + n), {:ok, ["mix"]})
            assert arms(effects, :hang) == [5 * 60_000]
            assert cancels(effects) == []
            # The look that came too late, or a second answer, changes nothing.
            assert Core.handle(s, {:timer, :hang, first, at(10, 20 + n), :error}) == {s, []}
            s
        end

      {s, effects} = look.(s, at(12, 0), {:ok, ["beam.smp", "mix"]})
      assert cancels(effects) == [:cancel]
      {s, _} = Core.handle(s, {:event, {:turn_done, %{stop: :cancelled}}, at(12, 0)})

      said = fn s, id ->
        {s, effects} = Core.handle(s, {:message, msg(id), at(12, 1)})
        [context] = for {:harness, {:prompt, prompt}} <- effects, do: prompt.context
        {s, context}
      end

      {s, note} = said.(s, "m-next")
      assert note =~ "Ontic stopped your last turn after 120 minutes without activity."
      assert note =~ "The owner did not stop it"
      assert note =~ "may still run: beam.smp, mix."

      {s, _} = Core.handle(s, {:event, {:turn_done, %{stop: :end_turn}}, at(12, 2)})
      assert {_s, nil} = said.(s, "m-after")

      # An event starts the count again, and with no command found the turn stops at once.
      for {found, left} <- [{{:ok, []}, "activity. The owner"}, {:error, "A command you started"}] do
        {s, _} =
          run(running(), [{:event, {:text_delta, %{message_id: "a", text: "x"}}, at(10, 0)}])

        {s, _} = look.(s, at(10, 20), {:ok, ["mix"]})

        {s, effects} =
          Core.handle(s, {:event, {:text_delta, %{message_id: "a", text: "y"}}, at(10, 21)})

        assert List.last(arms(effects, :hang)) == 20 * 60_000
        {s, effects} = look.(s, at(10, 41), found)
        assert cancels(effects) == [:cancel]
        {s, _} = Core.handle(s, {:event, {:turn_done, %{stop: :cancelled}}, at(10, 41)})
        {_s, note} = said.(s, "m-next")
        assert note =~ "after 20 minutes" and note =~ left
      end
    end

    @tag spec: "ontic.runtime.session.req.hang_timer"
    @tag spec: "ontic.runtime.session.scenario.hang_ends_extractor"
    @tag spec: "ontic.helpers.no_answer"
    test "an extractor's or a helper's hang emits a cancel and ends it as hung" do
      for kind <- [:extractor, :helper] do
        {s, _} =
          run(running(kind: kind), [
            {:event, {:text_delta, %{message_id: "a", text: "x"}}, at(10, 0)}
          ])

        {s, effects} = Core.handle(s, {:timer, :hang, token_of(s, :hang), at(10, 20)})
        assert cancels(effects) == [:cancel], "#{kind}"
        assert ended(s) == {:ended, :hung}, "#{kind}"
      end
    end

    @tag spec: "ontic.runtime.session.req.hang_timer"
    @tag spec: "ontic.runtime.session.scenario.hang_paused_while_waiting"
    @tag spec: "ontic.runtime.floor.ask_settles_on_end"
    @tag spec: "ontic.runtime.floor.scenario.waiting_ask_not_hung"
    test "the hang timer pauses while waiting on the owner and restarts from their answer" do
      {s, effects} =
        run(running(), [
          {:event,
           {:approval_requested,
            %{request_id: "r1", call_id: "c1", tool: "Bash", input_summary: ""}}, at(10, 0)}
        ])

      assert s.status == :waiting
      assert {:disarm, :hang} in effects
      refute Map.has_key?(s.timers, :hang)

      # Two and a half hours pass with no event: nothing armed can fire.
      {s, _} = Core.handle(s, {:timer, :hang, 1, at(12, 29)})
      assert s.status == :waiting

      {s, effects} = Core.handle(s, {:command, {:approval, "r1", :allow}, at(12, 30)})
      assert {:harness, {:approval, "r1", :allow, nil}} in effects
      assert s.status == :running
      assert arms(effects, :hang) == [20 * 60_000]

      {s, effects} = Core.handle(s, {:timer, :hang, token_of(s, :hang), at(12, 50)})
      assert cancels(effects) == [:cancel]
      assert s.status == :running
      assert s.end_reason == nil
    end
  end

  defp work_started(id), do: {:work_started, %{work_id: id, name: "Explorer", background?: true}}
  defp work_done(id), do: {:work_done, %{work_id: id, status: :completed}}

  defp ask(request_id, work_id \\ nil) do
    request = %{
      request_id: request_id,
      call_id: "c-" <> request_id,
      tool: "Bash",
      input_summary: ""
    }

    {:approval_requested, if(work_id, do: Map.put(request, :work_id, work_id), else: request)}
  end

  describe "work_outside_turn" do
    @tag spec: "ontic.runtime.session.req.work_outside_turn"
    @tag spec: "ontic.runtime.session.req.idle_timer"
    @tag spec: "ontic.runtime.session.scenario.live_work_holds_idle"
    test "a subagent that outlives its turn holds off the idle end until 30 minutes after it ends" do
      {s, _} =
        run(running(limits: %{idle_ms: 1_800_000}), [
          {:event, work_started("w1"), at(9, 0)},
          {:event, {:turn_done, %{stop: :end_turn}}, at(9, 1)}
        ])

      assert s.status == :idle and Map.has_key?(s.work, "w1")

      {s, effects} = Core.handle(s, {:timer, :idle, token_of(s, :idle), at(9, 31)})
      assert s.status == :idle
      assert arms(effects, :idle) == [30 * 60_000]
      rearmed = token_of(s, :idle)

      {s, effects} = Core.handle(s, {:event, work_done("w1"), at(9, 50)})
      assert s.work == %{}
      assert arms(effects, :idle) == [30 * 60_000]

      {s, _} = Core.handle(s, {:timer, :idle, rearmed, at(10, 1)})
      assert s.status == :idle

      {s, _} = Core.handle(s, {:timer, :idle, token_of(s, :idle), at(10, 20)})
      assert ended(s) == {:ended, :idle}
    end

    @tag spec: "ontic.runtime.session.req.work_outside_turn"
    @tag spec: "ontic.runtime.session.req.hang_timer"
    @tag spec: "ontic.runtime.session.scenario.live_work_hang_length"
    test "while a subagent is live the hang timer runs at the tool-call length, and its progress re-arms it" do
      {s, effects} =
        run(running(), [
          {:event, work_started("w1"), at(10, 0)},
          {:event, {:text_delta, %{message_id: "a", text: "x"}}, at(10, 1)}
        ])

      assert List.last(arms(effects, :hang)) == 60 * 60_000

      {s, effects} =
        Core.handle(s, {:event, {:work_updated, %{work_id: "w1", tokens: 900}}, at(10, 40)})

      assert arms(effects, :hang) == [60 * 60_000]

      {_s, effects} = Core.handle(s, {:event, work_done("w1"), at(10, 50)})
      assert arms(effects, :hang) == [20 * 60_000]
    end

    @tag spec: "ontic.runtime.session.req.work_outside_turn"
    @tag spec: "ontic.runtime.session.req.status_transitions"
    @tag spec: "ontic.runtime.session.scenario.work_request_outlives_turn"
    test "a subagent's request stays open past the turn's end, reaches the harness, and goes when its work ends" do
      {s, _} =
        run(running(), [
          {:event, work_started("w1"), at(9, 0)},
          {:event, ask("r0"), at(9, 1)},
          {:event, ask("r1", "w1"), at(9, 1)}
        ])

      {s, effects} = Core.handle(s, {:event, {:turn_done, %{stop: :end_turn}}, at(9, 2)})
      assert s.turn == nil and s.status == :waiting
      assert {:withdraw_asks, ["r0"]} in effects
      assert Map.keys(s.approvals) == ["r1"]

      {s, effects} = Core.handle(s, {:command, {:approval, "r1", :allow}, at(9, 10)})
      assert {:harness, {:approval, "r1", :allow, nil}} in effects
      assert s.status == :idle and statuses(effects) == [:idle]

      {s, effects} = Core.handle(s, {:event, ask("r2", "w1"), at(9, 20)})
      assert s.status == :waiting and statuses(effects) == [:waiting]

      {s, effects} = Core.handle(s, {:event, work_done("w1"), at(9, 30)})
      assert {:withdraw_asks, ["r2"]} in effects
      assert s.approvals == %{} and s.status == :idle
    end

    @tag spec: "ontic.runtime.session.req.subagent_state"
    test "a subagent keeps its latest progress while live and its result once it finishes, and a helper is neither" do
      {s, _} =
        run(running(), [
          {:event,
           {:work_started,
            %{work_id: "w1", name: "Explorer", agent_type: "Explore", call_id: "toolu_1"}},
           at(9, 0)},
          {:command, {:work, {:work_started, %{work_id: "helper-1", kind: :helper}}}, at(9, 0)},
          {:event, {:work_started, %{work_id: "w2", name: "Sleeper"}}, at(9, 1)},
          {:event, {:work_updated, %{work_id: "w1", tokens: 900, last_action: "Bash"}}, at(9, 2)},
          {:event, {:work_updated, %{work_id: "w1", tool_uses: 3}}, at(9, 3)},
          {:event, {:turn_done, %{stop: :end_turn}}, at(9, 4)}
        ])

      # The parent's turn ended; the session still reads idle.
      assert s.status == :idle

      assert [
               %{
                 work_id: "w1",
                 kind: :subagent,
                 name: "Explorer",
                 agent_type: "Explore",
                 call_id: "toolu_1",
                 turn: 1,
                 started_at: started,
                 tokens: 900,
                 tool_uses: 3,
                 last_action: "Bash"
               },
               %{work_id: "w2", tool_uses: 0, tokens: nil}
             ] = Core.live_subagents(s)

      assert started == at(9, 0)
      assert Core.finished_subagents(s) == []

      done = %{work_id: "w1", status: :failed, summary: "No such file", duration_ms: 240_000}
      {s, _} = Core.handle(s, {:event, {:work_done, done}, at(9, 5)})
      {s, _} = Core.handle(s, {:command, {:work, {:work_done, %{work_id: "helper-1"}}}, at(9, 6)})

      assert [%{work_id: "w2"}] = Core.live_subagents(s)

      assert [
               %{
                 work_id: "w1",
                 status: :failed,
                 summary: "No such file",
                 tokens: 900,
                 tool_uses: 3,
                 duration_ms: 240_000,
                 ended_at: ended_at
               }
             ] = Core.finished_subagents(s)

      assert ended_at == at(9, 5)

      # The finished list keeps the newest 20.
      s =
        Enum.reduce(1..25, s, fn n, s ->
          id = "x#{n}"
          {s, _} = Core.handle(s, {:event, {:work_started, %{work_id: id}}, at(10, n)})

          {s, _} =
            Core.handle(s, {:event, {:work_done, %{work_id: id, status: :completed}}, at(10, n)})

          s
        end)

      finished = Core.finished_subagents(s)
      assert length(finished) == 20
      assert hd(finished).work_id == "x25"
    end

    @tag spec: "ontic.runtime.session.req.work_outside_turn"
    @tag spec: "ontic.runtime.session.scenario.agent_turn_after_end"
    test "a turn the agent starts after the last one ended runs and records like any other" do
      {s, _} =
        run(running(limits: %{pace: false}), [
          {:event, {:turn_done, %{stop: :end_turn}}, at(9, 0)}
        ])

      {s, effects} =
        run(s, [
          {:event, {:turn_started, %{by: :agent}}, at(9, 5)},
          {:event, {:text_delta, %{message_id: "w", text: "Done."}}, at(9, 5)}
        ])

      assert {:record,
              {:turn_started,
               %{seq: 2, by: :agent, started_at: at(9, 5), sender_session_id: nil, via: nil}}} in effects

      assert {:disarm, :idle} in effects
      assert s.status == :running and length(Core.ring(s)) == 2

      {s, effects} = Core.handle(s, {:event, {:turn_done, %{stop: :end_turn}}, at(9, 6)})

      assert [%{seq: 2, stop_reason: "end_turn"}] =
               for({:record, {:turn_ended, t}} <- effects, do: t)

      assert s.status == :idle
    end
  end

  describe "message_ids and queue_and_stop" do
    @tag spec: "ontic.runtime.session.req.queue_and_stop"
    @tag spec: "ontic.runtime.session.scenario.mid_turn_queue"
    test "messages during a turn wait and start the next turns in order" do
      {s, effects} =
        run(running(), [{:message, msg("m-8"), at(1)}, {:message, msg("m-9"), at(2)}])

      assert prompts(effects) == []
      {s, effects} = Core.handle(s, {:event, {:turn_done, %{stop: :end_turn}}, at(3)})
      assert prompts(effects) == ["m-8"]
      assert s.turn.seq == 2

      assert Enum.any?(
               effects,
               &match?(
                 {:broadcast, {:event, %{event: {:turn_done, _}, session_id: "s1", turn_seq: 1}}},
                 &1
               )
             )

      {_s, effects} = Core.handle(s, {:event, {:turn_done, %{stop: :end_turn}}, at(4)})
      assert prompts(effects) == ["m-9"]
    end

    @tag spec: "ontic.runtime.session.req.queue_and_stop"
    @tag spec: "ontic.runtime.session.scenario.stop_then_redirect"
    test "Stop cancels the turn, which stops as cancelled; the next message starts a turn" do
      {s, effects} = Core.handle(running(), {:command, :stop, at(1)})
      assert cancels(effects) == [:cancel]
      {s, effects} = Core.handle(s, {:event, {:turn_done, %{stop: :end_turn}}, at(2)})
      assert [%{stop_reason: "cancelled"}] = for({:record, {:turn_ended, t}} <- effects, do: t)
      assert s.status == :idle
      {s, effects} = Core.handle(s, {:message, msg("m-10"), at(3)})
      assert prompts(effects) == ["m-10"]
      assert s.turn.seq == 2
    end

    @tag spec: "ontic.runtime.session.req.queue_and_stop"
    @tag spec: "ontic.runtime.session.scenario.send_now_jumps_queue"
    test "Send now stops the turn and makes that message next" do
      {s, _} = run(running(), [{:message, msg("m-11"), at(1)}, {:message, msg("m-12"), at(2)}])
      {s, effects} = Core.handle(s, {:command, {:send_now, "m-12"}, at(3)})
      assert cancels(effects) == [:cancel]
      {s, effects} = Core.handle(s, {:event, {:turn_done, %{stop: :cancelled}}, at(4)})
      assert prompts(effects) == ["m-12"]
      assert [%{stop_reason: "cancelled"}] = for({:record, {:turn_ended, t}} <- effects, do: t)
      {_s, effects} = Core.handle(s, {:event, {:turn_done, %{stop: :end_turn}}, at(5)})
      assert prompts(effects) == ["m-11"]
    end
  end

  describe "command turns" do
    @block "<ontic-context>\nBrief\n</ontic-context>"

    defp prompt_of(effects),
      do:
        Enum.find_value(effects, fn
          {:harness, {:prompt, p}} -> p
          _ -> nil
        end)

    @tag spec: "ontic.runtime.session.req.command_turns"
    @tag spec: "ontic.runtime.session.req.context_block"
    test "a leading command goes as typed and the block waits for the next prompt that is not one" do
      s = started(context: @block)
      {s, e1} = Core.handle(s, {:message, msg("m-1", "/compact"), @t0})
      assert %{text: "/compact", context: nil} = prompt_of(e1)
      assert Command.text(prompt_of(e1)) == "/compact"

      assert [%{seq: 1, command_name: "compact"}] =
               for({:record, {:turn_started, t}} <- e1, do: t)

      assert {:publish, {:command, %{turn: 1, name: "compact"}}} in e1

      {s, _} = Core.handle(s, {:event, {:turn_done, %{stop: :end_turn}}, at(1)})
      {s, e2} = Core.handle(s, {:message, msg("m-2", "What's open?"), at(2)})
      assert Command.text(prompt_of(e2)) == @block <> "\n\nWhat's open?"
      assert [turn] = for({:record, {:turn_started, t}} <- e2, do: t)
      refute Map.has_key?(turn, :command_name)
      refute Enum.any?(e2, &match?({:publish, {:command, _}}, &1))

      {s, _} = Core.handle(s, {:event, {:turn_done, %{stop: :end_turn}}, at(3)})
      {_s, e3} = Core.handle(s, {:message, msg("m-3", "And ONT-14?"), at(4)})
      assert Command.text(prompt_of(e3)) == "And ONT-14?"
    end
  end

  describe "the harness's own reports" do
    @tag spec: "ontic.runtime.session.req.mcp_before_first_turn"
    test "the first prompt waits for the MCP report, or for the wait to run out" do
      {s, effects} = Core.handle(Core.new(id: "s1", mcp_wait_ms: 3_000), {:started, @t0})
      assert arms(effects, :mcp_wait) == [3_000]
      token = token(effects, :mcp_wait)

      {s, effects} = Core.handle(s, {:message, msg("m-1"), @t0})
      assert prompts(effects) == []

      servers = [%{name: "ontic", status: :connected, tools: 12, error: nil}]
      {_s, effects} = Core.handle(s, {:event, {:mcp_status, %{servers: servers}}, at(0.02)})
      assert prompts(effects) == ["m-1"]
      assert {:disarm, :mcp_wait} in effects

      assert {:publish, {:mcp_status, %{servers: ^servers, updated_at: updated_at}}} =
               Enum.find(effects, &match?({:publish, _}, &1))

      assert updated_at == at(0.02)

      {_s, effects} = Core.handle(s, {:timer, :mcp_wait, token, at(0.05)})
      assert prompts(effects) == ["m-1"]

      {_s, effects} = Core.handle(started(), {:message, msg("m-1"), @t0})
      assert prompts(effects) == ["m-1"]
    end
  end

  describe "an exit mid-turn" do
    @tag spec: "ontic.harness.claude.req.exit_classified"
    @tag spec: "ontic.harness.claude.scn.crash_mid_turn"
    test "fails the running turn with turn_failed before the session ends, and an exit between turns fails none" do
      {s, effects} = Core.handle(running(), {:exit, %{status: 137, reason: :crashed}, at(1)})
      assert ended(s) == {:ended, :crashed}

      broadcasts = for {:broadcast, payload} <- effects, do: payload

      assert [{:event, %{event: {:turn_failed, failed}}}, {:status, :ended}] = broadcasts

      assert %{turn: 1, reason: :crashed, reset_at: nil, detail: "Exit 137"} = failed

      assert Enum.any?(
               effects,
               &match?({:record, {:turn_ended, %{seq: 1, stop_reason: "crashed"}}}, &1)
             )

      {idle, effects} = Core.handle(started(), {:exit, %{status: 1, reason: :crashed}, at(1)})
      assert ended(idle) == {:ended, :crashed}
      assert for({:broadcast, {:event, _}} <- effects, do: :event) == []
    end
  end

  describe "derived_tool_events and call_cache" do
    @tag spec: "ontic.runtime.session.req.derived_tool_events"
    @tag spec: "ontic.runtime.session.req.call_cache"
    test "a 70 KB output reaches pages as words under 4 KB; the cache keeps the last 50 calls with input and output" do
      s = running()
      big = String.duplicate("log line with a 429 in it\n", 2_700)
      assert byte_size(big) > 70_000

      {s, effects} =
        run(s, [
          {:event,
           {:tool_started,
            %{
              call_id: "c-1",
              name: "Bash",
              kind: :shell,
              summary: "kubectl logs",
              input: %{
                "command" => "kubectl -n ns logs deploy/poller",
                "description" => "Poller logs"
              }
            }}, at(1)},
          {:event,
           {:tool_updated, %{call_id: "c-1", status: :completed, summary: "", output: big}},
           at(2)}
        ])

      for {:broadcast, {:event, %{event: {_kind, info}} = stamped}} <- effects do
        refute Map.has_key?(info, :input)
        refute Map.has_key?(info, :output)
        assert :erlang.external_size(stamped) < 4096
      end

      assert [%{verb: "Poller logs"}] =
               for(
                 {:broadcast, {:event, %{event: {:tool_started, info}}}} <- effects,
                 do: info.call
               )

      assert Core.running_step(s) == nil

      detail = Core.call_detail(s, "c-1")
      assert detail.input["command"] == "kubectl -n ns logs deploy/poller"
      assert byte_size(detail.output) == 64 * 1024
      assert detail.truncated?
      assert detail.status == :completed
      assert DateTime.diff(detail.ended_at, detail.started_at) == 60

      s =
        Enum.reduce(2..51, s, fn n, s ->
          {s, _} =
            Core.handle(
              s,
              {:event,
               {:tool_started,
                %{
                  call_id: "c-#{n}",
                  name: "Read",
                  kind: :read,
                  summary: "",
                  input: %{"file_path" => "/a/#{n}.ex"}
                }}, at(3)}
            )

          s
        end)

      assert Core.call_detail(s, "c-1") == nil
      assert Core.call_detail(s, "c-2").input == %{"file_path" => "/a/2.ex"}
      assert Core.call_detail(s, "c-51").status == :running
      assert %{name: "Read", input: %{"file_path" => _}} = Core.running_step(s)
      assert Core.running_call(s, "Read", &(&1["file_path"] == "/a/7.ex")) == "c-7"
      assert Core.running_call(s, "outbox.draft", fn _ -> true end) == nil
    end
  end

  @tag spec: "ontic.runtime.session.req.restart"
  test "restart waits for turn_done and records the real stop before ending" do
    {s, _} =
      Core.handle(running(), {:event, {:text_delta, %{message_id: "a", text: "Done."}}, @t0})

    {s, []} = Core.handle(s, {:command, :restart, at(1)})
    assert s.status == :running
    {s, effects} = Core.handle(s, {:event, {:turn_done, %{stop: :end_turn}}, at(2)})
    assert {s.status, s.end_reason} == {:ended, :restarted}
    assert for({:record, {:turn_ended, t}} <- effects, do: t.stop_reason) == ["end_turn"]
    assert :stop in effects
  end

  @tag spec: "ontic.web.threads.req.harness_select"
  test "a switch waits for the turn and keeps the messages behind it, unless it is taken back" do
    {s, _} =
      Core.handle(running(), {:event, {:text_delta, %{message_id: "a", text: "Done."}}, @t0})

    {s, _} = Core.handle(s, {:message, msg("m-next"), at(1)})
    {s, []} = Core.handle(s, {:command, :switch_after_turn, at(2)})
    done = {:event, {:turn_done, %{stop: :end_turn}}, at(3)}

    {switched, effects} = Core.handle(s, done)
    assert {switched.status, switched.end_reason} == {:ended, :harness_switched}
    assert for({:record, {:turn_ended, t}} <- effects, do: t.stop_reason) == ["end_turn"]
    assert [%{message_id: "m-next"}] = switched.queue

    {s, []} = Core.handle(s, {:command, :keep_harness, at(3)})
    {kept, _} = Core.handle(s, done)
    assert {kept.status, kept.queue} == {:running, []}
  end

  @tag spec: "ontic.runtime.own_servers.switch_live"
  test "own MCP servers switched in a running turn: the turn ends, then a chat starts again" do
    {s, _} = Core.handle(running(), {:message, msg("m-next"), at(1)})
    {s, effects} = Core.handle(s, {:command, {:own_servers, {false, true}}, at(2)})
    assert s.status == :running
    assert inspect(effects) =~ "on from the next turn"
    assert {^s, []} = Core.handle(s, {:command, {:own_servers, {false, true}}, at(2)})
    done = {:event, {:turn_done, %{stop: :end_turn}}, at(3)}

    {switched, _} = Core.handle(s, done)
    assert {switched.status, switched.end_reason} == {:ended, :harness_switched}
    assert switched.end_after_turn == :harness_switched
    assert [%{message_id: "m-next"}] = switched.queue

    {s, effects} = Core.handle(s, {:command, {:own_servers, {false, false}}, at(3)})
    assert inspect(effects) =~ "stay off"
    {kept, _} = Core.handle(s, done)
    assert {kept.status, kept.queue} == {:running, []}
  end

  @tag spec: "ontic.runtime.own_servers.switch_live"
  test "own MCP servers switched on a worker: it reads what waits, then ends as an idle one" do
    s = %{running() | kind: :worker}
    {s, _} = Core.handle(s, {:message, msg("m-next"), at(1)})
    {s, _} = Core.handle(s, {:command, {:own_servers, {false, true}}, at(2)})
    done = {:event, {:turn_done, %{stop: :end_turn}}, at(3)}

    {s, _} = Core.handle(s, done)
    assert {s.status, s.queue} == {:running, []}
    {s, _} = Core.handle(s, done)
    assert {s.status, s.end_reason} == {:ended, :idle}
  end

  @tag spec: "ontic.runtime.session.req.paced_text"
  test "the running ring bounds thought previews with truncation marker and keeps them out of turn checks" do
    input = fn text -> {:event, {:thinking_delta, %{message_id: "a", text: text}}, @t0} end
    {s, _} = run(running(), [input.(String.duplicate("🎈", 20_000)), input.("skip")])
    assert [text] = for(%{event: {:thinking_delta, %{text: text}}} <- Core.ring(s), do: text)

    assert String.valid?(text) and byte_size(text) <= 65_536 + byte_size("\n[thinking truncated]") and
             String.ends_with?(text, "[thinking truncated]")

    {idle, effects} = Core.handle(s, {:event, {:turn_done, %{stop: :end_turn}}, @t0})

    assert [{:turn_checks, %{events: events}}] =
             Enum.filter(effects, &match?({:turn_checks, _}, &1))

    refute Enum.any?(events, &match?(%{event: {:thinking_delta, _}}, &1))
    assert {^idle, []} = Core.handle(idle, input.("late"))
    {s, _} = run(idle, [{:message, msg("m-2"), @t0} | List.duplicate(input.("a"), 2_100)])
    assert Enum.count(Core.ring(s), &match?(%{event: {:thinking_delta, _}}, &1)) == 2_048
  end

  @tag spec: "ontic.runtime.session.req.line_cap"
  test "line_over_cap emits a clear error notice before ending the session" do
    {s, effects} = Core.handle(running(), {:line_over_cap, 33_554_432, at(5)})
    assert ended(s) == {:ended, :error}

    notices =
      for {:broadcast, {:event, %{event: {:notice, info}}}} <- effects, do: info

    assert [%{severity: :error, text: text}] = notices
    assert text =~ "32.0 MB"
    assert text =~ "oversized"
  end

  test "context_exhausted on chat or worker pauses queue and requests async rotation" do
    for kind <- [:chat, :worker] do
      {s, _} = run(running(kind: kind), [{:message, msg("m-queued"), at(1)}])
      {s, effects} = Core.handle(s, {:event, {:turn_done, %{stop: :context_exhausted}}, at(2)})
      assert s.paused?
      assert {:rotate, :context_exhausted} in effects
      refute Enum.any?(effects, &match?({:send, %{message_id: "m-queued"}}, &1))
    end
  end

  test "only :error notices downgrade :end_turn to :turn_error; :info and untagged notices do not" do
    for notice <- [
          {:notice, %{text: "Foreign MCP server loaded."}},
          {:notice, %{text: "FYI mode note", severity: :info}}
        ] do
      {s, _} =
        run(running(), [
          {:event, {:text_delta, %{message_id: "a1", text: "Answer."}}, at(1)},
          {:event, notice, at(2)}
        ])

      {_s, effects} = Core.handle(s, {:event, {:turn_done, %{stop: :end_turn}}, at(3)})
      assert for({:record, {:turn_ended, t}} <- effects, do: t.stop_reason) == ["end_turn"]
    end

    {s, _} =
      run(running(), [
        {:event, {:text_delta, %{message_id: "a1", text: "Answer."}}, at(1)},
        {:event, {:notice, %{text: "Fatal harness error", severity: :error}}, at(2)}
      ])

    {_s, effects} = Core.handle(s, {:event, {:turn_done, %{stop: :end_turn}}, at(3)})
    assert for({:record, {:turn_ended, t}} <- effects, do: t.stop_reason) == ["turn_error"]
  end

  @tag spec: "ontic.runtime.session.req.failed_turn_words"
  test "a turn that failed is recorded with its last error's words, any other with none" do
    words = "Codex ended the turn with an error: no such model."

    ended = fn stop ->
      {s, _} =
        run(running(), [
          {:event, {:notice, %{text: "An earlier error", severity: :error}}, at(1)},
          {:event, {:notice, %{text: words}}, at(2)},
          {:event, {:notice, %{text: "FYI"}}, at(3)}
        ])

      {_s, effects} = Core.handle(s, {:event, {:turn_done, %{stop: stop}}, at(4)})
      [turn] = for {:record, {:turn_ended, turn}} <- effects, do: turn
      {turn.stop_reason, turn.stop_detail}
    end

    assert ended.(:turn_error) == {"turn_error", words}
    assert ended.(:context_exhausted) == {"context_exhausted", words}
    assert ended.(:cancelled) == {"cancelled", nil}
  end

  @tag spec: "ontic.runtime.session.req.failed_turn_words"
  test "a failed turn with no words of its own takes none from the turn before it" do
    failed = {:event, {:turn_done, %{stop: :turn_error}}}
    error = {:notice, %{text: "Codex ended the turn with an error: no such model."}}

    {s, _} =
      run(running(), [
        {:event, error, at(1)},
        Tuple.insert_at(failed, 2, at(2)),
        {:event, error, at(3)},
        {:message, msg("m-next"), at(4)}
      ])

    {_s, effects} = Core.handle(s, Tuple.insert_at(failed, 2, at(5)))
    assert [%{stop_detail: nil}] = for({:record, {:turn_ended, turn}} <- effects, do: turn)
  end

  @tag spec: "ontic.runtime.session.req.kept_plan"
  test "a turn's end records the last list its agent wrote, also when the session ends" do
    steps = &[%{content: "Draw the pier", status: &1}]
    todos = &%{"todos" => [%{"content" => "Draw the pier", "status" => &1}]}

    wrote =
      &{:event, {:tool_started, %{call_id: "c#{&1}", name: "TodoWrite", input: todos.(&2)}},
       at(&1)}

    plan = fn events, ending ->
      {s, _} = run(running(), events)
      {_s, effects} = Core.handle(s, ending)
      [turn] = for {:record, {:turn_ended, turn}} <- effects, do: turn
      turn.plan
    end

    done = {:event, {:turn_done, %{stop: :cancelled}}, at(4)}
    listed = {:event, {:plan, %{steps: steps.(:pending)}}, at(1)}

    assert plan.([listed, wrote.(2, "in_progress")], done) == steps.(:in_progress)
    assert plan.([wrote.(2, "pending"), put_elem(listed, 2, at(3))], done) == steps.(:pending)
    assert plan.([], done) == nil
    assert plan.([listed], {:exit, %{status: 1, reason: :crashed}, at(4)}) == steps.(:pending)
  end

  describe "a turn that ends without an answer" do
    defp stop_of(message, events, stop \\ :end_turn) do
      {s, _} = run(started(), [{:message, message, at(0)} | events])
      {_s, effects} = Core.handle(s, {:event, {:turn_done, %{stop: stop}}, at(5)})
      assert [%{stop_reason: reason}] = for({:record, {:turn_ended, t}} <- effects, do: t)
      reason
    end

    @tag spec: "ontic.runtime.session.req.silent_turn"
    test "with no text and no call it is recorded as that, whatever the harness said" do
      for stop <- [:end_turn, :max_tokens, :refusal] do
        assert stop_of(msg("m-1"), [], stop) == "no_text"
      end

      blank = {:event, {:text_delta, %{message_id: "a", text: " \n"}}, at(1)}
      thought = {:event, {:thinking_delta, %{message_id: "a", text: "Hm."}}, at(1)}
      assert stop_of(msg("m-1"), [blank, thought]) == "no_text"

      for via <- ["kickoff", "recovery"] do
        assert stop_of(Map.merge(msg("m-1"), %{by: :system, via: via}), []) == "no_text"
      end
    end

    @tag spec: "ontic.runtime.session.req.silent_turn"
    test "one with text or a call is done, and so is one that may be silent" do
      said = {:event, {:text_delta, %{message_id: "a", text: "Done."}}, at(1)}

      called =
        {:event, {:tool_started, %{call_id: "c", name: "Read", kind: :read, summary: ""}}, at(1)}

      assert stop_of(msg("m-1"), [said]) == "end_turn"
      assert stop_of(msg("m-1"), [called]) == "end_turn"
      assert stop_of(%{msg("m-1") | text: "/compact"}, []) == "end_turn"
      assert stop_of(Map.merge(msg("m-1"), %{by: :peer, via: "workers.notify"}), []) == "end_turn"
      assert stop_of(Map.merge(msg("m-1"), %{by: :system, via: "deploy"}), []) == "end_turn"
      assert stop_of(msg("m-1"), [{:command, :stop, at(1)}], :cancelled) == "cancelled"
    end
  end

  describe "reliability state machine fixes (#7.6, #7.7, #7.8, #7.9, #7.19, #7.20)" do
    test "#7.6 :stop and :send_now arm :cancel_wait and stop re-arming :hang" do
      for cmd <- [:stop, {:send_now, "m-next"}] do
        {s, _} =
          run(running(limits: %{hang_ms: 2_000, cancel_wait_ms: 1_500}), [
            {:message, msg("m-next"), at(0.5)}
          ])

        {s, effects} = Core.handle(s, {:command, cmd, at(1)})
        assert cancels(effects) == [:cancel]
        assert {:disarm, :hang} in effects
        assert arms(effects, :cancel_wait) == [1_500]
        refute Map.has_key?(s.timers, :hang)

        # Further turn events must not re-arm :hang while cancel is pending.
        {s, delta_effects} =
          Core.handle(
            s,
            {:event, {:text_delta, %{message_id: "a", text: "still talking"}}, at(1.5)}
          )

        assert arms(delta_effects, :hang) == []
        refute Map.has_key?(s.timers, :hang)

        # If the harness ignores cancel, :cancel_wait ends the session as :hung.
        {s, _} = Core.handle(s, {:timer, :cancel_wait, token_of(s, :cancel_wait), at(3)})
        assert ended(s) == {:ended, :hung}
      end
    end

    test "#7.8 an unanswered hand-over expires via :steer_wait and unblocks queued turns" do
      {s, effects} =
        Core.handle(
          running(steers: :turn, limits: %{steer_wait_ms: 500}),
          {:message, msg("m-steer", "redirect"), at(1)}
        )

      assert steered(effects) == ["m-steer"]
      {s, end_effects} = Core.handle(s, {:event, {:turn_done, %{stop: :end_turn}}, at(2)})
      assert s.turn == nil
      assert arms(end_effects, :steer_wait) == [500]
      assert prompts(end_effects) == []

      {s, timeout_effects} =
        Core.handle(s, {:timer, :steer_wait, token_of(s, :steer_wait), at(3)})

      assert s.steering == %{}
      assert prompts(timeout_effects) == ["m-steer"]
    end

    @tag spec: "ontic.runtime.session.req.next_step"
    test "a running turn takes people's and agents' messages once, in order, and never prompts them again" do
      {s, effects} =
        run(running(steers: :turn), [
          {:message, msg("a"), at(1)},
          {:message, msg("sys", "note", :system), at(1)},
          {:message, msg("b", "hi", :peer), at(1)},
          {:event, {:notice, %{text: "still working"}}, at(2)}
        ])

      assert steered(effects) == ["a", "b"]
      assert Enum.map(s.queue, & &1.message_id) == ["a", "sys", "b"]

      {_s, effects} =
        run(s, [
          {:steer_result, "a", true, at(3)},
          {:steer_result, "b", true, at(3)},
          {:event, {:turn_done, %{stop: :end_turn}}, at(4)}
        ])

      assert steered(effects) == []
      assert prompts(effects) == ["sys"]
    end

    @tag spec: "ontic.tools.reply_to_asker"
    test "a turn names the agents whose messages it read, and none it did not" do
      from = &Map.merge(msg(&1, "hi", :peer), %{sender_session_id: &2, via: "messages.send"})
      read = fn s -> Enum.map(s.turn.senders, & &1.session_id) end

      {s, _effects} =
        run(running(steers: :turn), [
          {:message, from.("a", "one"), at(1)},
          {:message, from.("b", "two"), at(1)}
        ])

      assert read.(s) == []

      {s, _effects} =
        run(s, [{:steer_result, "a", true, at(2)}, {:steer_result, "b", false, at(2)}])

      assert read.(s) == ["one"]
    end

    @tag spec: "ontic.runtime.session.req.next_step"
    test "a harness that takes a message only before a step waits for one, and none takes it never" do
      for {steers, taken} <- [step: ["a"], turn: ["a"], nil: []] do
        {s, first} = Core.handle(running(steers: steers), {:message, msg("a"), at(1)})
        if steers != :turn, do: assert(steered(first) == [])
        {_s, second} = Core.handle(s, {:next_step, true, at(2)})
        assert steered(first ++ second) == taken
      end
    end

    @tag spec: "ontic.runtime.session.req.next_step"
    test "nothing is handed over once the last step is written, and the message starts the next turn" do
      {_s, effects} =
        run(running(steers: :step), [
          {:next_step, true, at(1)},
          {:next_step, false, at(2)},
          {:message, msg("a"), at(3)},
          {:event, {:turn_done, %{stop: :end_turn}}, at(4)}
        ])

      assert steered(effects) == []
      assert prompts(effects) == ["a"]
    end

    @tag spec: "ontic.runtime.session.req.next_step"
    test "a command holds the messages behind it, and a refused one starts the next turn" do
      {s, effects} =
        run(running(steers: :turn), [
          {:message, msg("a"), at(1)},
          {:message, msg("c", "/compact"), at(1)},
          {:message, msg("b"), at(1)}
        ])

      assert steered(effects) == ["a"]
      {s, effects} = Core.handle(s, {:steer_result, "a", false, at(2)})
      assert steered(effects) == []
      {_s, effects} = Core.handle(s, {:event, {:turn_done, %{stop: :end_turn}}, at(3)})
      assert prompts(effects) == ["a"]
    end

    @tag spec: "ontic.runtime.session.req.next_step"
    test "nothing more is handed over once the turn is stopped or makes way for a switch" do
      for command <- [:stop, :switch_after_turn] do
        {_s, effects} =
          run(running(steers: :turn), [
            {:command, command, at(1)},
            {:message, msg("a"), at(2)}
          ])

        assert steered(effects) == []
      end
    end

    test "#7.9 handshake_wait_ms gates prompts until :session_started and ends :hung on timeout" do
      {s, effects} =
        Core.handle(Core.new(id: "s1", handshake_wait_ms: 2_000), {:started, @t0})

      assert arms(effects, :handshake_wait) == [2_000]
      {s, msg_effects} = Core.handle(s, {:message, msg("m-1"), @t0})
      assert prompts(msg_effects) == []

      # Ready path: :session_started clears handshake wait and dispatches queued prompt.
      {ready, ready_effects} =
        Core.handle(
          s,
          {:event, {:session_started, %{harness_session_id: "h-1"}}, at(0.5)}
        )

      assert {:disarm, :handshake_wait} in ready_effects
      assert prompts(ready_effects) == ["m-1"]
      assert ready.handshake_wait == :ready

      # Timeout path: :handshake_wait ends session :hung without touching queued prompts.
      {hung, _} =
        Core.handle(s, {:timer, :handshake_wait, token_of(s, :handshake_wait), at(3)})

      assert ended(hung) == {:ended, :hung}
      assert [%{message_id: "m-1"}] = hung.queue
    end
  end
end
