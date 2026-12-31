defmodule OnticWeb.ThreadCouncilTest do
  # A parent's thread and its council (ontic.web.threads, ontic.web.shell):
  # the live members fold into one rail row with each member's harness
  # mark, the work row's waits draw theirs, and on an ended parent the
  # helper links stay and the council's one message reads as its line. On
  # the fake harness.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [await_event: 2, eventually: 1, eventually: 2]

  alias Ontic.{FakeHarness, FleetStub, Repo, Runtime, Tools, ToolsHelpers}
  alias Ontic.Helpers.Away
  alias Ontic.Sessions.Session
  alias OnticWeb.ThreadLive.{Council, CouncilRoom, Thread}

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

  # What the conversation `parent_id` asked on the machine annex.
  defp away!(parent_id, fields) do
    base = %{
      id: Ecto.UUID.generate(),
      instance: "annex",
      session_id: Ecto.UUID.generate(),
      parent_session_id: parent_id,
      domain: Repo.get!(Session, parent_id).domain,
      status: :running,
      label: "Claude Opus",
      harness: "claude"
    }

    Repo.insert!(struct!(Away, Map.merge(base, fields)))
  end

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

    assert has_element?(view, ~s(#waiting-#{a.session_id} svg[data-harness="claude"]))
    assert has_element?(view, ~s(#waiting-#{b.session_id} svg[data-harness="codex"]))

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

    # A seat that settles nudges the page, and its wait leaves.
    :ok = Runtime.end_session(a.session_id)
    assert eventually(fn -> not has_element?(view, "#waiting-" <> a.session_id) end, 5_000)
    assert has_element?(view, "#waiting-" <> b.session_id)
    assert has_element?(view, "#pane-#{a.session_id}", "You stopped it")
    assert has_element?(view, "#pane-#{b.session_id}", "retry.ex")
    render_patch(view, "/chat/triage-pm")
    refute has_element?(view, "#council-room")
    refute Runtime.topic(b.session_id) in Registry.keys(Ontic.PubSub, view.pid)

    render_patch(view, "/chat/triage-pm?council=#{cid}")
    render_async(view)
    assert has_element?(view, "#pane-#{a.session_id}", "You stopped it")
    event.(b, {:text_delta, %{message_id: "next", text: "After reopening"}})
    assert has_element?(view, "#pane-#{b.session_id}", "After reopening")
    render_patch(view, "/?council=#{cid}")
    refute has_element?(view, "#council-room")
  end

  @tag spec: [
         "ontic.web.threads.req.council_card",
         "ontic.web.threads.req.council_reader",
         "ontic.web.threads.req.helper_lines"
       ]
  test "helpers and council members on another machine show with it and open there", %{
    conn: conn,
    s: s
  } do
    {:ok, pm} = Runtime.start_session(s.pm, kind: :chat)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(pm))
    await_event(pm, {:session_started, _})

    {:ok, %{council_id: cid, members: [here, _]}} =
      council(pm, %{
        "topic" => "the retry plan",
        "brief" => "!hang",
        "members" => [%{"harness" => "claude"}, %{"harness" => "codex"}]
      })

    lone = away!(pm, %{})

    seat =
      away!(pm, %{
        council_id: cid,
        council_topic: "the retry plan",
        council_role: "Judge",
        council_position: 2,
        council_outcome: :running
      })

    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    render_async(view, 5_000)
    there = "/instances/annex/chat/" <> lone.session_id
    waits = "#waiting-" <> lone.session_id
    assert has_element?(view, ~s(#{waits}[href="#{there}"]), "Claude Opus on annex")

    # The list of what runs has it with a way there and a Stop.
    render_hook(view, "inspect_tab", %{"tab" => "work"})
    row = "#insp-helper-" <> lone.session_id
    assert has_element?(view, ~s(#{row} a[href="#{there}"]), "Open thread")
    assert has_element?(view, "#insp-helper-stop-" <> lone.session_id, "Stop")

    # Its answer takes the wait off the open page.
    :ok = Away.heard("annex", Away.message_id(lone.id))
    assert eventually(fn -> not has_element?(view, waits) end)

    # The council's room has the member elsewhere beside those here.
    render_patch(view, "/chat/triage-pm?council=#{cid}")
    render_async(view)
    pane = "#pane-" <> seat.session_id
    assert has_element?(view, "#pane-" <> here.session_id)
    assert has_element?(view, pane, "Claude Opus on annex")
    assert has_element?(view, pane, "Working")
    assert has_element?(view, ~s(#{pane} a[href="/instances/annex/chat/#{seat.session_id}"]))

    :ok = Ontic.Helpers.finish_council_member(cid, seat.id, {:answered, "Retry **twice**."})
    assert eventually(fn -> has_element?(view, "#{pane} strong", "twice") end, 5_000)
  end

  @tag spec: "ontic.web.threads.req.stop_what_it_started"
  test "a helper on another machine is stopped there, once, and stays when that machine refuses",
       %{
         conn: conn,
         s: s
       } do
    test = self()
    {:ok, pm} = Runtime.start_session(s.pm, kind: :chat)
    [one, two] = for _n <- 1..2, do: away!(pm, %{})
    end_of = &"/peer/v1/operator/threads/#{&1.session_id}/end"
    refused = end_of.(two)

    FleetStub.use_stub!()

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      send(test, {:posted, conn.request_path})

      if conn.request_path == refused,
        do: conn |> Plug.Conn.put_status(422) |> Req.Test.json(%{"error" => "Not from there."}),
        else: Req.Test.json(conn, %{"outcome" => "ended"})
    end)

    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    render_async(view, 5_000)
    render_hook(view, "inspect_tab", %{"tab" => "work"})
    view |> element("#insp-helpers-stop") |> render_click()
    render_click(view, "stop_helper", %{"id" => one.session_id})
    render_async(view, 5_000)

    ended = end_of.(one)
    assert_receive {:posted, ^ended}
    assert_receive {:posted, ^refused}
    refute_receive {:posted, ^ended}, 50

    # One waits for its end. The other says why it still runs, and can be stopped again.
    assert has_element?(view, "#insp-helper-stop-#{one.session_id}[disabled]", "Stopping")
    assert has_element?(view, "#insp-helper-kept-" <> two.session_id, "Not from there.")
    refute has_element?(view, "#insp-helper-stop-#{two.session_id}[disabled]")

    # What its machine tells of the end takes it off, and the other keeps what it says.
    :ok = Away.heard("annex", Away.message_id(one.id))
    assert eventually(fn -> not has_element?(view, "#insp-helper-" <> one.session_id) end)
    assert has_element?(view, "#insp-helper-kept-" <> two.session_id)
  end

  @tag spec: ["ontic.web.threads.req.council_card", "ontic.helpers.council_elsewhere"]
  test "a seat elsewhere says why it ended, and a link for one domain hears of no machine", %{
    s: s
  } do
    asker = ToolsHelpers.session!(s.pm, %{status: :idle, domain: :work})
    cid = Ecto.UUID.generate()
    seat = %{council_id: cid, council_topic: "the retry plan", council_outcome: :ended}

    for {why, position} <- [
          {"annex refused it", 0},
          {Ontic.Helpers.why(:ended_by_owner), 1}
        ],
        do: away!(asker.id, Map.merge(seat, %{why: why, council_position: position}))

    thread = Thread.load("triage-pm")
    members = &for(m <- Council.members(thread, cid, &1), do: {m.why, m.failure != nil})
    stopped = {"You stopped it before it answered.", false}

    assert members.(nil) == [{"Annex refused it.", true}, stopped]
    assert members.(:work) == [{"It ended without an answer.", true}, stopped]
  end
end
