defmodule Ontic.Runtime.PaceTest do
  # Session.Core's pace on a fake clock: each input carries its time, and
  # a timer fires at the time its arming named, before any later input.
  # Counts, bytes and boundaries only, never wall time.
  use ExUnit.Case, async: true

  @moduletag :runtime

  alias Ontic.{MarkdownBlocks, PacedReply}
  alias Ontic.Runtime.Session.{Core, Pace}

  @t0 ~U[2026-12-07 09:00:00.000Z]

  # The owner's case: a spec file of 31 KB, its own three-backtick fences
  # inside a four-backtick markdown fence.
  @spec_reply_path Path.expand("../../fixtures/pace/spec_file_reply.md", __DIR__)
  @external_resource @spec_reply_path
  @spec_reply File.read!(@spec_reply_path)

  # Prose with what looks like a sentence's end and is none.
  @prose_reply_path Path.expand("../../fixtures/pace/prose_reply.md", __DIR__)
  @external_resource @prose_reply_path
  @prose_reply File.read!(@prose_reply_path)

  defp at(ms), do: DateTime.add(@t0, ms, :millisecond)

  defp running(opts \\ []) do
    s = Core.new(Keyword.merge([id: "s1"], opts))
    {s, _} = Core.handle(s, {:started, @t0})
    msg = %{id: "row-m1", message_id: "m1", by: :owner, text: "Where does the poller stand?"}
    {s, _} = Core.handle(s, {:message, msg, @t0})
    %{s: s, timers: %{}, effects: []}
  end

  defp delta(id, text, ms), do: {:event, {:text_delta, %{message_id: id, text: text}}, at(ms)}
  defp event(event, ms), do: {:event, event, at(ms)}

  # Fires every timer due by the input's time, earliest first, then the input.
  defp feed(clock, input) do
    clock |> run_to(time(input)) |> step(input)
  end

  defp feed_all(clock, inputs), do: Enum.reduce(inputs, clock, &feed(&2, &1))

  defp run_to(clock, now) do
    due =
      clock.timers
      |> Enum.filter(fn {_name, {when_, _token}} -> DateTime.compare(when_, now) != :gt end)
      |> Enum.min_by(fn {_name, {when_, _token}} -> when_ end, DateTime, fn -> nil end)

    case due do
      nil ->
        clock

      {name, {when_, token}} ->
        clock
        |> Map.update!(:timers, &Map.delete(&1, name))
        |> step({:timer, name, token, when_})
        |> run_to(now)
    end
  end

  defp step(clock, input) do
    {s, effects} = Core.handle(clock.s, input)

    timers =
      Enum.reduce(effects, clock.timers, fn
        {:arm, name, ms, token}, acc ->
          Map.put(acc, name, {DateTime.add(time(input), ms, :millisecond), token})

        {:disarm, name}, acc ->
          Map.delete(acc, name)

        _effect, acc ->
          acc
      end)

    %{clock | s: s, timers: timers, effects: clock.effects ++ effects}
  end

  defp time(input), do: elem(input, tuple_size(input) - 1)

  defp stamped(clock), do: for({:broadcast, {:event, e}} <- clock.effects, do: e)

  defp releases(clock, id \\ nil) do
    for %{event: {:text_delta, info}} = e <- stamped(clock), id == nil or info.message_id == id do
      %{seq: e.seq, at: e.at, text: info.text, id: info.message_id}
    end
  end

  defp seq_of(clock, kind),
    do: Enum.find_value(stamped(clock), &(elem(&1.event, 0) == kind && &1.seq))

  defp ms(%DateTime{} = t), do: DateTime.diff(t, @t0, :millisecond)
  defp joined(releases), do: Enum.map_join(releases, & &1.text)

  # Every release but the last ends as a reader would stop: at a line's end or a sentence's.
  # It looks at the text alone, so a change of the pace's own rules cannot hide from it.
  defp cut_short(releases) do
    for %{text: text} <- Enum.drop(releases, -1),
        not Regex.match?(~r/(?:\n|(?:[.!?]|。|！|？)[*)"'`]*\s?)\z/, text),
        do: text
  end

  defp write(program, text) do
    timed = PacedReply.recorded(program, text)
    {_last, end_ms} = List.last(timed)
    clock = running() |> feed_all(for {d, ms} <- timed, do: delta("m1", d, ms))
    done = event({:message_done, %{message_id: "m1", role: :assistant}}, end_ms + 50)
    {clock |> feed(done) |> releases(), end_ms + 50}
  end

  # The owner asked for this twice: text that comes a few words at a time is hard to read.
  # This fails when prose goes out in pieces below a sentence, whatever brought it back.
  @tag spec: "ontic.runtime.session.req.paced_text"
  @tag spec: "ontic.runtime.session.scenario.paced_sentences"
  test "prose never goes out in pieces below a sentence, however a program writes" do
    for program <- PacedReply.programs() do
      {releases, end_ms} = write(program, @prose_reply)
      assert joined(releases) == @prose_reply
      assert cut_short(releases) == [], "#{program} cut a sentence"
      assert length(releases) * 1_000 / end_ms <= 3.5, "#{program} changes the page too often"
    end
  end

  @tag spec: "ontic.runtime.session.req.paced_text"
  @tag spec: "ontic.runtime.session.scenario.paced_sentences"
  test "a pause cuts no sentence in two, and a finished one does not wait for more" do
    clock =
      running()
      |> feed_all([
        delta("m1", "The lock was free. The file was", 0),
        delta("m1", " twice as large.", 1_000)
      ])
      |> run_to(at(6_000))

    assert Enum.map(releases(clock), &{&1.text, ms(&1.at)}) == [
             {"The lock was free. ", 0},
             # Nothing after its mark proves the end, so a short silence does.
             {"The file was twice as large.", 1_700}
           ]
  end

  describe "the bench reply at 240 characters a second" do
    setup do
      timed = PacedReply.timed()
      {_last, end_ms} = List.last(timed)
      clock = running() |> feed_all(for {d, ms} <- timed, do: delta("m1", d, ms))
      done = event({:message_done, %{message_id: "m1", role: :assistant}}, end_ms + 50)
      %{clock: feed(clock, done), timed: timed, end_ms: end_ms + 50}
    end

    @tag spec: "ontic.runtime.session.req.paced_text"
    @tag spec: "ontic.runtime.session.scenario.paced_bench_reply"
    test "goes out by blocks and sentences, whole and in order", %{
      clock: clock,
      timed: timed,
      end_ms: end_ms
    } do
      releases = releases(clock)
      done = seq_of(clock, :message_done)
      text = PacedReply.text()

      # Whole and in order: nothing lost, nothing twice.
      assert joined(releases) == text
      assert Pace.held(clock.s.pace) == 0

      # Still coalesces raw deltas significantly while streaming smoothly.
      assert length(releases) * 3 < length(timed)

      assert cut_short(releases) == []

      # The floor of lines: no two releases under 60 ms apart, but for the done flush.
      for [a, b] <- Enum.chunk_every(releases, 2, 1, :discard), b.seq != done - 1 do
        assert DateTime.diff(b.at, a.at, :millisecond) >= 60, "#{inspect(a)} then #{inspect(b)}"
      end

      [last | _] = Enum.reverse(releases)
      assert last.seq == done - 1 and ms(last.at) == end_ms

      # Releases inside an open fence always end on a newline, and never on a lone title.
      Enum.reduce(Enum.drop(releases, -1), "", fn r, sent ->
        sent = sent <> r.text
        scan = MarkdownBlocks.advance(MarkdownBlocks.new(), sent)

        if scan.fence,
          do: assert(String.ends_with?(sent, "\n"), "mid-line in fence: #{inspect(r.text)}")

        refute Regex.match?(~r/(?:\A|\n)#+ [^\n]*\n*\z/, r.text),
               "a title went out alone: #{inspect(r.text)}"

        sent
      end)
    end
  end

  @tag spec: "ontic.runtime.session.req.paced_text"
  @tag spec: "ontic.runtime.session.scenario.paced_idle_flush"
  test "a long pause after half a sentence lets it out 1.5 s after its last delta" do
    clock =
      running()
      |> feed_all([
        delta("m1", "The poller is healthy.\n\n", 0),
        delta("m1", "The backlog cle", 50),
        delta("m1", "ared at 09:42", 100)
      ])
      |> run_to(at(2_200))

    assert [%{text: "The poller is healthy.\n\n"} = first, second] = releases(clock)
    assert ms(first.at) == 0
    assert second.text == "The backlog cleared at 09:42"
    assert ms(second.at) == 1_600
    assert Pace.held(clock.s.pace) == 0
    refute Map.has_key?(clock.timers, {:pace, "m1"})

    # More of the same paragraph waits 700 ms from the idle release.
    clock = feed_all(clock, [delta("m1", ".\n\nNext.\n\n", 2_300)])
    assert [_, _, %{text: ".\n\nNext.\n\n"}] = releases(clock)
  end

  @tag spec: "ontic.runtime.session.req.paced_text"
  @tag spec: "ontic.runtime.session.scenario.paced_rows_flush"
  test "a row lets out the text before it, and the turn checks read the whole text" do
    tool =
      {:tool_started,
       %{
         call_id: "c1",
         name: "Bash",
         kind: :tool,
         summary: "mix test",
         input: %{"command" => "mix test"}
       }}

    clock =
      running()
      |> feed_all([
        delta("m1", "Running the tests.\n\nThey take a min", 0),
        delta("m1", "ute", 100),
        event(tool, 150),
        delta("m2", "All 41 pass", 300),
        event({:turn_done, %{stop: :end_turn}}, 400)
      ])

    tool_seq = seq_of(clock, :tool_started)
    first = releases(clock, "m1")
    assert joined(first) == "Running the tests.\n\nThey take a minute"
    assert Enum.all?(first, &(&1.seq < tool_seq))

    [checks] = for {:turn_checks, checks} <- clock.effects, do: checks
    texts = for %{event: {:text_delta, info}} <- checks.events, do: info.text
    assert Enum.join(texts) == "Running the tests.\n\nThey take a minuteAll 41 pass"
    assert seq_of(clock, :turn_done) > List.last(releases(clock)).seq
  end

  describe "every end path lets out what is held" do
    @describetag spec: "ontic.runtime.session.req.paced_text"
    @describetag spec: "ontic.runtime.session.scenario.paced_end_paths"

    # Holds half a paragraph, then ends the turn by `input`, or with none
    # lets the hang and cancel timers fire before the idle flush would.
    defp held_then(clock, input) do
      clock =
        feed_all(clock, [delta("m1", "Done.\n\nThe last para", 0), delta("m1", "graph", 40)])

      assert Pace.held(clock.s.pace) > 0
      clock = if input, do: feed(clock, input), else: run_to(clock, at(100))
      assert Pace.held(clock.s.pace) == 0
      assert joined(releases(clock)) == "Done.\n\nThe last paragraph"
      assert [_checks] = for({:turn_checks, c} <- clock.effects, do: c)
      clock
    end

    test "the harness exits" do
      clock = held_then(running(), {:exit, %{status: 137, reason: :crashed}, at(80)})
      assert clock.s.end_reason == :crashed
      assert seq_of(clock, :turn_failed) > List.last(releases(clock)).seq
    end
  end

  @tag spec: "ontic.runtime.session.req.paced_text"
  @tag spec: "ontic.runtime.session.scenario.paced_per_message"
  test "a subagent's held text never holds the parent back, and a long sentence goes by its clauses" do
    child = for i <- 0..29, do: delta("child", "line #{i} of the child, ", 40 + i * 100)

    clock =
      running()
      |> feed_all([
        delta("parent", "Checking the queue.\n\nThe queue holds", 0),
        delta("parent", " 12 records.\n\nAnd the dead", 30) | child
      ])

    assert Enum.map(releases(clock, "parent"), &{&1.text, ms(&1.at)}) == [
             {"Checking the queue.\n\n", 0},
             {"The queue holds 12 records.\n\n", 700},
             {"And the dead", 1_530}
           ]

    # The child wrote no end of a sentence, so its hold let it out: 2 s after its first
    # delta (at 2,040 ms), up to its last comma.
    assert [%{text: child} = out | _] = releases(clock, "child")
    assert ms(out.at) == 2_040
    assert child == Enum.map_join(0..19, &"line #{&1} of the child, ")
    assert Pace.held(clock.s.pace, "child") > 0
  end

  describe "a 31 KB spec file in a markdown fence at 400 characters a second" do
    @describetag spec: "ontic.runtime.session.req.paced_text"
    @describetag spec: "ontic.runtime.session.scenario.paced_long_fence"

    setup do
      timed = PacedReply.timed(@spec_reply, 400)
      {_last, end_ms} = List.last(timed)
      clock = running() |> feed_all(for {d, ms} <- timed, do: delta("m1", d, ms))
      done = event({:message_done, %{message_id: "m1", role: :assistant}}, end_ms + 50)
      clock = feed(clock, done)
      releases = releases(clock)
      sent = Enum.scan(releases, 0, &(&2 + byte_size(&1.text)))
      %{clock: clock, timed: timed, releases: Enum.zip(releases, sent)}
    end

    test "grows by lines from soon after the fence opens, at most every 60 ms", %{
      clock: clock,
      timed: timed,
      releases: releases
    } do
      done = seq_of(clock, :message_done)
      paced = Enum.reject(releases, fn {r, _sent} -> r.seq == done - 1 end)

      assert releases |> Enum.map(&elem(&1, 0)) |> joined() == @spec_reply
      assert Pace.held(clock.s.pace) == 0

      # The first release inside the fence: promptly after its opening line.
      {start, len} = :binary.match(@spec_reply, "````markdown\n")
      opened = arrived(timed, start + len - 1)
      {inside, _sent} = Enum.find(releases, fn {_r, sent} -> sent > start + len end)
      assert ms(inside.at) - opened <= 500

      for [{a, _}, {b, _}] <- Enum.chunk_every(paced, 2, 1, :discard) do
        assert DateTime.diff(b.at, a.at, :millisecond) >= 60, "#{inspect(a)} then #{inspect(b)}"
      end

      # No release ends mid-line inside a fence, and no byte of it waits past 500 ms (250 ms hold + title/line).
      Enum.reduce(paced, 0, fn {r, sent}, before ->
        prefix = binary_part(@spec_reply, 0, sent)
        scan = MarkdownBlocks.advance(MarkdownBlocks.new(), prefix)
        if scan.fence, do: assert(String.ends_with?(prefix, "\n"), "mid-line: #{inspect(r.text)}")
        assert ms(r.at) - arrived(timed, before) <= 500, "held too long: #{inspect(r.text)}"
        sent
      end)

      # It grew: most of the fence went out in releases that end inside it.
      grown = Enum.count(paced, fn {_r, sent} -> sent > start + len end)
      assert grown > 100
    end
  end

  # When the delta carrying byte `at` arrived, in ms.
  defp arrived(timed, at) do
    timed
    |> Enum.reduce_while(0, fn {d, ms}, sent ->
      if sent + byte_size(d) > at, do: {:halt, {:at, ms}}, else: {:cont, sent + byte_size(d)}
    end)
    |> then(fn {:at, ms} -> ms end)
  end

  @tag spec: "ontic.runtime.session.req.paced_text"
  @tag spec: "ontic.runtime.session.scenario.paced_off_turn"
  test "with no turn running, or the pace off, each delta goes out as it came" do
    s = Core.new(id: "s1")
    {s, _} = Core.handle(s, {:started, @t0})
    {s, effects} = Core.handle(s, delta("m1", "half a", 0))
    assert s.turn == nil and Pace.held(s.pace) == 0

    assert [%{event: {:text_delta, %{text: "half a"}}}] =
             for({:broadcast, {:event, e}} <- effects, do: e)

    refute Enum.any?(effects, &match?({:arm, {:pace, _}, _, _}, &1))

    clock =
      running(limits: %{pace: false})
      |> feed_all([delta("m1", "half a", 0), delta("m1", " line", 10)])

    assert Enum.map(releases(clock), & &1.text) == ["half a", " line"]
  end
end
