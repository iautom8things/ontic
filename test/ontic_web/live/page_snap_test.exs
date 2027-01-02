defmodule OnticWeb.PageSnapTest do
  # Annotate page on Ontic's own pages: the ways in, the annotator it opens
  # and where the snapshot goes, through to the target thread's composer.
  # assets/js/page_snap.js drives it; test/ontic/parts/snap_host_test.exs
  # runs its picker and the capture in a real browser.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.{FakeHarness, FleetStub, ToolsHelpers}
  alias Ontic.Parts.SnapStub

  setup :register_and_log_in_owner

  setup do
    owner = self()
    fake = FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    %{s: ToolsHelpers.seed!(), log: fake.log}
  end

  @open %{"title" => "Schedules", "width" => 390, "theme" => "dark"}

  defp hook(view, event, params), do: view |> element("#page-snap") |> render_hook(event, params)

  defp dispatched(view, selector) do
    [ops] =
      view
      |> element(selector)
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[phx-click]")
      |> LazyHTML.attribute("phx-click")

    for ["dispatch", %{"event" => event} = args] <- Jason.decode!(ops),
        do: {event, args["detail"]}
  end

  defp goes_to(view) do
    view
    |> element("#annotator-to")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute("data-to")
    |> List.first()
  end

  # The row that wears the ink bar, which the search names too.
  defp lit(view) do
    [id] =
      view
      |> element("#annotator-targets [aria-selected=true]")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("id")

    assert has_element?(view, "#annotator-find-q[aria-activedescendant='#{id}']")
    id
  end

  defp pick(view, to), do: view |> element("#annotator-to") |> render_change(%{"to" => to})

  defp decision!(agent) do
    session = ToolsHelpers.session!(agent, %{status: :ended, end_reason: :idle})
    row = %{agent_id: agent.id, session_id: session.id, project_id: nil, turn: 1}

    {:ok, hold} =
      Ontic.Holds.open_decision_ask(row, %{
        topic: "The import",
        question: "Ship it now?",
        options: [%{"label" => "Ship now"}, %{"label" => "Wait"}]
      })

    hold
  end

  # The same decision on the linked machine annex, by the id of its row here.
  defp linked_decision!(more \\ %{}) do
    test = self()
    Ontic.TestEnv.put(Ontic.Fleet, transport: FleetStub)
    options = [%{"label" => "Ship now"}, %{"label" => "Wait"}]
    payload = %{"topic" => "The import", "question" => "Ship it now?", "options" => options}
    detail = %{"hold" => %{"ref" => "h-31", "kind" => "decision_ask", "payload" => payload}}

    item = %{
      "id" => "decision-h-31",
      "kind" => "decision_ask",
      "group" => "decide",
      "title" => "Waits",
      "thread" => "triage-pm",
      "detail" => detail,
      "digest" => Ontic.Fleet.Remote.digest(detail)
    }

    FleetStub.online!("annex", Map.put(more, "waiting", [item]), fn conn ->
      case conn.request_path do
        "/peer/v1/operator/threads/triage-pm/files" ->
          name = Plug.Conn.fetch_query_params(conn).query_params["name"]
          send(test, {:file, name, Req.Test.raw_body(conn)})
          id = "work-#{Ecto.UUID.generate()}-#{String.duplicate("a", 64)}.png"
          Req.Test.json(conn, %{"id" => id, "name" => name})

        "/peer/v1/operator/approvals/decision_ask/decision-h-31" ->
          send(test, {:decided, Jason.decode!(Req.Test.raw_body(conn))})
          Req.Test.json(conn, %{"outcome" => "decided"})

        _other ->
          Plug.Conn.send_resp(conn, 404, "")
      end
    end)

    [%{id: id}] = Ontic.Fleet.Remote.rows()
    id
  end

  defp prompt!(log, text) do
    assert Ontic.RuntimeCase.eventually(fn ->
             Enum.any?(FakeHarness.prompts(log), &(&1["text"] =~ text))
           end)

    assert [prompt] = Enum.filter(FakeHarness.prompts(log), &(&1["text"] =~ text))
    prompt
  end

  defp send_snap(conn, target, params \\ %{}),
    do: conn |> send_to(target, params) |> Map.fetch!("path")

  defp send_to(conn, target, params, status \\ 200) do
    path = Path.join(Ontic.TestTmp.dir!("page-snap"), Ecto.UUID.generate())
    File.write!(path, SnapStub.png())

    chip = %{
      "kind" => "page",
      "label" => "Schedules",
      "path" => "/schedules",
      "viewport" => %{"w" => 390, "h" => 844},
      "theme" => "dark",
      "fresh" => true
    }

    params =
      Map.merge(
        %{
          "target" => target,
          "png" => %Plug.Upload{path: path, filename: "Schedules snapshot.png"},
          "chip" => Jason.encode!(Map.merge(chip, params["chip"] || %{})),
          "comment" => "Set all three up at once."
        },
        Map.delete(params, "chip")
      )

    conn |> post(~p"/snaps", params) |> json_response(status)
  end

  describe "the ways in" do
    @tag spec: ["ontic.web.shell.req.more_sheet", "ontic.web.shell.req.page_annotator"]
    test "the phone's More sheet begins with both, over what scrolls", %{conn: conn, s: s} do
      for path <- [~p"/", ~p"/schedules", ~p"/settings", ~p"/chat/#{s.pm.slug}"] do
        {:ok, view, _html} = live(conn, path)

        assert has_element?(
                 view,
                 "#more-sheet > [data-sheet-grab] + #more-annotate + #more-focus"
               )

        assert has_element?(view, "#more-annotate > #more-snap + #more-part")
        refute has_element?(view, "#more-list button", "Annotate page")
        refute has_element?(view, "#more-list button", "Comment on a part")

        assert {"ontic:snap", %{"part" => false}} in dispatched(view, "#more-snap")
        assert {"ontic:snap", %{"part" => true}} in dispatched(view, "#more-part")
      end
    end

    @tag spec: ["ontic.web.shell.req.page_annotator", "ontic.web.shell.req.palette_streaming"]
    test "a right click on the page offers Annotate page and the picker, and a link keeps its own items first",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/schedules")

      hook(view, "menu", %{"x" => 900, "y" => 420, "href" => nil})

      assert has_element?(
               view,
               "dialog#page-ctx-top[data-top-layer=page-ctx-menu] #page-ctx-menu[data-x='900'][data-y='420']"
             )

      assert dispatched(view, "#page-ctx-annotate") == [{"ontic:snap", %{"part" => false}}]
      assert dispatched(view, "#page-ctx-part") == [{"ontic:snap", %{"part" => true}}]
      refute has_element?(view, "#page-ctx-link")
      # The shared menu adds no second Annotate page to the page's own.
      refute has_element?(view, "#page-ctx-menu-annotate")

      hook(view, "menu_close", %{})
      refute has_element?(view, "#page-ctx-menu")

      hook(view, "menu", %{"x" => 1, "y" => 2, "href" => "http://127.0.0.1:4848/tickets"})

      assert has_element?(
               view,
               "#page-ctx-open[href='http://127.0.0.1:4848/tickets'][target=_blank]"
             )

      assert has_element?(
               view,
               "#page-ctx-open + #page-ctx-link[data-copy-menu='http://127.0.0.1:4848/tickets'] + [role=separator] + #page-ctx-annotate + #page-ctx-part"
             )

      view |> element("#page-ctx-annotate") |> render_click()
      refute has_element?(view, "#page-ctx-menu")

      for href <- ["javascript:alert(1)", "file:///srv/pier.txt", "localhost:4000/pier"] do
        hook(view, "menu", %{"x" => 1, "y" => 2, "href" => href})
        refute has_element?(view, "#page-ctx-open")
        assert has_element?(view, "#page-ctx-link[data-copy-menu='#{href}']")
      end
    end

    @tag spec: "ontic.web.threads.req.image_copy"
    test "an image that is open leads the menu, and a toast says how a copy went", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/schedules")
      src = "/instances/annex/files/a/abc"
      image = %{"src" => src, "name" => "Pier.jpg", "open" => nil}
      hook(view, "menu", %{"x" => 1, "y" => 2, "href" => nil, "image" => image})

      assert has_element?(
               view,
               "#page-ctx-image-copy[data-copy-image='#{src}'] + #page-ctx-image-download[href='#{src}'] + [role=separator] + #page-ctx-annotate"
             )

      refute has_element?(view, "#page-ctx-image-open")

      render_hook(view, "shell_copied", %{"what" => "image"})
      assert has_element?(view, "#toasts", "Copied image")
      render_hook(view, "shell_copied", %{"what" => "image_failed"})
      assert has_element?(view, "#toasts", "Could not copy the image.")
    end
  end

  describe "the annotator on a page" do
    @tag spec: "ontic.web.shell.req.annotation_drafts"
    test "closing it tells the browser, which keeps the drawing for the next one", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/schedules")
      hook(view, "open", @open)
      assert has_element?(view, "dialog#annotator-layer #annotator[data-keys-dialog]")
      assert has_element?(view, "#annotator-earlier[hidden] #annotator-earlier-back")
      assert has_element?(view, ~s(#annotator-file[type=file][accept="image/*"]))
      assert has_element?(view, "#annotator-tool [role=radio][data-value=arrow]")
      assert has_element?(view, "#annotator-canvas.touch-none")
      assert has_element?(view, "#annotator-send[disabled]")
      # With no picture they still add their own with one tap.
      assert has_element?(view, "[data-annotate-failed] #annotator-add[data-annotate=use]")

      hook(view, "close", %{})
      refute has_element?(view, "#annotator-layer")
      assert_push_event(view, "annotator:closed", %{})
    end

    @tag spec: "ontic.web.shell.req.page_annotator"
    test "the thread they are in leads, then a new one, one they find or the Operator", %{
      conn: conn,
      s: s
    } do
      {:ok, view, _html} = live(conn, ~p"/chat/#{s.pm.slug}")

      hook(
        view,
        "open",
        Map.merge(@open, %{"thread" => s.pm.slug, "about" => ~s(button "Run free")})
      )

      assert has_element?(view, "#annotator-about", ~s(button "Run free"))
      assert goes_to(view) == s.pm.slug
      assert has_element?(view, "#annotator-destination-button", "This thread")
      assert has_element?(view, "#annotator-attach", "Add to message")

      hook(view, "captured", %{})
      refute has_element?(view, "#annotator-about")
      assert goes_to(view) == s.pm.slug

      pick(view, "operator")
      assert goes_to(view) == "operator"

      # A new thread has no message to add to yet.
      pick(view, "new")
      assert goes_to(view) == "new"
      refute has_element?(view, "#annotator-attach")

      pick(view, "other")
      assert has_element?(view, "#annotator-body[data-send-off]")
      # The open thread and Diagnose have their own places.
      refute has_element?(view, "#annotator-target-#{s.pm.slug}")
      refute has_element?(view, "#annotator-target-operator")

      view |> element("#annotator-find") |> render_change(%{"q" => "chief"})
      view |> element("#annotator-target-chief-of-staff") |> render_click()
      assert goes_to(view) == "chief-of-staff"
      refute has_element?(view, "#annotator-body[data-send-off]")
    end

    @tag spec: "ontic.web.shell.req.annotation_send"
    test "a linked machine's thread leads too, and says when only words get there", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/schedules")
      hook(view, "open", Map.put(@open, "thread", "peer:annex/triage-pm"))
      assert goes_to(view) == "peer:annex/triage-pm"
      assert has_element?(view, "#annotator-destination-button", "This thread on annex")
      assert has_element?(view, "#annotator-words-only", "annex gets your words, not the picture")
      refute has_element?(view, "#annotator-attach")
    end

    @tag spec: "ontic.web.shell.req.annotation_send"
    test "Another thread takes one on a linked machine", %{conn: conn} do
      agent = &%{"slug" => &1, "name" => &2, "key" => "chat:" <> &1, "open" => true}
      FleetStub.use_stub!()
      agents = [agent.("garden-pm", "Garden PM"), agent.("shed-pm", "Shed PM")]
      FleetStub.online!("annex", %{"agents" => agents, "protocol_version" => nil})
      {:ok, view, _html} = live(conn, ~p"/schedules")
      hook(view, "open", Map.put(@open, "thread", "peer:annex/shed-pm"))
      hook(view, "to", %{"to" => "other"})

      # An older Ontic still gets the words. The open thread is not another one.
      refute has_element?(view, "#annotator-target-peer-annex--shed-pm")
      view |> element("#annotator-target-peer-annex--garden-pm", "Garden PM") |> render_click()
      assert goes_to(view) == "peer:annex/garden-pm"
      assert has_element?(view, "#annotator-words-only", "annex gets your words, not the picture")
      refute has_element?(view, "#annotator-attach")

      # One that takes files into its field here has Add to message.
      snapshot = %{"agents" => agents, "protocol_version" => Ontic.Fleet.Protocol.version()}
      Ontic.Fleet.Store.update("annex", &%{&1 | snapshot: snapshot})
      hook(view, "open", Map.put(@open, "thread", "peer:annex/shed-pm"))
      assert has_element?(view, "#annotator-attach")

      Ontic.Fleet.Store.update("annex", &%{&1 | status: :offline})
      hook(view, "open", @open)
      hook(view, "to", %{"to" => "other"})
      assert has_element?(view, "#annotator-target-machine-annex[disabled]", "Out of reach")
    end

    @tag spec: "ontic.web.shell.req.annotation_send"
    test "the search lights the thread Enter picks, and the arrows pass one out of reach", %{
      conn: conn
    } do
      agent = &%{"slug" => &1, "name" => &2, "key" => "chat:" <> &1, "open" => true}
      FleetStub.use_stub!()

      FleetStub.online!("annex", %{
        "agents" => [agent.("beds", "Compost beds"), agent.("heap", "Compost heap")],
        "protocol_version" => nil
      })

      FleetStub.online!("barn", %{"agents" => [agent.("bins", "Compost bins")]})
      Ontic.Fleet.Store.update("barn", &%{&1 | status: :offline})

      {:ok, view, _html} = live(conn, ~p"/schedules")
      hook(view, "open", @open)
      pick(view, "other")
      assert lit(view) == "annotator-target-chief-of-staff"
      assert goes_to(view) == nil

      # The words can come with the key, before the filter does.
      beds = "annotator-target-peer-annex--beds"
      heap = "annotator-target-peer-annex--heap"
      hook(view, "step", %{"q" => "compost", "by" => 1})
      assert has_element?(view, "#annotator-target-machine-barn[disabled]")
      assert lit(view) == heap
      hook(view, "step", %{"q" => "compost", "by" => 1})
      assert lit(view) == beds
      hook(view, "step", %{"q" => "compost", "by" => -1})
      assert lit(view) == heap
      assert goes_to(view) == nil

      # Its machine is older and takes no pictures, so the browser leaves Send to them.
      hook(view, "go", %{"q" => "compost"})
      assert_reply(view, %{picked: true, words_only: true})
      assert goes_to(view) == "peer:annex/heap"
      assert has_element?(view, "#annotator-words-only", "annex gets your words, not the picture")

      # The filter for the same words comes late and changes nothing.
      view |> element("#annotator-find") |> render_change(%{"q" => "compost"})
      assert goes_to(view) == "peer:annex/heap"

      # Other words look for another one, so Send waits again.
      view |> element("#annotator-find") |> render_change(%{"q" => "beds"})
      assert lit(view) == beds
      assert goes_to(view) == nil

      # A click on a row the filter has taken away comes late and picks nothing.
      hook(view, "pick", %{"slug" => "chief-of-staff"})
      assert lit(view) == beds
      assert goes_to(view) == nil
      hook(view, "go", %{"q" => "beds"})
      assert_reply(view, %{picked: true})
      assert goes_to(view) == "peer:annex/beds"

      view |> element("#annotator-find") |> render_change(%{"q" => "bins"})
      hook(view, "pick", %{"slug" => "chief-of-staff"})
      hook(view, "pick", %{"slug" => "machine:barn"})
      hook(view, "go", %{"q" => "bins"})
      assert_reply(view, %{picked: false})
      assert has_element?(view, "#annotator-target-machine-barn[disabled]")
      refute has_element?(view, "#annotator-find-q[aria-activedescendant]")
      assert goes_to(view) == nil

      hook(view, "go", %{"q" => "chief"})
      assert_reply(view, %{picked: true, words_only: false})
      assert goes_to(view) == "chief-of-staff"
    end

    @tag spec: "ontic.web.shell.req.annotation_send"
    test "over a decision's dialog the answer leads, with the decision's own options", %{
      conn: conn,
      s: s
    } do
      hold = decision!(s.pm)
      {:ok, view, _html} = live(conn, ~p"/chat/#{s.pm.slug}")
      open = Map.merge(@open, %{"thread" => s.pm.slug, "decision" => hold.id})

      hook(view, "open", open)
      assert goes_to(view) == s.pm.slug

      hook(view, "open", Map.put(open, "deciding", true))
      assert goes_to(view) == "decision:" <> hold.id
      view |> element("#annotator-choice-form") |> render_change(%{"choice" => "Wait"})
      assert has_element?(view, "#annotator-to[data-choice='Wait']")
    end
  end

  describe "sending it" do
    @describetag spec: "ontic.web.shell.req.annotation_send"

    test "a thread here gets the picture, the page and their words once", %{
      conn: conn,
      s: s,
      log: log
    } do
      params = %{"send" => "true", "id" => "mfx3k2abcd"}
      assert %{"sent" => "Triage PM"} = send_to(conn, s.pm.slug, params)
      assert %{"sent" => "Triage PM"} = send_to(conn, s.pm.slug, params)

      prompt = prompt!(log, "Set all three up at once.")
      assert prompt["text"] =~ ~s(The "Schedules" page at `/schedules` in Ontic)

      assert [%{attachments: %{"images" => [%{"name" => "Schedules snapshot.png"}]}}] =
               Ontic.Repo.all(Ontic.Runtime.Inbox.Row)
    end

    test "a new thread starts with it and takes its name from their words", %{
      conn: conn,
      log: log
    } do
      assert %{"sent" => _name} = send_to(conn, "new", %{"send" => "true"})
      prompt!(log, "Set all three up at once.")
      assert [%{title: title}] = Ontic.Threads.list_standalone()
      assert title =~ "Set all three up"
    end

    test "a decision takes the picked option with their words and the picture as its note", %{
      conn: conn,
      s: s
    } do
      hold = decision!(s.pm)
      target = "decision:" <> hold.id

      assert %{"error" => "Pick an answer or write one."} =
               send_to(conn, target, %{"send" => "true", "comment" => ""}, 422)

      assert %{"sent" => "The import"} =
               send_to(conn, target, %{"send" => "true", "choice" => "Wait"})

      assert %{answer: %{"choice" => "Wait", "note" => note}} = Ontic.Holds.get(hold.id)
      assert note =~ "Set all three up at once."
      assert [_, path] = Regex.run(~r/picture at `([^`]+)`/, note)
      assert File.read!(path) == SnapStub.png()

      assert %{"error" => "Already decided elsewhere." <> _} =
               send_to(conn, target, %{"send" => "true", "choice" => "Wait"}, 422)
    end

    test "a decision of a linked machine takes the answer, the words and the picture", %{
      conn: conn
    } do
      row = linked_decision!()
      target = "decision:" <> row
      {:ok, view, _html} = live(conn, ~p"/schedules")
      hook(view, "open", Map.merge(@open, %{"decision" => row, "deciding" => true}))
      assert goes_to(view) == target
      assert has_element?(view, "#annotator-choice-form", "Wait")

      assert %{"error" => "Pick an answer or write one."} =
               send_to(conn, target, %{"send" => "true", "comment" => ""}, 422)

      refute_received {:file, _name, _bytes}

      assert %{"sent" => "The import"} =
               send_to(conn, target, %{"send" => "true", "choice" => "Wait"})

      assert_receive {:file, "Schedules snapshot.png", png}
      assert png == SnapStub.png()
      assert_receive {:decided, %{"decision" => "decide", "choice" => "Wait", "note" => note}}
      assert note =~ "Set all three up at once."
      assert note =~ ~s(The "Schedules" page at `/schedules` in Ontic)
      assert note =~ ~r/^Attached: Schedules snapshot.png \(work-/m

      # With no option picked their words are the answer.
      assert %{"sent" => "The import"} = send_to(conn, target, %{"send" => "true"})
      assert_receive {:decided, %{"note" => "Set all three up at once." <> _} = body}
      assert body["choice"] in [nil, ""]

      Ontic.Fleet.Store.update("annex", &put_in(&1.snapshot["waiting"], []))

      assert %{"error" => "Already decided elsewhere." <> _} =
               send_to(conn, target, %{"send" => "true", "choice" => "Wait"}, 422)
    end

    test "a decision of a linked machine on an older Ontic takes no drawing", %{conn: conn} do
      row = linked_decision!(%{"protocol_version" => nil})
      {:ok, view, _html} = live(conn, ~p"/schedules")
      hook(view, "open", Map.merge(@open, %{"decision" => row, "deciding" => true}))
      assert goes_to(view) == Ontic.Operator.slug()
    end

    test "a linked machine's thread gets the words and the picture", %{conn: conn} do
      test = self()
      Ontic.TestEnv.put(Ontic.Fleet, transport: FleetStub)

      FleetStub.online!("annex", %{}, fn conn ->
        send(test, {:peer, conn.request_path, Jason.decode!(Req.Test.raw_body(conn))})
        Req.Test.json(conn, %{"outcome" => "ok"})
      end)

      assert %{"sent" => "annex"} =
               send_to(conn, "peer:annex/triage-pm", %{"send" => "true", "id" => "mfx3k2abcd"})

      assert_receive {:peer, "/peer/v1/operator/threads/triage-pm/send", body}
      assert %{"message_id" => "drawing-mfx3k2abcd", "text" => text, "picture" => picture} = body
      assert text =~ "Set all three up at once."
      assert %{"name" => "Schedules snapshot.png", "png" => png} = picture
      assert Base.decode64!(png) == SnapStub.png()

      assert %{"error" => "This machine is no longer linked."} =
               send_to(conn, "peer:nowhere/triage-pm", %{"send" => "true"}, 422)
    end

    @tag spec: "ontic.platform.peer_answers"
    test "a linked machine that restarts gets it once it is back, under the same id", %{
      conn: conn
    } do
      test = self()
      Ontic.TestEnv.put(Ontic.Fleet, transport: FleetStub)
      {:ok, status} = Agent.start_link(fn -> 503 end)

      FleetStub.online!("annex", %{}, fn conn ->
        conn = Plug.Conn.put_status(conn, Agent.get(status, & &1))

        # The kept picture goes first, as a file.
        if String.ends_with?(conn.request_path, "/files") do
          id = "work-#{Ecto.UUID.generate()}-#{String.duplicate("a", 64)}.png"
          Req.Test.json(conn, %{"id" => id, "name" => "Schedules snapshot.png"})
        else
          send(test, {:peer, Jason.decode!(Req.Test.raw_body(conn))["message_id"]})
          Req.Test.json(conn, %{})
        end
      end)

      place = {"annex", "triage-pm"}
      params = %{"send" => "true", "id" => "mfx3k2abcd"}

      assert %{"sent" => "annex once it is back"} =
               send_to(conn, "peer:annex/triage-pm", params)

      assert_receive {:peer, "drawing-mfx3k2abcd"}
      assert [%{kept: "Sending to annex"}] = OnticWeb.ThreadLive.Kept.entries(place)

      Agent.update(status, fn _ -> 200 end)
      Oban.drain_queue(queue: :delivery, with_scheduled: true)
      assert_receive {:peer, "drawing-mfx3k2abcd"}
      assert OnticWeb.ThreadLive.Kept.entries(place) == []

      Agent.update(status, fn _ -> 500 end)

      assert %{"error" => "annex had an error, so it is not known whether this arrived there."} =
               send_to(conn, "peer:annex/triage-pm", %{params | "id" => "mfx3k2abce"}, 422)

      assert OnticWeb.ThreadLive.Kept.entries(place) == []
    end
  end

  describe "a comment on words they selected" do
    @describetag spec: "ontic.web.shell.req.selection_comment"

    @words %{
      "kind" => "quote",
      "label" => "Pull requests",
      "ref" => "/prs",
      "body" => "Two checks fail"
    }
    @lines %{
      "kind" => "diff_line",
      "path" => "lib/a.ex",
      "from" => 3,
      "to" => 4,
      "body" => "+one\n token"
    }

    defp comment(conn, chip, comment, status \\ 200) do
      params = %{
        "send" => "true",
        "target" => "triage-pm",
        "comment" => comment,
        "chip" => Jason.encode!(chip)
      }

      conn |> post(~p"/snaps", params) |> json_response(status)
    end

    test "opens on the words with no composer to put them on", %{conn: conn, s: s} do
      {:ok, view, _html} = live(conn, ~p"/chat/#{s.pm.slug}")
      hook(view, "open", Map.merge(@open, %{"thread" => s.pm.slug, "quote" => @lines}))

      assert has_element?(view, "#annotator-quote figcaption", "lib/a.ex:3-4")
      assert has_element?(view, "#annotator-quote blockquote", "+one")
      assert has_element?(view, "#annotator-stage[hidden]")
      assert goes_to(view) == s.pm.slug
      refute has_element?(view, "#annotator-attach")
    end

    test "sends the words, where they are and the comment", %{conn: conn, log: log} do
      assert %{"error" => "Draw or write something first."} = comment(conn, @words, " ", 422)

      assert %{"sent" => "Triage PM"} = comment(conn, @words, "Which two?")

      assert prompt!(log, "Which two?")["text"] =~
               "[Pull requests](/prs)\n> Two checks fail\n\nWhich two?"

      assert %{"sent" => "Triage PM"} = comment(conn, @lines, "Rename this")
      assert prompt!(log, "Rename this")["text"] =~ "`lib/a.ex:3-4`:\n```diff\n+one"
    end

    @tag :capture_log
    test "keeps a secret out of the message, and sends nothing it could not check", %{
      conn: conn,
      log: log
    } do
      Ontic.TestEnv.put(Ontic.Secrets, impl: Ontic.FoundSecrets)
      found = %{@words | "body" => "It prints ghp_" <> String.duplicate("a", 36)}
      comment(conn, found, "Is this live?")
      text = prompt!(log, "Is this live?")["text"]
      assert text =~ "[redacted]"
      refute text =~ "ghp_"

      Ontic.TestEnv.put(Ontic.Secrets, impl: Ontic.UnfinishedSecrets)
      assert %{"error" => words} = comment(conn, @words, "Not checked", 422)
      assert words =~ "could not be checked"
    end
  end

  describe "the handoff to another thread" do
    @tag spec: "ontic.web.shell.req.page_snap_handoff"
    test "the Operator opens with the picture, the page and their comment ready to send, running free",
         %{conn: conn, log: log} do
      path = send_snap(conn, "operator")
      {:ok, view, _html} = live(conn, path)

      assert has_element?(view, "#composer [data-draft-image]", "Schedules snapshot.png")
      assert has_element?(view, "[data-chip=page]", "Schedules")
      assert has_element?(view, "[data-chip=page]", "390 px, dark (reloaded)")

      assert_push_event(view, "composer:prefill", %{
        thread: "operator",
        text: "Set all three up at once."
      })

      # Nothing is sent until they send it.
      assert FakeHarness.prompts(log) == []

      view
      |> element("#composer")
      |> render_hook("send", %{"text" => "Set all three up at once.", "message_id" => "m-snap"})

      Ontic.RuntimeCase.eventually(fn ->
        Enum.any?(FakeHarness.prompts(log), &(&1["text"] =~ "Set all three up at once."))
      end)

      prompt = Enum.find(FakeHarness.prompts(log), &(&1["text"] =~ "Set all three up"))
      assert prompt["text"] =~ ~s(The "Schedules" page at `/schedules` in Ontic)

      assert Ontic.RuntimeCase.eventually(fn ->
               has_element?(
                 view,
                 "[data-entry=you] [data-bubble]",
                 ~r/^Set all three up at once\.$/
               )
             end)

      assert has_element?(
               view,
               "[data-entry=you] button[aria-expanded=false][id$='-context-toggle']"
             )

      assert has_element?(view, "[data-entry=you] .hidden[id$='-context']", "Schedules")
      assert has_element?(view, "[data-entry=you] img")

      session = Ontic.Repo.get_by!(Ontic.Sessions.Session, agent_id: diagnose().id)
      assert Ontic.Runtime.info(session.id).mode == :run_free

      # The link worked once; opened again it says so and adds nothing.
      {:ok, again, _html} = live(conn, path)
      assert has_element?(again, "#toast-error", "That snapshot is out of date")
      refute has_element?(again, "[data-chip]")
    end
  end

  defp diagnose, do: Ontic.Agents.get("operator")
end
