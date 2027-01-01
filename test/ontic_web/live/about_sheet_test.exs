defmodule OnticWeb.AboutSheetTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.{Attention, FleetStub, Holds, Tools, ToolsHelpers}
  alias Ontic.Fleet.{Remote, Store}
  alias OnticWeb.Peer.OperatorController

  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
       )

  setup :register_and_log_in_owner

  setup do
    ToolsHelpers.clean_secrets(%{})
    %{pm: pm} = ToolsHelpers.seed!()
    cwd = Ontic.TestTmp.dir!("about-sheet")
    File.write!(Path.join(cwd, "home.png"), @png)
    File.write!(Path.join(cwd, "plan.html"), "<h1>The plan</h1><p>#{Ecto.UUID.generate()}</p>")
    ctx = Tools.Context.for_session(ToolsHelpers.session!(pm, %{cwd: cwd}))

    {:ok, %{hold: ref}} =
      Tools.call(ctx, "decisions.ask", %{
        "topic" => "The new Home",
        "question" => "Should #{Path.join(cwd, "home.png")} go in?",
        "options" => [%{"label" => "Yes"}, %{"label" => "No"}],
        "about" => [
          Path.join(cwd, "home.png"),
          "https://github.com/acme/ledger/pull/41",
          "plan.html",
          "gone.png"
        ]
      })

    %{ref: ref, card: "#decision-ask-" <> ref, ctx: ctx, cwd: cwd}
  end

  # A decision about notes.md and run.log, and plan.md as an older Ontic wrote it down.
  defp texts!(ctx, cwd) do
    unique = Ecto.UUID.generate()
    File.write!(Path.join(cwd, "notes.md"), "# Notes\n\n**#{unique}**")
    File.write!(Path.join(cwd, "run.log"), "<b>#{unique}</b>")

    {:ok, %{hold: ref}} =
      Tools.call(ctx, "decisions.ask", %{
        "topic" => "The notes",
        "question" => "Are they right?",
        "options" => [%{"label" => "Yes"}, %{"label" => "No"}],
        "about" => ["notes.md", "run.log"]
      })

    old = %{"kind" => "gone", "name" => "plan.md", "path" => Path.join(cwd, "plan.md")}
    about!(ref, &(&1 ++ [old]))
    ref
  end

  defp about!(ref, change) do
    hold = Holds.get(ref)
    payload = Map.update!(hold.payload, "about", change)

    {:ok, _hold} =
      Ontic.Ledger.transact({:system, :test}, "What an older Ontic wrote", fn _change ->
        hold |> Ecto.Changeset.change(payload: payload) |> Ontic.Repo.update()
      end)
  end

  @tag spec: "ontic.attention.question_shows"
  test "Markdown opens as prose and a log as written, and an older card's file as it is now",
       %{conn: conn, ctx: ctx, cwd: cwd} do
    ref = texts!(ctx, cwd)
    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    card = open_item(view, "#decision-ask-" <> ref)

    view |> element(card <> "-about-0", "notes.md") |> render_click()
    assert has_element?(view, "#about-prose-#{ref}-0.md-prose h1", "Notes")
    refute has_element?(view, "#about-now")
    assert has_element?(view, "#about-answer", "Are they right?")

    view |> element("#about-next") |> render_click()
    assert has_element?(view, "pre#about-text-#{ref}-1", "<b>")

    # Its file is not there yet, then it is.
    view |> element("#about-next") |> render_click()
    render_async(view)

    assert has_element?(
             view,
             "#about-gone",
             "plan.md cannot be shown here: the file is no longer"
           )

    File.write!(Path.join(cwd, "plan.md"), "# The plan")
    view |> element("#about-retry") |> render_click()
    render_async(view)
    assert has_element?(view, "#about-prose-#{ref}-2 h1", "The plan")
    assert has_element?(view, "#about-now", "as it is now")
  end

  @tag spec: "ontic.attention.question_shows"
  test "a tile opens what the question is about, with its answers under it",
       %{conn: conn, ref: ref, card: card} do
    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    card = open_item(view, card)
    assert has_element?(view, card <> "-about-0", "home.png")

    assert has_element?(view, card <> "-question", "Should home.png go in?")

    {:ok, other, _html} = live(conn, ~p"/chat/chief-of-staff")
    assert has_element?(other, "#question-line", "Should home.png go in?")

    link = card <> "-about-1[href='https://github.com/acme/ledger/pull/41']"
    assert has_element?(view, link, "acme/ledger #41")

    assert has_element?(
             view,
             card <> "-about-3",
             "gone.png cannot be shown here: the file is no longer there."
           )

    view |> element(card <> "-about-0") |> render_click()
    assert has_element?(view, "#about-image-#{ref}-0")
    assert has_element?(view, "#about-answer", "Should home.png go in?")

    # The tile and the open picture name the whole file, for Copy image and Download.
    assert has_element?(view, "#about-sheet-copy[data-copy-image^='/files/a/']")
    assert has_element?(view, "#about-sheet-download[download='home.png']")
    assert has_element?(view, "#about-pan-#{ref}-0[data-image^='/files/a/']")

    assert has_element?(
             view,
             card <> "-about-0[data-image^='/files/a/'][data-image-name='home.png']"
           )

    # The link between them stands on the card alone.
    view |> element("#about-next") |> render_click()
    assert has_element?(view, "#about-name", "plan.html")
    refute has_element?(view, "#about-sheet-copy")
    assert has_element?(view, "#about-part-#{ref}-2-iframe[sandbox=allow-scripts]")
    assert has_element?(view, "#about-next[disabled]")

    view |> element("#about-decision-ask-#{ref}-opt-0") |> render_click()
    refute has_element?(view, "#about-sheet")
    assert %{answer: %{"choice" => "Yes"}} = Holds.get(ref)
    assert eventually(fn -> has_element?(view, card <> "-answered", "You chose Yes.") end, 5_000)
  end

  # The machine annex has the same question, and answers as this one would. `change` may
  # answer a read of a file in its place.
  defp annex!(ref, change \\ fn -> nil end) do
    FleetStub.use_stub!(thread_backoff: [20])
    Ontic.TestEnv.put(:linked_again_ms, [5, 5])
    test = self()
    row = Enum.find(Attention.state(fleet: false).rows, &(&1.id == "decision-" <> ref))
    detail = row |> OperatorController.detail() |> Jason.encode!() |> Jason.decode!()

    item = %{
      "id" => row.id,
      "kind" => "decision_ask",
      "group" => "decide",
      "title" => "Waits",
      "who" => "Chat",
      "thread" => "triage-pm",
      "detail" => detail,
      "digest" => Remote.digest(detail)
    }

    FleetStub.online!("annex", Map.put(FleetStub.snapshot(), "waiting", [item]), fn
      %{method: "POST"} = conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:posted, Jason.decode!(body)})
        Req.Test.json(conn, %{"outcome" => "decided"})

      %{request_path: "/peer/v1/operator/files/" <> id} = conn ->
        send(test, {:read, id})
        conn = Plug.Conn.fetch_query_params(conn)

        if status = change.(),
          do: Plug.Conn.send_resp(conn, status, ""),
          else:
            %{conn | params: Map.put(conn.query_params, "id", URI.decode(id))}
            |> Plug.Conn.assign(:peer_domains, [:work, :personal])
            |> OperatorController.call(:file)

      %{path_info: ["peer", "v1", "operator", "threads", slug, "holds", ref, "about", n]} = conn ->
        if status = change.(),
          do: Plug.Conn.send_resp(conn, status, ""),
          else:
            %{conn | params: %{"slug" => slug, "ref" => ref, "n" => n}}
            |> Plug.Conn.assign(:peer_domains, [:work, :personal])
            |> OperatorController.call(:thread_hold_about)

      conn ->
        Plug.Conn.send_resp(conn, 404, "")
    end)

    "#object-peer-annex--decision-ask-" <> ref
  end

  @tag spec: "ontic.attention.question_shows"
  test "a question of a linked machine shows it too, and sends only what is opened",
       %{conn: conn, ref: ref} do
    card = annex!(ref)
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(
             view,
             card <> "-about-0 img[src^='/instances/annex/files/a/'][loading=lazy]"
           )

    assert has_element?(
             view,
             card <> "-about-3",
             "gone.png cannot be shown here: the file is no longer there."
           )

    refute_received {:read, _id}

    view |> element(card <> "-about-2") |> render_click()
    render_async(view)
    assert has_element?(view, "#about-part-#{ref}-2-iframe[sandbox=allow-scripts]")
    assert_received {:read, _page}

    # What came is kept here.
    view |> element("#about-close") |> render_click()
    view |> element(card <> "-about-2") |> render_click()
    render_async(view)
    assert has_element?(view, "#about-part-#{ref}-2-iframe")
    refute_received {:read, _id}

    view
    |> element("#about-object-peer-annex--decision-ask-#{ref}-opt-0", "Yes")
    |> render_click()

    render_async(view)
    assert_receive {:posted, %{"decision" => "decide", "choice" => "Yes"}}
    refute has_element?(view, "#about-sheet")
    assert has_element?(view, "#toast-info-text", "Decision recorded on annex.")
  end

  @tag spec: "ontic.attention.question_shows"
  test "texts of a linked machine open too, and an older one says that it cannot send them",
       %{conn: conn, ctx: ctx, cwd: cwd} do
    ref = texts!(ctx, cwd)
    File.write!(Path.join(cwd, "plan.md"), "# Plan #{Ecto.UUID.generate()}")
    link = start_supervised!({Agent, fn -> nil end})
    card = annex!(ref, fn -> Agent.get(link, & &1) end)
    {:ok, view, _html} = live(conn, ~p"/")

    for {n, shown} <- [{0, "#about-prose-#{ref}-0 h1"}, {1, "pre#about-text-#{ref}-1"}] do
      view |> element(card <> "-about-#{n}") |> render_click()
      render_async(view)
      assert has_element?(view, shown)
    end

    Agent.update(link, fn _status -> 404 end)
    view |> element(card <> "-about-2") |> render_click()
    render_async(view)
    assert has_element?(view, "#about-gone", "annex runs an older Ontic")

    Agent.update(link, fn _status -> nil end)
    view |> element("#about-retry") |> render_click()
    render_async(view)
    assert has_element?(view, "#about-prose-#{ref}-2 h1", "Plan")
    assert has_element?(view, "#about-now")
  end

  @tag spec: "ontic.attention.question_shows"
  test "a file that stays on its machine leads to the thread there",
       %{conn: conn, ctx: ctx, cwd: cwd} do
    ref = texts!(ctx, cwd)
    # As an older Ontic sends it over a link that sees the project only in part.
    stays = %{"kind" => "gone", "name" => "plan.md", "why" => "it stays on its own machine"}
    about!(ref, &List.replace_at(&1, 2, stays))
    card = annex!(ref)
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, card <> "-about-2", "it stays on its own machine")
    there = card <> "-about-2-there[href='/instances/annex/chat/triage-pm']"
    assert has_element?(view, there, "Open thread on annex")
  end

  @tag spec: "ontic.attention.question_shows"
  test "a linked machine that does not answer leaves the question to be answered",
       %{conn: conn, ref: ref} do
    link = start_supervised!({Agent, fn -> 503 end})
    card = annex!(ref, fn -> Agent.get(link, & &1) end)
    {:ok, view, _html} = live(conn, ~p"/")

    # Its answer waits until the page was looked at.
    :sys.suspend(link)
    view |> element(card <> "-about-2") |> render_click()
    assert has_element?(view, "#about-loading [role=status]", "Loading from annex")
    :sys.resume(link)
    # It is up, so it is asked a few more times, and then they are.
    assert eventually(
             fn -> has_element?(view, "#about-gone", "annex does not answer.") end,
             5_000
           )

    for _ <- 1..3, do: assert_received({:read, _page})
    refute_received {:read, _page}
    assert has_element?(view, "#about-answer button", "Yes")

    Agent.update(link, fn _status -> nil end)
    view |> element("#about-retry") |> render_click()
    render_async(view)
    assert has_element?(view, "#about-part-#{ref}-2-iframe")
  end

  @tag spec: "ontic.attention.question_shows"
  test "what a machine away did not send has its place, and comes by itself once it is back",
       %{conn: conn, ref: ref} do
    link = start_supervised!({Agent, fn -> nil end})
    card = annex!(ref, fn -> Agent.get(link, & &1) end)
    {:ok, view, _html} = live(conn, ~p"/")

    Agent.update(link, fn _status -> 503 end)
    since = DateTime.utc_now()
    away = &Map.merge(&1, %{status: :offline, failed_at: since, error: nil})
    Store.update("annex", away)
    tell("annex", :status)

    view |> element(card <> "-about-2") |> render_click()
    render_async(view)
    words = "annex is out of reach since #{Ontic.Stamp.stamp(since)}. This shows as soon as"
    assert has_element?(view, "#about-loading.o-linked-place [role=status]", words)
    assert has_element?(view, "#about-retry")
    assert_received {:read, _page}

    # No news, no request.
    render(view)
    refute_received {:read, _page}

    Agent.update(link, fn _status -> nil end)
    Store.update("annex", &Map.merge(&1, %{status: :online, failed_at: nil}))
    tell("annex", :snapshot)

    assert eventually(
             fn -> has_element?(view, "#about-part-#{ref}-2-iframe") end,
             5_000
           )

    assert has_element?(view, "#about-answer button:not([disabled])", "Yes")
    assert_push_event(view, "linked-pictures", %{name: "annex"})
  end

  defp tell(name, kind),
    do:
      Phoenix.PubSub.broadcast(
        Ontic.PubSub,
        Ontic.Fleet.Peer.topic(),
        {:fleet_changed, name, kind}
      )

  @tag spec: "ontic.attention.question_shows"
  test "a small picture that did not come yet says that its machine is away",
       %{conn: conn, ref: ref} do
    card = annex!(ref)
    Store.update("annex", &%{&1 | status: :offline})
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, card <> "-about-0", "annex is away")
    refute has_element?(view, card <> "-about-0 img")
    assert has_element?(view, card, "Should home.png go in?")
  end

  @tag spec: "ontic.attention.question_shows"
  test "multi-image decision cards show a 1 / N gallery indicator and step across images",
       %{conn: conn, ctx: ctx, cwd: cwd} do
    for name <- ["first.png", "second.png", "third.png"] do
      File.write!(Path.join(cwd, name), @png)
    end

    {:ok, %{hold: ref}} =
      Tools.call(ctx, "decisions.ask", %{
        "topic" => "Pick layout",
        "question" => "Which screenshot looks right?",
        "options" => [%{"label" => "Option A"}, %{"label" => "Option B"}],
        "about" => ["first.png", "second.png", "third.png"]
      })

    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    card = open_item(view, "#decision-ask-" <> ref)

    view |> element(card <> "-about-0") |> render_click()
    assert has_element?(view, "#about-sheet.overscroll-x-contain")
    assert has_element?(view, "#about-body[phx-hook='OnticWeb.AboutSheet.AboutGallery']")
    assert has_element?(view, "#about-place", "1 / 3")
    assert has_element?(view, "#about-before[disabled]")
    refute has_element?(view, "#about-next[disabled]")

    view |> element("#about-next") |> render_click()
    assert has_element?(view, "#about-name", "second.png")
    assert has_element?(view, "#about-place", "2 / 3")
    refute has_element?(view, "#about-before[disabled]")
    refute has_element?(view, "#about-next[disabled]")

    view |> element("#about-next") |> render_click()
    assert has_element?(view, "#about-name", "third.png")
    assert has_element?(view, "#about-place", "3 / 3")
    assert has_element?(view, "#about-next[disabled]")

    view |> element("#about-before") |> render_click()
    assert has_element?(view, "#about-name", "second.png")
    assert has_element?(view, "#about-place", "2 / 3")
  end
end
