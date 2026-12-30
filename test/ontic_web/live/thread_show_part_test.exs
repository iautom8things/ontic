defmodule OnticWeb.ThreadShowPartTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [await_event: 2, await_status: 2]

  alias Ontic.{FakeHarness, Repo, Runtime, Tools, ToolsHelpers}
  alias Ontic.Sessions.Session
  alias OnticWeb.{PartComponents, ThreadCost}

  setup :register_and_log_in_owner

  setup do
    owner = self()
    ToolsHelpers.clean_secrets(%{})
    %{pm: pm} = ToolsHelpers.seed!()
    fake = FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    {:ok, id} = Runtime.start_session(pm, kind: :chat, limits: %{pace: false})
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    await_event(id, {:session_started, _})
    %{id: id, ctx: ToolsHelpers.ctx(Repo.get!(Session, id)), log: fake.log}
  end

  @tag spec: "ontic.web.threads.req.shown_charts"
  test "a chart lands in reply order and switches to the first 20 rows", %{
    conn: conn,
    id: id,
    ctx: ctx
  } do
    {:ok, view, _} = live(conn, ~p"/chat/triage-pm")
    render_async(view)
    input = ThreadCost.chart("bar", ThreadCost.points(25))
    call = call!(ctx, "c-chart", input)

    replay!(id, [
      %{event: "text_delta", message_id: "before", text: "Here is the chart."},
      %{event: "message_done", message_id: "before"},
      %{event: "tool_started", name: call.name, input: call.input, call_id: call.call_id},
      %{event: "tool_updated", status: "completed", output: call.output, call_id: call.call_id},
      %{event: "text_delta", message_id: "after", text: "I used the last 25 turns."},
      %{event: "message_done", message_id: "after"}
    ])

    render_async(view)
    doc = view |> render() |> LazyHTML.from_fragment()
    ids = doc |> LazyHTML.query("#entries > [id]") |> LazyHTML.attribute("id")

    assert ["entry-msg-before", "entry-part-c-chart", "entry-msg-after"] ==
             Enum.filter(
               ids,
               &(&1 in ["entry-msg-before", "entry-part-c-chart", "entry-msg-after"])
             )

    refute has_element?(view, "#part-c-chart .o-chart-bar:nth-child(13)")
    view |> element("#part-c-chart-expand-bars") |> render_click()
    assert has_element?(view, "#part-c-chart .o-chart-bar:nth-child(25)")
    view |> element("#part-c-chart-view-table") |> render_click()
    assert has_element?(view, "#part-c-chart-view-table[aria-checked=true]")
    refute has_element?(view, "#part-c-chart .o-chart-bars")
    assert has_element?(view, "#part-c-chart #part-c-chart-table")
    assert has_element?(view, "#part-c-chart p", "Showing first 20 of 25 rows.")

    doc = view |> render() |> LazyHTML.from_fragment()
    assert doc |> LazyHTML.query("#part-c-chart-table tbody tr") |> Enum.count() == 20
    view |> element("#part-c-chart-expand-rows") |> render_click()
    assert has_element?(view, "#part-c-chart-table tbody tr:nth-child(25)")
    view |> element("#part-c-chart-expand-rows") |> render_click()
    refute has_element?(view, "#part-c-chart-table tbody tr:nth-child(21)")
  end

  @tag spec: "ontic.web.threads.req.shown_charts"
  test "a chart with its rows is drawn at once, and one in a file holds its place" do
    entry = %{id: "part-c", type: :part, ref: %{id: "p-1", source: nil}, mode: "chart"}
    inline = Map.put(entry, :input, ThreadCost.chart("line", ThreadCost.points(4)))
    filed = put_in(inline, [:input, "spec", "data"], %{"path" => "/tmp/points.json"})

    assert %{validation: {:ok, %{points: [_, _, _, _]}}} = PartComponents.check_inline(inline)
    assert PartComponents.check_inline(filed) == filed

    waiting = render_component(&PartComponents.part/1, entry: filed)
    assert waiting =~ ~s(aria-busy="true")
    assert waiting =~ "<svg"
    refute waiting =~ ~s(id="part-c")
  end

  defp widget(spec \\ %{}, top \\ %{}) do
    Map.merge(
      %{
        "kind" => "html",
        "spec" =>
          Map.merge(
            %{"title" => "Pricing", "html" => ~s(<button id="buy">Start trial</button>)},
            spec
          )
      },
      top
    )
  end

  defp history!(calls) do
    at = DateTime.utc_now()

    FakeHarness.put_env(FakeHarness,
      history: [
        %{message_id: "prompt", role: :user, at: at, text: "Show me the pricing card", tools: []},
        %{message_id: "widget-message", role: :assistant, at: at, text: "", tools: calls}
      ]
    )
  end

  # Opens the widget beside the thread, as its card's button does, and gives its frame's address.
  defp open_widget(view, id) do
    render_hook(view, "open_workbench", %{"id" => id})
    assert has_element?(view, "#thread-workbench[data-state=open] #workbench-widget")

    [src] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#workbench-frames[data-key='#{id}']")
      |> LazyHTML.attribute("data-src")

    src
  end

  @tag spec: ["ontic.web.threads.req.shown_widgets", "ontic.web.threads.req.earlier_history"]
  test "Personal widgets keep their domain in the tail and Show earlier after switching to Work",
       %{
         conn: conn,
         ctx: ctx
       } do
    {:ok, thread} =
      Ontic.Threads.create_standalone(%{harness: :codex, profile: "team"}, by: :owner)

    agent = Ontic.Agents.get(thread.agent_id)
    start = DateTime.add(DateTime.utc_now(), -60)
    attrs = [thread_id: thread.id, status: :ended, pointer: %{"id" => "shared"}]

    personal =
      ToolsHelpers.session!(
        agent,
        attrs ++ [profile: "personal", domain: :personal, started_at: start]
      )

    work =
      ToolsHelpers.session!(
        agent,
        attrs ++
          [
            profile: "team",
            domain: :work,
            parent_session_id: personal.id,
            started_at: DateTime.add(start, 10)
          ]
      )

    prompt = fn n ->
      %{
        message_id: "prompt-#{n}",
        role: :user,
        at: DateTime.add(start, n),
        text: "Show pricing",
        tools: []
      }
    end

    card = fn n, session_id ->
      call = call!(ctx, "card-#{n}", widget())
      tools = if session_id, do: [call], else: [Map.delete(call, :ended_at)]

      %{
        message_id: "reply-#{n}",
        role: :assistant,
        at: DateTime.add(start, n),
        text: "",
        tools: tools,
        session_id: session_id
      }
    end

    history =
      [prompt.(1), card.(1, personal.id), prompt.(2), card.(2, nil)] ++
        Enum.map(3..11, prompt) ++ [card.(11, work.id)]

    FakeHarness.put_env(FakeHarness, history: history)
    OnticWeb.DomainFocus.set(:work)
    {:ok, view, _} = live(conn, ~p"/chat/#{thread.id}")
    render_async(view)
    refute has_element?(view, "#part-card-1")
    # One of the other domain keeps its place in the page, out of sight.
    assert has_element?(view, "#part-card-2[data-widget-domain=personal][hidden]")
    assert has_element?(view, "#part-card-11[data-widget-domain=work]:not([hidden])")
    work_src = open_widget(view, "part-card-11")
    refute has_element?(view, "#workbench-row-part-card-2")
    assert conn |> get(work_src) |> html_response(200) =~ "Start trial"

    view |> element("#show-earlier") |> render_click()
    render_async(view)
    assert has_element?(view, "#part-card-1[data-widget-domain=personal][hidden]")

    OnticWeb.DomainFocus.set(:personal)
    render_async(view)
    src = open_widget(view, "part-card-1")
    assert has_element?(view, "#workbench-frames[data-domain=personal]")

    for focus <- [:personal, :all] do
      OnticWeb.DomainFocus.set(focus)
      assert conn |> get(src) |> html_response(200) =~ "Start trial"
    end

    OnticWeb.DomainFocus.set(:work)
    assert conn |> get(src) |> response(404) == ""
  end

  defp page(conn) do
    {:ok, view, _} = live(conn, ~p"/chat/triage-pm")
    render_async(view)
    view
  end

  @tag spec: ["ontic.web.threads.req.shown_widgets", "ontic.access.req.sixty_day_session"]
  test "a large widget stays out of the thread and only loads in the same login and focus",
       %{conn: conn, owner: owner, ctx: ctx} do
    image = Base.encode64(Ontic.Parts.SnapStub.png())
    body = String.duplicate(~s(<img src="data:image/png;base64,#{image}">), 2400)
    assert byte_size(body) > 256 * 1024
    history!([call!(ctx, "large", widget(%{"html" => body, "inherit_theme" => true}))])
    view = page(conn)
    page = render(view)
    refute page =~ image
    assert byte_size(render(element(view, "#part-large"))) < 32 * 1024

    src = open_widget(view, "part-large")
    refute render(view) =~ image
    document = conn |> get(src) |> html_response(200)
    assert document =~ body
    assert document =~ ~s(id="ontic-look")
    assert redirected_to(get(build_conn(), src)) == "/login"
    assert build_conn() |> log_in_user(owner) |> get(src) |> response(404) == ""
    assert conn |> get(src <> "x") |> response(404) == ""
    OnticWeb.DomainFocus.set(:work)
    assert conn |> get(src) |> html_response(200) =~ body
    OnticWeb.DomainFocus.set(:personal)
    assert conn |> get(src) |> response(404) == ""
  end

  @tag spec: ["ontic.web.threads.req.shown_widgets", "ontic.web.threads.req.workbench_frames"]
  test "a widget runs in one frame sandboxed to scripts alone, under its controls", %{
    conn: conn,
    ctx: ctx
  } do
    history!([call!(ctx, "c-widget", widget())])
    view = page(conn)
    # In the thread it is a card, and nothing of it is registered before it is opened.
    assert has_element?(view, "section#part-c-widget[data-marker]", "Pricing")
    assert has_element?(view, "#thread[data-workbench]")
    refute has_element?(view, "#entries iframe")
    assert has_element?(view, "#workbench-frames[phx-update=ignore]:not([data-src])")
    src = open_widget(view, "part-c-widget")

    # The hook makes each frame from the one drawn here.
    [frame] =
      Regex.run(~r/<template id="workbench-frame-template".*?<\/template>/s, render(view))
      |> hd()
      |> then(&Regex.run(~r/<iframe.*<\/iframe>/s, &1))
      |> hd()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("iframe")
      |> Enum.to_list()

    assert LazyHTML.attribute(frame, "sandbox") == ["allow-scripts"]
    assert LazyHTML.attribute(frame, "referrerpolicy") == ["no-referrer"]
    assert LazyHTML.attribute(frame, "allow") == [""]
    assert LazyHTML.attribute(frame, "srcdoc") == []
    assert LazyHTML.attribute(frame, "src") == []
    [policy] = conn |> get(~p"/chat/triage-pm") |> get_resp_header("content-security-policy")
    assert policy =~ "frame-src 'self'"
    assert conn |> put_req_header("sec-fetch-dest", "document") |> get(src) |> response(404) == ""
    response = conn |> put_req_header("sec-fetch-dest", "iframe") |> get(src)

    assert get_resp_header(response, "content-security-policy") == [
             "sandbox allow-scripts; frame-ancestors 'self'; " <> Ontic.Parts.Html.csp()
           ]

    assert get_resp_header(response, "cache-control") == ["private, no-store"]
    srcdoc = html_response(response, 200)

    assert srcdoc =~
             ~s(<meta http-equiv="Content-Security-Policy" content="#{Ontic.Parts.Html.csp()}">)

    assert srcdoc =~ ~s(<button id="buy">Start trial</button>)
    refute render(view) =~ "allow-same-origin"

    assert has_element?(view, "#workbench-widget h3", "Pricing")
    assert has_element?(view, "#workbench-widget-theme [role=radio][data-value=dark]")
    assert has_element?(view, "#workbench-widget-width [role=radio][data-value=phone]")
    assert has_element?(view, "#workbench-widget-comment[aria-pressed=false]")
    assert has_element?(view, "#workbench-widget h3 #workbench-widget-hint[hidden][role=status]")
    assert has_element?(view, "#workbench-widget-snap")
    assert has_element?(view, "#workbench-widget-pick textarea")
    refute has_element?(view, "#annotator")

    # Its row in the list, and closed it is still the open one.
    view |> element("#workbench-row-part-c-widget") |> has_element?() |> refute()
    render_hook(view, "close_workbench", %{})
    assert has_element?(view, "#thread-workbench[data-state=closed] #workbench-frames[data-src]")
  end

  @tag spec: "ontic.web.threads.req.widget_comments"
  test "an element they pick rides as a chip and goes before their message", %{
    conn: conn,
    ctx: ctx,
    id: id,
    log: log
  } do
    call = call!(ctx, "c-pick", widget())
    history!([call])
    view = page(conn)
    "p-" <> _ = ref = Jason.decode!(call.output)["part_ref"]

    pick = %{
      "kind" => "element",
      "part" => ref,
      "label" => "Pricing",
      "selector" => "#buy",
      "name" => ~s(button "Start trial"),
      "text" => "Start trial",
      "html" => ~s(<button id="buy">Start trial</button>),
      "rect" => %{"x" => 8, "y" => 8, "w" => 90, "h" => 21},
      "viewport" => %{"w" => 768, "h" => 320},
      "theme" => "dark",
      "width" => "desktop",
      "comment" => "Make this the loudest thing on the card."
    }

    view |> element("#workbench-frames") |> render_hook("chip-add", pick)
    assert has_element?(view, "#composer-chips [data-chip=element]", "Pricing")
    assert has_element?(view, "#composer-chips [data-chip=element]", ~s(button "Start trial"))

    view |> element("#workbench-frames") |> render_hook("chip-add", %{pick | "rect" => "big"})
    view |> element("#workbench-frames") |> render_hook("chip-add", %{pick | "part" => "p-x"})

    assert view
           |> render()
           |> LazyHTML.from_fragment()
           |> LazyHTML.query("[data-chip=element]")
           |> Enum.count() == 1

    view
    |> element("#composer")
    |> render_hook("send", %{"text" => "Thanks.", "message_id" => "m-pick"})

    await_event(id, {:turn_done, _})

    assert Enum.any?(
             FakeHarness.prompts(log),
             &(&1["text"] =~ ~s(On `#buy` in the "Pricing" widget (#{ref}, desktop width, dark;) and
                 &1["text"] =~
                   "> Make this the loudest thing on the card.\n```html\n<button id=\"buy\">")
           )
  end

  @tag spec: "ontic.web.threads.req.widget_annotator"
  test "Snap and draw captures the widget the page validated and answers its PNG or the failure",
       %{
         conn: conn,
         ctx: ctx
       } do
    Ontic.TestEnv.put(:part_snap, Ontic.Parts.SnapStub)
    history!([call!(ctx, "c-snap", widget())])
    view = page(conn)
    png = Base.encode64(Ontic.Parts.SnapStub.png())

    view
    |> element("#workbench-frames")
    |> render_hook("part_snap", %{"part" => "part-c-snap", "width" => "phone", "theme" => "dark"})

    assert_push_event(view, "part:snapped", %{part: "part-c-snap", png: ^png})

    Ontic.TestEnv.put(:part_snap_result, {:error, :busy})

    view
    |> element("#workbench-frames")
    |> render_hook("part_snap", %{
      "part" => "part-c-snap",
      "width" => "desktop",
      "theme" => "light"
    })

    assert_push_event(view, "part:snap_failed", %{part: "part-c-snap"})

    view
    |> element("#workbench-frames")
    |> render_hook("part_snap", %{"part" => "part-nope", "width" => "desktop", "theme" => "light"})

    assert_push_event(view, "part:snap_failed", %{part: "part-nope"})
  end

  defp call!(ctx, id, input) do
    {:ok, result} = Tools.call(ctx, "thread.show_part", input)

    %{
      call_id: id,
      name: "mcp__ontic__thread_show_part",
      input: input,
      output: Jason.encode!(result),
      ended_at: DateTime.to_iso8601(DateTime.utc_now())
    }
  end

  defp replay!(id, events) do
    file = Path.join(Ontic.TestTmp.dir!("chart-live"), "replay.jsonl")
    File.write!(file, Enum.map_join(events, "\n", &Jason.encode!/1) <> "\n")
    :ok = Runtime.send_message(id, "chart-live", "!replay #{file}")
    await_event(id, {:turn_done, _})
    await_status(id, :idle)
  end
end
