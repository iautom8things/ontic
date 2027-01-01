Code.require_file("../../ontic/worktrees/fixtures.exs", __DIR__)

defmodule OnticWeb.LinkedFilesTest do
  # Artifacts and Diff of a thread on another machine. annex is this machine behind its own
  # peer routes, so both ends are read together.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Ontic.WorktreeFixtures
  import OnticWeb.Taps
  import Phoenix.LiveViewTest

  alias Ontic.{Agents, FleetStub, Repo, Threads, ToolsHelpers, Turns}
  alias Ontic.Artifacts.Exoterm
  alias Ontic.Fleet.Store
  alias Ontic.Sessions.Session
  alias Ontic.Worktrees.Diff
  alias OnticWeb.LinkedArtifacts
  alias OnticWeb.Peer.ThreadFilesController
  alias OnticWeb.ThreadLive.{Remote, RemoteArtifacts, RemoteDiff, Thread}

  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAFUlEQVR4nGP8z8Dwn4GBgYEJRIAwAB8XAgICR7MUAAAAAElFTkSuQmCC"
       )

  @a_ex """
  diff --git a/lib/a.ex b/lib/a.ex
  --- a/lib/a.ex
  +++ b/lib/a.ex
  @@ -1,2 +1,3 @@ defmodule A
   keep
  -old
  +new
  +more
  """

  defmodule Reader do
    @behaviour Exoterm
    @impl Exoterm
    def read("ex-md"), do: {:ok, %{source: "# Week two", type: "markdown", version: 2}}
    def read(_id), do: {:ok, %{source: "<h1>Retries by hour</h1>", type: "html", version: 3}}
  end

  defmodule Stored do
    def history(_pointer) do
      tools = [
        part("c-widget", "html", %{"title" => "Queue layout", "html" => "<p>queue</p>"}),
        part("c-chart", "chart", %{
          "mark" => "bar",
          "title" => "Runs by day",
          "data" => %{
            "values" => [%{"day" => "Mon", "runs" => 3}, %{"day" => "Tue", "runs" => 5}]
          },
          "encoding" => %{
            "x" => %{"field" => "day", "type" => "nominal"},
            "y" => %{"field" => "runs", "type" => "quantitative"}
          }
        })
      ]

      at = DateTime.to_iso8601(DateTime.utc_now())
      {:ok, [%{role: :assistant, message_id: "m-1", text: "", at: at, tools: tools}]}
    end

    defp part(id, kind, spec) do
      ref = "p-" <> String.pad_trailing(String.replace(id, "-", ""), 16, "a")

      %{
        call_id: id,
        name: "mcp__ontic__thread_show_part",
        input: %{"kind" => kind, "spec" => spec},
        output: Jason.encode!(%{part_ref: ref})
      }
    end
  end

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!(thread_backoff: [20])
    Ontic.TestEnv.put(Exoterm, reader: Reader)
    Ontic.TestEnv.put(Ontic.Harness, modules: %{claude: Stored})

    repo = repo!()
    feat = linked!(repo, "app-feat-x", "ref: refs/heads/feat/x")
    %{project: project} = project!(repo)
    made!(project, feat)
    {:ok, thread} = Threads.create_in_worktree(project, feat, %{title: "Login fix"}, by: :owner)

    Ontic.TestEnv.put(Diff,
      impl: Diff.Stub,
      answers: %{
        feat => %{
          uncommitted: [
            %{path: "lib/a.ex", added: 2, deleted: 1},
            %{path: ".env", added: 1, deleted: 1},
            %{path: "logo.png", hold: :binary}
          ],
          branch: [%{path: "lib/c.ex", status: :added, added: 1, deleted: 0}],
          patches: %{"lib/a.ex" => @a_ex}
        }
      }
    )

    %{thread: thread, path: "/instances/annex/chat/#{thread.id}", session: session!(thread)}
  end

  defp session!(thread) do
    agent = Agents.get("triage-pm")

    Repo.insert!(%Session{
      agent_id: agent.id,
      agent_version_id: Agents.current_version(agent).id,
      kind: :chat,
      harness: :claude,
      model: "opus",
      profile: "work",
      domain: Thread.domain(Thread.load(thread.id)),
      project_id: thread.project_id,
      thread_id: thread.id,
      status: :ended,
      pointer: %{"id" => "old"},
      started_at: DateTime.utc_now(),
      ended_at: DateTime.utc_now()
    })
  end

  # What the agent of `session` made in no project.
  defp beside!(session, agent) do
    agent
    |> ToolsHelpers.session!(%{status: :ended, domain: session.domain, project_id: nil})
    |> exoterm!(1, "ex-2", "Queue report")
  end

  # The library of annex, which tells `test` whose artifacts it is asked for.
  defp library(test) do
    fn params ->
      send(test, {:asked, Map.take(params, ["agent", "project"])})
      LinkedArtifacts.page_json(params, [:work, :personal])
    end
  end

  defp artifact!(session, seq, name, input, output) do
    id = "c-#{System.unique_integer([:positive])}"

    events = [
      {:tool_started, %{call_id: id, name: name, kind: :tool}},
      {:tool_updated, %{call_id: id, status: :completed, summary: ""}}
    ]

    output = %{id => %{input: input, output: Jason.encode!(output)}}
    %{artifacts: [%{id: node}]} = Turns.check(session, seq, events, output)
    "n-" <> node
  end

  defp exoterm!(session, seq, id, title) do
    artifact!(session, seq, "mcp__exoterm-artifacts__artifact_publish", %{"type" => "html"}, %{
      id: id,
      url: "https://exoterm.example/artifacts/#{id}",
      title: title,
      version: 1
    })
  end

  defp image!(session, seq, bytes) do
    path = Path.join(Ontic.TestTmp.dir!("linked-image"), "poller.png")
    File.write!(path, bytes)
    made = %{path: path, caption: "Poller chart"}
    artifact!(session, seq, "mcp__ontic__media_generate_image", %{"prompt" => "chart"}, made)
  end

  defp sse(event, data), do: "event: #{event}\ndata: #{Jason.encode!(data)}\n\n"

  # annex, which answers the pane's reads with this machine's own controller. `change` may
  # put another answer in its place, and `takes` what an older Ontic says of itself.
  defp annex!(thread, opts \\ []) do
    test = self()
    base = "/peer/v1/operator/threads/#{thread.id}"
    loaded = Thread.load(thread.id)
    json = Remote.thread_json(loaded, Remote.session(loaded, nil))
    json = if opts[:takes], do: %{json | "takes" => opts[:takes]}, else: json
    json = json |> Map.drop(opts[:without] || []) |> Map.merge(opts[:put] || %{})
    entries = opts[:entries] || []
    page = %{"thread" => json, "entries" => entries, "cursor" => nil, "status" => "idle"}

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      path = String.replace_prefix(conn.request_path, base, "")

      if path == "/stream" do
        {owner, ref} = conn.private.req_private.ontic_thread
        send(owner, {:remote_thread, ref, {:data, sse("page", page)}})

        receive do
          :close_stream -> Plug.Conn.send_resp(conn, 200, "")
        end
      else
        send(test, {:read, path})
        library = opts[:library]

        older = if conn.query_string =~ "older", do: "?older", else: ""

        case (opts[:change] && opts[:change].(path <> older)) ||
               (library && library(conn, library)) do
          nil -> ask(conn, String.split(path, "/", trim: true), thread.id)
          status when is_integer(status) -> Plug.Conn.send_resp(conn, status, "")
          answer -> Req.Test.json(conn, answer)
        end
      end
    end)
  end

  # What annex answers of all its artifacts: a page, or one with what it shows.
  defp library(conn, page) do
    params = Plug.Conn.fetch_query_params(conn).query_params

    case conn.request_path do
      "/peer/v1/artifacts" -> page.(params)
      "/peer/v1/artifacts/" <> key -> LinkedArtifacts.item_json(key, params, [:work, :personal])
      _thread -> nil
    end
  end

  # A finished turn as the machine that ran it sends it.
  defp turn(id, files) do
    edits =
      for file <- files,
          do: %{call_id: "c-" <> file, family: :edit, status: :completed, target: file, adds: 2}

    tests = %{call_id: "c-t", family: :shell, status: :completed, tests: :passed}

    run = %{
      id: id,
      type: :run,
      at: ~U[2026-08-28 09:00:00Z],
      head?: false,
      calls: [tests | edits]
    }

    [json] = Remote.json(run, nil)
    json |> Jason.encode!() |> Jason.decode!()
  end

  defp ask(conn, path, slug) do
    {action, params} =
      case Enum.map(path, &URI.decode/1) do
        ["artifacts"] -> {:artifacts, %{}}
        ["artifacts", key] -> {:artifact, %{"key" => key}}
        ["artifacts", key, "image"] -> {:artifact_image, %{"key" => key}}
        ["diff"] -> {:diff, %{}}
        ["diff", "file"] -> {:diff_file, %{}}
      end

    conn = Plug.Conn.fetch_query_params(conn)

    %{conn | params: conn.query_params |> Map.merge(params) |> Map.put("slug", slug)}
    |> Plug.Conn.assign(:peer_domains, [:work, :personal])
    |> ThreadFilesController.call(action)
  end

  defp open!(c) do
    {:ok, view, _html} = live(c.conn, c.path)
    render_async(view)
    view
  end

  defp artifacts!(view) do
    view |> element("#artifacts-toggle") |> render_click()
    render_async(view)
    render_async(view)
  end

  defp pick!(view, key) do
    view |> element("#artifact-pick-#{key}") |> render_click()
    render_async(view)
  end

  defp frame(conn, view) do
    html = view |> element("#artifacts-preview iframe") |> render()
    assert html =~ ~s(sandbox="allow-scripts")

    [src] =
      html |> LazyHTML.from_fragment() |> LazyHTML.query("iframe") |> LazyHTML.attribute("src")

    conn |> get(src) |> html_response(200)
  end

  @tag spec: "ontic.web.threads.req.linked_artifacts"
  test "Artifacts lists what annex's thread made, and each one shows here as it does there", c do
    page = exoterm!(c.session, 1, "ex-1", "Retry report")
    prose = exoterm!(c.session, 2, "ex-md", "Week two notes")
    image = image!(c.session, 3, @png)
    annex!(c.thread)
    view = open!(c)
    assert has_element?(view, "#artifacts-count", "3")
    assert has_element?(view, "#palette button", "Open Artifacts")

    artifacts!(view)

    assert has_element?(
             view,
             "#artifacts-sheet.o-inspector #artifacts-panel-tabs-artifacts[aria-checked=true]"
           )

    assert has_element?(view, "#artifact-row-#{page}", "Retry report")

    # A link in a message names it with its machine.
    render_hook(view, "open_artifact", %{"item" => "annex--" <> page})
    for _read <- 1..2, do: render_async(view)
    assert has_element?(view, "#artifact-name", "Retry report")
    view |> element("#artifacts-back") |> render_click()
    assert has_element?(view, "#artifact-row-p-c-widget[data-provider=widget]", "Queue layout")
    # A picture is asked of annex, never looked for here.
    assert has_element?(
             view,
             "#artifact-thumb-#{page}[src^='/instances/annex/files/artifacts/#{page}/thumb?theme=']"
           )

    refute has_element?(view, "#artifacts-rows [data-thumb]")
    # Its reference finds the widget in the chat, which then opens in the workbench.
    assert has_element?(view, "#artifact-pick-p-c-widget[data-side-for^=p-cwidget]")
    refute has_element?(view, "[id^=artifact-turn-], #artifacts-older, #artifacts-older-ontic")

    pick!(view, page)
    assert frame(c.conn, view) =~ "Retries by hour"
    assert has_element?(view, "#artifact-open[href='https://exoterm.example/artifacts/ex-1']")

    pick!(view, "p-c-widget")
    assert frame(c.conn, view) =~ "queue"

    pick!(view, "p-c-chart")
    assert has_element?(view, "#artifacts-preview .o-chart [data-chart-view=chart]", "Tue")
    view |> element("#artifacts-preview .o-chart [data-value=table]") |> render_click()
    assert has_element?(view, "#artifacts-preview [data-chart-view=table]", "Tue")

    pick!(view, prose)
    assert has_element?(view, "#artifacts-preview .md-prose h1", "Week two")

    pick!(view, image)

    [src] =
      view
      |> element("#artifact-image-#{image}")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("src")

    assert src =~ "/instances/annex/files/artifacts/#{c.thread.id}/#{image}?v="
    served = get(c.conn, src)
    assert response(served, 200) == @png
    assert get_resp_header(served, "content-type") == ["image/png"]

    assert get_resp_header(served, "content-security-policy") == [
             "sandbox; frame-ancestors 'self'"
           ]

    view |> element("#artifacts-close") |> render_click()
    refute has_element?(view, "#artifacts-sheet")
  end

  @tag spec: "ontic.web.threads.req.linked_artifacts"
  test "Artifacts goes on to the whole project on annex", c do
    mine = exoterm!(c.session, 1, "ex-1", "Retry report")
    agent = Thread.load(c.thread.id).agent

    other = beside!(c.session, agent)
    annex!(c.thread, library: library(self()))

    # The project is personal, and a link for work alone would leave its rows out.
    Ontic.Fleet.Store.update("annex", &%{&1 | allowed_domains: [:work, :personal]})
    view = open!(c)
    artifacts!(view)
    assert has_element?(view, "#artifact-row-#{mine}")
    refute has_element?(view, "#artifact-row-#{other}")

    view |> element("#artifacts-scope [data-value=project]") |> render_click()
    render_async(view)
    assert has_element?(view, "#artifact-row-annex--#{mine}", "Retry report")
    refute has_element?(view, "#artifact-row-annex--#{other}")
    pick!(view, "annex--" <> mine)
    assert frame(c.conn, view) =~ "Retries by hour"

    view |> element("#artifacts-scope [data-value=thread]") |> render_click()
    render_async(view)
    assert has_element?(view, "#artifact-row-#{mine}")
    refute has_element?(view, "#artifacts-scope [data-value=agent]")
  end

  @tag spec: "ontic.web.threads.req.linked_artifacts"
  test "without a project Artifacts goes on to all that its agent made on annex", c do
    agent = Thread.load(c.thread.id).agent
    other = beside!(c.session, agent)
    annex!(c.thread, library: library(self()), without: ["project"])
    Ontic.Fleet.Store.update("annex", &%{&1 | allowed_domains: [:work, :personal]})
    view = open!(c)
    artifacts!(view)

    view
    |> element("#artifacts-scope [data-value=agent]", "All for #{agent.name}")
    |> render_click()

    render_async(view)
    slug = agent.slug
    assert_receive {:asked, %{"agent" => ^slug}}
    assert has_element?(view, "#artifact-row-annex--#{other}", "Queue report")
    # A row says which thread there made it, and what it shows comes from that machine.
    pick!(view, "annex--" <> other)
    assert has_element?(view, "#artifacts-preview #artifact-open[href*='ex-2']")
  end

  @tag spec: "ontic.web.threads.req.linked_artifacts"
  test "an older Ontic offers this thread's artifacts and says what needs an update", c do
    annex!(c.thread, without: ["made_by", "project"])
    view = open!(c)
    artifacts!(view)
    refute has_element?(view, "#artifacts-scope")
    assert has_element?(view, "#artifacts-older-ontic", "annex needs a newer Ontic")
  end

  @tag spec: "ontic.web.threads.req.linked_artifacts"
  test "a project that comes with its name alone is no choice", c do
    annex!(c.thread, put: %{"project" => %{"name" => "Harbor", "domain" => "work"}})
    view = open!(c)
    artifacts!(view)
    assert has_element?(view, "#artifacts-scope [data-value=agent]")
    refute has_element?(view, "#artifacts-scope [data-value=project]")
  end

  for {scope, pages, without} <- [{"agent", 10, ["project"]}, {"project", 2, []}] do
    @scope scope
    @pages pages
    @without without
    @tag spec: "ontic.web.threads.req.linked_artifacts"
    test "the pane says when it does not have all of the #{scope}", c do
      agent = Thread.load(c.thread.id).agent
      exoterm!(c.session, 1, "ex-1", "Retry report")

      beside =
        ToolsHelpers.session!(agent, %{status: :ended, domain: c.session.domain, project_id: nil})

      exoterm!(beside, 1, "ex-2", "Retry report")
      test = self()

      # Every page of annex names a next one, and the project's second page does not come.
      library = fn params ->
        send(test, {:page, params["cursor"]})

        if params["project"] && params["cursor"],
          do: 500,
          else:
            params
            |> Map.delete("cursor")
            |> LinkedArtifacts.page_json([:work, :personal])
            |> Map.put("next", "more")
      end

      slug = if @scope == "agent", do: agent.slug, else: Thread.load(c.thread.id).project.slug
      annex!(c.thread, library: library, without: @without)
      Ontic.Fleet.Store.update("annex", &%{&1 | allowed_domains: [:work, :personal]})
      view = open!(c)
      artifacts!(view)
      refute has_element?(view, "#artifacts-cut")
      view |> element("#artifacts-scope [data-value=#{@scope}]") |> render_click()
      # Ten answers take longer than the usual wait.
      render_async(view, 5_000)
      for _page <- 1..@pages, do: assert_received({:page, _cursor})
      refute_received {:page, _cursor}
      link = ~p"/artifacts?#{%{"machine" => "annex", @scope => slug}}"
      assert has_element?(view, "#artifacts-cut a[href='#{link}']", "Open Artifacts")
      assert has_element?(view, "[id^=artifact-row-annex--]", "Retry report")

      view |> element("#artifacts-scope [data-value=thread]") |> render_click()
      render_async(view)
      refute has_element?(view, "#artifacts-cut")
    end
  end

  @tag spec: "ontic.web.threads.req.linked_artifacts"
  test "a link that may not hear of the agent has no choice of it, and no word of it", c do
    annex!(c.thread, put: %{"made_by" => nil, "project" => nil})
    view = open!(c)
    artifacts!(view)
    refute has_element?(view, "#artifacts-scope, #artifacts-older-ontic")
  end

  @tag spec: "ontic.web.threads.req.linked_artifacts"
  test "an image comes in pieces once, and annex still decides at each look", c do
    bytes = large_png()
    assert byte_size(bytes) > 2 * 128 * 1024
    path = Path.join(Ontic.TestTmp.dir!("linked-large"), "noise.png")
    File.write!(path, bytes)
    made = %{path: path, caption: "Noise"}
    image = artifact!(c.session, 1, "mcp__ontic__media_generate_image", %{"prompt" => "n"}, made)
    {:ok, closed} = Agent.start_link(fn -> nil end)
    annex!(c.thread, change: fn _path -> Agent.get(closed, & &1) end)
    version = :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower) |> binary_part(0, 12)
    src = "/instances/annex/files/artifacts/#{c.thread.id}/#{image}"
    asked = "/artifacts/#{image}/image"

    look = fn version ->
      answer = get(c.conn, "#{src}?v=#{version}")
      {answer.status, answer.resp_body, Enum.count(flush_reads(), &(&1 == asked))}
    end

    assert {200, ^bytes, 3} = look.(version)
    # From the copy, after one question.
    assert {200, ^bytes, 1} = look.(version)

    # The file changed there since the page was drawn: what it is now, and no copy under the old name.
    File.write!(path, @png)
    assert {200, @png, _reads} = look.(version)

    # Not shared any more, or out of reach: the copy is not shown.
    for status <- [403, 404, 503] do
      Agent.update(closed, fn _ -> status end)
      assert {404, "Not found", 1} = look.(version)
    end
  end

  defp flush_reads do
    receive do
      {:read, path} -> [path | flush_reads()]
    after
      0 -> []
    end
  end

  # Noise, which no compression makes small.
  defp large_png do
    chunk = fn type, data ->
      <<byte_size(data)::32, type::binary, data::binary, :erlang.crc32(type <> data)::32>>
    end

    rows = for _ <- 1..300, into: <<>>, do: <<0, :crypto.strong_rand_bytes(900)::binary>>

    <<137, "PNG\r\n", 26, 10>> <>
      chunk.("IHDR", <<300::32, 300::32, 8, 2, 0, 0, 0>>) <>
      chunk.("IDAT", :zlib.compress(rows)) <> chunk.("IEND", "")
  end

  @tag spec: "ontic.web.threads.req.linked_artifacts"
  test "another tab takes the place of Artifacts, and a machine that does not answer says so",
       c do
    page = exoterm!(c.session, 1, "ex-1", "Retry report")
    {:ok, broken} = Agent.start_link(fn -> nil end)
    annex!(c.thread, change: fn _path -> Agent.get(broken, & &1) end)
    view = open!(c)
    artifacts!(view)
    render_click(view, "inspect_tab", %{"tab" => "usage"})
    assert has_element?(view, "#artifacts-sheet[data-state=closed]")
    artifacts!(view)
    view |> element("#artifacts-close") |> render_click()
    refute has_element?(view, "#artifacts-sheet")

    Agent.update(broken, fn _ -> 503 end)
    artifacts!(view)

    assert has_element?(
             view,
             "#artifacts-failed",
             "annex did not answer. Try again once it is back."
           )

    refute has_element?(view, "#artifacts-failed-diagnose")

    Agent.update(broken, fn _ -> nil end)
    view |> element("#artifacts-retry") |> render_click()
    render_async(view)
    Agent.update(broken, fn _ -> 503 end)
    pick!(view, page)

    assert has_element?(
             view,
             "#artifact-failed",
             "annex did not answer. Try again once it is back."
           )

    refute has_element?(view, "#artifact-failed-diagnose")
  end

  @tag spec: "ontic.web.threads.req.linked_artifacts"
  test "a link that is no web address and a row that cannot be read are never drawn", c do
    at = DateTime.to_iso8601(DateTime.utc_now())
    row = %{"key" => "n-1", "name" => "Report", "at" => at, "url" => "javascript:alert(1)"}

    annex!(c.thread,
      change: fn
        "/artifacts" -> %{"rows" => [row, %{"key" => "n-2"}]}
        "/artifacts?older" -> %{"rows" => []}
      end
    )

    view = open!(c)
    artifacts!(view)
    assert has_element?(view, "#artifact-row-n-1", "Report")
    refute has_element?(view, "#artifact-open-n-1, #artifact-row-n-2")
  end

  @tag spec: "ontic.web.threads.req.linked_diff"
  test "Diff lists annex's changed files, opens one, and a line goes into the message", c do
    annex!(c.thread)
    view = open!(c)
    view |> element("#header-diff-toggle") |> render_click()
    render_async(view)

    assert has_element?(view, "#diff-total", "3 files")
    assert has_element?(view, "#diff-file-1", ".env")
    assert has_element?(view, "#diff-body", "Hidden (may hold secrets)")
    assert has_element?(view, "#diff-body", "Binary file")
    assert has_element?(view, "#diff-scope", "Branch vs origin/")
    refute has_element?(view, "#diff-editor-menu, [id^=diff-open-editor-], #diff-scope-turn")

    # VS Code opens the folder there over SSH, and a file by the line and column after it.
    {:ok, %{"root" => root}} = RemoteDiff.files_json(Thread.load(c.thread.id), %{})
    there = "vscode://vscode-remote/ssh-remote+" <> Store.get("annex").ssh_target <> root
    assert has_element?(view, "#diff-vscode[href='#{there}']")
    assert has_element?(view, "#diff-vscode-0[href='#{there}/lib/a.ex:1:1']")

    view |> element("#diff-file-0") |> render_click()
    render_async(view)
    assert has_element?(view, "#diff-lines-0-2[data-kind=del]", "old")
    view |> element("#diff-lines-0-3") |> render_click()
    render_async(view)
    view |> element("#diff-comment") |> render_click()
    assert has_element?(view, "[id^='chip-diff_line-']", "lib/a.ex:2")

    view |> element("#diff-scope [data-value=branch]") |> render_click()
    render_async(view)
    assert has_element?(view, "#diff-file-0", "lib/c.ex")

    # Cmd+Shift+D closes it and opens it again.
    render_hook(view, "toggle_diff", %{})
    refute has_element?(view, "#diff-sheet")

    # An open Inspector makes room for it.
    render_hook(view, "inspect_tab", %{"tab" => "usage"})
    assert has_element?(view, "#thread-inspector")
    render_hook(view, "toggle_diff", %{})
    assert has_element?(view, "#diff-sheet")
    refute has_element?(view, "#thread-inspector")

    # Its tabs lead there and back, and Close closes both.
    view |> element("#diff-tabs-usage") |> render_click()
    assert has_element?(view, "#diff-sheet[data-under]")
    view |> element("#inspector-tabs-diff") |> render_click()
    assert has_element?(view, "#diff-sheet:not([data-under])")
    view |> element("#diff-tabs-usage") |> render_click()
    view |> element("#inspector-close") |> render_click()
    refute has_element?(view, "#diff-sheet, #thread-inspector")
  end

  @tag spec: ["ontic.web.threads.req.panel_tabs", "ontic.web.threads.req.linked_diff"]
  test "a machine that sends the diff and no activity has Logs with the diff alone", c do
    annex!(c.thread, takes: ["diff"])
    view = open!(c)
    render_hook(view, "workbench_room", %{"room" => "one"})
    view |> element("#panel-tabs-logs") |> render_click()
    render_async(view)
    assert has_element?(view, "#panel-tabs-logs[aria-checked=true]")
    assert has_element?(view, "#diff-total", "3 files")
    refute has_element?(view, "#diff-tabs")
  end

  @tag spec: "ontic.web.threads.req.linked_diff"
  test "Open diff in a worker's menu lands with the Diff open, once annex says it has one", c do
    annex!(c.thread)
    {:ok, view, _html} = live(c.conn, c.path <> "?diff=1")
    render_async(view)
    assert has_element?(view, "#diff-total", "3 files")
  end

  @tag spec: "ontic.web.threads.req.linked_diff"
  test "Open diff opens nothing in a thread that has none", c do
    annex!(c.thread, takes: ["artifacts"])
    {:ok, view, _html} = live(c.conn, c.path <> "?diff=1")
    render_async(view)
    refute has_element?(view, "#diff-sheet")
  end

  @tag spec: "ontic.web.threads.req.linked_diff"
  test "a finished turn names its files, and opens the Diff on those alone", c do
    annex!(c.thread,
      entries: [turn("run-1", ["lib/z.ex"]), turn("run-2", ["lib/a.ex", "app-feat-x/.env"])]
    )

    view = open!(c)
    assert has_element?(view, "#run-2-evidence", "Evidence · 3 commands")
    refute has_element?(view, "#run-2-evidence", "Edited")
    assert has_element?(view, "#run-2-tests", "Last tests passed, files edited since")
    assert has_element?(view, "#run-2-diff", "a.ex")
    refute_received {:read, "/diff"}

    view |> element("#run-2-diff") |> render_click()
    render_async(view)
    assert has_element?(view, "#diff-total", "2 files")
    assert has_element?(view, "#diff-file-0", "lib/a.ex")
    # One at the top of the checkout is named with the checkout's own folder.
    assert has_element?(view, "#diff-file-1", ".env")
    refute has_element?(view, "#diff-file-2")

    # The Diff of the header offers the newest turn too, which holds here from its own row.
    render_hook(view, "toggle_diff", %{})
    view |> element("#header-diff-toggle") |> render_click()
    render_async(view)
    assert has_element?(view, "#diff-total", "3 files")
    view |> element("#diff-scope-turn") |> render_click()
    render_async(view)
    assert has_element?(view, "#diff-total", "2 files")

    # On the machine's own page too.
    {:ok, view, _html} = live(c.conn, "/chat/#{c.thread.id}")
    render_hook(view, "open_diff_turn", %{"files" => ["app-feat-x/.env"]})
    render_async(view)
    assert has_element?(view, "#diff-file-0", ".env")
    refute has_element?(view, "#diff-file-1")
  end

  @tag spec: "ontic.web.threads.req.linked_diff"
  test "a turn of an older Ontic keeps its files in its line", c do
    old = Map.drop(turn("run-1", ["lib/a.ex"]), ~w(evidence tests edited tally))
    annex!(c.thread, entries: [old])
    view = open!(c)
    assert has_element?(view, "#run-1-evidence", "Edited 1 file")
    refute has_element?(view, "#run-1-diff, #run-1-files, #run-1-tests")
    # A hand-made click opens nothing it should not.
    render_hook(view, "open_diff_turn", %{"files" => "not json"})
    assert has_element?(view, "#diff-sheet")
  end

  @tag spec: "ontic.web.threads.req.linked_diff"
  test "a link for one domain gets no Diff of a folder that a project of the other one has", c do
    thread = Thread.load(c.thread.id)
    mine = thread.project.domain
    other = if mine == :work, do: :personal, else: :work

    assert "diff" in Remote.thread_json(thread, nil, mine)["takes"]
    # It hears what changed, and not where the folder is.
    assert {:ok, %{"files" => [_ | _], "root" => nil}} = RemoteDiff.files_json(thread, %{}, mine)

    # As for a thread of `other` that works in this folder. Its name stays here too.
    assert Remote.thread_json(thread, nil, mine)["folder"] == "app-feat-x"
    assert Remote.thread_json(thread, nil, other)["folder"] == nil
    refute "diff" in Remote.thread_json(thread, nil, other)["takes"]
    assert {:error, words} = RemoteDiff.files_json(thread, %{}, other)
    assert {:error, ^words} = RemoteDiff.lines_json(thread, %{"path" => "lib/a.ex"}, other)
    refute words =~ "a.ex"

    # So for the repository a project names, wherever its checkout is.
    project = thread.project
    {:ok, _} = Ontic.Projects.update(:owner, project, %{workdir: nil, repo_key: "acme/app"})
    repo = project.workdir
    Ontic.Repos.Catalog.put_for_test(%{repo_key: "acme/app", path: repo})
    refute "diff" in Remote.thread_json(thread, nil, other)["takes"]
    assert "diff" in Remote.thread_json(thread, nil, mine)["takes"]

    # The owner opened the project for such links, and closes it again.
    for {on?, lists?} <- [{true, true}, {false, false}] do
      {:ok, _} =
        Ontic.Projects.update_autonomy(:owner, Repo.reload!(project), %{"linked_messages" => on?})

      assert "diff" in Remote.thread_json(thread, nil, other)["takes"] == lists?
      assert match?({:ok, _}, RemoteDiff.files_json(thread, %{}, other)) == lists?
    end
  end

  @tag spec: "ontic.web.threads.req.linked_diff"
  test "a link for one domain gets the Diff of a folder that no project has", c do
    thread = Thread.load(c.thread.id)
    loose = repo!("loose")
    thread = %{thread | record: %{thread.record | worktree: loose}}
    other = if thread.project.domain == :work, do: :personal, else: :work
    assert "diff" in Remote.thread_json(thread, nil, thread.project.domain)["takes"]
    # A thread that is only shared with it shows folders of shared projects alone.
    refute "diff" in Remote.thread_json(thread, nil, other)["takes"]
  end

  @tag spec: "ontic.web.threads.req.linked_diff"
  test "a file of very many short lines shows to its end", c do
    long = "@@ -0,0 +1,100100 @@\n" <> Enum.map_join(1..100_100, "\n", fn _n -> "+a" end)
    config = Application.get_env(:ontic, Diff, [])
    [{root, answer}] = Map.to_list(Ontic.Env.get(Diff, config)[:answers])
    answer = put_in(answer.patches["lib/a.ex"], long)
    Ontic.TestEnv.put(Diff, impl: Diff.Stub, answers: %{root => answer})
    thread = Thread.load(c.thread.id)
    ask = &RemoteDiff.lines_json(thread, %{"path" => "lib/a.ex", "limit" => &1})
    assert {:ok, %{"cut" => 101}} = ask.("100000")
    assert {:ok, %{"cut" => 0}} = ask.("101500")
  end

  @tag spec: "ontic.web.threads.req.linked_diff"
  test "a long file comes in parts, and a failed read says why", c do
    long = "@@ -0,0 +1,1600 @@\n" <> Enum.map_join(1..1600, "\n", &"+line #{&1}")
    config = Application.get_env(:ontic, Diff, [])
    [{root, answer}] = Map.to_list(Ontic.Env.get(Diff, config)[:answers])
    answer = put_in(answer.patches["lib/a.ex"], long)
    Ontic.TestEnv.put(Diff, impl: Diff.Stub, answers: %{root => answer})

    {:ok, broken} = Agent.start_link(fn -> nil end)
    annex!(c.thread, change: fn _path -> Agent.get(broken, & &1) end)
    view = open!(c)
    render_hook(view, "toggle_diff", %{})
    render_async(view)
    view |> element("#diff-file-0") |> render_click()
    render_async(view)
    refute has_element?(view, "#diff-lines-0", "line 1600")
    view |> element("#diff-cut-0") |> render_click()
    render_async(view)
    assert has_element?(view, "#diff-lines-0", "line 1600")

    Agent.update(broken, fn _ -> 503 end)
    view |> element("#diff-refresh") |> render_click()
    render_async(view)
    assert has_element?(view, "#diff-failed", "annex did not answer. Try again once it is back.")
    refute has_element?(view, "#diff-failed-diagnose")
  end

  @tag spec: ["ontic.web.threads.req.linked_artifacts", "ontic.web.threads.req.linked_diff"]
  test "an older Ontic, or a thread with no git folder, gets no control it cannot answer", c do
    annex!(c.thread, takes: ["files", "activity"])
    view = open!(c)
    refute has_element?(view, "#artifacts-toggle, #header-diff-toggle, #diff-drawer-toggle")
    render_hook(view, "toggle_diff", %{})
    refute has_element?(view, "#diff-sheet")
    refute_received {:read, _path}

    here = Thread.load(c.thread.id)
    assert ["artifacts", "diff"] -- Remote.thread_json(here, nil)["takes"] == []
    bare = %{here | record: %{here.record | worktree: "/nowhere", worktree_state: :pending}}
    refute "diff" in Remote.thread_json(bare, nil)["takes"]
  end

  @tag spec: ["ontic.web.threads.req.linked_artifacts", "ontic.web.threads.req.linked_diff"]
  test "the machine that has the files answers for its own thread and domains alone", c do
    page = exoterm!(c.session, 1, "ex-1", "Retry report")
    image = image!(c.session, 2, @png)

    {:ok, other} =
      Threads.create(Repo.reload!(c.thread) |> project(), %{title: "Other"}, by: :owner)

    mine = Thread.load(c.thread.id)
    theirs = Thread.load(other.id)
    domains = [:work, :personal]

    assert %{"rows" => [_, _]} = RemoteArtifacts.list_json(mine, domains)
    assert %{"rows" => []} = RemoteArtifacts.list_json(mine, [])

    # The project counts before the login the session ran on.
    login = c.session.domain
    other_domain = if login == :work, do: :personal, else: :work
    moved = %{mine | project: %{mine.project | domain: other_domain}}
    assert %{"rows" => []} = RemoteArtifacts.list_json(moved, [login])
    assert %{"rows" => [_, _]} = RemoteArtifacts.list_json(moved, [other_domain])
    assert {:ok, %{"kind" => :html}} = RemoteArtifacts.preview_json(mine, page, domains)
    assert RemoteArtifacts.preview_json(theirs, page, domains) == nil
    assert {:ok, %{mime: "image/png"}} = RemoteArtifacts.image(mine, image, domains)
    assert RemoteArtifacts.image(theirs, image, domains) == {:error, :not_found}
    assert RemoteArtifacts.image(mine, image, []) == {:error, :not_found}

    assert {:ok, %{"hold" => :secret}} = RemoteDiff.lines_json(mine, %{"path" => ".env"})

    assert {:error, "This file is no longer" <> _} =
             RemoteDiff.lines_json(mine, %{"path" => "../../etc/passwd"})
  end

  defp project(thread), do: Repo.get!(Ontic.Projects.Project, thread.project_id)

  test "every button of both has an answer", c do
    page = exoterm!(c.session, 1, "ex-1", "Retry report")
    annex!(c.thread)
    view = open!(c)
    artifacts!(view)
    list = render(view)
    pick!(view, page)
    shown = render(view)
    view |> element("#artifacts-close") |> render_click()
    render_hook(view, "toggle_diff", %{})
    render_async(view)
    view |> element("#diff-file-0") |> render_click()
    render_async(view)
    view |> element("#diff-lines-0-3") |> render_click()
    render_async(view)

    taps = [list, shown, render(view)] |> Enum.flat_map(&taps/1) |> Enum.uniq()
    names = Enum.map(taps, &elem(&1, 0))
    for name <- ~w(toggle_diff shell_copied chip-add inspect_tab), do: assert(name in names)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        for {event, params} <- taps, do: c |> open!() |> render_click(event, params)
      end)

    for name <- names, do: refute(log =~ "has no answer for " <> name)
  end
end
