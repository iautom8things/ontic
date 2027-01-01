defmodule OnticWeb.ThreadRenderBudgetTest do
  # Core non-regression checks for thread render cost: opening a windowed
  # thread and streaming a reply, unchanged ledger notices inserting nothing,
  # and paced reply release/follow budgeting (ontic.web.threads.req.thread_cost).
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [await_event: 2, await_status: 2, eventually: 2]

  alias Ontic.{FakeHarness, Ontology, PacedReply, Runtime}
  alias Ontic.Runtime.Gate
  alias OnticWeb.{ThreadCost, UxqTurn}
  alias OnticWeb.ThreadLive.Thread

  @ceilings %{
    open: %{
      inserts: %{you: 10, agent: 30, run: 10, day: 1},
      markdown_calls: 30,
      markdown_bytes: 28_000,
      renders: 2,
      handle_params: 1
    },
    reply: %{
      inserts: %{agent: 5, run: 1, day: 1},
      markdown_calls: 5,
      markdown_bytes: 8_000,
      renders: 9
    }
  }

  @view "OnticWeb.ThreadLive"

  setup :register_and_log_in_owner

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    seeded = Ontic.ToolsHelpers.seed!()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    %{s: seeded}
  end

  @tag spec: [
         "ontic.web.threads.req.window_history",
         "ontic.web.threads.req.thread_cost",
         "ontic.web.threads.scenario.render_budget"
       ]
  test "opening 20 stored turns and streaming a 30-delta reply stay within the budget", %{
    conn: conn,
    s: s
  } do
    stored = ThreadCost.turns(20)
    FakeHarness.put_env(FakeHarness, history: stored)
    {:ok, id} = Runtime.start_session(s.pm, kind: :chat, limits: %{pace: true})
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    await_event(id, {:session_started, _})
    ThreadCost.attach()

    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    render_async(view, 5_000)
    open = measured(ThreadCost.take(view.pid))
    %{runs: runs, run_of: run_of, seen: seen} = :sys.get_state(view.pid).socket.assigns
    assert map_size(runs) == 10
    assert map_size(run_of) == 140
    assert MapSet.size(seen) == 50

    :ok = Runtime.send_message(id, "m-budget", "!replay #{ThreadCost.reply!(30, "m-reply")}")
    await_event(id, {:turn_done, _})
    await_status(id, :idle)
    assert eventually(fn -> :sys.get_state(view.pid).socket.assigns.status == :idle end, 5_000)
    reply = measured(ThreadCost.take(view.pid))

    texts = for %{role: :assistant, text: text} <- ThreadCost.turns(10), text != "", do: text
    assert open.inserts[:you] == 10
    assert open.inserts[:agent] >= length(texts)
    assert open.markdown_bytes >= texts |> Enum.map(&byte_size/1) |> Enum.sum()
    assert open.handle_params == 1 and open.renders >= 1
    assert reply.inserts[:agent] >= 1
    assert reply.markdown_bytes >= byte_size(UxqTurn.reply())

    assert over(open, @ceilings.open) == [], "open: #{inspect(open)}"
    assert over(reply, @ceilings.reply) == [], "reply: #{inspect(reply)}"
  end

  @tag spec: [
         "ontic.web.threads.req.chips_follow_facts",
         "ontic.web.threads.req.thread_cost",
         "ontic.web.threads.scenario.unchanged_notice_budget",
         "ontic.web.threads.req.ticket_chips",
         "ontic.web.threads.scenario.ticket_board_warms",
         "ontic.web.threads.req.part_budget",
         "ontic.web.threads.req.council_budget"
       ]
  test "ledger notices insert nothing when the thread's entries did not change", %{
    conn: conn,
    s: s
  } do
    {:ok, %{fact: fact}} =
      Ontology.assert({:system, :fixture}, %{
        subject_id: s.triage.node_id,
        predicate: "note",
        value: "The poller runs every 60 seconds",
        project_id: s.triage.id
      })

    {:ok, id} = Runtime.start_session(s.pm, kind: :chat)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    await_event(id, {:session_started, _})

    {:ask, hold} =
      Gate.ask(
        %{
          tool: "Bash",
          input: %{"command" => "mix test"},
          tool_use_id: "call-req-1",
          request_id: "req-1"
        },
        %{session_id: id, cwd: Thread.session(id).cwd}
      )

    :ok = Runtime.send_message(id, "m-unchanged", "!reply See [[#{fact.ref}]]\n!approval Bash")
    await_event(id, {:approval_requested, _})

    ThreadCost.attach()
    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    render_async(view, 5_000)
    assert has_element?(view, "#entries a[data-chip][href='/projects/triage?fact=#{fact.ref}']")
    assert has_element?(view, "#entries #ask-#{hold.ref}[data-status=pending]")
    assert has_element?(view, "#thread-top", "Waiting on you")
    _ = ThreadCost.take(view.pid)

    for table <- ~w(attention_acks facts holds) do
      send(view.pid, {:ledger_changed, %{tables: [table]}})
      _ = :sys.get_state(view.pid)

      assert ThreadCost.take(view.pid).inserts == %{}, "inserts for unchanged #{table}"
    end
  end

  @tag spec: [
         "ontic.web.threads.req.paced_page",
         "ontic.web.threads.scenario.paced_reply_budget",
         "ontic.web.threads.scenario.reattach_without_fade",
         "ontic.web.threads.scenario.streamed_keeps_fade",
         "ontic.web.threads.scenario.follow_once_per_turn",
         "ontic.web.threads.scenario.follow_without_turn_started"
       ]
  test "a paced reply inserts one agent entry per release and thread:follow fires once per turn",
       %{conn: conn, s: s} do
    # The reply ends with "Tell me if", and no question to the agent may add a turn here.
    nothing = fn _pick, _system, _input -> {:ok, %{text: ~s({"answer": "no"}), usage: %{}}} end
    Ontic.TestEnv.put(Ontic.House, enabled: true, runner: nothing)

    {:ok, id} =
      Runtime.start_session(s.pm, kind: :chat, limits: %{pace: true, pace_idle_ms: 1_500})

    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    await_event(id, {:session_started, _})

    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    render_async(view)
    ThreadCost.attach()
    text = PacedReply.text()

    :ok = Runtime.send_message(id, "m-paced", "!replay #{PacedReply.replay!(text, "m-paced")}")
    await_event(id, {:turn_done, _})
    assert eventually(fn -> :sys.get_state(view.pid).socket.assigns.status == :idle end, 5_000)
    cost = ThreadCost.take(view.pid)

    releases = releases("m-paced")
    assert Enum.join(releases) == text
    assert cost.inserts[:agent] <= length(releases) + 2
    assert cost.inserts[:run] == 1
    assert Map.take(cost.inserts, [:you, :day]) == %{}
    assert has_element?(view, "#msg-m-paced-text[data-streaming]")
    assert has_element?(view, "article#msg-m-paced > #msg-m-paced-head + #msg-m-paced-text")

    :ok =
      Runtime.send_message(
        id,
        "m-t1",
        "!reply Looking.\n!tool Bash mix test\n!tool Read lib/poller.ex"
      )

    await_event(id, {:turn_done, _})
    assert_push_event(view, "thread:follow", %{}, 5_000)
    refute_push_event(view, "thread:follow", %{}, 200)
  end

  defp releases(mid) do
    receive do
      {:session, _id, {:event, %{event: {:text_delta, %{message_id: ^mid, text: text}}}}} ->
        [text | releases(mid)]
    after
      0 -> []
    end
  end

  defp measured(cost) do
    %{
      inserts: cost.inserts,
      markdown_calls: cost.markdown.calls,
      markdown_bytes: cost.markdown.bytes,
      renders: Map.get(cost.renders, @view, 0),
      handle_params: Map.get(cost.handle_params, @view, 0),
      ms: cost.ms
    }
  end

  defp over(cost, ceilings) do
    inserts =
      for {type, n} <- cost.inserts,
          ceiling = Map.get(ceilings.inserts, type, 0),
          n > ceiling,
          do: {{:inserts, type}, n, ceiling}

    rest =
      for {key, ceiling} <- Map.delete(ceilings, :inserts),
          Map.fetch!(cost, key) > ceiling,
          do: {key, Map.fetch!(cost, key), ceiling}

    inserts ++ rest
  end
end
