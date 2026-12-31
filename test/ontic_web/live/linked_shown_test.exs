defmodule OnticWeb.LinkedShownTest do
  # What an agent showed among its messages, read from another machine. annex is this machine
  # behind its own peer route, so both ends are read together.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.linked_shown"

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.{Attachments, FleetStub, Projects, Repo, Threads, ToolsHelpers}
  alias Ontic.Fleet.{Contents, Store}
  alias OnticWeb.Peer.{OperatorController, ThreadFilesController}
  alias OnticWeb.ThreadLive.{Remote, RemoteArtifacts, Thread}

  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAFUlEQVR4nGP8z8Dwn4GBgYEJRIAwAB8XAgICR7MUAAAAAElFTkSuQmCC"
       )
  # The most thread.show_part takes.
  @most Ontic.Parts.Html.max_bytes()

  @all ~w(entry-part-c-chart entry-part-c-widget entry-files-c-file entry-images-c-image)

  defmodule Stored do
    def history(%{"dir" => dir, "image" => image}) do
      {:ok,
       [
         message("m-0", "Here is the week.", [
           call("c-chart", "show_part", chart(), part("a")),
           call("c-widget", "show_part", widget(), part("b")),
           call("c-file", "show_file", %{}, %{
             files: [%{path: Path.join(dir, "plan.md"), name: "plan.md", lines: "1-2"}],
             errors: ["gone.md: no such file."]
           }),
           call("c-image", "show_image", %{}, %{image: image, caption: "The queue at noon"})
         ]),
         message("m-1", "That is all.", [])
       ]}
    end

    defp message(id, text, tools),
      do: %{
        role: :assistant,
        message_id: id,
        text: text,
        at: "2026-12-09T09:00:00Z",
        tools: tools
      }

    defp call(id, tool, input, output),
      do: %{
        call_id: id,
        name: "mcp__ontic__thread_" <> tool,
        input: input,
        output: Jason.encode!(output)
      }

    defp noise(n) do
      state = :rand.seed_s(:exsss, 7)

      {bytes, _state} =
        Enum.map_reduce(1..n, state, fn _, state -> :rand.uniform_s(256, state) end)

      Enum.map(bytes, &(&1 - 1))
    end

    defp part(letter), do: %{part_ref: "p-" <> String.duplicate(letter, 16)}

    defp widget do
      # Bytes that do not pack, so it comes in many pieces.
      noise = Base.encode64(:binary.list_to_bin(noise(300_000)))
      html = String.pad_trailing("<p>queue</p><!--#{noise}-->", Ontic.Parts.Html.max_bytes())
      %{"kind" => "html", "spec" => %{"title" => "Queue layout", "html" => html}}
    end

    def chart do
      values = [%{"day" => "Mon", "runs" => 3}, %{"day" => "Tue", "runs" => 5}]

      %{
        "kind" => "chart",
        "spec" => %{
          "mark" => "bar",
          "title" => "Runs by day",
          "data" => %{"values" => values},
          "encoding" => %{
            "x" => %{"field" => "day", "type" => "nominal"},
            "y" => %{"field" => "runs", "type" => "quantitative"}
          }
        }
      }
    end
  end

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!(thread_backoff: [20])

    cache = Ontic.TestTmp.dir!("linked-shown-cache")
    Ontic.TestEnv.put(Ontic.Paths, Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :cache, cache))
    ToolsHelpers.seed!()
    Ontic.TestEnv.put(Ontic.Harness, modules: %{claude: Stored})

    {:ok, project} =
      Projects.create(:owner, %{name: "Shop", slug: "shop-shown", domain: :work})

    {:ok, thread} = Threads.create(project, %{title: "Login fix", harness: "claude"}, by: :owner)
    {:ok, other} = Threads.create(project, %{title: "Other", harness: "claude"}, by: :owner)

    dir = Ontic.TestTmp.dir!("linked-shown")
    File.write!(Path.join(dir, "plan.md"), "# Plan\nShip on Friday\n")
    {:ok, image} = Attachments.put({:work, thread.id}, @png, "queue.png")

    session =
      ToolsHelpers.session!(Ontic.Agents.get(thread.agent_id), %{
        thread_id: thread.id,
        project_id: project.id,
        harness: :claude,
        profile: "work",
        domain: :work,
        status: :ended,
        pointer: %{"id" => "old", "dir" => dir, "image" => image},
        started_at: ~U[2026-12-09 09:00:00.000000Z],
        ended_at: ~U[2026-12-09 09:01:00.000000Z]
      })

    %{thread: thread, other: other, session: session, path: "/instances/annex/chat/#{thread.id}"}
  end

  defp sse(event, data), do: "event: #{event}\ndata: #{Jason.encode!(data)}\n\n"

  # `fields` go into the page it sends, and `change` may answer a read in its place.
  defp annex!(thread, fields \\ %{}, change \\ fn _id -> nil end) do
    Ontic.TestEnv.put(:linked_again_ms, [])
    test = self()
    base = "/peer/v1/operator/threads/#{thread.id}"
    {page, _state, _id} = Remote.page(Thread.load(thread.id))
    page = Map.merge(page, fields)

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      case String.replace_prefix(conn.request_path, base, "") do
        "/stream" ->
          {owner, ref} = conn.private.req_private.ontic_thread
          send(test, {:stream, self(), owner, ref})
          send(owner, {:remote_thread, ref, {:data, sse("page", page)}})

          receive do
            :close_stream -> Plug.Conn.send_resp(conn, 200, "")
          end

        "" ->
          {all, _state, _id} = Remote.page(Thread.load(thread.id))
          Req.Test.json(conn, %{all | "cursor" => nil})

        "/shown/" <> path ->
          send(test, {:read, path})

          if status = change.(path),
            do: Plug.Conn.send_resp(conn, status, ""),
            else: ask(conn, thread, String.split(path, "/"))

        "/peer/v1/operator/files/" <> id ->
          conn = Plug.Conn.fetch_query_params(conn)
          send(test, {:read, "file?thumb=#{conn.query_params["thumb"]}"})

          %{conn | params: Map.put(conn.query_params, "id", URI.decode(id))}
          |> Plug.Conn.assign(:peer_domains, [:work, :personal])
          |> OperatorController.call(:file)

        _other ->
          Plug.Conn.send_resp(conn, 404, "")
      end
    end)

    page
  end

  defp ask(conn, thread, [id | content]) do
    conn = Plug.Conn.fetch_query_params(conn)

    %{conn | params: Map.merge(conn.query_params, %{"slug" => thread.id, "id" => id})}
    |> Plug.Conn.assign(:peer_domains, [:work, :personal])
    |> ThreadFilesController.call(if(content == [], do: :shown, else: :shown_content))
  end

  defp open!(c) do
    {:ok, view, _html} = live(c.conn, c.path)
    assert_receive {:stream, stub, owner, ref}
    settle(view)
    {view, %{stub: stub, owner: owner, ref: ref}}
  end

  # The browser tells what is near the screen. Two are read at a time.
  defp near(view, ids \\ @all) do
    for "entry-" <> id <- ids, do: render_hook(view, "shown_near", %{"id" => id})
    settle(view)
  end

  defp settle(view), do: for(_ <- 1..4, do: render_async(view, 10_000))

  defp reads(seen \\ []) do
    receive do
      {:read, path} -> reads([path | seen])
    after
      0 -> Enum.reverse(seen)
    end
  end

  defp rows(view) do
    view
    |> render()
    |> LazyHTML.from_document()
    |> LazyHTML.query("#entries > div")
    |> LazyHTML.attribute("id")
  end

  defp shown(view), do: Enum.filter(rows(view), &(&1 in @all))

  test "a chart, a widget of the most bytes, a file and a picture stand where they were shown",
       c do
    annex!(c.thread)
    {view, stream} = open!(c)

    # Each has its place and nothing of it is read before it comes near.
    all = rows(view)
    assert shown(view) == @all
    assert reads() == []
    assert has_element?(view, "#wait-part-c-chart", "Loading Runs by day")
    # A widget has its card at once and is read when it is opened.
    assert has_element?(view, "section#part-c-widget[data-marker]", "Queue layout")
    assert has_element?(view, "#thread[data-workbench]")
    assert has_element?(view, "#wait-files-c-file", "Loading plan.md")
    assert has_element?(view, "#wait-images-c-image", "Loading a picture")
    refute has_element?(view, "#entries iframe, #entries img")
    at = fn id -> Enum.find_index(all, &(&1 == id)) end
    assert at.("entry-msg-m-0") < at.(hd(@all))
    assert at.(List.last(@all)) < at.("entry-msg-m-1")

    near(view, @all -- ["entry-part-c-widget"])
    refute Enum.any?(reads(), &(&1 =~ "c-widget"))
    render_hook(view, "open_workbench", %{"id" => "part-c-widget"})
    assert has_element?(view, "#workbench-widget-loading", "Loading Queue layout, 8.4 MB")
    assert has_element?(view, "#workbench-frames[data-far=part-c-widget]:not([data-src])")
    near(view, ["entry-part-c-widget"])
    read = reads()
    # What the widget packs to does not fit in two pieces.
    assert Enum.count(read, &(&1 == "part-c-widget/content")) > 2

    assert has_element?(view, "#part-c-chart [data-chart-view=chart]", "Tue")
    view |> element("#part-c-chart [data-value=table]") |> render_click()
    assert has_element?(view, "#part-c-chart [data-chart-view=table]", "Tue")

    assert has_element?(view, "#workbench-widget h3", "Queue layout")
    [_, src] = Regex.run(~r/data-src="([^"]+)"/, view |> element("#workbench-frames") |> render())
    html = c.conn |> get(src) |> html_response(200)
    assert html =~ "<p>queue</p>"
    assert byte_size(html) > @most

    assert has_element?(view, "#files-c-file [data-path]", "plan.md")
    assert has_element?(view, "#files-c-file code", "Ship on Friday")
    assert has_element?(view, "#files-c-file", "Could not show gone.md: no such file.")
    assert has_element?(view, "#entry-images-c-image figcaption", "The queue at noon")
    assert has_element?(view, "#entry-images-c-image img[src^='/instances/annex/files/a/work-']")

    # A link in a message and a row of the Artifacts tab find it by its own reference.
    assert has_element?(view, "#part-c-chart[data-part-ref=p-#{String.duplicate("a", 16)}]")
    assert has_element?(view, "#part-c-widget[data-part-ref=p-#{String.duplicate("b", 16)}]")

    # A file opens beside the thread too, and a chart and a picture stay in it.
    refute has_element?(view, "#entry-part-c-chart [aria-controls=thread-workbench]")
    assert has_element?(view, "#entry-images-c-image button[data-picture^='/instances/annex/']")
    [_, file] = Regex.run(~r/data-marker="(files-c-file[^"]*)"/, render(view))
    assert has_element?(view, "[id='#{file}-marker'][aria-controls=thread-workbench]")
    render_hook(view, "open_workbench", %{"id" => file})
    assert has_element?(view, "#workbench-file code", "Ship on Friday")

    # The page that comes back after a lost line asks for nothing again and keeps the table.
    send(stream.stub, :close_stream)
    send(stream.owner, {:remote_thread, stream.ref, {:closed, :done}})
    assert_receive {:stream, _stub, _owner, _ref}
    settle(view)
    assert shown(view) == @all
    assert has_element?(view, "#part-c-chart [data-chart-view=table]", "Tue")
    # The one read is of the file, when the workbench opened it.
    assert reads() == ["files-c-file"]

    # Nor does a page that opens anew, but for the file, which may have changed.
    {again, _stream} = open!(c)
    assert has_element?(again, "#part-c-chart [data-chart-view=chart]", "Tue")
    render_hook(again, "open_workbench", %{"id" => "part-c-widget"})
    assert has_element?(again, "#workbench-frames[data-src]")
    assert has_element?(again, "#entry-images-c-image img")
    near(again)
    assert reads() == ["files-c-file"]
    assert has_element?(again, "#files-c-file code", "Ship on Friday")
  end

  test "a picture of a widget whose file is gone fails, and the page stays", c do
    annex!(c.thread)
    {view, _stream} = open!(c)
    near(view, ["entry-part-c-widget"])
    render_hook(view, "open_workbench", %{"id" => "part-c-widget"})
    assert has_element?(view, "#workbench-frames[data-src]")
    File.rm_rf!(Path.join(Ontic.Paths.cache_dir(), "linked-content"))

    ExUnit.CaptureLog.capture_log(fn ->
      params = %{"part" => "part-c-widget", "width" => "desktop", "theme" => "light"}
      render_hook(view, "part_snap", params)
      assert_push_event(view, "part:snap_failed", %{part: "part-c-widget"}, 5_000)
    end)

    assert has_element?(view, "#part-c-widget")
  end

  test "they come live and with older messages", c do
    page = annex!(c.thread, %{"entries" => [], "cursor" => "older"})
    assert page["cursor"] == "older"
    {view, _stream} = open!(c)
    assert shown(view) == []
    view |> element("#show-earlier") |> render_click()
    settle(view)
    near(view)
    assert shown(view) == @all
    assert has_element?(view, "#part-c-chart [data-chart-view=chart]", "Tue")
  end

  test "one that just ran is drawn as its line arrives", c do
    annex!(c.thread, %{"entries" => []})
    {view, stream} = open!(c)

    entry = %{
      id: "part-c-chart",
      type: :part,
      call_id: "c-chart",
      ref: %{id: "p-1", source: nil},
      input: nil,
      head?: true,
      at: DateTime.utc_now()
    }

    sent = sse("entries", %{"entries" => Remote.entry_json(entry)})
    send(stream.owner, {:remote_thread, stream.ref, {:data, sent}})
    settle(view)
    near(view, ["entry-part-c-chart"])
    assert has_element?(view, "#part-c-chart [data-chart-view=chart]", "Tue")
  end

  test "one that cannot be read says so at its place, and Retry reads it", c do
    down = :counters.new(1, [])
    annex!(c.thread, %{}, fn _id -> if :counters.get(down, 1) == 0, do: 503 end)
    {view, _stream} = open!(c)

    near(view)
    assert has_element?(view, "#entry-part-c-chart", "Could not show this.")
    assert shown(view) == @all
    :counters.add(down, 1, 1)
    view |> element("#part-c-chart-retry") |> render_click()
    settle(view)
    assert has_element?(view, "#part-c-chart [data-chart-view=chart]", "Tue")
  end

  test "what a machine that is up did not send is asked for a few more times", c do
    asked = :counters.new(1, [])

    annex!(c.thread, %{}, fn _id ->
      :counters.add(asked, 1, 1)
      if :counters.get(asked, 1) < 3, do: 503
    end)

    Ontic.TestEnv.put(:linked_again_ms, [5, 5])
    {view, _stream} = open!(c)
    near(view, ["entry-part-c-chart"])

    assert eventually(
             fn -> has_element?(view, "#part-c-chart [data-chart-view=chart]", "Tue") end,
             5_000
           )

    assert reads() == List.duplicate("part-c-chart", 3)
  end

  test "what a machine away did not send keeps its place, and comes once it is back", c do
    away = :counters.new(1, [])
    :counters.add(away, 1, 1)
    annex!(c.thread, %{}, fn _id -> if :counters.get(away, 1) == 1, do: 503 end)
    {view, _stream} = open!(c)

    Store.update("annex", &Map.merge(&1, %{status: :offline, failed_at: DateTime.utc_now()}))
    near(view, ["entry-part-c-chart", "entry-files-c-file"])

    for id <- ["part-c-chart", "files-c-file"] do
      assert has_element?(view, "#wait-#{id} [role=status]", "annex is out of reach since")
      assert has_element?(view, "#wait-#{id} button", "Retry")
    end

    reads()
    :counters.sub(away, 1, 1)
    Store.update("annex", &Map.merge(&1, %{status: :online, failed_at: nil}))

    Phoenix.PubSub.broadcast(
      Ontic.PubSub,
      Ontic.Fleet.Peer.topic(),
      {:fleet_changed, "annex", :snapshot}
    )

    assert eventually(
             fn ->
               has_element?(view, "#part-c-chart [data-chart-view=chart]", "Tue") and
                 has_element?(view, "#files-c-file code", "Ship on Friday")
             end,
             5_000
           )

    assert Enum.sort(reads()) == ["files-c-file", "part-c-chart"]
  end

  @tag spec: "ontic.web.threads.req.linked_panels"
  test "a file that did not come near the screen is in the workbench, and opens there", c do
    path = Path.join(c.session.pointer["dir"], "plan.md")
    down = :counters.new(1, [])
    annex!(c.thread, %{}, fn _id -> if :counters.get(down, 1) == 1, do: 503 end)
    {view, _stream} = open!(c)
    render_hook(view, "open_workbench", %{})
    assert has_element?(view, "#workbench-row-files-c-file-0", "plan.md")
    assert reads() == []

    # It says why it cannot be read, and reads again when they open it again.
    :counters.add(down, 1, 1)
    view |> element("#workbench-row-files-c-file-0") |> render_click()
    settle(view)
    assert has_element?(view, "#workbench-file", "Could not show plan.md")
    view |> element("#workbench-back") |> render_click()

    :counters.sub(down, 1, 1)
    view |> element("#workbench-row-files-c-file-0") |> render_click()
    settle(view)
    assert has_element?(view, "#workbench-file code", "Ship on Friday")
    assert has_element?(view, "#entry-files-c-file code", "Ship on Friday")

    # One that is gone there stays open with why.
    File.rm!(path)
    {view, _stream} = open!(c)
    render_hook(view, "open_workbench", %{"id" => "files-c-file-0"})
    settle(view)
    assert has_element?(view, "#workbench-file", "no such file")
  end

  test "a file that is opened again shows what it holds now, here and over the link", c do
    path = Path.join(c.session.pointer["dir"], "plan.md")
    down = :counters.new(1, [])
    annex!(c.thread, %{}, fn _id -> if :counters.get(down, 1) == 1, do: 503 end)
    {there, _stream} = open!(c)
    near(there, ["entry-files-c-file"])
    {:ok, here, _html} = live(c.conn, "/chat/#{c.thread.id}")
    settle(here)

    open = fn view ->
      [_, file] = Regex.run(~r/data-marker="(files-c-file[^"]*)"/, render(view))
      render_hook(view, "open_workbench", %{"id" => file})
      settle(view)
    end

    for view <- [here, there] do
      open.(view)
      assert has_element?(view, "#workbench-file code", "Ship on Friday")
      render_hook(view, "close_workbench", %{})
    end

    File.write!(path, "# Plan\nShip on Monday\n")

    for view <- [here, there] do
      open.(view)
      assert has_element?(view, "#workbench-file code", "Ship on Monday")
      refute has_element?(view, "#workbench-file code", "Ship on Friday")
      refute has_element?(view, "#workbench-file-kept")
      render_hook(view, "close_workbench", %{})
    end

    # Out of reach, the text that was read stays and says when it was.
    :counters.add(down, 1, 1)
    open.(there)
    assert has_element?(there, "#workbench-file code", "Ship on Monday")
    assert has_element?(there, "#workbench-file-kept", "This is the file as read at")
    render_hook(there, "close_workbench", %{})

    # A file that is gone says so on both, and comes back when it does.
    :counters.sub(down, 1, 1)
    File.rm!(path)

    for view <- [here, there] do
      open.(view)
      assert has_element?(view, "#workbench-file", "no such file")
      refute has_element?(view, "#workbench-file code", "Ship on Monday")
      render_hook(view, "close_workbench", %{})
    end

    File.write!(path, "# Plan\nShip on Tuesday\n")
    open.(there)
    assert has_element?(there, "#workbench-file code", "Ship on Tuesday")
  end

  @tag spec: "ontic.web.threads.req.linked_panels"
  test "a thread that annex no longer shows leaves nothing of itself on the page", c do
    annex!(c.thread)
    {view, stream} = open!(c)
    near(view, ["entry-files-c-file"])
    [_, file] = Regex.run(~r/data-marker="(files-c-file[^"]*)"/, render(view))
    render_hook(view, "open_workbench", %{"id" => file})
    settle(view)
    assert render(view) =~ "Ship on Friday"

    send(stream.owner, {:remote_thread, stream.ref, {:closed, {:status, 403}}})
    settle(view)
    assert has_element?(view, "#remote-closed")
    refute has_element?(view, "#workbench-file")
    refute render(view) =~ "Ship on Friday"
    refute render(view) =~ "plan.md"
  end

  @tag spec: "ontic.web.threads.req.linked_panels"
  test "a workbench that stands open leaves nothing of a thread that annex no longer shows", c do
    annex!(c.thread)
    {view, stream} = open!(c)
    render_hook(view, "workbench_room", %{"room" => "both"})
    near(view, ["entry-files-c-file"])
    stands = "#thread-workbench[data-state=open][data-stands]"
    assert has_element?(view, "#{stands} #workbench-list", "plan.md")
    [_, file] = Regex.run(~r/data-marker="(files-c-file[^"]*)"/, render(view))
    render_hook(view, "open_workbench", %{"id" => file})
    settle(view)
    assert has_element?(view, "#{stands} #workbench-file code", "Ship on Friday")

    send(stream.owner, {:remote_thread, stream.ref, {:closed, {:status, 403}}})
    settle(view)
    assert has_element?(view, "#remote-closed")

    # Nor does it come again: not with the window, not by its address, not by a press.
    render_hook(view, "workbench_room", %{"room" => "one"})
    render_patch(view, c.path <> "?workbench=all")
    render_hook(view, "open_workbench", %{"id" => file})
    settle(view)
    refute has_element?(view, "#thread-workbench")
    refute has_element?(view, "#workbench-toggle")
    refute has_element?(view, "#thread[data-workbench]")
    refute render(view) =~ "Ship on Friday"
    refute render(view) =~ "plan.md"
  end

  test "an older Ontic only names what it showed, and one line says so", c do
    old = %{"id" => "images-c-9", "type" => "shown", "what" => "a picture", "at" => nil}
    annex!(c.thread, %{"entries" => [old]})
    {view, _stream} = open!(c)

    assert has_element?(view, "#entry-images-c-9", "annex showed a picture here.")
    assert has_element?(view, "#entry-images-c-9 a[href*='item=annex']", "Open annex")
  end

  test "the machine answers for its own thread, its domains and what was shown alone", c do
    mine = Thread.load(c.thread.id)
    domains = [:work, :personal]
    ask = &RemoteArtifacts.shown_json/4

    assert {:ok, %{"kind" => "chart", "domain" => :work}} =
             ask.(mine, "part-c-chart", c.session.id, domains)

    assert {:ok, %{"kind" => "chart"}} = ask.(mine, "part-c-chart", nil, [:work])

    # The content goes by a token for this entry alone.
    assert {:ok, %{"token" => token} = widget} = ask.(mine, "part-c-widget", nil, domains)
    refute is_map_key(widget, "html")
    assert RemoteArtifacts.content("part-c-widget", token)
    assert RemoteArtifacts.content("part-c-chart", token) == nil
    assert RemoteArtifacts.content("part-c-widget", "guess") == nil
    assert ask.(mine, "part-c-chart", nil, []) == nil
    assert ask.(mine, "part-c-chart", nil, [:personal]) == nil
    assert ask.(mine, "part-c-chart", Ecto.UUID.generate(), domains) == nil
    assert ask.(mine, "part-c-file", nil, domains) == nil
    assert ask.(mine, "msg-m-0", nil, domains) == nil
    assert ask.(Thread.load(c.other.id), "part-c-chart", c.session.id, domains) == nil

    # What it made in a project of the other domain, before it moved here, stays there.
    {:ok, home} = Projects.create(:owner, %{name: "Home", slug: "home-shown", domain: :personal})
    c.session |> Ecto.Changeset.change(project_id: home.id) |> Repo.update!()
    assert ask.(mine, "part-c-chart", nil, [:work]) == nil

    {page, _state, _id} = Remote.page(mine)
    refute Jason.encode!(page) =~ Ontic.TestTmp.dir!("linked-shown")
    # Its entries name what was shown and carry none of it.
    assert page["entries"] |> Jason.encode!() |> byte_size() < 4_000
  end

  test "what is kept here has a limit, and what was used last stays" do
    Ontic.TestEnv.put(:linked_content_bytes, 250)
    keys = for n <- 1..3, do: Contents.hash("#{n}")

    write = fn path ->
      with :ok <- File.write(path, String.duplicate("x", 100)), do: {:ok, "html"}
    end

    for {key, n} <- Enum.zip(keys, [30, 20]) do
      {:ok, path} = Contents.keep(key, write)
      File.touch!(path, System.os_time(:second) - n)
    end

    [first, second, third] = keys
    assert Contents.path(first)
    assert {:ok, _path} = Contents.keep(third, write)
    assert Contents.path(first)
    assert Contents.path(third)
    assert Contents.path(second) == nil
    assert {:error, :changed} = Contents.keep(second, write, check: true)
    assert Contents.path("../" <> first) == nil
  end
end
