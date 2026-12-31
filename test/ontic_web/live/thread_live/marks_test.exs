defmodule OnticWeb.ThreadLive.MarksTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.turn_marks"

  import Ecto.Query, only: [from: 2]
  import Ontic.ClaudeTranscript
  import Phoenix.LiveViewTest

  alias Ontic.{Agents, Holds, Projects, Repo, Threads}
  alias Ontic.Sessions.{Session, Turn}
  alias OnticWeb.ThreadLive.{Marks, Thread}

  @start ~U[2026-12-18 10:00:00.000000Z]

  setup do
    slug = "marks-#{System.unique_integer([:positive])}"
    {:ok, project} = Projects.create(:owner, %{name: slug, slug: slug, domain: :work})
    pm = Agents.get("triage-pm")
    {:ok, project} = Projects.update(:owner, project, %{lead_agent_id: pm.id})
    {:ok, record} = Threads.create(project, %{title: "Crane slots"}, by: :owner)
    %{thread: Thread.load(record.id), agent: pm, project: project, record: record}
  end

  # A session of the thread that stores one prompt for each {who, words}, a minute apart. A
  # turn the agent started stores none.
  defp session(ctx, turns, at, attrs \\ %{}) do
    version = Agents.current_version(ctx.agent)
    first = attrs[:stored] || []

    records =
      for {{by, text}, minute} <- Enum.with_index(turns), by != :agent do
        time = DateTime.to_iso8601(DateTime.add(at, minute, :minute))
        [prompt(text, time), said("a-#{minute}-#{at.hour}", "Done.", time)]
      end

    records = first ++ List.flatten(records)
    {harness_id, pointer} = write!(records)

    session =
      Repo.insert!(
        struct!(
          %Session{
            kind: :chat,
            agent_id: ctx.agent.id,
            agent_version_id: version.id,
            project_id: ctx.project.id,
            thread_id: ctx.record.id,
            domain: :work,
            harness: :claude,
            model: "claude-opus",
            profile: "work",
            status: :ended,
            end_reason: :idle,
            started_at: at,
            harness_session_id: harness_id,
            pointer: pointer
          },
          Map.delete(attrs, :stored)
        )
      )

    for {{by, text}, minute} <- Enum.with_index(turns) do
      Repo.insert!(%Turn{
        session_id: session.id,
        seq: minute + 1,
        by: by,
        via:
          if(by == :peer, do: text |> Ontic.Runtime.Inbox.stamped() |> elem(0) |> Map.get(:via)),
        started_at: DateTime.add(at, minute, :minute)
      })
    end

    {session, records}
  end

  test "a page names the owner's turns alone, with their numbers, times and first words", ctx do
    turns = [
      {:owner, "Look at the crane slots"},
      {:system, "[Ontic: recovery]\n\nContinue."},
      {:agent, nil},
      {:owner, "<ontic-context>\nProject state\n</ontic-context>\n\nNow  the\nberths"},
      {:owner, String.duplicate("long ", 100)}
    ]

    {session, _records} = session(ctx, turns, @start)

    assert %{total: 3, marks: [first, second, third]} = Marks.page(ctx.thread, session)
    assert %{n: 0, seq: 1, place: 1, words: "Look at the crane slots", artifacts: []} = first
    assert %{n: 1, seq: 4, place: 3, words: "Now the berths"} = second
    assert %{n: 2, seq: 5, place: 4} = third
    assert String.length(third.words) == 80
    assert DateTime.compare(second.at, DateTime.add(@start, 3, :minute)) == :eq

    assert %{total: 3, marks: [%{n: 1}]} = Marks.page(ctx.thread, session, 1, 1)
    assert %{total: 3, marks: []} = Marks.page(ctx.thread, session, 9, 5)
    assert %{total: 0, marks: []} = Marks.page(ctx.thread, nil)
  end

  test "agents' messages count where the owner wrote fewer than two, and Ontic's notes never",
       ctx do
    header = fn via ->
      "[Ontic: Harbor lead, session #{Ecto.UUID.generate()}, sent this with #{via}. Not from Owner.]\n\n"
    end

    turns = [
      {:peer, header.("messages.send") <> "Check berth 4"},
      {:system, "[Ontic: recovery]\n\nContinue."},
      {:peer, header.("pr.watch") <> "PR watch: acme/shop#7 checks passed"},
      {:owner, "How far are you?"},
      {:peer, header.("messages.reply") <> "Berth 5 too"}
    ]

    {session, _records} = session(ctx, turns, @start)

    assert %{agents: true, total: 3, marks: marks} = page = Marks.page(ctx.thread, session)

    assert Enum.map(marks, &{&1.n, &1.seq, &1.from, &1.words}) == [
             {0, 1, "Harbor lead", "Check berth 4"},
             {1, 4, nil, "How far are you?"},
             {2, 5, "Harbor lead", "Berth 5 too"}
           ]

    assert Thread.earlier_turns([session.id], 4, []) == {1, 1}
    linked = page |> Jason.encode!() |> Jason.decode!()
    assert Marks.told(linked, "/chat/a") == Marks.told(page, "/chat/a")
    # An older Ontic says nothing of whose turns it counts.
    assert Marks.told(Map.delete(linked, "agents"), "/chat/a").agents == nil

    # For one that does not ask for them they stay out.
    assert %{agents: false, total: 1} = Marks.page(ctx.thread, session, nil, 30, :all, false)

    later = DateTime.add(@start, 1, :hour)
    {next, _} = session(ctx, [{:owner, "Go on"}], later, %{handoff_from_id: session.id})
    assert %{agents: false, total: 2, marks: marks} = Marks.page(ctx.thread, next)
    assert Enum.map(marks, & &1.words) == ["How far are you?", "Go on"]
  end

  test "each prompt counts in a conversation with no turns on record", ctx do
    {session, _} = session(ctx, [{:owner, "One"}, {:owner, "Two"}], @start)
    Repo.delete_all(from t in Turn, where: t.session_id == ^session.id)

    assert %{total: 2, marks: marks} = page = Marks.page(ctx.thread, session)
    assert [%{n: 0, seq: nil, words: "One"}, %{n: 1, words: "Two", at: %DateTime{}}] = marks

    # What another machine answers reads the same.
    linked = page |> Jason.encode!() |> Jason.decode!()
    assert Marks.told(linked, "/chat/a") == Marks.told(page, "/chat/a")

    assert %{path: "/chat/a", marks: [%{words: "One", artifacts: []}, _]} =
             Marks.told(page, "/chat/a")
  end

  test "a place counts in the store of its own conversation", ctx do
    {old, _} = session(ctx, [{:owner, "Before the switch"}], @start)
    later = DateTime.add(@start, 1, :hour)
    {one, stored} = session(ctx, [{:owner, "After it"}], later, %{handoff_from_id: old.id})
    last = DateTime.add(@start, 2, :hour)
    attrs = %{parent_session_id: one.id, stored: stored}
    {two, _} = session(ctx, [{:owner, "Resumed by id"}], last, attrs)

    assert %{total: 3, marks: marks} = Marks.page(ctx.thread, two)

    assert Enum.map(marks, &{&1.session_id, &1.place, &1.words}) == [
             {old.id, 1, "Before the switch"},
             {one.id, 1, "After it"},
             {two.id, 2, "Resumed by id"}
           ]
  end

  test "a thread's turns go on past a session that stored nothing and names none before it",
       ctx do
    at = &DateTime.add(@start, &1, :hour)
    {old, _} = session(ctx, [{:owner, "One"}, {:owner, "Two"}], @start)
    {empty, _} = session(ctx, [], at.(1))
    {new, _} = session(ctx, [{:owner, "Three"}], at.(2))
    {newest, _} = session(ctx, [{:owner, "Four"}], at.(3), %{handoff_from_id: new.id})

    assert Thread.resume_chain(newest) == [newest.id, new.id, empty.id, old.id]
    assert Thread.store_chain(newest) == [newest.id]
    assert Thread.resume_chain(old) == [old.id]

    earlier = newest |> Thread.resume_sessions() |> Thread.earlier_handoff_sessions(newest)
    assert earlier == [new.id, empty.id, old.id]
    assert Thread.earlier_turns(Thread.store_chain(newest), 0, earlier) == {3, 0}

    assert %{total: 4, marks: marks} = Marks.page(ctx.thread, newest)
    assert Enum.map(marks, & &1.words) == ["One", "Two", "Three", "Four"]
    assert Enum.map(marks, & &1.current?) == [false, false, false, true]

    # The page counts them, and Show earlier goes on to the first.
    %{conn: conn} = register_and_log_in_owner(ctx)
    {:ok, view, _html} = live(conn, ~p"/chat/#{ctx.record.id}")
    render_async(view, 5_000)
    assert has_element?(view, "#thread-body[data-earlier-turns='3']")

    for _ <- 1..3 do
      render_hook(view, "show_earlier", %{})
      render_async(view, 5_000)
    end

    for words <- ["One", "Two", "Three", "Four"],
        do: assert(has_element?(view, "#entries [data-entry=you]", words))

    assert has_element?(view, "#thread-body[data-earlier-turns='0']")
  end

  test "the turns before a session that starts anew on purpose stay out", ctx do
    at = &DateTime.add(@start, &1, :hour)
    other = Agents.get("chief-of-staff")

    for {attrs, hour} <- [
          {%{end_reason: :ended_by_owner}, 0},
          {%{end_reason: :finished}, 2},
          {%{domain: :personal}, 4},
          {%{agent_id: other.id, agent_version_id: Agents.current_version(other).id}, 6}
        ] do
      session(ctx, [{:owner, "Before"}], at.(hour), attrs)
      {new, _} = session(ctx, [{:owner, "After"}], at.(hour + 1))
      assert Thread.resume_chain(new) == [new.id]
      assert %{total: 1} = Marks.page(ctx.thread, new)
    end
  end

  test "an artifact stands at the owner's turn before it was made", ctx do
    turns = [{:owner, "Draw the tides"}, {:agent, nil}, {:owner, "Thanks"}]
    {session, _records} = session(ctx, turns, @start)

    {:ok, node} =
      Ontic.Ontology.create_node({:system, :fixture}, %{
        kind: "artifact",
        name: "Tide table",
        domain: :work,
        props: %{"provider" => "exoterm", "session_id" => session.id, "turn_seq" => 2}
      })

    Repo.insert!(%Ontic.Artifacts.Membership{
      artifact_id: node.id,
      session_id: session.id,
      turn: 2
    })

    assert %{marks: [%{artifacts: [%{name: "Tide table", key: key}]}, %{artifacts: []}]} =
             Marks.page(ctx.thread, session)

    assert key == "n-" <> node.id
  end

  test "a turn names the switch before it and the question asked after it", ctx do
    start = DateTime.add(DateTime.utc_now(), -90)
    {old, _} = session(ctx, [{:owner, "Before"}, {:owner, "Still before"}], start)
    ask(old)
    later = DateTime.add(start, 1, :hour)
    attrs = %{handoff_from_id: old.id, model: "claude-sonnet"}
    {new, _} = session(ctx, [{:owner, "After"}, {:owner, "Later"}], later, attrs)

    assert %{marks: marks} = page = Marks.page(ctx.thread, new)
    assert Enum.map(marks, & &1.asked) == [false, true, false, false]
    assert [nil, nil, %{harness: "claude", label: label}, nil] = Enum.map(marks, & &1.switch)
    assert label =~ "Sonnet"

    # A linked machine names the switch too, and an older one neither fact.
    linked = ctx.thread |> Marks.page(new, nil, 30, [:work]) |> Jason.encode!() |> Jason.decode!()

    assert %{total: 4, marks: [_, _, %{words: "After", switch: %{}}, _]} =
             Marks.told(linked, "/chat/a")

    older = page |> Jason.encode!() |> Jason.decode!()

    older =
      update_in(older["marks"], fn marks ->
        Enum.map(marks, &Map.drop(&1, ["switch", "asked"]))
      end)

    assert Enum.all?(Marks.told(older, "/chat/a").marks, &(&1.switch == nil and not &1.asked))
  end

  @tag spec: "ontic.web.threads.req.turn_provenance"
  test "a turn names the model that answered it, and a switch inside a session is a switch",
       ctx do
    {old, _} = session(ctx, [{:owner, "One"}, {:owner, "Two"}], @start)
    later = DateTime.add(@start, 1, :hour)

    attrs = %{handoff_from_id: old.id, harness: :codex, model: "gpt-6.3-astra", effort: :high}
    turns = [{:owner, "Three"}, {:agent, nil}, {:owner, "Four"}, {:owner, "Five"}]
    {new, _} = session(ctx, turns, later, attrs)

    for {seq, model} <- [{1, "gpt-6.3-astra"}, {2, "gpt-6.2-sol"}, {3, "gpt-6.2-sol"}],
        do: answered(new, seq, model)

    thread = %{ctx.thread | runs: %{harness: :codex, model: "gpt-6.3-astra"}}
    assert %{marks: marks, switches: switches} = page = Marks.page(thread, new)

    assert Enum.map(marks, &{&1.answer.harness, &1.answer.confirmed, &1.answer.earlier}) == [
             {"claude", false, true},
             {"claude", false, true},
             {"codex", true, true},
             {"codex", true, false},
             {"codex", false, false}
           ]

    assert %{words: words, model: model} = Enum.at(marks, 3).answer
    assert words == "Codex " <> model
    assert model =~ "Sol"

    # The agent's own turn moved, so the owner's next one is the first after it.
    assert [nil, nil, %{label: first}, %{harness: "codex", label: second}, nil] =
             Enum.map(marks, & &1.switch)

    refute first =~ "rerouted"
    assert second =~ ~r/Sol · High \(rerouted\)$/

    # All of them come with each page, however short it is.
    assert Enum.map(switches, & &1.n) == [2, 3]
    assert %{switches: ^switches, marks: [%{n: 4}]} = Marks.page(thread, new, 4, 1)

    # A linked machine tells the same, and an older one nothing of it.
    linked = page |> Jason.encode!() |> Jason.decode!()
    assert Marks.told(linked, "/chat/a") == Marks.told(page, "/chat/a")
    assert %{switches: [%{n: 2, stamp: "" <> _}, _]} = Marks.told(page, "/chat/a")

    older =
      linked
      |> Map.delete("switches")
      |> update_in(["marks", Access.all()], &Map.delete(&1, "answer"))

    assert %{switches: [], marks: [%{answer: nil} | _]} = Marks.told(older, "/chat/a")
  end

  defp answered(session, seq, model) do
    usage = %{"model" => model, "model_confirmed" => true}
    turn = from t in Turn, where: t.session_id == ^session.id and t.seq == ^seq
    {1, _} = Repo.update_all(turn, set: [usage: usage])
  end

  defp ask(session) do
    row = %{agent_id: session.agent_id, session_id: session.id, project_id: session.project_id}
    ask = %{topic: "Berth 4", question: "Close it for the night?", options: ["Yes", "No"]}
    {:ok, _hold} = Holds.open_decision_ask(row, ask)
  end
end
