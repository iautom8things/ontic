defmodule OnticWeb.ArtifactsLiveTest do
  # /artifacts (ontic.artifacts.library_page): every session's artifacts in one
  # gallery, over nodes the turn check links and files the test writes.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.{Agents, Artifacts, Ledger, Ontology, Projects, Repo, Threads, Turns}
  alias Ontic.Artifacts.Thumbs
  alias Ontic.Sessions.Session
  alias OnticWeb.{ArtifactsLive, DomainFocus, PageBudget}
  alias OnticWeb.Plugs.ThemeCookie

  @publish "mcp__exoterm-artifacts__artifact_publish"
  # A whole PNG of one pixel.
  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
       )

  defmodule Reader do
    @behaviour Ontic.Artifacts.Exoterm
    @impl Ontic.Artifacts.Exoterm
    def read("gone"), do: {:error, "Exoterm has no such page for you."}
    def read(_id), do: {:ok, %{source: "# Week two", type: "markdown", version: 1}}
  end

  setup :register_and_log_in_owner

  setup do
    Ontic.TestEnv.put(Ontic.Artifacts.Exoterm, reader: Reader)
    project = Projects.get_by_slug("triage")
    {:ok, thread} = Threads.create(project, %{title: "Poller retries"}, by: :owner)
    %{pm: Agents.get("triage-pm"), project: project, thread: thread}
  end

  defp session!(agent, thread) do
    Repo.insert!(%Session{
      agent_id: agent.id,
      agent_version_id: Agents.current_version(agent).id,
      kind: :chat,
      harness: :claude,
      model: "opus",
      profile: "work",
      domain: :work,
      project_id: agent.project_id,
      thread_id: thread.id,
      status: :ended,
      started_at: DateTime.utc_now()
    })
  end

  defp published!(session, seq, id, title) do
    call = "c-#{System.unique_integer([:positive])}"

    events = [
      {:tool_started, %{call_id: call, name: @publish, kind: :tool}},
      {:tool_updated, %{call_id: call, status: :completed, summary: ""}}
    ]

    output = Jason.encode!(%{id: id, url: "/artifacts/#{id}", title: title})

    %{artifacts: [%{id: node}]} =
      Turns.check(session, seq, events, %{call => %{input: %{}, output: output}})

    "n-" <> node
  end

  defp node!(name, props, attrs \\ %{}) do
    {:ok, node} =
      Ontology.create_node(
        {:system, :test},
        Map.merge(%{kind: "artifact", name: name, props: props, domain: :work}, attrs)
      )

    "n-" <> node.id
  end

  defp open!(conn, path \\ "/artifacts") do
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    view
  end

  defp opened!(conn, key) do
    view = open!(conn, "/artifacts?item=#{key}")
    assert shows?(view, "#artifact-at", "")
    render_async(view)
    view
  end

  # A later turn made the artifact of `key` once more.
  defp again!("n-" <> id, at) do
    node = Repo.get!(Ontology.Node, id)
    changed = Ecto.Changeset.change(node, props: Map.put(node.props, "last_published_at", at))

    {:ok, _} =
      Ledger.transact({:system, :test}, "Made again", fn _ -> {:ok, Repo.update!(changed)} end)
  end

  defp shows?(view, selector, text) do
    Ontic.RuntimeCase.eventually(fn ->
      send(view.pid, {:ledger_changed, %{tables: ["nodes"]}})
      render_async(view)
      has_element?(view, selector, text)
    end)
  end

  defp row?(view, key), do: has_element?(view, "#library-row-" <> key)

  describe "the gallery" do
    @tag spec: "ontic.artifacts.library_page"
    test "the first paint reads nothing, then rows come by day with their agent", ctx do
      now = published!(session!(ctx.pm, ctx.thread), 3, "ex-1", "Retry report")
      old = node!("Old page", %{"last_published_at" => "2026-01-02T10:00:00.000000Z"})

      dead = ctx.conn |> get("/artifacts") |> html_response(200)
      assert dead =~ "library-loading"
      refute dead =~ "Retry report"

      view = open!(ctx.conn)
      assert has_element?(view, "#library-today #library-row-#{now}", "Retry report")
      assert has_element?(view, "#library-earlier #library-row-#{old}", "Jan 2")
      refute has_element?(view, "#library-yesterday")
      assert has_element?(view, "#library-count", "2 artifacts")
      assert has_element?(view, "#library-older")

      assert has_element?(
               view,
               "#library-turn-#{now}[href^='/chat/#{ctx.thread.id}?turn=3']",
               "Poller retries"
             )

      # The thread that made it answers for it, and one with no thread has nobody to ask.
      view |> element("#library-ask-#{now}") |> render_click()
      assert has_element?(view, "#shell-ask-title", "Ask Poller retries")
      assert has_element?(view, "#shell-ask-sheet", "About artifact Retry report")
      refute has_element?(view, "#library-ask-#{old}")

      # The agent, with its mark, and no number of a turn.
      assert has_element?(view, "#library-turn-#{now} [data-mark=pick]")
      refute has_element?(view, "#library-turn-#{now}", "Turn")

      # The time as people say it, with the exact one on hover and for a screen reader.
      assert has_element?(view, "#library-row-#{now} time[title] [aria-hidden]", "just now")
      send(view.pid, :minute)
      assert has_element?(view, "#library-row-#{now} time[title]", "just now")

      refute has_element?(view, "#library-turn-#{old}")
    end

    @tag spec: "ontic.artifacts.library_page"
    test "one made again says updated, and its preview leads back to its first turn", ctx do
      {first, later} = {session!(ctx.pm, ctx.thread), session!(ctx.pm, ctx.thread)}
      key = published!(first, 1, "ex-1", "Retry report")
      published!(later, 6, "ex-1", "Retry report")

      view = open!(ctx.conn, "/artifacts?item=#{key}")
      render_async(view)
      assert has_element?(view, "#library-turn-#{key}", ~r/Poller retries\s*, updated/)
      assert has_element?(view, "#artifact-origin[href*='turn=1&session=#{first.id}']")
    end

    @tag spec: "ontic.artifacts.library_page"
    test "a tile says its kind, words and place without a token, and a small image shows itself",
         ctx do
      path = Path.join(Ontic.TestTmp.dir!("library-image"), "chart.png")
      File.write!(path, Ontic.Parts.SnapStub.png())
      image = node!("Poller chart", %{"path" => path})

      page =
        node!("Brief", %{
          "url" => "https://claude.ai/artifact/brief?token=hush",
          "summary" => "What changed this week"
        })

      view = open!(ctx.conn)
      "n-" <> id = image
      on_screen(view, [image, page])

      assert has_element?(
               view,
               "#library-image-#{image}[loading=lazy][src^='/files/artifacts/#{id}?v=']"
             )

      words = view |> element("#library-row-#{page} [data-words]") |> render()
      for text <- ["Page", "What changed this week", "claude.ai"], do: assert(words =~ text)
      refute render(view) =~ "hush"
      refute has_element?(view, "#library-image-#{page}")
    end

    @tag spec: ["ontic.artifacts.library_page", "ontic.artifacts.thumbs"]
    test "a page's words give way to its picture once it is drawn, in the page's theme", ctx do
      Ontic.TestEnv.put(Thumbs, enabled: true)
      Ontic.TestEnv.put(:part_snap, Ontic.Parts.SnapStub)
      path = Path.join(Ontic.TestTmp.dir!("library-thumb"), "retries.html")
      File.write!(path, "<h1>Retries</h1>")
      page = node!("Retries", %{"path" => path})
      "n-" <> id = page

      view = open!(ctx.conn)
      refute has_element?(view, "#library-image-#{page}")

      on_screen(view, [page], "dark")
      picture = "#library-image-#{page}[src^='/files/artifacts/#{id}/thumb?theme=dark&v=']"
      assert Ontic.RuntimeCase.eventually(fn -> has_element?(view, picture) end)
      assert has_element?(view, "#library-row-#{page} [data-words]")

      # A light page never shows the dark one.
      Ontic.TestEnv.put(:part_snap_result, {:error, :no_browser})
      on_screen(view, [page], "light")
      refute has_element?(view, "#library-image-#{page}")

      # It is ready for the next visit.
      again = open!(ctx.conn)
      on_screen(again, [page], "dark")
      assert has_element?(again, picture)
    end

    @tag spec: ["ontic.artifacts.library_page", "ontic.artifacts.thumbs"]
    test "a picture that comes late never shows on an artifact that moved to the other domain",
         ctx do
      page = node!("Retries", %{"path" => "/x/retries.html"})
      "n-" <> id = page
      work = Artifacts.get(page)
      view = open!(ctx.conn)
      picture = "#library-image-#{page}"

      drawn = fn row ->
        notice = %{stamp: Thumbs.stamp(row), theme: "light", shown: "0123456789abcdef"}
        send(view.pid, {:artifact_thumb, notice})
      end

      drawn.(work)
      assert has_element?(view, picture)

      {:ok, _node} =
        Ledger.transact({:system, :test}, "move artifact", fn _change ->
          node = Repo.get!(Ontology.Node, id)
          {:ok, Repo.update!(Ecto.Changeset.change(node, domain: :personal))}
        end)

      send(view.pid, :refresh)
      render_async(view)
      refute has_element?(view, picture)

      drawn.(work)
      refute has_element?(view, picture)

      drawn.(Artifacts.get(page))
      assert has_element?(view, picture)
    end

    defp on_screen(view, keys, theme \\ "light") do
      view
      |> element("#library-tiles")
      |> render_hook("thumbs", %{"theme" => theme, "keys" => keys})

      render_async(view)
    end

    @tag spec: "ontic.artifacts.library_page"
    test "Show more reads the next page after the last row", ctx do
      for n <- 1..50, do: node!("Page #{n}", %{})
      view = open!(ctx.conn)

      count = fn ->
        view |> render() |> String.split("id=\"library-row-") |> length() |> Kernel.-(1)
      end

      assert count.() == 48
      refute has_element?(view, "#library-older")

      view |> element("#library-more") |> render_click()
      render_async(view)
      assert count.() == 50
      refute has_element?(view, "#library-more")

      # A refresh keeps the rows that were loaded.
      node!("Page 51", %{})
      send(view.pid, :refresh)
      render_async(view)
      assert count.() == 50
      assert has_element?(view, "#library-rows, [id^=library-row-]", "Page 51")
    end

    @tag spec: "ontic.artifacts.library_page"
    test "a new artifact shows with no reload", ctx do
      view = open!(ctx.conn)
      assert has_element?(view, "#library-empty", "Nothing made yet")
      refute has_element?(view, "#library-filters")

      key = node!("Fresh page", %{})
      for _burst <- 1..3, do: send(view.pid, {:ledger_changed, %{tables: ["nodes"]}})

      assert Ontic.RuntimeCase.eventually(fn ->
               render_async(view)
               row?(view, key)
             end)
    end
  end

  describe "filters" do
    @tag spec: "ontic.artifacts.library_page"
    test "search, chips, kinds and the view live in the address and clear together", ctx do
      made = published!(session!(ctx.pm, ctx.thread), 1, "ex-1", "Retry report")
      image = node!("Poller chart", %{"path" => "/x/chart.png"})
      view = open!(ctx.conn)

      view |> element("#library-kind-image") |> render_click()
      assert_patch(view, "/artifacts?kind=image")
      render_async(view)
      assert row?(view, image)
      refute row?(view, made)
      assert has_element?(view, "#library-kind-image[aria-pressed=true]")

      view |> element("#library-clear") |> render_click()
      assert_patch(view, "/artifacts")
      render_async(view)
      assert row?(view, made)

      view |> form("#library-filters", %{"q" => "poller"}) |> render_change()
      assert_patch(view, "/artifacts?q=poller")
      render_async(view)
      # One by its thread, one by its name.
      assert row?(view, made) and row?(view, image)

      view
      |> form("#library-filters", %{"project" => "triage", "source" => "exoterm"})
      |> render_change()

      render_async(view)
      assert row?(view, made)
      refute row?(view, image)
      assert has_element?(view, "#library-count", "1 artifact found")
      refute has_element?(view, "#library-clear")

      view |> element("#library-filters-clear") |> render_click()
      assert_patch(view, "/artifacts")

      view |> element("#library-view button[phx-value-view=list]") |> render_click()
      assert_patch(view, "/artifacts?view=list")
    end

    @tag spec: "ontic.artifacts.library_page"
    test "an address with filters opens on them, and an unknown value filters nothing", ctx do
      made = published!(session!(ctx.pm, ctx.thread), 1, "ex-1", "Retry report")
      image = node!("Poller chart", %{"path" => "/x/chart.png"})

      view = open!(ctx.conn, "/artifacts?agent=triage-pm&source=exoterm")
      assert row?(view, made)
      refute row?(view, image)

      view = open!(ctx.conn, "/artifacts?kind=nope&source=nope")
      assert row?(view, made) and row?(view, image)

      view = open!(ctx.conn, "/artifacts?project=nobody")
      assert has_element?(view, "#library-empty", "Nothing matches")
      view |> element("#library-empty-clear") |> render_click()
      render_async(view)
      assert row?(view, made)
    end

    @tag spec: "ontic.artifacts.library_page"
    test "the focus hides the other domain's rows and closes its open preview", ctx do
      {:ok, home} = Projects.create(:owner, %{name: "Home reports", domain: :personal})
      work = published!(session!(ctx.pm, ctx.thread), 1, "ex-1", "Retry report")
      private = node!("Private page", %{}, %{project_id: home.id, domain: :personal})

      view = open!(ctx.conn, "/artifacts?item=#{private}")
      render_async(view)
      assert has_element?(view, "#library-sheet #artifact-name", "Private page")

      DomainFocus.set(:work)
      assert_patch(view, "/artifacts")
      render_async(view)
      assert row?(view, work)
      refute render(view) =~ "Private page"
      refute render(view) =~ "Home reports"

      # Focus hides and never refuses: its own address still opens it.
      view = open!(ctx.conn, "/artifacts?item=#{private}")
      render_async(view)
      assert has_element?(view, "#artifact-name", "Private page")
      refute row?(view, private)
    end
  end

  describe "what the page keeps to itself" do
    @tag spec: "ontic.artifacts.library_page"
    test "a change of focus drops the rows, the menu and the preview, also when the read fails",
         ctx do
      key = node!("Private page", %{}, %{domain: :personal})
      view = open!(ctx.conn, "/artifacts?item=#{key}")
      render_async(view)
      render_hook(view, "ctx_open", %{"row" => "library-row-#{key}", "x" => 1, "y" => 1})
      assert has_element?(view, "#artifacts-ctx-menu")
      assert has_element?(view, "#library-sheet")

      # The page's own state, moved by hand so that its read can be made to fail.
      socket = :sys.get_state(view.pid).socket
      socket = Phoenix.Component.assign(socket, domain_focus: :work)
      {:noreply, moved} = ArtifactsLive.handle_info({:domain_focus_changed, :work}, socket)

      assert %{ctx: nil, item: nil, row: nil, preview: nil, page: %{ok?: false, result: nil}} =
               moved.assigns

      {:noreply, failed} = ArtifactsLive.handle_async(:page, {:exit, :boom}, moved)
      # Every row, count and filter on the page is drawn from this result.
      assert %{ok?: false, failed: :boom, result: nil} = failed.assigns.page

      # A page of the old focus that lands late joins nothing.
      late = %{rows: [%{name: "Private page"}], next_cursor: nil}
      assert {:noreply, ^failed} = ArtifactsLive.handle_async(:more, {:ok, late}, failed)
    end

    @tag spec: "ontic.artifacts.library_page"
    test "an untitled link shows no share token in its tile, its preview or its title", ctx do
      url = "https://claude.ai/artifact/plan?token=secret"
      key = node!(url, %{"url" => url})
      view = open!(ctx.conn)
      assert has_element?(view, "#library-open-#{key}", "https://claude.ai/artifact/plan")
      refute render(view) =~ "secret"

      view |> element("#library-open-#{key}") |> render_click()
      render_async(view)
      assert view |> element("#artifact-name") |> render() =~ "artifact/plan"
      text = view |> element("#library-sheet") |> render() |> LazyHTML.from_fragment()
      refute LazyHTML.text(text) =~ "secret"
      # The link itself opens whole.
      assert has_element?(view, "#artifact-open[href='#{url}']")
    end
  end

  describe "the preview" do
    @tag spec: "ontic.artifacts.library_page"
    test "a tile opens its preview from the address, and closing leaves the filters", ctx do
      key = published!(session!(ctx.pm, ctx.thread), 2, "ex-1", "Retry report")
      view = open!(ctx.conn, "/artifacts?kind=page")
      refute has_element?(view, "#library-sheet")

      view |> element("#library-open-#{key}") |> render_click()
      assert_patch(view, "/artifacts?item=#{key}&kind=page")
      render_async(view)

      assert has_element?(view, "#library-sheet[role=dialog] #artifact-prose-#{key}", "Week two")
      assert has_element?(view, "#library-row-#{key}[aria-current=true]")
      assert has_element?(view, "#artifact-go-to-turn[href*='turn=2']", "Go to turn")
      assert has_element?(view, "#artifact-open[href='https://exoterm.dev/artifacts/ex-1']")
      assert has_element?(view, "#artifact-copy", "Copy link")
      # One control per destination.
      refute has_element?(view, "a#artifact-turn")

      view |> element("#library-sheet-close") |> render_click()
      assert_patch(view, "/artifacts?kind=page")
      refute has_element?(view, "#library-sheet")
    end

    @tag spec: "ontic.artifacts.library_page"
    @tag spec: "ontic.artifacts.versions"
    @tag spec: "ontic.artifacts.scenario.test_copies"
    test "a tile counts its versions, and its preview opens each older one", ctx do
      session = session!(ctx.pm, ctx.thread)
      dir = Ontic.TestTmp.dir!("versions")

      [old, new] =
        for {title, hour} <- [{"The review", 1}, {"The review (corrected)", 2}] do
          path = Path.join(dir, "#{hour}.html")
          File.write!(path, "<p>Hour #{hour}</p>")

          node!(title, %{
            "provider" => "claude_artifact",
            "content_type" => "html",
            "title" => title,
            "path" => path,
            "session_id" => session.id,
            "last_published_at" => "2026-12-02T1#{hour}:00:00.000000Z"
          })
        end

      node!("dark.html", %{"path" => Path.join(dir, "dark.html"), "session_id" => session.id})

      view = open!(ctx.conn)
      assert has_element?(view, "#library-count", "1 artifact")
      assert has_element?(view, "#library-row-#{new} [data-versions]", "2 versions")
      refute row?(view, old)

      view |> element("#library-open-#{new}") |> render_click()
      render_async(view)
      assert has_element?(view, "#artifact-version-#{new}[aria-pressed=true]", "Newest")

      view |> element("#artifact-version-#{old}") |> render_click()
      assert_patch(view, "/artifacts?item=#{old}")
      render_async(view)
      render_async(view)
      assert has_element?(view, "#artifact-version-#{old}[aria-pressed=true]")
      assert has_element?(view, "#artifact-name", ~r/^\s*The review\s*$/)
      assert has_element?(view, "#artifact-version-#{new}", "Newest")
    end

    @tag spec: "ontic.artifacts.library_page"
    test "an open note made again takes the place of the old one", ctx do
      path = Path.join(Ontic.TestTmp.dir!("again"), "note.md")
      File.write!(path, "Six long rows")

      note =
        node!("Berths", %{"path" => path, "last_published_at" => "2026-12-02T10:00:00.000000Z"})

      view = opened!(ctx.conn, note)
      assert has_element?(view, "#artifact-inside", "Six long rows")

      File.write!(path, "Two rows")
      again!(note, "2026-12-02T11:00:00.000000Z")

      assert shows?(view, "#artifact-inside", "Two rows")
      refute has_element?(view, "#artifact-new-version")
    end

    @tag spec: "ontic.artifacts.library_page"
    test "a page in a frame waits for its New version button, and then goes on", ctx do
      path = Path.join(Ontic.TestTmp.dir!("again"), "page.html")
      File.write!(path, "<input>")

      page =
        node!("Form", %{"path" => path, "last_published_at" => "2026-12-02T10:00:00.000000Z"})

      view = opened!(ctx.conn, page)
      frame = "#artifact-#{page}-iframe"
      assert has_element?(view, frame)

      again!(page, "2026-12-02T11:00:00.000000Z")
      # Hidden until the browser knows that somebody typed in the frame.
      assert shows?(view, "#artifact-newer[hidden] #artifact-new-version", "New version")
      assert has_element?(view, frame)

      view |> element("#artifact-new-version") |> render_click()
      assert shows?(view, "iframe[id^='artifact-#{page}-']:not(#{frame})", "")
      refute has_element?(view, "#artifact-new-version")
      refute has_element?(view, frame)
    end

    @tag spec: "ontic.artifacts.library_page"
    test "the newest version goes on to the one made since, and an older one stays", ctx do
      session = session!(ctx.pm, ctx.thread)
      dir = Ontic.TestTmp.dir!("again")

      made = fn hour, title ->
        path = Path.join(dir, "#{hour}.md")
        File.write!(path, "Hour #{hour}")

        node!(title, %{
          "provider" => "claude_artifact",
          "content_type" => "markdown",
          "title" => title,
          "path" => path,
          "session_id" => session.id,
          "last_published_at" => "2026-12-02T1#{hour}:00:00.000000Z"
        })
      end

      first = made.(1, "The review")
      second = made.(2, "The review (corrected)")
      newest = opened!(ctx.conn, second)
      older = open!(ctx.conn)
      older |> element("#library-open-#{second}") |> render_click()
      render_async(older)
      older |> element("#artifact-version-#{first}") |> render_click()
      render_async(older)

      third = made.(3, "The review (final)")
      for view <- [newest, older], do: send(view.pid, {:ledger_changed, %{tables: ["nodes"]}})

      assert shows?(newest, "#artifact-version-#{third}[aria-pressed=true]", "Newest")
      assert_patch(newest, "/artifacts?item=#{third}")
      assert shows?(older, "#library-row-#{third}", "3 versions")
      assert has_element?(older, "#artifact-version-#{first}[aria-pressed=true]")
    end

    @tag spec: "ontic.artifacts.library_page"
    test "an image, a failed read with Try again, and an artifact that is gone", ctx do
      path = Path.join(Ontic.TestTmp.dir!("library"), "chart.png")
      File.write!(path, @png)
      image = node!("Poller chart", %{"path" => path})
      gone = published!(session!(ctx.pm, ctx.thread), 1, "gone", "Lost page")

      view = open!(ctx.conn, "/artifacts?item=#{image}")
      render_async(view)
      render_async(view)
      assert has_element?(view, "#artifact-image-#{image}[src^='/files/artifacts/']")

      src = view |> element("#artifact-image-#{image}") |> render() |> src()
      render_hook(view, "image_error", %{"key" => image, "src" => "/files/artifacts/other"})
      refute has_element?(view, "#artifact-failed")
      render_hook(view, "image_error", %{"key" => image, "src" => src})
      assert has_element?(view, "#artifact-failed", "could not be displayed")

      view |> element("#artifact-retry") |> render_click()
      render_async(view)
      assert has_element?(view, "#artifact-image-#{image}")

      render_patch(view, "/artifacts?item=#{gone}")
      render_async(view)
      assert has_element?(view, "#artifact-failed", "Exoterm has no such page for you.")

      render_patch(view, "/artifacts?item=n-#{Ecto.UUID.generate()}")
      render_async(view)
      assert has_element?(view, "#library-item-gone")
    end

    @tag spec: "ontic.artifacts.library_page"
    test "the ref an agent got for a part opens its artifact, once its turn has ended", ctx do
      view = open!(ctx.conn, "/artifacts?item=p-0011aabb")
      assert has_element?(view, "#library-item-gone", "once its turn has ended")

      props = %{
        "provider" => "widget",
        "content_type" => "html",
        "part_ref" => "p-0011aabb",
        "session_id" => session!(ctx.pm, ctx.thread).id
      }

      "n-" <> id = key = node!("Bench", props)
      view = open!(ctx.conn, "/artifacts?item=p-0011aabb")
      assert_patch(view, "/artifacts?item=#{key}")
      render_async(view)
      refute has_element?(view, "#library-item-gone")

      # A linked machine asks by the same ref.
      assert %{"row" => %{key: "n-" <> ^id}} =
               OnticWeb.LinkedArtifacts.item_json("p-0011aabb", %{}, [:work])

      refute OnticWeb.LinkedArtifacts.item_json("p-0011aabb", %{}, [:personal])
    end

    @tag spec: "ontic.artifacts.library_page"
    test "a right click opens a row's own actions", ctx do
      key = published!(session!(ctx.pm, ctx.thread), 2, "ex-1", "Retry report")
      view = open!(ctx.conn)
      refute has_element?(view, "#artifacts-ctx-menu")

      render_hook(view, "ctx_open", %{"row" => "library-row-#{key}", "x" => 10, "y" => 20.5})
      assert has_element?(view, "#artifacts-ctx-show", "Open preview")
      assert has_element?(view, "#artifacts-ctx-turn[href*='turn=2']")
      assert has_element?(view, "#artifacts-ctx-open[href='https://exoterm.dev/artifacts/ex-1']")
      assert has_element?(view, "#artifacts-ctx-copy", "Copy link")
    end

    defp src(html), do: ~r/src="([^"]+)"/ |> Regex.run(html) |> List.last()
  end

  @tag spec: ["ontic.artifacts.library_page", "ontic.web.shell.req.theme_cookie"]
  test "the page opens in the theme the owner chose", %{conn: conn} do
    for {cookie, theme} <- [{"dark", ["dark"]}, {"light", ["light"]}, {"system", []}] do
      html =
        conn
        |> put_req_cookie(ThemeCookie.cookie(), cookie)
        |> get("/artifacts")
        |> html_response(200)
        |> LazyHTML.from_document()

      assert html |> LazyHTML.query("html") |> LazyHTML.attribute("data-theme") == theme
    end
  end

  @tag spec: ["ontic.artifacts.library_page", "ontic.web.shell.req.places_dock"]
  test "the page sits fourth in the dock and reads with bounded SQL", %{conn: conn} do
    {view, cost} = PageBudget.open(conn, "/artifacts")
    assert has_element?(view, "#rail-places #nav-artifacts[href='/artifacts'][aria-current=page]")
    assert has_element?(view, "#more-sheet #more-artifacts[href='/artifacts']")
    assert cost.dead.render_sql == 0
    assert cost.connected.render_sql == 0
  end
end
