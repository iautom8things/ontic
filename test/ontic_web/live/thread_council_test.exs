defmodule OnticWeb.ThreadCouncilTest do
  # A parent's thread and its council (ontic.web.threads, ontic.web.shell):
  # the live members fold into one rail row with each member's harness
  # mark, the work row's waits draw theirs, and on an ended parent the
  # helper links stay and the council's one message reads as its line. On
  # the fake harness.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [await_event: 2, eventually: 2]

  alias Ontic.{FakeHarness, Repo, Runtime, Tools, ToolsHelpers}
  alias Ontic.Sessions.Session
  alias OnticWeb.ThreadLive.CouncilRoom

  setup :register_and_log_in_owner

  setup do
    owner = self()
    ToolsHelpers.clean_secrets(%{})
    seeded = ToolsHelpers.seed!()
    fake = FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    %{s: seeded, log: fake.log}
  end

  defp council(parent_id, args),
    do: Tools.call(ToolsHelpers.ctx(Repo.get!(Session, parent_id)), "helpers.council", args)

  @tag spec: "ontic.web.threads.req.council_reader"
  test "a pane deduplicates replay deltas, caps pending tails at 256, and detects gaps vs recovery" do
    delta = fn seq, text ->
      %{
        seq: seq,
        at: DateTime.utc_now(),
        event: {:text_delta, %{message_id: "reply", text: text}}
      }
    end

    first = delta.(1, "Try ")
    overlap = delta.(2, "three")
    last = delta.(3, " times.")
    pane = Enum.reduce([overlap, last], %CouncilRoom{}, &CouncilRoom.step/2)
    replayed = CouncilRoom.replay(pane, {:ok, %{ring: [first, overlap]}})
    assert replayed.draft.text == "Try three times."

    events = for n <- 1..300, do: delta.(n, "#{n} ")
    bounded = Enum.reduce(events, %CouncilRoom{}, &CouncilRoom.step/2)
    assert :queue.len(bounded.pending) == 256
    failed = CouncilRoom.replay(bounded, {:exit, :timeout})
    assert failed.incomplete?
    assert failed.draft.text == Enum.map_join(45..300, &"#{&1} ")

    assert CouncilRoom.replay(bounded, {:ok, %{ring: Enum.drop(events, 44)}}).incomplete?
    assert CouncilRoom.replay(bounded, {:ok, %{ring: List.delete_at(events, 20)}}).incomplete?

    recovered = CouncilRoom.replay(bounded, {:ok, %{ring: Enum.take(events, 50)}})
    refute recovered.incomplete?
    assert recovered.draft.text == Enum.map_join(1..300, &"#{&1} ")
  end

  @tag spec: [
         "ontic.web.threads.req.council_reader",
         "ontic.web.shell.req.helper_rows",
         "ontic.web.threads.req.helper_lines"
       ]
  test "a live council folds into one rail row with each member's harness, and each wait draws its own",
       %{conn: conn, s: s} do
    {:ok, pm} = Runtime.start_session(s.pm, kind: :chat)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(pm))
    await_event(pm, {:session_started, _})

    {:ok, %{council_id: cid, members: [a, b]}} =
      council(pm, %{
        "topic" => "the retry plan",
        "brief" => "!hang",
        "members" => [%{"harness" => "claude"}, %{"harness" => "codex"}]
      })

    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    render_async(view, 5_000)
    row = "#thread-row-council-" <> cid

    # The PM's row counts its members, and unfolds to the council.
    refute has_element?(view, row)
    assert has_element?(view, "#tree-count-thread-row-triage-pm[title='2 helpers']", "2")
    view |> element("#tree-fold-thread-row-triage-pm") |> render_click()

    assert has_element?(
             view,
             ~s(#{row}[href="/chat/triage-pm?council=#{cid}"]),
             "Council on the retry plan"
           )

    assert has_element?(view, ~s(#{row} [data-harnesses] svg[data-harness="claude"]))
    assert has_element?(view, ~s(#{row} [data-harnesses] svg[data-harness="codex"]))
    refute has_element?(view, "#thread-row-" <> a.session_id)
    refute has_element?(view, "#thread-row-" <> b.session_id)

    # Each member stands in Lineage, and the thread has no row for one.
    view |> element("#workbench-toggle") |> render_click()
    member = &~s(#lineage-running [data-lineage="helper:#{&1.session_id}"])

    for {seat, harness} <- [{a, "claude"}, {b, "codex"}] do
      mark = ~s(#{member.(seat)} svg[data-harness="#{harness}"])
      assert eventually(fn -> has_element?(view, mark) end, 5_000)
    end

    refute has_element?(view, "#helper-waits")

    view |> element(row) |> render_click()
    assert_patch(view, "/chat/triage-pm?council=#{cid}")
    assert has_element?(view, "#council-room #pane-#{a.session_id}")
    assert has_element?(view, "#council-room #pane-#{b.session_id}")

    render_async(view)

    event = fn seat, payload ->
      Phoenix.PubSub.broadcast(
        Ontic.PubSub,
        Runtime.topic(seat.session_id),
        {:session, seat.session_id,
         {:event, %{seq: 1000, at: DateTime.utc_now(), event: payload}}}
      )
    end

    event.(a, {:text_delta, %{message_id: "draft", text: "Check the retry budget"}})

    event.(
      b,
      {:tool_started, %{call_id: "read", name: "Read", input: %{"file_path" => "retry.ex"}}}
    )

    assert has_element?(view, "#pane-#{a.session_id}", "Check the retry budget")
    refute has_element?(view, "#pane-#{b.session_id}", "Check the retry budget")
    assert has_element?(view, "#pane-#{b.session_id}", "retry.ex")

    for n <- 1..11 do
      tool =
        {:tool_started,
         %{call_id: "step-#{n}", name: "Read", input: %{"file_path" => "step-#{n}.ex"}}}

      send(
        view.pid,
        {:session, a.session_id, {:event, %{seq: 1000 + n, at: DateTime.utc_now(), event: tool}}}
      )
    end

    assert has_element?(view, "#pane-#{a.session_id}", "1 earlier step")
    refute has_element?(view, "#pane-#{a.session_id}", "step-1.ex")
    assert has_element?(view, "#pane-#{a.session_id}", "step-11.ex")

    # A seat that settles nudges the page.
    :ok = Runtime.end_session(a.session_id)

    # The pane hears of it in a message of its own.
    stopped? = fn -> has_element?(view, "#pane-#{a.session_id}", "You stopped it") end
    assert eventually(stopped?, 5_000)
    assert has_element?(view, "#pane-#{b.session_id}", "retry.ex")
    render_patch(view, "/chat/triage-pm")
    refute has_element?(view, "#council-room")

    # Lineage was under the room. The seat that settled has left it.
    assert eventually(fn -> has_element?(view, member.(b)) end, 5_000)
    assert eventually(fn -> not has_element?(view, member.(a)) end, 10_000)
    refute Runtime.topic(b.session_id) in Registry.keys(Ontic.PubSub, view.pid)

    render_patch(view, "/chat/triage-pm?council=#{cid}")
    render_async(view)
    assert eventually(stopped?, 5_000)
    event.(b, {:text_delta, %{message_id: "next", text: "After reopening"}})
    assert has_element?(view, "#pane-#{b.session_id}", "After reopening")
    render_patch(view, "/?council=#{cid}")
    refute has_element?(view, "#council-room")
  end
end
