defmodule OnticWeb.PageSnapTest do
  # Annotate page on Ontic's own pages: the ways in, the annotator it opens
  # and where the snapshot goes, through to the target thread's composer.
  # assets/js/page_snap.js drives it; test/ontic/parts/snap_host_test.exs
  # runs its picker and the capture in a real browser.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.{FakeHarness, ToolsHelpers}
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

  defp send_snap(conn, target, params \\ %{}) do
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

    conn |> post(~p"/snaps", params) |> json_response(200) |> Map.fetch!("path")
  end

  describe "the ways in" do
    @tag spec: ["ontic.web.shell.req.page_annotator", "ontic.web.shell.req.palette_streaming"]
    test "a right click on the page offers Annotate page and the picker, and a link keeps its own items first",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/schedules")

      hook(view, "menu", %{"x" => 900, "y" => 420, "href" => nil})
      assert has_element?(view, "#page-ctx-menu[data-x='900'][data-y='420']")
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
      assert has_element?(view, "#annotator-attach[disabled]")
      # With no picture they still add their own with one tap.
      assert has_element?(view, "[data-annotate-failed] #annotator-add[data-annotate=use]")

      hook(view, "close", %{})
      refute has_element?(view, "#annotator-layer")
      assert_push_event(view, "annotator:closed", %{})
    end

    @tag spec: "ontic.web.shell.req.page_annotator"
    test "in a thread it attaches here, or goes to Diagnose or a thread they find", %{
      conn: conn,
      s: s
    } do
      {:ok, view, _html} = live(conn, ~p"/chat/#{s.pm.slug}")

      hook(
        view,
        "open",
        Map.merge(@open, %{
          "thread" => s.pm.slug,
          "about" => ~s(button "Run free")
        })
      )

      assert has_element?(view, "#annotator-about", ~s(button "Run free"))
      assert has_element?(view, "#annotator-to[data-to=this]")
      assert has_element?(view, "#annotator-attach", "Attach to this thread")

      hook(view, "captured", %{})
      refute has_element?(view, "#annotator-about")
      assert has_element?(view, "#annotator-to[data-to=this]")

      view |> element("#annotator-destination-diagnose") |> render_click()
      assert has_element?(view, "#annotator-to[data-to=diagnose]")

      view |> element("#annotator-destination-other") |> render_click()
      assert has_element?(view, "#annotator-body[data-attach-off]")
      assert has_element?(view, "#annotator-attach", "Pick a thread")
      # The open thread and Diagnose have their own segments.
      refute has_element?(view, "#annotator-target-#{s.pm.slug}")
      refute has_element?(view, "#annotator-target-diagnose")

      view |> element("#annotator-find") |> render_change(%{"q" => "chief"})
      view |> element("#annotator-target-chief-of-staff") |> render_click()
      assert has_element?(view, "#annotator-to[data-to=chief-of-staff]")
      refute has_element?(view, "#annotator-body[data-attach-off]")
      assert has_element?(view, "#annotator-attach", "Attach to Chief of staff")
    end
  end

  describe "the handoff to another thread" do
    @tag spec: "ontic.web.shell.req.page_snap_handoff"
    test "Diagnose opens with the picture, the page and their comment ready to send, running free",
         %{conn: conn, log: log} do
      path = send_snap(conn, "diagnose")
      {:ok, view, _html} = live(conn, path)

      assert has_element?(view, "#composer [data-draft-image]", "Schedules snapshot.png")
      assert has_element?(view, "[data-chip=page]", "Schedules")
      assert has_element?(view, "[data-chip=page]", "390 px, dark (reloaded)")

      assert_push_event(view, "composer:prefill", %{
        thread: "diagnose",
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

  defp diagnose, do: Ontic.Agents.get("diagnose")
end
