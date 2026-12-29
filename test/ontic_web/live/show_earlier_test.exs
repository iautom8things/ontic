defmodule OnticWeb.ShowEarlierTest do
  # Show earlier in a busy thread: more rows than the page keeps, and a session that
  # goes on writing while they read back (ontic.web.threads.req.earlier_history).
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [await_event: 2, await_status: 2, eventually: 2]

  alias Ontic.{FakeHarness, Ontology, Runtime}

  setup :register_and_log_in_owner

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    seeded = Ontic.ToolsHelpers.seed!()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    stored = start_supervised!({Agent, fn -> [] end})
    test = self()

    FakeHarness.put_env(FakeHarness,
      history: fn ->
        case Agent.get(stored, & &1) do
          {:hold, messages} ->
            send(test, {:reading, self()})
            receive do: (:go_on -> :ok)
            messages

          messages ->
            messages
        end
      end
    )

    %{s: seeded, stored: stored}
  end

  # `turns` turns, each a prompt and 14 answers, so nine of them are more than the page keeps.
  defp turns(turns) do
    for n <- 1..turns, k <- 0..14 do
      %{
        message_id: "t#{n}-#{k}",
        role: if(k == 0, do: :user, else: :assistant),
        text: "Turn #{n} row #{k}.",
        tools: [],
        at: ~U[2026-12-09 07:00:00Z] |> DateTime.add(n * 60 + k) |> DateTime.to_iso8601()
      }
    end
  end

  defp start!(agent) do
    {:ok, id} = Runtime.start_session(agent, kind: :chat)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    await_event(id, {:session_started, _})
    id
  end

  defp page(conn) do
    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    assert eventually(fn -> assigns(view)[:loading_history] == nil end, 5_000)
    view
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  # What the messages on the page say, from top to bottom.
  defp said(view) do
    for row <-
          view
          |> render()
          |> LazyHTML.from_fragment()
          |> LazyHTML.query("#entries > [id^=entry-you-], #entries > [id^=entry-msg-]"),
        [text] <- [Regex.run(~r/(?:Turn|Live) \d+ row \d+\./, LazyHTML.text(row))],
        do: text
  end

  defp earlier(view) do
    view |> element("#show-earlier") |> render_click()

    assert eventually(
             fn -> render_async(view, 5_000) && assigns(view).earlier_loading == false end,
             5_000
           )

    said(view)
  end

  # Clicks to the top. After each click the page holds the end of `all`, with no gap.
  defp to_top(view, all) do
    if has_element?(view, "#show-earlier") do
      before = length(said(view))
      shown = earlier(view)
      assert shown == Enum.take(all, -length(shown))
      assert length(shown) > before
      to_top(view, all)
    end
  end

  # One live turn with `rows` rows, stored as the program stores it.
  defp live!(id, view, n, rows) do
    lines = Enum.map_join(1..rows//1, "\n", &"!reply Live #{n} row #{&1}.")

    view
    |> element("#composer")
    |> render_hook("send", %{"text" => "Live #{n} row 0.\n" <> lines, "message_id" => "live-#{n}"})

    await_event(id, {:turn_done, _})
    await_status(id, :idle)
    last = "Live #{n} row #{rows}."
    assert eventually(fn -> List.last(said(view)) == last end, 10_000)
    ids = for "msg-fm-" <> _ = "msg-" <> mid <- assigns(view).seen, do: mid
    newest = ids |> Enum.sort_by(&(&1 |> String.split("-") |> List.last() |> String.to_integer()))
    now = DateTime.to_iso8601(DateTime.utc_now())

    prompt = %{
      message_id: "p-#{n}",
      role: :user,
      text: "Live #{n} row 0.\n" <> lines,
      tools: [],
      at: now
    }

    answers =
      for {mid, k} <- newest |> Enum.take(-rows) |> Enum.with_index(1),
          do: %{
            message_id: mid,
            role: :assistant,
            text: "Live #{n} row #{k}.",
            tools: [],
            at: now
          }

    [prompt | answers]
  end

  @tag spec: "ontic.web.threads.req.earlier_history"
  test "every turn of a long thread comes once, in order, and the newest ones stay", ctx do
    all = turns(40)
    Agent.update(ctx.stored, fn _ -> all end)
    id = start!(ctx.s.pm)
    :ok = Runtime.end_session(id)
    await_status(id, :ended)

    view = page(ctx.conn)
    texts = Enum.map(all, & &1.text)
    opened = said(view)
    assert opened == Enum.take(texts, -length(opened))
    assert length(opened) < 130
    refute has_element?(view, "#thread-start")

    to_top(view, texts)
    assert said(view) == texts
    assert has_element?(view, "#thread-start", "Start of thread")
  end

  @tag spec: "ontic.web.threads.req.turn_spine"
  test "the turns that long answers push off the page count as earlier ones", ctx do
    Agent.update(ctx.stored, fn _ -> turns(9) end)
    id = start!(ctx.s.pm)
    view = page(ctx.conn)

    counted = fn ->
      [count] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#thread-body")
        |> LazyHTML.attribute("data-earlier-turns")

      String.to_integer(count) + Enum.count(said(view), &(&1 =~ "row 0."))
    end

    assert counted.() == 9
    old = turns(9) ++ live!(id, view, 1, 130)
    refute Enum.any?(said(view), &(&1 =~ "row 0."))
    assert counted.() == 10

    Agent.update(ctx.stored, fn _ -> old end)
    earlier(view)
    assert counted.() == 10
  end

  @tag spec: "ontic.web.threads.req.earlier_history"
  test "a thread that writes while they read back skips and repeats nothing", ctx do
    old = turns(12)
    Agent.update(ctx.stored, fn _ -> old end)
    id = start!(ctx.s.pm)
    view = page(ctx.conn)

    # The live turn pushes every stored row off the page.
    first = live!(id, view, 1, 130)
    Agent.update(ctx.stored, fn _ -> {:hold, old ++ first} end)
    refute "Turn 12 row 14." in said(view)

    # Another one comes between the click and its answer.
    view |> element("#show-earlier") |> render_click()
    assert_receive {:reading, reader}, 5_000
    second = live!(id, view, 2, 40)
    all = old ++ first ++ second
    Agent.update(ctx.stored, fn _ -> all end)
    send(reader, :go_on)

    assert eventually(
             fn -> render_async(view, 5_000) && assigns(view).earlier_loading == false end,
             5_000
           )

    texts = Enum.map(all, &(&1.text |> String.split("\n") |> hd()))
    shown = said(view)
    assert shown == Enum.take(texts, -length(shown))
    to_top(view, texts)
    assert said(view) == texts

    # And what comes after that stands at the end.
    third = live!(id, view, 3, 5)
    assert said(view) == texts ++ Enum.map(third, &(&1.text |> String.split("\n") |> hd()))
  end

  @tag spec: "ontic.web.threads.req.chips_follow_facts"
  test "a fact that changes leaves the rows alone that the page has dropped", ctx do
    {:ok, node} =
      Ontology.create_node(:owner, %{kind: :decision, name: "Poller", project_id: ctx.s.triage.id})

    {:ok, %{fact: fact}} =
      Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: "status",
        value: "Active",
        project_id: ctx.s.triage.id,
        valid_from: DateTime.utc_now()
      })

    cite = fn
      %{message_id: mid} = m when mid in ~w(t11-3 t20-14) ->
        %{m | text: m.text <> " [[#{fact.ref}]]"}

      m ->
        m
    end

    Agent.update(ctx.stored, fn _ -> Enum.map(turns(20), cite) end)
    id = start!(ctx.s.pm)
    :ok = Runtime.end_session(id)
    await_status(id, :ended)

    view = page(ctx.conn)
    render_async(view, 5_000)
    before = said(view)
    refute "Turn 11 row 3." in before
    assert has_element?(view, "#entry-msg-t20-14 [data-chip]")
    old = view |> element("#entry-msg-t20-14") |> render()

    {:ok, _} = Ontology.retract(:owner, fact.id)

    send(
      view.pid,
      {:ledger_changed,
       %{change_id: Ecto.UUID.generate(), tables: ["facts"], project_ids: [ctx.s.triage.id]}}
    )

    assert eventually(fn -> view |> element("#entry-msg-t20-14") |> render() != old end, 5_000)
    assert said(view) == before
  end
end
