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

    %{ref: ref, card: "#decision-ask-" <> ref}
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
    test = self()
    row = Enum.find(Attention.state(fleet: false).rows, &(&1.id == "decision-" <> ref))
    detail = row |> OperatorController.detail() |> Jason.encode!() |> Jason.decode!()

    item = %{
      "id" => row.id,
      "kind" => "decision_ask",
      "group" => "decide",
      "title" => "Waits",
      "who" => "Chat",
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
  test "a linked machine that does not answer leaves the question to be answered",
       %{conn: conn, ref: ref} do
    link = start_supervised!({Agent, fn -> 503 end})
    card = annex!(ref, fn -> Agent.get(link, & &1) end)
    {:ok, view, _html} = live(conn, ~p"/")

    view |> element(card <> "-about-2") |> render_click()
    render_async(view)
    assert has_element?(view, "#about-gone", "annex does not answer.")
    assert has_element?(view, "#about-answer button", "Yes")

    Agent.update(link, fn _status -> nil end)
    view |> element("#about-retry") |> render_click()
    render_async(view)
    assert has_element?(view, "#about-part-#{ref}-2-iframe")
  end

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
end
