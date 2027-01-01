defmodule OnticWeb.LinkedAnsweredCardsTest do
  # What an agent on annex asked stays where it asked, with its answer, in the thread that this
  # machine shows of it: after a reload, by its link and in the evidence. annex is this machine
  # behind its own peer routes, so both ends run.
  use OnticWeb.ConnCase, async: true

  import Ontic.RuntimeCase, only: [await_event: 2, eventually: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{
    Attention,
    FakeHarness,
    FleetStreamAdapter,
    FleetStub,
    Holds,
    Ledger,
    Repo,
    Runtime
  }

  alias Ontic.{Agents, Instances, ToolsHelpers}
  alias Ontic.Fleet.Remote, as: Fleet
  alias Ontic.Runtime.Gate.Call
  alias OnticWeb.ThreadLive.{RemoteHolds, Thread}

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.linked_answered"
  @path "/instances/annex/chat/triage-pm"

  setup :register_and_log_in_owner

  setup do
    test = self()
    FleetStub.use_stub!(thread_backoff: [20])
    ToolsHelpers.clean_secrets(%{})
    s = ToolsHelpers.seed!()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(test) end)
    link!([:work, :personal])

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      conn = Plug.Conn.put_req_header(conn, "x-ontic-peer", "homebox")

      if String.ends_with?(conn.request_path, "/stream") do
        {owner, ref} = conn.private.req_private.ontic_thread
        passes_on = spawn_link(fn -> pass_on(owner, ref) end)
        conn |> FleetStreamAdapter.wrap(passes_on, 1) |> endpoint()
      else
        endpoint(conn)
      end
    end)

    {:ok, id} = Runtime.start_session(s.pm, kind: :chat)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    await_event(id, {:session_started, _})
    {:ok, s: s, id: id, row: %{agent_id: s.pm.id, session_id: id, project_id: nil, turn: 1}}
  end

  defp link!(domains) do
    FleetStub.write_key!("homebox", "key-for-annex")
    peers = Instances.peers_path()
    entry = %{name: "homebox", ssh_target: "me@homebox", allowed_domains: domains}
    File.write!(peers, Jason.encode!([entry]))
    File.chmod!(peers, 0o600)
  end

  defp endpoint(conn), do: OnticWeb.AgentEndpoint.call(conn, OnticWeb.AgentEndpoint.init([]))

  defp pass_on(owner, ref) do
    receive do
      {:fleet_stream, 1, chunk} -> send(owner, {:remote_thread, ref, {:data, chunk}})
    end

    pass_on(owner, ref)
  end

  defp decision!(row, topic, about \\ nil) do
    {:ok, hold} =
      Holds.open_decision_ask(row, %{
        topic: topic,
        question: "Round each line or only the total?",
        options: [%{"label" => "Only the total"}, %{"label" => "Each line"}],
        about: about
      })

    hold
  end

  defp decide!(hold, choice, note \\ nil) do
    {:ok, _kept} = Holds.answer_decision(hold.id, choice, note)
    {:ok, _sent} = Holds.send_answer(hold.id, DateTime.add(DateTime.utc_now(), 60))
    Repo.reload!(hold)
  end

  # No listener runs in a test, so this says what it says after each commit.
  defp told!(reason) do
    import Ecto.Query, only: [from: 2]

    change =
      Repo.one!(
        from c in Ledger.Change, where: c.reason == ^reason, order_by: [desc: c.id], limit: 1
      )

    notice = Ledger.notice(change.id)
    Phoenix.PubSub.broadcast(Ontic.PubSub, Attention.topic(), {:ledger_changed, notice})
  end

  defp history!(calls) do
    now = DateTime.to_iso8601(DateTime.utc_now())

    FakeHarness.put_env(FakeHarness,
      history: [
        %{message_id: "q1", role: :user, text: "Round the invoices.", tools: [], at: now},
        %{
          message_id: "a1",
          role: :assistant,
          text: "I need a word first.",
          tools: calls,
          at: now
        },
        %{message_id: "a2", role: :assistant, text: "Done as you said.", tools: [], at: now}
      ]
    )
  end

  defp asked(hold),
    do: %{
      call_id: "c-" <> hold.ref,
      name: "mcp__ontic__decisions_ask",
      input: %{"topic" => "Rounding"},
      output: Jason.encode!(%{"hold" => hold.ref})
    }

  defp shows(view, selector, text),
    do:
      assert(
        eventually(fn -> has_element?(view, selector, text) end, 8_000),
        "no #{text} in #{selector}: " <>
          (view
           |> render()
           |> LazyHTML.from_fragment()
           |> LazyHTML.query(selector)
           |> LazyHTML.to_html())
      )

  defp order(view) do
    for id <-
          view
          |> element("#entries")
          |> render()
          |> LazyHTML.from_fragment()
          |> LazyHTML.query("#entries > div")
          |> LazyHTML.attribute("id"),
        do: id
  end

  defp marker(hold), do: "#object-peer-annex--decision-ask-" <> hold.ref

  test "an answered decision stands where it was asked, here and over the link, after a reload",
       %{conn: conn, id: id, row: row} do
    hold = row |> decision!("Rounding") |> decide!("Only the total")
    history!([asked(hold)])
    Runtime.end_session(id)

    {:ok, here, _html} = live(conn, "/chat/triage-pm")
    {:ok, there, _html} = live(conn, @path)
    shows(here, "#entries #decision-ask-" <> hold.ref, "Only the total")
    shows(there, "#entries " <> marker(hold), "Only the total")

    for view <- [here, there] do
      ids = order(view)
      at = &Enum.find_index(ids, fn id -> id == &1 end)
      card = at.("entry-hold-" <> hold.ref)
      assert at.("entry-msg-a1") < card and card < at.("entry-msg-a2")
    end

    # A tap opens it with its outcome, as any other card.
    there |> element(marker(hold) <> "-marker") |> render_click()
    render_hook(there, "open_workbench", %{"id" => "peer-annex--decision-" <> hold.ref})
    shows(there, "#workbench-linked", "Decided: Only the total at")
    refute has_element?(there, "#remote-holds " <> marker(hold))
    refute has_element?(there, "#item-missing")
  end

  @tag spec: "ontic.web.threads.req.linked_refs"
  test "a card that a message names says its answer over the link and opens in its thread there",
       %{conn: conn, id: id, row: row} do
    hold = row |> decision!("Rounding") |> decide!("Only the total")
    now = DateTime.to_iso8601(DateTime.utc_now())

    FakeHarness.put_env(FakeHarness,
      history: [
        %{message_id: "q1", role: :user, text: "Which one?", tools: [], at: now},
        %{message_id: "a1", role: :assistant, text: "See #{hold.ref}.", tools: [], at: now}
      ]
    )

    Runtime.end_session(id)

    {:ok, there, _html} = live(conn, @path)
    link = "#entries a[data-entity=card][href='#{@path}?item=#{hold.ref}']"
    shows(there, link <> " .md-entity-title", "Rounding")
    shows(there, link <> " .md-entity-meta", "#{hold.ref}, Only the total")

    {:ok, opened, _html} = live(conn, "#{@path}?item=#{hold.ref}")
    shows(opened, marker(hold), "Only the total")
  end

  @tag spec: "ontic.web.threads.req.settled_decision"
  test "it shows what was asked and chosen, here and over the link, and opens its picture there",
       %{conn: conn, id: id, row: row} do
    picture = %{"kind" => "image", "id" => "personal-gone", "name" => "plan.png"}

    hold =
      row |> decision!("Rounding", [picture]) |> decide!("Only the total", "From January.")

    history!([asked(hold)])
    Runtime.end_session(id)

    {:ok, here, _html} = live(conn, "/chat/triage-pm")
    {:ok, there, _html} = live(conn, @path)
    shows(there, "#entries " <> marker(hold), "Only the total")
    render_hook(here, "open_workbench", %{"id" => hold.id})
    render_hook(there, "open_workbench", %{"id" => "peer-annex--decision-" <> hold.ref})

    for {view, card} <- [
          {here, "#wb-decision-ask-" <> hold.ref},
          {there, "#wb-object-peer-annex--decision-ask-" <> hold.ref}
        ] do
      shows(view, card <> "-question", "Round each line or only the total?")
      assert has_element?(view, card <> "-options [data-chosen]", "Only the total")
      assert has_element?(view, card <> "-options li:not([data-chosen])", "Each line")
      assert has_element?(view, card <> "-receipt-said", "Your note: From January.")
      refute has_element?(view, card <> "-dismiss")
      refute has_element?(view, card <> "-opt-0")
      refute has_element?(view, card <> " button", "Undo")

      # No list names a settled one any more, so its machine is asked for it.
      view |> element(card <> "-about-0") |> render_click()
      shows(view, "#about-sheet #about-name", "plan.png")
      refute has_element?(view, "#about-answer")
    end
  end

  test "a decision keeps its place while the thread goes on, and says its answer there",
       %{conn: conn, row: row} do
    {:ok, view, _html} = live(conn, @path)
    render_async(view, 5_000)
    hold = decision!(row, "Rounding")
    told!("Asked #{Ontic.Identity.display_name()} to decide: Rounding")
    shows(view, "#entries #{marker(hold)}[data-status=pending]", "Rounding")

    :ok = Runtime.send_message(row.session_id, "m-1", "!reply Meanwhile, the totals.")
    shows(view, "#entries", "Meanwhile, the totals.")
    before = order(view)
    card = "entry-hold-" <> hold.ref
    assert List.last(before) != card

    decide!(hold, "Each line")
    told!("Answered #{hold.ref}")
    shows(view, "#entries " <> marker(hold), "Each line")
    refute has_element?(view, marker(hold) <> "[data-status=pending]")
    assert Enum.find_index(order(view), &(&1 == card)) == Enum.find_index(before, &(&1 == card))
    refute has_element?(view, "#remote-holds " <> marker(hold))
  end

  @tag spec: "ontic.web.threads.req.deep_links"
  test "?item= finds an answered card of an older session, and none of another thread",
       %{conn: conn, s: s, id: id, row: row} do
    Runtime.end_session(id)
    hold = row |> decision!("Rounding") |> decide!("Only the total")
    other = ToolsHelpers.session!(s.chief)

    elsewhere =
      decision!(%{row | agent_id: s.chief.id, session_id: other.id}, "Another thread's")
      |> decide!("Each line")

    {:ok, view, _html} = live(conn, @path <> "?item=" <> hold.ref)
    shows(view, "#remote-holds " <> marker(hold), "Only the total")
    refute has_element?(view, "#item-missing")

    {:ok, view, _html} = live(conn, @path <> "?item=" <> elsewhere.ref)
    shows(view, "#remote-item #item-missing", "This was answered already, or it is gone.")
    refute render(view) =~ "Another thread's"
  end

  @tag spec: "ontic.attention.answer_acts"
  test "a card whose answer did the steps says so over the link, with no path of that machine",
       %{conn: conn, s: s, id: id, row: row} do
    Runtime.end_session(id)
    board = "tickets-#{System.unique_integer([:positive])}"
    :ok = Ontic.Bw.Store.put_for_test(%{path: "/linked-act/#{board}", domain: :work}, [])

    act = %{
      "do" => "link_board",
      "project" => s.triage.id,
      "slug" => board,
      "board" => board,
      "line" => "Ontic links it.",
      "doing" => "Linking it"
    }

    {:ok, hold} =
      Holds.open_decision_ask(row, %{
        topic: "The board",
        question: "Link it?",
        options: [%{"label" => "Link it", "act" => act}, %{"label" => "Leave it"}]
      })

    {:ok, _kept} = Holds.answer_decision(hold.id, "Link it")
    later = DateTime.add(DateTime.utc_now(), 60)
    assert {:error, :acting} = Holds.send_answer(hold.id, later)
    assert {:ok, _sent} = Holds.send_answer(hold.id, later)

    history!([asked(hold)])
    {:ok, here, _html} = live(conn, "/chat/triage-pm")
    {:ok, there, _html} = live(conn, @path)
    shows(there, "#entries " <> marker(hold), "Link it")
    render_hook(here, "open_workbench", %{"id" => hold.id})
    render_hook(there, "open_workbench", %{"id" => "peer-annex--decision-" <> hold.ref})
    did = "#{board} is linked to #{s.triage.name}."
    options = "decision-ask-" <> hold.ref <> "-options [data-chosen]"
    shows(here, "#wb-" <> options, did)
    shows(there, "#wb-object-peer-annex--" <> options, did)
    assert has_element?(here, "#wb-" <> options <> " a", "Open")
    refute has_element?(there, "#wb-object-peer-annex--" <> options <> " a", "Open")
  end

  test "a link for one domain hears nothing of a card of the other", %{s: s, row: row} do
    personal = ToolsHelpers.env_project!()
    ours = row |> decision!("Rounding") |> decide!("Each line")
    theirs = %{row | project_id: personal.id} |> decision!("Private") |> decide!("Each line")
    history!([asked(ours), asked(theirs)])
    thread = Thread.load("triage-pm")

    assert %{"item" => %{"settled" => %{"status" => :approved}}} =
             RemoteHolds.card(thread, ours.ref, :work)

    assert RemoteHolds.card(thread, theirs.ref, nil)
    refute RemoteHolds.card(thread, theirs.ref, :work)
    refute RemoteHolds.card(thread, theirs.ref, :personal)

    # An agent that the link may not name asked it.
    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "private-#{System.unique_integer([:positive])}",
        name: "Private agent",
        kind: :chat,
        project_id: personal.id,
        harness: :claude,
        model: "opus",
        profile: "personal",
        permission: :ask
      })

    hold = decision!(%{row | agent_id: agent.id}, "Whose")
    assert %{"item" => %{"who" => "Another agent"}} = RemoteHolds.card(thread, hold.ref, :work)
    assert s.pm.slug == thread.slug

    link!([:work])
    {:ok, page} = Fleet.get_thread("annex", "triage-pm")
    told = Jason.encode!(page)
    assert told =~ "hold-" <> ours.ref
    refute told =~ "Private"
    refute told =~ "hold-" <> theirs.ref
    assert {:ok, %{"entry" => _}} = Fleet.get_hold("annex", "triage-pm", ours.ref)
    assert {:error, _gone} = Fleet.get_hold("annex", "triage-pm", theirs.ref)
  end

  @tag spec: "ontic.web.threads.req.panel_decisions"
  test "the Decisions tab reads what was answered there, a page at a time", %{
    conn: conn,
    row: row
  } do
    [first | _] = for n <- 1..31, do: row |> decision!("Old #{n}") |> decide!("Each line")
    waits = decision!(row, "The total")

    {:ok, view, _html} = live(conn, @path)
    render_hook(view, "workbench_room", %{"room" => "one"})
    view |> element("#panel-tabs-decisions") |> render_click()
    rows = "#decision-rows > li"
    assert eventually(fn -> has_element?(view, "#{rows}:nth-child(30)", "Old 2") end, 5_000)
    refute has_element?(view, "#decision-rows", waits.ref)
    view |> element("#decisions-more") |> render_click()
    assert eventually(fn -> has_element?(view, "#{rows}:nth-child(31)", "Old 1") end, 5_000)

    view |> element("#{rows}:nth-child(31) button") |> render_click()
    card = ".o-workbench-item:not([hidden]) [id$='decision-ask-#{first.ref}']"
    assert has_element?(view, card, "Round each line or only the total?")
    assert has_element?(view, card, "Each line")
  end

  @tag spec: "ontic.web.threads.req.panel_decisions"
  test "a machine with an older Ontic is not asked for them", %{conn: conn} do
    Ontic.Fleet.Store.update("annex", &put_in(&1.snapshot["protocol_version"], 4))
    {:ok, view, _html} = live(conn, @path)
    render_hook(view, "workbench_room", %{"room" => "one"})
    view |> element("#panel-tabs-decisions") |> render_click()
    assert eventually(fn -> has_element?(view, "#decisions-older", "older Ontic") end, 5_000)
  end

  @tag spec: "ontic.web.threads.req.remote_activity"
  test "the evidence says what a held call came to, here and over the link",
       %{conn: conn, row: row} do
    call = %Call{tool: "Bash", command: "git push -d origin old", tool_use_id: "c-9"}

    {:ok, hold} = Holds.open_tool(row, call, :remote_delete, "digest-9")

    decided = row |> decision!("Rounding") |> decide!("Each line")

    history!([
      %{
        call_id: "c-9",
        name: "Bash",
        input: %{"command" => "git push -d origin old"},
        output: "ok"
      },
      asked(decided)
    ])

    for {act, word} <- [{nil, "Held"}, {:approve, "Allowed"}] do
      if act, do: {:ok, _hold} = Holds.approve(:owner, hold.ref)

      for path <- ["/chat/triage-pm", @path] do
        {:ok, view, _html} = live(conn, path <> "?evidence=run-c-9")
        shows(view, "#evidence-drawer #call-c-9", word)
        shows(view, "#evidence-drawer #call-c-#{decided.ref}", "Answered")
      end
    end
  end
end
