defmodule OnticWeb.ArtifactsDrawerTest do
  # The Artifacts pane (ontic.artifacts.drawer) on a thread, an agent and a
  # project, over nodes the turn check linked and a stubbed Exoterm reader.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest

  alias Ontic.{Agents, Projects, Repo, Threads, Turns}
  alias Ontic.Artifacts.Exoterm
  alias Ontic.Sessions.Session
  alias OnticWeb.ArtifactsDrawer

  defmodule Reader do
    @behaviour Exoterm
    @impl Exoterm
    def read("ex-gone"), do: {:error, "Exoterm has no such page for you."}
    def read("ex-md"), do: {:ok, %{source: "# Week two\n\nGood.", type: "markdown", version: 2}}

    def read(_id),
      do: {:ok, %{source: "<h1>Retries by hour</h1>", type: "html", version: 3}}
  end

  defmodule Stored do
    # The harness storage a widget's HTML is read back from.
    def history(%{"id" => "gated"}) do
      case Ontic.Env.get(:artifacts_older_gate) do
        pid when is_pid(pid) ->
          older_task = List.first(Process.get(:"$callers", []))
          send(pid, {:older_entered, self(), older_task})

          receive do
            {:release, :widget} -> history(%{"id" => "old"})
            {:release, :empty} -> {:ok, []}
          end

        _none ->
          history(%{"id" => "old"})
      end
    end

    def history(_pointer) do
      spec = %{"title" => "Queue layout", "html" => "<p>queue</p>"}

      tools = [
        %{
          call_id: "c-widget",
          name: "mcp__ontic__thread_show_part",
          input: %{"kind" => "html", "spec" => spec},
          output: ~s({"part_ref":"p-aaaaaaaaaaaaaaaa"})
        }
      ]

      {:ok,
       [
         %{
           role: :assistant,
           message_id: "m-1",
           text: "",
           at: DateTime.to_iso8601(DateTime.utc_now()),
           tools: tools
         }
       ]}
    end
  end

  setup :register_and_log_in_owner

  setup do
    Ontic.TestEnv.put(Exoterm, reader: Reader)
    Ontic.TestEnv.put(Ontic.Harness, modules: %{claude: Stored})
    project = Projects.get_by_slug("triage")
    pm = Agents.get("triage-pm")
    {:ok, thread} = Threads.create(project, %{title: "Poller retries"}, by: :owner)
    {:ok, other} = Threads.create(project, %{title: "Week two"}, by: :owner)

    %{project: project, pm: pm, thread: thread, other: other}
  end

  defp session!(agent, thread, attrs \\ %{}) do
    Repo.insert!(
      struct!(
        %Session{
          agent_id: agent.id,
          agent_version_id: Agents.current_version(agent).id,
          kind: :chat,
          harness: :claude,
          model: "opus",
          profile: "work",
          domain: :work,
          project_id: agent.project_id,
          thread_id: thread && thread.id,
          status: :ended,
          started_at: DateTime.utc_now(),
          ended_at: DateTime.utc_now()
        },
        attrs
      )
    )
  end

  defp made!(session, seq, name, input, output, answer \\ "") do
    id = "c-#{System.unique_integer([:positive])}"

    events = [
      {:tool_started, %{call_id: id, name: name, kind: :tool}},
      {:tool_updated, %{call_id: id, status: :completed, summary: ""}},
      {:text_delta, %{message_id: "a-#{seq}", text: answer}}
    ]

    output = if is_binary(output), do: output, else: Jason.encode!(output)

    %{artifacts: [%{id: node}]} =
      Turns.check(session, seq, events, %{id => %{input: input, output: output}})

    "n-" <> node
  end

  defp exoterm!(session, seq, id, title) do
    made!(session, seq, "mcp__exoterm-artifacts__artifact_publish", %{"type" => "html"}, %{
      id: id,
      url: "/artifacts/#{id}",
      title: title,
      version: 1
    })
  end

  defp open!(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    view |> element("#artifacts-toggle") |> render_click()
    assert has_element?(view, "#page-overlays #artifacts-sheet-scrim + #artifacts-sheet")
    refute has_element?(view, "#main #artifacts-sheet")
    # The list, then the widgets older sessions showed.
    render_async(view)
    render_async(view)
    view
  end

  defp pick!(view, key) do
    view |> element("#artifact-pick-" <> key) |> render_click()
    render_async(view)
  end

  defp has_row?(view, key), do: has_element?(view, "#artifact-row-" <> key)

  describe "closed and empty" do
    @tag spec: "ontic.artifacts.button"
    test "closed it is one button with its count, and no row until they open it", ctx do
      exoterm!(session!(ctx.pm, ctx.thread), 1, "ex-1", "Retry report")
      {:ok, view, _html} = live(ctx.conn, "/chat/#{ctx.thread.id}")
      render_async(view)

      assert has_element?(view, "#thread-more #artifacts-toggle[aria-expanded=false]")
      assert has_element?(view, "#artifacts-count", "1")
      refute has_element?(view, "#artifacts-sheet")
      refute render(view) =~ "Retry report"
      assert view |> element("#artifacts-drawer") |> render() |> byte_size() < 1_500
    end

    @tag spec: "ontic.artifacts.button"
    test "a turn that makes something moves the count on an open page", ctx do
      Ontic.FakeHarness.setup()
      owner = self()
      on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
      {:ok, id} = Ontic.Runtime.start_session(ctx.pm, thread_id: ctx.thread.id)
      Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Runtime.topic(id))

      {:ok, view, _html} = live(ctx.conn, "/chat/#{ctx.thread.id}")
      render_async(view)
      refute has_element?(view, "#artifacts-count")

      file = "/srv/poller/made.html"
      :ok = Ontic.Runtime.send_message(id, "m-1", "!tool Write #{file}\n!tool_done\n!reply done")
      assert_receive {:session, ^id, {:turn_report, %{artifacts: [%{path: ^file}]}}}, 5_000

      # The page gets the same broadcast, then reads the count off itself.
      assert Ontic.RuntimeCase.eventually(fn ->
               render_async(view)
               has_element?(view, "#artifacts-count", "1")
             end)
    end
  end

  describe "the list" do
    @tag spec: ["ontic.artifacts.drawer", "ontic.artifacts.scenario.every_session"]
    test "the scope moves from this thread to the whole project", ctx do
      mine = exoterm!(session!(ctx.pm, ctx.thread), 1, "ex-1", "Retry report")
      theirs = exoterm!(session!(ctx.pm, ctx.other), 4, "ex-2", "Week one")
      chief = session!(Agents.get("chief-of-staff"), nil, %{project_id: ctx.project.id})
      brief = exoterm!(chief, 1, "ex-3", "Chief brief")

      view = open!(ctx.conn, "/chat/#{ctx.thread.id}")
      assert has_element?(view, "#artifacts-scope-thread[aria-checked=true]", "This thread")
      assert has_row?(view, mine)
      refute has_row?(view, theirs)

      view |> element("#artifacts-scope-project", "Whole project") |> render_click()
      render_async(view)
      assert has_row?(view, mine)
      assert has_row?(view, theirs)
      assert has_row?(view, brief)
      assert has_element?(view, "#artifact-turn-#{theirs}", "Week two")
    end

    @tag spec: "ontic.artifacts.drawer"
    test "path titles lead with the filename and keep the full path for search and reading",
         ctx do
      session = session!(ctx.pm, ctx.thread)

      titles = [
        "/srv/demo/notes/2026-12-28-architecture-notes.md",
        "~/file.md",
        "~/notes/second draft.md",
        "docs/AGENT.md"
      ]

      files =
        for {title, seq} <- Enum.with_index(titles, 1) do
          {exoterm!(session, seq, "file-#{seq}", title), title}
        end

      view = open!(ctx.conn, "/chat/#{ctx.thread.id}")

      for {key, title} <- files do
        pick = "#artifact-pick-#{key}"
        assert has_element?(view, "#{pick}[title='#{title}'] .sr-only", title)
        assert has_element?(view, "#{pick} .text-ink", Path.basename(title))
        refute has_element?(view, "#{pick} .text-ink", Path.dirname(title))
        assert has_element?(view, "#{pick} .text-graphite", Path.dirname(title))
      end

      view |> element("#artifacts-find") |> render_click()
      view |> form("#artifacts-search", %{q: "/demo/notes"}) |> render_change()
      assert has_element?(view, "#artifacts-rows .text-ink", "2026-12-28-architecture-notes.md")
      refute has_element?(view, "#artifacts-rows .text-ink", "AGENT.md")
    end

    @tag spec: "ontic.artifacts.drawer"
    test "titles without a file path stay whole even when they contain slashes", ctx do
      session = session!(ctx.pm, ctx.thread)

      titles = [
        "Harbor API report",
        "https://example.org/harbor.md",
        "Q1/Q2",
        "Example.run/1",
        "/usage vs /chat",
        "feat/example",
        "/notes/reports/",
        "/notes/archive.md/",
        "/notes/.env",
        "/",
        "draft.md"
      ]

      rows =
        for {title, seq} <- Enum.with_index(titles, 1) do
          {exoterm!(session, seq, "report-#{seq}", title), title}
        end

      view = open!(ctx.conn, "/chat/#{ctx.thread.id}")

      for {key, title} <- rows do
        assert has_element?(view, "#artifact-pick-#{key}:not([title]) .text-ink", title)
      end
    end

    @tag spec: "ontic.artifacts.drawer"
    test "search and the provider filter narrow it as they type", ctx do
      session = session!(ctx.pm, ctx.thread)
      report = exoterm!(session, 1, "ex-1", "Retry report")

      chart =
        made!(session, 2, "Artifact", %{"title" => "Retry chart"}, "https://claude.ai/artifact/r")

      view = open!(ctx.conn, "/chat/#{ctx.thread.id}")
      assert has_row?(view, report) and has_row?(view, chart)
      refute has_element?(view, "#artifacts-search, #artifacts-filter")
      view |> element("#artifacts-find[aria-expanded=false]") |> render_click()
      assert has_element?(view, "header.grid-cols-1 #artifacts-filter.flex-wrap")

      view |> form("#artifacts-search", %{q: "chart"}) |> render_change()
      refute has_row?(view, report)
      assert has_row?(view, chart)

      view |> element("#artifacts-filter-exoterm") |> render_click()
      assert has_element?(view, "#artifacts-empty", "Nothing matches.")

      view |> form("#artifacts-search", %{q: ""}) |> render_change()
      assert has_row?(view, report)
      refute has_row?(view, chart)
      assert has_element?(view, "#artifacts-filter-exoterm[aria-pressed=true]")
      assert has_element?(view, "#artifacts-filter-all[aria-pressed=false]")

      # With the field away nothing is narrowed any more.
      view |> element("#artifacts-find[aria-expanded=true]") |> render_click()
      assert has_row?(view, report) and has_row?(view, chart)
    end

    @tag spec: "ontic.artifacts.drawer"
    test "a row jumps to its turn, copies its link and opens its menu", ctx do
      session = session!(ctx.pm, ctx.thread)
      key = exoterm!(session, 7, "ex-1", "Retry report")
      url = "https://exoterm.dev/artifacts/ex-1"
      turn = "/chat/#{ctx.thread.id}?turn=7&session=#{session.id}"

      view = open!(ctx.conn, "/chat/#{ctx.thread.id}")
      assert view |> element("#artifact-turn-#{key}") |> render() =~ Plug.HTML.html_escape(turn)

      {:ok, page, _html} = live(ctx.conn, "/agents/triage-pm?artifacts=1")
      render_async(page)
      assert has_element?(page, "#artifact-open-#{key}[href='#{url}'][target=_blank]")
      assert has_element?(page, "#artifact-copy-#{key}[data-copy-menu='#{url}']")

      refute has_element?(view, "#artifacts-ctx-menu")

      view
      |> element("#artifacts-menus")
      |> render_hook("ctx_open", %{row: "artifact-row-" <> key, x: 10, y: 20})

      assert has_element?(view, "#artifacts-ctx-menu #artifacts-ctx-open[href='#{url}']")
      assert has_element?(view, "#artifacts-ctx-turn", "Go to its turn")
      view |> element("#artifacts-ctx-copy[data-copy-menu='#{url}']") |> render_click()
      refute has_element?(view, "#artifacts-ctx-menu")
    end

    @tag spec: "ontic.artifacts.drawer"
    test "an address that is no web address shows as text, with no link", ctx do
      key = exoterm!(session!(ctx.pm, ctx.thread), 7, "ex-1", "Retry report")
      "n-" <> id = key
      node = Repo.get!(Ontic.Ontology.Node, id)
      url = "file:///srv/demo.html"
      props = Map.merge(node.props, %{"url" => url, "provider" => "web"})

      {:ok, _} =
        Ontic.Ledger.transact({:system, :test}, "Another address", fn _change ->
          node |> Ecto.Changeset.change(props: props) |> Repo.update()
        end)

      {:ok, page, _html} = live(ctx.conn, "/agents/triage-pm?artifacts=1")
      render_async(page)
      assert has_element?(page, "#artifact-copy-#{key}[data-copy-menu='#{url}']")
      refute has_element?(page, "#artifact-open-#{key}")

      view = open!(ctx.conn, "/chat/#{ctx.thread.id}")

      view
      |> element("#artifacts-menus")
      |> render_hook("ctx_open", %{row: "artifact-row-" <> key, x: 10, y: 20})

      assert has_element?(view, "#artifacts-ctx-copy")
      refute has_element?(view, "#artifacts-ctx-open")

      pick!(view, key)
      assert has_element?(view, "#artifact-elsewhere", "Its address is #{url}.")
      refute has_element?(view, "#artifact-open")
    end
  end

  defp frame_src(view) do
    [src] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#artifacts-preview iframe")
      |> LazyHTML.attribute("src")

    src
  end

  defp frame_document(conn, view) do
    conn |> get(frame_src(view)) |> html_response(200)
  end

  describe "the tab beside the thread" do
    @tag spec: ["ontic.web.threads.req.panel_artifacts", "ontic.web.threads.req.panel_tabs"]
    test "a link to an artifact opens it here, from the whole project too, and else on its page",
         ctx do
      mine = exoterm!(session!(ctx.pm, ctx.thread), 1, "ex-1", "Retry report")
      near = exoterm!(session!(ctx.pm, ctx.other), 1, "ex-2", "Week two report")
      {:ok, view, _html} = live(ctx.conn, "/chat/#{ctx.thread.id}")
      render_async(view)

      render_hook(view, "open_artifact", %{"item" => mine})
      for _read <- 1..3, do: render_async(view)
      assert has_element?(view, "#artifacts-sheet.o-inspector #artifact-name", "Retry report")
      assert has_element?(view, "#artifacts-scope-thread[aria-checked=true]")

      # The list is open by now, and this one is of another thread.
      render_hook(view, "open_artifact", %{"item" => near})
      for _read <- 1..4, do: render_async(view)
      assert has_element?(view, "#artifact-name", "Week two report")
      assert has_element?(view, "#artifacts-scope-project[aria-checked=true]")

      # No list here has it.
      gone = "n-" <> Ecto.UUID.generate()
      render_hook(view, "open_artifact", %{"item" => gone})
      assert_redirect(view, "/artifacts?item=#{gone}", 5_000)
    end

    @tag spec: "ontic.web.threads.req.panel_artifacts"
    test "waits under another tab with what is open in it, and Close starts it anew", ctx do
      session = session!(ctx.pm, ctx.thread)
      key = exoterm!(session, 1, "ex-1", "Retry report")
      {:ok, view, _html} = live(ctx.conn, "/chat/#{ctx.thread.id}")
      render_async(view)
      render_hook(view, "workbench_room", %{"room" => "one"})

      tab = fn name -> view |> element("#panel-tabs-#{name}") |> render_click() end
      tab.("artifacts")
      render_async(view)
      render_async(view)
      assert has_element?(view, "#panel-tabs-artifacts[aria-checked=true]")
      assert has_element?(view, "#thread-workbench[data-under]")
      pick!(view, key)

      tab.("work")
      assert has_element?(view, "#panel-tabs-work[aria-checked=true]")
      assert has_element?(view, "#artifacts-sheet[data-state=closed] #artifact-name")

      # What is made meanwhile is read when they come back, and what was open still is.
      later = exoterm!(session, 2, "ex-2", "Queue report")

      Phoenix.LiveView.send_update(view.pid, ArtifactsDrawer,
        id: "artifacts-drawer",
        refresh: true
      )

      render_async(view)
      refute has_row?(view, later)
      tab.("logs")
      assert has_element?(view, "#panel-tabs-logs[aria-checked=true]")
      tab.("artifacts")
      render_async(view)

      assert has_element?(
               view,
               "#artifacts-sheet[data-state=open] #artifact-name",
               "Retry report"
             )

      assert has_row?(view, later)
      assert has_element?(view, "#artifacts-place", "2 / 2")

      # A tap on the lit tab leads to the list.
      tab.("artifacts")
      refute has_element?(view, "#artifact-name")

      view |> element("#artifacts-close") |> render_click()
      refute has_element?(view, "#artifacts-sheet")
      assert has_element?(view, "#panel-tabs-work[aria-checked=true]")
    end

    @tag spec: ["ontic.web.threads.req.panel_artifacts", "ontic.artifacts.thumbs"]
    test "a tile has its first words until its picture is drawn", ctx do
      key = exoterm!(session!(ctx.pm, ctx.thread), 1, "ex-1", "Retry report")
      view = open!(ctx.conn, "/chat/#{ctx.thread.id}")

      [stamp] =
        view
        |> element("#artifact-row-#{key} [data-thumb]")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("data-thumb-stamp")

      render_hook(element(view, "#artifacts-tiles"), "thumbs", %{
        "theme" => "dark",
        "keys" => [key]
      })

      render_async(view)
      refute has_element?(view, "#artifact-thumb-#{key}")

      picture = %{stamp: stamp, theme: "dark", shown: "v1"}

      Phoenix.PubSub.broadcast(
        Ontic.PubSub,
        Ontic.Artifacts.Thumbs.topic(),
        {:artifact_thumb, picture}
      )

      assert Ontic.RuntimeCase.eventually(fn ->
               has_element?(view, "#artifact-thumb-#{key}[src*='/thumb?theme=dark']")
             end)
    end
  end

  describe "previews" do
    @tag spec: [
           "ontic.artifacts.drawer",
           "ontic.artifacts.page_frame",
           "ontic.web.threads.req.panel_artifacts"
         ]
    test "an Exoterm page runs in the one sandboxed frame, and Markdown reads as prose", ctx do
      session = session!(ctx.pm, ctx.thread)
      html = exoterm!(session, 1, "ex-1", "Retry report")
      prose = exoterm!(session, 2, "ex-md", "Week two notes")
      view = open!(ctx.conn, "/chat/#{ctx.thread.id}")

      pick!(view, html)
      assert has_element?(view, "#artifact-row-#{html}[aria-current=true]")

      # It takes the list's place, with the way back and to the one before it.
      assert has_element?(
               view,
               "#artifacts-item-head #artifacts-back[data-escape]",
               "All artifacts"
             )

      assert has_element?(view, "#artifacts-place", "2 / 2")
      assert has_element?(view, "#artifacts-after[disabled]")
      assert has_element?(view, "#artifact-name", "Retry report")
      frame = view |> element("#artifacts-preview iframe") |> render()
      assert frame =~ ~s(sandbox="allow-scripts")
      document = frame_document(ctx.conn, view)
      assert document =~ "Content-Security-Policy"
      assert document =~ "Retries by hour"
      assert has_element?(view, "#artifact-facts dt", "Made")
      refute has_element?(view, "#artifact-facts dt", "Updated")

      pick!(view, prose)
      refute has_element?(view, "#artifacts-preview iframe")
      assert has_element?(view, "#artifacts-preview .md-prose h1", "Week two")

      assert has_element?(view, "#artifacts-place", "1 / 2")
      view |> element("#artifacts-after") |> render_click()
      render_async(view)
      assert has_element?(view, "#artifact-name", "Retry report")

      # In full screen Escape makes it small first.
      view |> element("#artifacts-full") |> render_click()
      assert has_element?(view, "#artifacts-sheet.o-panel-wide #artifacts-full[data-escape]")
      refute has_element?(view, "#artifacts-back[data-escape]")
      view |> element("#artifacts-full") |> render_click()
      view |> element("#artifacts-back", "All artifacts") |> render_click()
      refute has_element?(view, "#artifact-name")

      # Made again, it says when it last changed.
      exoterm!(session, 3, "ex-1", "Retry report")
      view |> element("#artifacts-scope-project") |> render_click()
      render_async(view)
      pick!(view, html)
      assert has_element?(view, "#artifact-facts dt", "Updated")
      view |> element("#artifacts-close") |> render_click()
      refute has_element?(view, "#artifacts-sheet")
    end

    @tag spec: ["ontic.artifacts.part_preview", "ontic.artifacts.file_preview"]
    test "a widget an older session showed and a local page both run in the frame", ctx do
      dir = Ontic.TestTmp.dir!("drawer")
      file = Path.join(dir, "poller.html")
      File.write!(file, "<p>from disk</p>")
      session = session!(ctx.pm, ctx.thread, %{pointer: %{"id" => "old"}})
      page = made!(session, 1, "Write", %{"file_path" => file}, "", "[The page](#{file})")

      view = open!(ctx.conn, "/chat/#{ctx.thread.id}")
      assert has_element?(view, "#artifact-row-p-c-widget[data-provider=widget]", "Queue layout")

      pick!(view, "p-c-widget")
      assert frame_document(ctx.conn, view) =~ "queue"

      # Refreshing the drawer while a historical past_parts widget is picked keeps it selected once :older finishes.
      Phoenix.LiveView.send_update(view.pid, ArtifactsDrawer,
        id: "artifacts-drawer",
        refresh: true
      )

      render_async(view)
      render_async(view)
      assert has_element?(view, "#artifact-row-p-c-widget[aria-current=true]")
      assert frame_document(ctx.conn, view) =~ "queue"

      widget_src = frame_src(view)
      pick!(view, page)
      assert ctx.conn |> get(widget_src) |> response(404) == ""
      assert frame_document(ctx.conn, view) =~ "from disk"
      page_src = frame_src(view)
      OnticWeb.DomainFocus.set(:personal)
      assert ctx.conn |> get(page_src) |> response(404) == ""
      OnticWeb.DomainFocus.set(:all)
      assert frame_document(ctx.conn, view) =~ "from disk"
      view |> element("#artifacts-close") |> render_click()
      render_async(view)
      assert ctx.conn |> get(page_src) |> response(404) == ""

      # The thread's own frame of it is not the preview's.
      render_hook(view, "open_workbench", %{"id" => "part-c-widget"})

      [_, src] =
        Regex.run(~r/data-src="([^"]+)"/, view |> element("#workbench-frames") |> render())

      assert ctx.conn |> get(src) |> html_response(200) =~ "queue"

      # In full screen it stands in the list beside itself.
      view |> element("#workbench-full") |> render_click()
      assert has_element?(view, "#workbench-list:not([hidden]) #workbench-shows", "Interactive")

      assert has_element?(
               view,
               "#workbench-show-rows [aria-current=true]",
               "Queue layout"
             )
    end

    @tag spec: [
           "ontic.artifacts.file_preview",
           "ontic.artifacts.drawer",
           "ontic.artifacts.scenario.image_preview"
         ]
    test "a raster image loads via /files/artifacts/:id, while SVG falls back and truncated or broken images fail",
         ctx do
      png =
        Base.decode64!(
          "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAFUlEQVR4nGP8z8Dwn4GBgYEJRIAwAB8XAgICR7MUAAAAAElFTkSuQmCC"
        )

      gif =
        Base.decode64!(
          "R0lGODlhAwACAIEAAP8AAAAAAAAAAAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQACgAAACwAAAAAAwACAAAIBgABCBwYEAAh+QQBCgABACwAAAAAAwACAIEAAP8AAAAAAAAAAAAIBgABCBwYEAA7"
        )

      webp =
        Base.decode64!(
          "UklGRsoAAABXRUJQVlA4WAoAAAACAAAABQAABAAAQU5JTQYAAAAAAAAAAABBTk1GSgAAAAAAAAAAAAUAAAQAAGQAAAJWUDggMgAAADABAJ0BKgYABQABQCYloAADcAD+8ut///mwP/bz/wR6Af//0uD//pcH//S4P/SkAAAAQU5NRkwAAAAAAAAAAAAFAAAEAABkAAAAVlA4IDQAAAA0AQCdASoGAAUAAAAmJaAAA3AA/ukiH//3nz//ufP/+58/6M///yn7//I4//8jj/5QIAAA"
        )

      dir = Ontic.TestTmp.dir!("drawer-images")
      png_path = Path.join(dir, "poller.png")
      gif_path = Path.join(dir, "spinner.gif")
      webp_path = Path.join(dir, "motion.webp")
      svg_path = Path.join(dir, "diagram.svg")
      truncated_path = Path.join(dir, "truncated.png")

      File.write!(png_path, png)
      File.write!(gif_path, gif)
      File.write!(webp_path, webp)
      File.write!(svg_path, ~s(<svg xmlns="http://www.w3.org/2000/svg"></svg>))
      # Valid 24-byte PNG signature + IHDR, truncated before IDAT/IEND.
      File.write!(truncated_path, binary_part(png, 0, 24))

      session = session!(ctx.pm, ctx.thread)

      "n-" <> png_id =
        png_key =
        made!(session, 1, "mcp__ontic__media_generate_image", %{"prompt" => "chart"}, %{
          path: png_path,
          caption: "Drawer chart"
        })

      gif_key =
        made!(session, 2, "mcp__ontic__media_generate_image", %{"prompt" => "gif"}, %{
          path: gif_path,
          caption: "Animated gif"
        })

      webp_key =
        made!(session, 3, "mcp__ontic__media_generate_image", %{"prompt" => "webp"}, %{
          path: webp_path,
          caption: "Animated webp"
        })

      svg_key =
        made!(session, 4, "mcp__ontic__media_generate_image", %{"prompt" => "diagram"}, %{
          path: svg_path,
          caption: "Vector diagram"
        })

      truncated_key =
        made!(session, 5, "mcp__ontic__media_generate_image", %{"prompt" => "broken"}, %{
          path: truncated_path,
          caption: "Truncated shot"
        })

      view = open!(ctx.conn, "/chat/#{ctx.thread.id}")

      pick!(view, png_key)
      digest = :crypto.hash(:sha256, png) |> Base.encode16(case: :lower) |> String.slice(0, 12)
      expected_src = "/files/artifacts/#{png_id}?v=#{digest}"

      assert has_element?(
               view,
               "#artifact-image-#{png_key}[src='#{expected_src}'][decoding='async'][phx-hook='OnticWeb.ArtifactComponents.ArtifactImage'][alt='Drawer chart']"
             )

      assert has_element?(view, "#artifact-image-size-#{png_key}", "2 × 2 px")
      refute render(view) =~ "data:image/"
      refute has_element?(view, "#artifact-elsewhere")
      refute has_element?(view, "#artifacts-preview iframe")

      # The rendered URL serves the exact PNG bytes behind authentication.
      served = get(ctx.conn, expected_src)
      assert response(served, 200) == png
      assert get_resp_header(served, "content-type") == ["image/png"]

      # A stale image_error for an older digest is ignored; a matching src transitions into <.failure>.
      view
      |> element("#artifact-image-#{png_key}")
      |> render_hook("image_error", %{
        key: png_key,
        src: "/files/artifacts/#{png_id}?v=stale0000000"
      })

      assert has_element?(view, "#artifact-image-#{png_key}")
      refute has_element?(view, "#artifact-failed")

      view
      |> element("#artifact-image-#{png_key}")
      |> render_hook("image_error", %{key: png_key, src: expected_src})

      assert has_element?(view, "#artifact-failed[data-failure]", "could not be displayed")
      assert has_element?(view, "#artifact-retry")
      assert has_element?(view, "#artifact-failed-diagnose")

      pick!(view, gif_key)
      assert has_element?(view, "#artifact-image-size-#{gif_key}", "3 × 2 px")

      pick!(view, webp_key)
      assert has_element?(view, "#artifact-image-size-#{webp_key}", "6 × 5 px")

      pick!(view, svg_key)

      assert has_element?(
               view,
               "#artifact-elsewhere",
               "There is no preview for this kind of file."
             )

      refute has_element?(view, "#artifact-local")
      refute has_element?(view, "#artifact-image-#{svg_key}")
      refute has_element?(view, "#artifacts-preview img")

      pick!(view, truncated_key)
      assert has_element?(view, "#artifact-failed[data-failure]", "not a supported image")
      assert has_element?(view, "#artifact-retry")
      assert has_element?(view, "#artifact-failed-diagnose")
      refute has_element?(view, "#artifact-image-#{truncated_key}")
    end
  end

  describe "other pages" do
    @tag spec: "ontic.artifacts.entries"
    test "an open page on an agent's page and a project's page has its new version ready", ctx do
      file = Path.join(Ontic.TestTmp.dir!("drawer"), "page.html")
      session = session!(ctx.pm, ctx.other)

      write = fn seq, text ->
        File.write!(file, text)
        made!(session, seq, "Write", %{"file_path" => file}, "", "[The page](#{file})")
      end

      key = write.(1, "<p>Six long rows</p>")

      views =
        for path <- ["/projects/triage", "/agents/triage-pm"] do
          view = open!(ctx.conn, path)
          pick!(view, key)
          assert frame_document(ctx.conn, view) =~ "Six long rows"
          refute has_element?(view, "#artifact-new-version")
          view
        end

      assert write.(2, "<p>Two rows</p>") == key

      for view <- views do
        project_ids = [ctx.project.id]
        notice = %{change_id: Ecto.UUID.generate(), tables: ["nodes"], project_ids: project_ids}
        send(view.pid, {:ledger_changed, notice})

        assert Ontic.RuntimeCase.eventually(fn ->
                 render_async(view)
                 has_element?(view, "#artifact-new-version")
               end)

        view |> element("#artifact-new-version") |> render_click()
        render_async(view)
        refute has_element?(view, "#artifact-new-version")
        assert frame_document(ctx.conn, view) =~ "Two rows"
      end
    end

    @tag spec: "ontic.artifacts.drawer"
    test "an agent's page and a project's page open theirs, and a menu's link opens it at once",
         ctx do
      key = exoterm!(session!(ctx.pm, ctx.other), 1, "ex-1", "Retry report")

      view = open!(ctx.conn, "/projects/triage")
      assert has_row?(view, key)
      refute has_element?(view, "#artifacts-scope")

      {:ok, view, _html} = live(ctx.conn, "/agents/triage-pm?artifacts=1")
      render_async(view)
      assert has_row?(view, key)

      {:ok, view, _html} = live(ctx.conn, "/chat/#{ctx.other.id}?artifacts=1")
      assert has_element?(view, "#artifacts-sheet")
    end
  end
end
