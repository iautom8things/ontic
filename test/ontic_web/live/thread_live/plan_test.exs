defmodule OnticWeb.ThreadLive.PlanTest do
  # The running turn's plan, from what each program printed for a made-up task
  # (test/fixtures/plans, cut to the lines and fields that carry a plan) to the
  # list the page keeps and the bar it draws.
  use Ontic.DataCase, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.plan_bar"

  import Phoenix.LiveViewTest

  alias Ontic.Harness.{ACP, Antigravity, Claude, Codex, Grok}
  alias Ontic.Runtime.Launch
  alias Ontic.Sessions.Session
  alias OnticWeb.Components.ThreadTrustComponents
  alias OnticWeb.ThreadComponents
  alias OnticWeb.ThreadLive.{Entries, Thread}

  @fixtures Path.expand("../../../fixtures/plans", __DIR__)
  @at ~U[2026-12-30 09:00:00Z]

  defp records(name) do
    @fixtures
    |> Path.join(name <> ".jsonl")
    |> File.stream!()
    |> Enum.map(&Jason.decode!/1)
  end

  # The step states the page holds after each line, one letter a step, repeats left out.
  defp lists(records, harness, state) do
    {after_each, _state} =
      Enum.flat_map_reduce(records, {state, running()}, fn record, {state, page} ->
        {events, _lines, state} = harness.handle_line(Jason.encode!(record), state)
        page = Enum.reduce(events, page, &fold(&2, &1))
        {[letters(page.plan)], {state, page}}
      end)

    Enum.dedup(after_each)
  end

  defp letters(steps),
    do: Enum.map_join(steps, &(&1.status |> Atom.to_string() |> String.first()))

  defp running, do: fold(Entries.new(), {:turn_started, %{turn: 1}})

  defp fold(page, event) do
    {page, _entries} = Entries.step(page, %{seq: page.seq + 1, at: @at, event: event})
    page
  end

  defp claude, do: started(Claude, :claude)

  defp started(harness, name) do
    {_init, state} =
      harness.handshake(%Launch{
        session_id: "0193f1c2-7a4e-7b10-9c3d-5e6f7a8b9c0d",
        harness: name,
        executable: "/shims/#{name}",
        argv: [],
        env: [],
        cwd: "/tmp/ontic-work",
        profile: "work",
        profile_home: "/tmp/#{name}-work",
        permission: :ask,
        mcpd_mounts: []
      })

    state
  end

  defp acp(agent, harness, records) do
    %ACP{
      agent: agent,
      harness: harness,
      acp_id: hd(records)["params"]["sessionId"],
      phase: :ready,
      extra: %{profile: "personal", instructions?: false, system_prompt?: false, yolo?: false}
    }
  end

  defp codex(%{"threadId" => thread, "turnId" => turn}) do
    state = started(Codex, :codex)
    %{state | phase: :ready, thread: thread, turn: %{id: turn}}
  end

  describe "a recorded run" do
    test "of Claude gives each list it wrote" do
      assert lists(records("claude"), Claude, claude()) == ~w(ippp dipp ddip dddi dddd)
    end

    test "of Claude leaves a subagent's own list out" do
      assert lists(records("claude_subagent"), Claude, claude()) == ~w(ip di dd)
    end

    test "of Codex gives each list of the running turn, and none of a turn that is over" do
      records = records("codex")
      first = codex(hd(records)["params"])
      second = codex(List.last(records)["params"])

      assert lists(records, Codex, first) == ~w(ip di dd)
      assert lists(records, Codex, second) == ["", "i", "d"]
      assert lists(records, Codex, %{first | turn: nil}) == [""]
    end

    test "of Codex leaves a subagent's list out" do
      own = codex(%{"threadId" => "parent", "turnId" => "turn"})
      assert lists(records("codex_child"), Codex, own) == [""]
    end

    test "of Grok reads the whole list it sends beside the call that names steps by id" do
      records = records("grok")
      assert lists(records, Grok, acp(Grok, :grok, records)) == ["", "ippp", "dipp", "dddd"]
    end

    test "of Grok leaves a subagent's list out" do
      records = records("grok_subagent")
      assert lists(records, Grok, acp(Grok, :grok, records)) == ~w(ip dd)
    end

    test "of Antigravity gives each list it wrote" do
      records = records("antigravity")

      assert lists(records, Antigravity, acp(Antigravity, :antigravity, records)) ==
               ~w(ippp dipp ddip dddi dddd)
    end

    test "of Antigravity reads a failed and a skipped step, and no plan in its background tasks" do
      records = records("antigravity_manage_task")

      assert lists(records, Antigravity, acp(Antigravity, :antigravity, records)) == ["", "dsf"]
      refute Ontic.Activity.call("manage_task", %{"Action" => "list"}).verb =~ "plan"
    end
  end

  describe "the list of a turn" do
    defp steps(statuses),
      do: for({s, n} <- Enum.with_index(statuses, 1), do: %{content: "Step #{n}", status: s})

    defp wrote(page, input),
      do: fold(page, {:tool_started, %{call_id: "c#{page.seq}", name: "TodoWrite", input: input}})

    test "an empty list clears it, and a call with no list to read leaves it" do
      page = wrote(running(), %{"todos" => [%{"content" => "Draw", "status" => "new word"}]})
      assert page.plan == [%{content: "Draw", status: :pending}]
      assert wrote(page, %{}).plan == page.plan
      assert wrote(page, %{"todos" => "Draw"}).plan == page.plan
      assert wrote(page, %{"todos" => []}).plan == []

      page = fold(page, {:plan, %{steps: steps([:done])}})
      assert fold(page, {:plan, %{steps: []}}).plan == []
    end

    test "it goes with its turn, and a late one does not come back" do
      page = fold(running(), {:plan, %{steps: steps([:in_progress])}})
      over = fold(page, {:turn_done, %{}})
      assert over.plan == []
      assert fold(over, {:plan, %{steps: steps([:done])}}).plan == []
      assert fold(page, {:turn_started, %{turn: 2}}).plan == []
    end

    test "a page that opens during the turn has the list storage and the ring hold" do
      todos = &[%{"content" => "Draw", "status" => &1}]

      call = %{
        call_id: "c1",
        name: "TodoWrite",
        input: %{"todos" => todos.("pending")},
        output: ""
      }

      messages = [
        %{message_id: "u1", role: :user, text: "Draw it", at: @at, tools: []},
        %{message_id: "a1", role: :assistant, text: "", at: @at, tools: [call]},
        %{message_id: "a2", role: :assistant, text: "Next", at: @at, tools: []}
      ]

      ring = [%{seq: 1, at: @at, event: {:text_delta, %{message_id: "a2", text: "Next"}}}]
      {_entries, page} = Entries.reattach(messages, ring, 1)
      assert letters(page.plan) == "p"

      ring = ring ++ [%{seq: 2, at: @at, event: {:plan, %{steps: steps([:done])}}}]
      {_entries, page} = Entries.reattach(messages, ring, 1)
      assert letters(page.plan) == "d"
    end

    test "Grok's own call for it draws no line in the turn's work" do
      page = fold(running(), {:tool_started, %{call_id: "c1", name: "todo_write", input: %{}}})
      assert Entries.visible_calls(Entries.open_run(page)) == []
    end
  end

  describe "a finished turn" do
    @describetag spec: "ontic.web.threads.req.kept_plan"

    test "comes out with its last list, also one that did nothing else, and the next has none" do
      page = fold(running(), {:plan, %{steps: steps([:done, :in_progress])}})
      page = fold(page, {:text_delta, %{message_id: "m1", text: "Half of it"}})

      {page, entries} =
        Entries.step(page, %{seq: page.seq + 1, at: @at, event: {:turn_done, %{}}})

      assert [run] = for(%{type: :run} = run <- entries, do: run)
      assert letters(run.plan) == "di"
      assert Entries.tally(run).plan == run.plan

      page = fold(page, {:turn_started, %{turn: 2}})
      page = fold(page, {:text_delta, %{message_id: "m2", text: "Yes"}})

      {_page, entries} =
        Entries.step(page, %{seq: page.seq + 1, at: @at, event: {:turn_done, %{}}})

      assert [run] = for(%{type: :run} = run <- entries, do: run)
      assert Entries.tally(run) == nil
    end

    test "says how far it got" do
      ended = &(&1 |> steps() |> ThreadTrustComponents.plan_end())
      assert ended.([:done, :done]) == "Plan 2 of 2"
      assert ended.([:done, :skipped]) == "Plan 1 of 2"
      assert ended.([:done, :failed, :done]) == "Plan 2 of 3"
      assert ended.([:done, :done, :in_progress, :pending]) == "Stopped at step 3 of 4"
      assert ended.([:done, :pending]) == "Stopped at step 2 of 2"
      assert ended.([:done, :failed, :pending]) == "Stopped at step 2 of 3"
    end
  end

  describe "the bar" do
    defp bar(statuses) do
      html =
        render_component(&ThreadTrustComponents.plan_bar/1, id: "bar", steps: steps(statuses))

      LazyHTML.from_fragment(html)
    end

    defp line(statuses),
      do: statuses |> bar() |> LazyHTML.query("#bar-toggle") |> LazyHTML.text() |> squish()

    defp squish(text), do: text |> String.split() |> Enum.join(" ")

    test "its one line counts only what is done" do
      assert line([:done, :in_progress, :pending]) == "Step 2 of 3 · Step 2 1/3"
      assert line([:done, :pending]) == "1 of 2 steps done 1/2"
      assert line([:done, :done]) == "Plan complete · 2 of 2 2/2"
      assert line([:done, :failed]) == "1 of 2 done, 1 failed 1/2"
      assert line([:done, :failed, :skipped]) == "1 of 3 done, 1 failed, 1 skipped 1/3"
    end

    test "a failed and a skipped step say so in words, and no plan draws nothing" do
      bar = bar([:done, :failed, :skipped, :pending])

      for {n, said} <- [{0, "Step 1"}, {1, "Step 2 Failed"}, {2, "Step 3 Skipped"}, {3, "Step 4"}],
          do:
            assert(bar |> LazyHTML.query("#bar-step-#{n}") |> LazyHTML.text() |> squish() == said)

      assert [] |> bar() |> LazyHTML.query("#bar") |> Enum.empty?()
    end
  end

  @tag spec: "ontic.runtime.session.req.plan_nudge"
  test "Session info says so when Claude started without its plan tool" do
    info = fn plan_tool ->
      runs = %{harness: :claude, model: "opus", profile: "personal", effort: nil}

      render_component(&ThreadComponents.session_info/1,
        thread: %Thread{
          record: nil,
          version:
            Map.merge(runs, %{
              agent_id: Ecto.UUID.generate(),
              skills: [],
              permission: :ask,
              config: %{}
            }),
          runs: runs
        },
        session: %Session{
          id: Ecto.UUID.generate(),
          harness: :claude,
          model: "opus",
          binary_version: "2.1.400",
          plan_tool: plan_tool,
          started_at: @at,
          status: :idle
        },
        presence: :idle,
        mode: :ask,
        pairs: [],
        watches: []
      )
    end

    assert info.(false) =~ "Claude Code 2.1.400 has no step list on this model"
    for there <- [true, nil], do: refute(info.(there) =~ "session-info-plan")
  end
end
