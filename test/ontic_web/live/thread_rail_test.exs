defmodule OnticWeb.ThreadRailTest do
  # The turn spine and the turn index (ontic.web.threads.req.turn_spine,
  # ontic.web.threads.req.turn_jump). The browser builds the ticks and rows
  # from the page the server sent, so these tests hold what the server sends
  # and what the hook may read; the browser proof covers the rest.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [await_event: 2, env_pm!: 0, env_slug: 0, eventually: 2]

  alias Ontic.{Agents, FakeHarness, Helpers, Repo, Runtime, Stamp, ToolsHelpers}
  alias Ontic.Harness.History.Claude, as: History
  alias Ontic.Sessions.Session
  alias OnticWeb.HookSource
  alias OnticWeb.ThreadLive.{Remote, Thread}

  setup :register_and_log_in_owner

  setup do
    owner = self()
    ToolsHelpers.clean_secrets(%{})
    ToolsHelpers.seed!()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    :ok
  end

  @tag spec: ["ontic.web.threads.req.turn_spine", "ontic.web.threads.req.turn_jump"]
  test "live helper and council outcomes appear once even after inbox delivery", %{conn: conn} do
    %{agent: agent} = env_pm!()
    {:ok, pm} = Runtime.start_session(agent, kind: :chat)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(pm))
    await_event(pm, {:session_started, _})
    {:ok, view, _} = live(conn, ~p"/chat/#{env_slug()}")
    render_async(view, 5_000)

    id = Ecto.UUID.generate()
    {answer, line} = Helpers.words("Reviewer", id, {:answered, "Private answer"})
    info = %{helper_id: id, outcome: :answered, line: line}
    send(view.pid, {:session, pm, {:helper, info}})
    assert has_element?(view, "#entries [data-helper=answered]")
    refute has_element?(view, "#entries [data-helper=council]")

    for text <- [helper_message(id, answer), council_message()] do
      row = %{message_id: Ecto.UUID.generate(), text: text}
      send(view.pid, {:session, pm, {:inbox_delivered, row}})
    end

    assert_outcomes(view)
  end

  defp helper_message(id, answer),
    do:
      "[Ontic: Reviewer, session #{id}, sent this with helpers.answer. Not from Owner.]\n\n#{answer}"

  defp council_message do
    "[Ontic: Council of Reviewer, Scout, sent this with helpers.council. Not from Owner.]\n\n" <>
      "Council on the plan: 2 of 2 answered.\n\nPrivate answer"
  end

  defp assert_outcomes(view) do
    doc = LazyHTML.from_fragment(render(view))
    outcomes = LazyHTML.query(doc, "#entries > * > [data-entry=system][data-helper]")
    assert LazyHTML.attribute(outcomes, "data-author") == ["Helper", "Council"]

    assert LazyHTML.attribute(outcomes, "data-preview") == [
             "Reviewer answered.",
             "the plan: 2 of 2 answered."
           ]

    assert Enum.count(LazyHTML.query(outcomes, "[data-who] [data-mark]")) == 2
    assert [helper, council] = LazyHTML.attribute(outcomes, "data-stamp")
    assert helper != "" and council != ""
    refute has_element?(view, "#entries [data-entry=sent]")
  end

  @tag spec: [
         "ontic.web.threads.req.turn_spine",
         "ontic.web.threads.req.turn_jump",
         "ontic.web.threads.scenario.turn_spine_marks"
       ]
  test "a thread sends the spine, jump index proto, and stamped landmarks, while unknown threads send none",
       %{conn: conn} do
    FakeHarness.put_env(Ontic.Harness, modules: %{})
    %{agent: agent} = env_pm!()

    {hsid, pointer} =
      jsonl!([
        prompt("First question", "2026-12-09T17:01:00Z"),
        said("msg_1", "First answer.", "2026-12-09T17:01:10Z"),
        prompt("Second question", "2026-12-09T17:31:00Z"),
        said("msg_2", "Second answer.", "2026-12-09T17:31:10Z")
      ])

    first =
      row!(agent, %{
        harness_session_id: hsid,
        pointer: pointer,
        started_at: ~U[2026-12-09 17:00:00.000000Z],
        ended_at: ~U[2026-12-09 17:10:00.000000Z]
      })

    row!(agent, %{
      effort: :high,
      harness_session_id: hsid,
      pointer: pointer,
      parent_session_id: first.id,
      started_at: ~U[2026-12-09 17:30:00.000000Z],
      ended_at: ~U[2026-12-09 17:40:00.000000Z]
    })

    {:ok, view, _html} = live(conn, ~p"/chat/#{env_slug()}")
    assert eventually(fn -> has_element?(view, "#entries [data-entry=you]") end, 5_000)
    doc = view |> render() |> LazyHTML.from_fragment()

    assert has_element?(
             view,
             "#thread > #thread-rail[phx-hook$='ThreadRail'][phx-update=ignore][class*=layer-sticky]"
           )

    # The marks are for the pointer. The number above them is a button for everybody.
    for part <- ~w(track marks roll),
        do: assert(has_element?(view, "#thread-rail [data-#{part}][aria-hidden=true]"))

    assert has_element?(view, "#thread-rail button[data-earlier-turns]")
    assert has_element?(view, "#thread-rail [data-rail-wait][hidden][aria-hidden=true]")
    assert has_element?(view, "#thread-body[data-earlier-turns='0']")

    assert has_element?(view, "#thread-rail [data-rail][hidden] [data-track]")
    assert has_element?(view, "#rail-reveal[phx-hook$='Reveal'][data-on='rail:reveal']")
    assert doc |> LazyHTML.query("#turn-index-toggle") |> Enum.count() == 1

    assert has_element?(
             view,
             "#page-overlays #turn-index[phx-hook$='Overlay'][data-state=closed][data-trigger='#turn-index-toggle'][data-anchor='#thread-more-toggle']"
           )

    assert has_element?(view, "#turn-index-rows[phx-update=ignore]")
    assert doc |> LazyHTML.query("#turn-index-rows > *") |> Enum.count() == 0
    assert has_element?(view, "template#turn-index-proto")

    stamps =
      doc
      |> LazyHTML.query("#entries [data-entry=you][data-stamp]")
      |> LazyHTML.attribute("data-stamp")

    assert Stamp.stamp(~U[2026-12-09 17:01:00Z]) in stamps
    assert Stamp.stamp(~U[2026-12-09 17:31:00Z]) in stamps
    assert has_element?(view, "#entries [data-entry=you] [data-bubble]", "Second question")

    assert has_element?(
             view,
             "#entries [data-entry=switch-divider][data-harness=claude][data-stamp='#{Stamp.stamp(~U[2026-12-09 17:30:00.000000Z])}']"
           )

    {:ok, missing, _html} = live(conn, ~p"/chat/no-such-thread")
    assert has_element?(missing, "#thread-unknown")
    refute has_element?(missing, "#thread-rail")
    refute has_element?(missing, "#turn-index-toggle")
    refute has_element?(missing, "#turn-index")
  end

  @tag spec: [
         "ontic.web.threads.req.turn_spine",
         "ontic.web.threads.req.turn_jump",
         "ontic.web.threads.req.typing_off_layout",
         "ontic.web.threads.scenario.turn_spine_reads_no_layout_while_typing"
       ]
  test "the hook reads layout only on scroll, resize or hover, and app.css draws spine ticks on look tokens" do
    hook = HookSource.read!("lib/ontic_web/components/thread_components.ex", ".ThreadRail")

    refute hook =~ "IntersectionObserver"
    refute hook =~ "subtree:"
    assert hook =~ "observe(this.entries, {childList: true})"
    assert hook =~ "observe(this.body, {childList: true, attributes: true"

    assert hook =~
             ~s(attributeFilter: ["data-earlier-turns", "data-earlier-agent-turns", "data-loading"])

    assert hook =~ ~s(attributeFilter: ["data-status"])
    refute hook =~ ~r/"(input|keydown|keyup|beforeinput|compositionend)"/

    assert hook =~ ~s([this.main, "scroll", this.queue])
    assert hook =~ "{passive: true}"
    assert hook =~ "requestAnimationFrame(() => { this.frame = null; this.sync() })"

    readers =
      for {name, body} <- methods(hook),
          body =~
            ~r/getBoundingClientRect|getComputedStyle|offset(Top|Height)|scroll(Top|Height)|clientHeight/,
          do: name

    assert Enum.sort(readers) == ~w(apart fill measure showCurrent sync)
    assert hook =~ ~r/ontic:reveal.*phx:rail:reveal/s

    css = File.read!("assets/css/app.css")
    [_, spine] = String.split(css, ".o-rail {", parts: 2)

    for token <- ~w(--o-icon --o-ink --o-turn-ink --o-harness-claude --o-harness-codex
                    --o-harness-antigravity --o-harness-grok --o-dur-quick) do
      assert spine =~ "var(#{token})", "the spine reads #{token}"
    end

    assert spine =~ "@media (hover: none)"
  end

  @tag spec: "ontic.web.threads.req.turn_spine"
  test "the turns a page lacks count apart, the owner's and those of agents, in one count" do
    %{agent: agent} = env_pm!()

    [older, first, second] =
      for _ <- 1..3, do: row!(agent, %{started_at: ~U[2026-12-09 17:00:00.000000Z]})

    turns = [
      {older, ~w(owner peer owner)a, 0},
      {first, ~w(owner peer system owner agent)a, 10},
      {second, ~w(peer owner owner)a, 20}
    ]

    for {session, by, from} <- turns, {by, n} <- Enum.with_index(by, 1) do
      Repo.insert!(%Ontic.Sessions.Turn{
        session_id: session.id,
        seq: n,
        by: by,
        started_at: DateTime.add(~U[2026-12-09 17:00:00.000000Z], from + n, :minute)
      })
    end

    chain = [second.id, first.id]
    # A turn the agent began itself stores no prompt, so it takes no place.
    assert Thread.earlier_turns(chain, 5, []) == {2, 2}
    assert Thread.earlier_turns(chain, 6, []) == {3, 2}
    assert Thread.earlier_turns(chain, 6, [older.id]) == {5, 3}
    assert Thread.earlier_turns(chain, 0, [older.id]) == {2, 1}
    assert Thread.earlier_turns(chain, 0, []) == {0, 0}
    # Ontic has no turns of a conversation it did not run.
    assert Thread.earlier_turns([Ecto.UUID.generate()], 7, []) == {7, 0}
  end

  @tag spec: ["ontic.web.threads.req.turn_spine", "ontic.web.threads.req.message_reference"]
  test "a thread that took over from a session counts each of its turns once", %{conn: conn} do
    FakeHarness.put_env(Ontic.Harness, modules: %{})
    %{agent: agent} = env_pm!()

    [_first, second] =
      for {hour, turns, from} <- [{15, 3, nil}, {16, 14, :first}], reduce: [] do
        made ->
          time = fn n -> DateTime.new!(~D[2026-12-09], Time.new!(hour, n, 0, {0, 6})) end
          at = &DateTime.to_iso8601(time.(&1))

          {hsid, pointer} =
            1..turns
            |> Enum.flat_map(
              &[prompt("Ask #{hour}-#{&1}", at.(&1)), said("m#{hour}-#{&1}", "Yes.", at.(&1))]
            )
            |> jsonl!()

          session =
            row!(agent, %{
              harness_session_id: hsid,
              pointer: pointer,
              started_at: time.(0),
              handoff_from_id: from && hd(made).id
            })

          for n <- 1..turns do
            Repo.insert!(%Ontic.Sessions.Turn{
              session_id: session.id,
              seq: n,
              by: :owner,
              started_at: time.(n)
            })
          end

          made ++ [session]
      end

    assert Thread.store_chain(second) == [second.id]

    # The page holds the newest ten of 17.
    {:ok, view, _html} = live(conn, ~p"/chat/#{env_slug()}?turn=2&session=#{second.id}")

    assert eventually(
             fn -> has_element?(view, "#entries [data-entry=you]", "Ask 16-2") end,
             5_000
           )

    refute has_element?(view, "#thread-body[data-earlier-turns='7']")

    {:ok, view, _html} = live(conn, ~p"/chat/#{env_slug()}")
    assert eventually(fn -> has_element?(view, "#thread-body[data-earlier-turns='7']") end, 5_000)
    render_hook(view, "go_to_turn", %{"n" => 3})

    assert eventually(
             fn -> has_element?(view, "#entries [data-entry=you]", "Ask 16-2") end,
             5_000
           )

    # One of the conversation before opens at its own place there, not at the same one here.
    # Of two quick clicks the later one counts.
    render_hook(view, "go_to_turn", %{"n" => 12})
    render_hook(view, "go_to_turn", %{"n" => 1})

    assert eventually(
             fn -> has_element?(view, "#entries [data-entry=you]", "Ask 15-2") end,
             5_000
           )

    refute has_element?(view, "#entries [data-entry=you]", "Ask 16-2")
  end

  @tag spec: "ontic.web.threads.req.turn_spine"
  test "a linked machine's page says how many of the owner's turns come before it" do
    FakeHarness.put_env(Ontic.Harness, modules: %{})
    %{agent: agent} = env_pm!()

    records =
      for n <- 1..3,
          record <- [
            prompt("Question #{n}", "2026-12-09T17:0#{n}:00Z"),
            said("msg_#{n}", "Answer #{n}.", "2026-12-09T17:0#{n}:10Z")
          ],
          do: record

    {hsid, pointer} = jsonl!(records)

    row!(agent, %{
      harness_session_id: hsid,
      pointer: pointer,
      started_at: ~U[2026-12-09 17:00:00.000000Z]
    })

    thread = Thread.load(env_slug())

    {page, _state, _id} = Remote.page(thread, limit: 2)
    assert Enum.map(page["entries"], & &1["text"]) == ["Question 3", "Answer 3."]
    assert page["earlier_turns"] == 2
    {page, _state, _id} = Remote.page(thread, limit: 2, before: page["cursor"])
    assert page["earlier_turns"] == 1
    {page, _state, _id} = Remote.page(thread, limit: 9)
    assert {page["cursor"], page["earlier_turns"]} == {nil, 0}
  end

  @tag spec: "ontic.web.threads.req.earlier_history"
  test "a linked machine's page reads on where the thread took over from a session" do
    FakeHarness.put_env(Ontic.Harness, modules: %{})
    %{agent: agent} = env_pm!()
    first = row!(agent, %{started_at: ~U[2026-12-09 16:00:00.000000Z]})
    {hsid, pointer} = jsonl!([prompt("Go on.", "2026-12-09T17:01:00Z")])

    row!(agent, %{
      harness_session_id: hsid,
      pointer: pointer,
      handoff_from_id: first.id,
      started_at: ~U[2026-12-09 17:00:00.000000Z]
    })

    thread = Thread.load(env_slug())
    {page, _state, _id} = Remote.page(thread, limit: 9)
    assert is_binary(page["cursor"])
    # That session stored nothing, so there the thread starts.
    {page, _state, _id} = Remote.page(thread, limit: 9, before: page["cursor"])
    assert {page["entries"], page["cursor"], page["earlier_turns"]} == {[], nil, 0}
  end

  @tag spec: ["ontic.web.threads.req.turn_provenance", "ontic.web.threads.req.switch_dividers"]
  test "a page says which model answered before, here and on a linked machine", %{conn: conn} do
    FakeHarness.put_env(Ontic.Harness, modules: %{})
    %{agent: agent} = env_pm!()

    records =
      for n <- 1..3,
          record <- [
            prompt("Question #{n}", "2026-12-09T17:0#{n}:00Z"),
            said("msg_#{n}", "Answer #{n}.", "2026-12-09T17:0#{n}:10Z")
          ],
          do: record

    {hsid, pointer} = jsonl!(records)

    row =
      row!(agent, %{
        harness_session_id: hsid,
        pointer: pointer,
        started_at: ~U[2026-12-09 17:00:00.000000Z]
      })

    # The program moved to another version before the third turn.
    for {model, n} <- Enum.with_index(~w(claude-opus-5-5 claude-opus-5-5 claude-opus-5-6), 1) do
      Repo.insert!(%Ontic.Sessions.Turn{
        session_id: row.id,
        seq: n,
        by: :owner,
        # A moment after the message that began it.
        started_at: DateTime.new!(~D[2026-12-09], Time.new!(17, n, 0, {400_000, 6})),
        usage: %{"model" => model, "model_confirmed" => true}
      })
    end

    thread = Thread.load(env_slug())
    now = %{harness: :claude, model: "claude-opus-5-6"}
    thread = %{thread | runs: Map.merge(thread.runs, now)}
    {page, _state, _id} = Remote.page(thread, limit: 20)

    divider = "switch-turn-#{row.id}-3"

    assert ["Question 1", "Answer 1.", "Question 2", "Answer 2.", ^divider, "Question 3" | _] =
             for(
               %{"type" => type} = entry <- page["entries"],
               type != "run",
               do: entry["text"] || entry["id"]
             )

    assert %{"reroute" => true, "harness" => :claude} =
             Enum.find(page["entries"], &(&1["id"] == divider))

    {:ok, view, _html} = live(conn, ~p"/chat/#{env_slug()}")
    assert eventually(fn -> has_element?(view, "#entries [data-entry=you]") end, 5_000)
    assert has_element?(view, "#entries [data-entry=switch-divider][data-label$='(rerouted)']")

    order =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#entries [data-entry=you], #entries [data-entry=switch-divider]")
      |> LazyHTML.attribute("data-entry")

    assert order == ~w(you you switch-divider you)
  end

  @tag spec: "ontic.web.threads.req.switch_dividers"
  test "each switch stands where it happened, also over several conversations", %{conn: conn} do
    FakeHarness.put_env(Ontic.Harness, modules: %{})
    %{agent: agent} = env_pm!()

    Enum.reduce(~w(claude-opus-5-5 claude-sonnet-5-6 opus), {15, nil}, fn
      model, {hour, from} ->
        at = "2026-12-09T#{hour}:01:00Z"
        {hsid, pointer} = jsonl!([prompt("Ask #{hour}", at), said("m#{hour}", "Yes.", at)])

        attrs = %{
          harness_session_id: hsid,
          pointer: pointer,
          model: model,
          handoff_from_id: from,
          started_at: DateTime.new!(~D[2026-12-09], Time.new!(hour, 0, 0, {0, 6}))
        }

        session = row!(agent, attrs)
        turn = %Ontic.Sessions.Turn{session_id: session.id, seq: 1, by: :owner}
        Repo.insert!(%{turn | started_at: DateTime.add(session.started_at, 60)})
        {hour + 1, session.id}
    end)

    {:ok, view, _html} = live(conn, ~p"/chat/#{env_slug()}")
    assert eventually(fn -> has_element?(view, "#entries [data-entry=you]", "Ask 17") end, 5_000)
    assert landmarks(view) == ["Claude Opus", "you"]

    for _ <- 1..2 do
      render_hook(view, "show_earlier", %{})
      render_async(view, 5_000)
    end

    assert landmarks(view) == ["you", "Claude Sonnet 5.6", "you", "Claude Opus", "you"]
  end

  defp landmarks(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#entries [data-entry=you], #entries [data-entry=switch-divider]")
    |> Enum.map(&(List.first(LazyHTML.attribute(&1, "data-label")) || "you"))
  end

  @tag spec: "ontic.web.threads.req.turn_provenance"
  test "an agent's head line wears the harness of its own turn" do
    thread = %{mark: :harness, name: "Claude", runs: %{harness: :claude}}

    head = fn answer ->
      (&OnticWeb.ThreadComponents.agent_head/1)
      |> render_component(thread: thread, at: ~U[2026-12-09 17:01:00Z], answer: answer)
      |> LazyHTML.from_fragment()
    end

    before = head.(%{harness: :codex, name: "Codex", note: "GPT-6.3 Astra"})
    marks = before |> LazyHTML.query("svg[data-harness]") |> LazyHTML.attribute("data-harness")
    assert Enum.uniq(marks) == ["codex"]

    assert before |> LazyHTML.query("[data-slot=model]") |> LazyHTML.text() =~ "GPT-6.3 Astra"
    assert before |> LazyHTML.query("b") |> LazyHTML.text() == "Codex"

    # What runs now needs no word.
    now = head.(%{harness: :claude, name: "Claude", note: nil})
    marks = now |> LazyHTML.query("svg[data-harness]") |> LazyHTML.attribute("data-harness")
    assert Enum.uniq(marks) == ["claude"]
    assert now |> LazyHTML.query("[data-slot=model]") |> LazyHTML.text() == ""
  end

  @tag spec: "ontic.web.threads.req.turn_provenance"
  test "a plain thread's turn is signed by the harness that answered it, here and linked",
       %{conn: conn} do
    FakeHarness.put_env(Ontic.Harness, modules: %{codex: Ontic.Harness.Claude})
    at = "2026-12-09T17:01:00Z"
    env_pm!()

    plain = Agents.get("plain")

    {:ok, record} = Ontic.Threads.create_standalone(%{agent: "plain", title: "Tides"}, by: :owner)
    {hsid, pointer} = jsonl!([prompt("Ask", at), said("m1", "Yes.", at)])

    session =
      row!(plain, %{
        thread_id: record.id,
        harness: :codex,
        model: "gpt-6.3-astra",
        harness_session_id: hsid,
        pointer: pointer,
        started_at: ~U[2026-12-09 17:00:00.000000Z]
      })

    turn = %Ontic.Sessions.Turn{session_id: session.id, seq: 1, by: :owner}
    Repo.insert!(%{turn | started_at: ~U[2026-12-09 17:00:30.000000Z]})

    {page, _state, _id} = Remote.page(Thread.load(record.id), limit: 9)
    agent = Enum.find(page["entries"], &(&1["type"] == "agent"))
    assert %{"harness" => "codex", "name" => "Codex", "note" => note} = agent["answer"]
    assert note == "GPT-6.3 Astra"
    assert page["thread"]["mark"] == "harness"

    {:ok, view, _html} = live(conn, ~p"/chat/#{record.id}")
    assert eventually(fn -> has_element?(view, "#entries [data-entry=agent]") end, 5_000)
    assert has_element?(view, "#entries [data-entry=agent] b", "Codex")
    assert has_element?(view, "#entries [data-entry=agent] [data-slot=model]", "· " <> note)
    refute has_element?(view, "#entries [data-entry=agent] [data-slot=model]", "Codex")
  end

  @tag spec: "ontic.web.threads.req.turn_provenance"
  test "a live reply of a plain thread is signed by the harness that runs", %{conn: conn} do
    env_pm!()
    {:ok, record} = Ontic.Threads.create_standalone(%{agent: "plain", title: "Tides"}, by: :owner)
    {:ok, id} = Runtime.start_session(Agents.get("plain"), thread_id: record.id)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    await_event(id, {:session_started, _})
    {:ok, view, _html} = live(conn, ~p"/chat/#{record.id}")
    render_async(view, 5_000)
    :ok = Runtime.send_message(id, "m-1", "!reply Low tide at noon")

    assert eventually(
             fn -> has_element?(view, "#entries [data-entry=agent]", "Low tide at noon") end,
             5_000
           )

    assert has_element?(view, "#entries [data-entry=agent] b", "Claude")
    refute has_element?(view, "#entries [data-entry=agent] [data-slot=model]", "·")
  end

  @tag spec: "ontic.web.threads.req.turn_provenance"
  test "a program that moves to another model draws its switch as the turn ends", %{conn: conn} do
    %{agent: agent} = env_pm!()
    {:ok, id} = Runtime.start_session(agent, kind: :chat)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    await_event(id, {:session_started, _})
    {:ok, view, _html} = live(conn, ~p"/chat/#{env_slug()}")
    render_async(view, 5_000)

    for {tide, n} <- [{"Low", 1}, {"High", 2}] do
      :ok = Runtime.send_message(id, "m-#{n}", "!reply #{tide} tide")
      reply = fn -> has_element?(view, "#entries [data-entry=agent]", "#{tide} tide") end
      assert eventually(reply, 5_000)
      assert eventually(fn -> match?(%{status: :idle, turn_seq: ^n}, Runtime.info(id)) end, 5_000)
    end

    refute has_element?(view, "#entries [data-entry=switch-divider]")
    render_async(view, 5_000)

    for {model, n} <- [{"claude-opus-5-5", 1}, {"claude-sonnet-5-6", 2}] do
      Ontic.Sessions.Turn
      |> Repo.get_by!(session_id: id, seq: n)
      |> Ecto.Changeset.change(usage: %{"model" => model, "model_confirmed" => true})
      |> Repo.update!()
    end

    # Twice, for a later turn's end brings no second line.
    for _ <- 1..2 do
      send(view.pid, {:session, id, {:status, :idle}})
      render_async(view, 5_000)

      rows =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#entries [data-entry=agent], #entries [data-entry=switch-divider]")
        |> LazyHTML.attribute("data-entry")

      assert rows == ~w(agent switch-divider agent)
    end

    # The older reply names its model now, and the one that brought the new one does not.
    assert_push_event(view, "turn-models", %{rows: [%{note: "Claude Opus 5.5"} | rows]})
    assert List.last(rows).note == nil
  end

  # Each method of the hook object, by name, with its body.
  defp methods(hook) do
    ~r/^ {8}(\w+)\([^)]*\) \{/m
    |> Regex.split(hook, include_captures: true, trim: true)
    |> Enum.drop(1)
    |> Enum.chunk_every(2)
    |> Enum.map(fn [head, body] ->
      [_, name] = Regex.run(~r/(\w+)\(/, head)
      {name, body}
    end)
  end

  defp jsonl!(records) do
    home = Ontic.TestTmp.dir!("claude-rail")
    id = Ecto.UUID.generate()
    path = Path.join([home, "projects", History.project_dir("/tmp/ontic-work"), id <> ".jsonl"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Enum.map_join(records, "", &(Jason.encode!(&1) <> "\n")))
    {id, %{"harness" => "claude", "home" => home, "id" => id, "store" => path}}
  end

  defp prompt(text, at),
    do: %{
      "type" => "user",
      "uuid" => Ecto.UUID.generate(),
      "timestamp" => at,
      "message" => %{"role" => "user", "content" => text}
    }

  defp said(id, text, at),
    do: %{
      "type" => "assistant",
      "uuid" => Ecto.UUID.generate(),
      "timestamp" => at,
      "message" => %{
        "id" => id,
        "role" => "assistant",
        "content" => [%{"type" => "text", "text" => text}]
      }
    }

  defp row!(agent, attrs) do
    version = Agents.current_version(agent)

    Repo.insert!(
      struct!(
        Session,
        Map.merge(
          %{
            agent_id: agent.id,
            agent_version_id: version.id,
            kind: :chat,
            harness: :claude,
            model: "opus",
            profile: "personal",
            domain: :personal,
            project_id: agent.project_id,
            status: :ended,
            end_reason: :idle
          },
          attrs
        )
      )
    )
  end
end
