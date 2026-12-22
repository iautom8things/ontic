defmodule OnticWeb.SessionLiveTest do
  # The session reader on Claude JSONL written into each test's own tmp
  # CLAUDE_CONFIG_DIR, read through Ontic.Harness.Claude.history/1. The
  # Resume tests run sessions on the fake harness. async: false, since the
  # fake harness and the harness modules are app env.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest

  alias Ontic.{Agents, Attachments, FakeHarness, Ontology, Projects, Repo, Runtime}
  alias Ontic.Harness.Grok.Store
  alias Ontic.Harness.History.Claude, as: History
  alias Ontic.Runtime.Inbox.Row
  alias Ontic.Sessions.{Session, Turn}
  alias OnticWeb.{Nav, SessionComponents, SessionLive}

  @key "key=FAKE-ONTIC-TEST-0001\n"

  setup :register_and_log_in_owner

  setup do
    owner = self()
    Ontology.Seeds.run!()
    fake = FakeHarness.setup()
    # The reader reads Claude storage through the real Claude module; the
    # fake stays wired as the launcher, so any start would land in its log.
    FakeHarness.put_env(Ontic.Harness, modules: %{})

    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)

    %{pm: Agents.get("triage-pm"), log: fake.log, home: Ontic.TestTmp.dir!("claude-work")}
  end

  ## Fixtures

  defp record!(agent, attrs) do
    version = Agents.current_version(agent)

    Repo.insert!(
      struct!(
        Session,
        Map.merge(
          %{
            agent_id: agent.id,
            agent_version_id: version.id,
            kind: :chat,
            harness: version.harness,
            model: version.model,
            profile: version.profile,
            domain: :work,
            project_id: agent.project_id,
            status: :ended,
            end_reason: :idle,
            started_at: ~U[2026-12-03 17:31:00.000000Z],
            ended_at: ~U[2026-12-03 18:52:00.000000Z],
            usage: %{"input" => 2_000, "cache_read" => 10_000, "output" => 3_000}
          },
          Map.new(attrs)
        )
      )
    )
  end

  # Writes a Claude JSONL under home and returns the pointer the runtime
  # would have recorded for it.
  defp jsonl!(home, records) do
    id = Ecto.UUID.generate()
    path = Path.join([home, "projects", History.project_dir("/tmp/ontic-work"), id <> ".jsonl"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Enum.map_join(records, "", &(Jason.encode!(&1) <> "\n")))
    %{"harness" => "claude", "home" => home, "id" => id, "store" => path}
  end

  defp prompt(text, at),
    do: %{
      "type" => "user",
      "uuid" => Ecto.UUID.generate(),
      "timestamp" => at,
      "message" => %{"role" => "user", "content" => text}
    }

  defp said(id, content, at),
    do: %{
      "type" => "assistant",
      "uuid" => Ecto.UUID.generate(),
      "timestamp" => at,
      "message" => %{"id" => id, "role" => "assistant", "content" => content}
    }

  defp result(call_id, output),
    do: %{
      "type" => "user",
      "uuid" => Ecto.UUID.generate(),
      "message" => %{
        "role" => "user",
        "content" => [%{"type" => "tool_result", "tool_use_id" => call_id, "content" => output}]
      }
    }

  defp text(text), do: [%{"type" => "text", "text" => text}]

  # Four turns; turn 2 runs Bash, whose output holds the fake key line.
  defp conversation do
    [
      prompt("Where are we on the write switch?", "2026-12-03T17:31:10Z"),
      said("msg_1", text("bw-3m8 is on a Claude worker."), "2026-12-03T17:31:20Z"),
      prompt("Read the test env file.", "2026-12-03T17:40:00Z"),
      said(
        "msg_2",
        [
          %{
            "type" => "tool_use",
            "id" => "toolu_env",
            "name" => "Bash",
            "input" => %{"command" => "cat .env.test"}
          }
        ],
        "2026-12-03T17:40:05Z"
      ),
      result("toolu_env", @key),
      said("msg_3", text("That is the test key."), "2026-12-03T17:40:09Z"),
      prompt("Draft the status note.", "2026-12-03T18:10:00Z"),
      said("msg_4", text("Drafted."), "2026-12-03T18:10:30Z"),
      prompt("Anything else?", "2026-12-03T18:20:00Z"),
      said("msg_5", text("Turn four: nothing else waits."), "2026-12-03T18:20:10Z")
    ]
  end

  # A digest of every table's rows, to show the reader wrote nothing.
  defp snapshot do
    %{rows: tables} =
      Repo.query!(
        "SELECT tablename FROM pg_tables WHERE schemaname = 'public' ORDER BY tablename"
      )

    for [table] <- tables, into: %{} do
      %{rows: [[digest]]} =
        Repo.query!(
          ~s{SELECT md5(coalesce(string_agg(t::text, '|' ORDER BY t::text), '')) FROM "#{table}" t}
        )

      {table, digest}
    end
  end

  defp local_clock(at) do
    at
    |> DateTime.shift_zone!(Ontic.Ops.LocalZone.name(), Ontic.Ops.LocalZone)
    |> Calendar.strftime("%H:%M")
  end

  defp text_of(view, selector) do
    view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query(selector) |> LazyHTML.text()
  end

  @tag spec: ["ontic.web.threads.req.part_budget", "ontic.web.threads.req.shown_charts"]
  test "the reader loads a large bar chart on demand", %{conn: conn, pm: pm, home: home} do
    OnticWeb.ThreadCost.attach()
    call_id = "toolu_chart"
    input = OnticWeb.ThreadCost.chart("bar", OnticWeb.ThreadCost.points(250))

    pointer =
      jsonl!(home, [
        prompt("Compare the totals.", "2026-12-03T17:31:10Z"),
        said(
          "msg_chart",
          [
            %{
              "type" => "tool_use",
              "id" => call_id,
              "name" => "mcp__ontic__thread_show_part",
              "input" => input
            }
          ],
          "2026-12-03T17:31:20Z"
        ),
        result(call_id, Jason.encode!(%{part_ref: "p-0123456789abcdef"}))
      ])

    session = record!(pm, pointer: pointer)
    {:ok, view, _html} = live(conn, ~p"/sessions/#{session.id}")
    render_async(view, 5_000)

    assert [bytes] = OnticWeb.ThreadCost.take(view.pid).parts["bar"]
    assert bytes <= 8_000
    assert has_element?(view, ~s(#part-toolu_chart[data-part-ref="p-0123456789abcdef"]))
    assert has_element?(view, ~s(#part-toolu_chart-view-chart[aria-checked="true"]))
    refute has_element?(view, "#part-toolu_chart-table")

    assert has_element?(view, "#part-toolu_chart .o-chart-bar:nth-child(12)")
    refute has_element?(view, "#part-toolu_chart .o-chart-bar:nth-child(13)")
    view |> element("#part-toolu_chart-expand-bars") |> render_click()
    assert has_element?(view, "#part-toolu_chart .o-chart-bar:nth-child(250)")

    view |> element("#part-toolu_chart-view-table") |> render_click()
    assert has_element?(view, "#part-toolu_chart-table tbody tr:nth-child(20)")
    refute has_element?(view, "#part-toolu_chart-table tbody tr:nth-child(21)")
    view |> element("#part-toolu_chart-expand-rows") |> render_click()
    assert has_element?(view, "#part-toolu_chart-table tbody tr:nth-child(250)")
    view |> element("#part-toolu_chart-expand-rows") |> render_click()
    refute has_element?(view, "#part-toolu_chart-table tbody tr:nth-child(21)")
  end

  @tag spec: "ontic.web.threads.req.shown_widgets"
  test "the reader loads a stored inline widget after the history task exits", %{
    conn: conn,
    pm: pm,
    home: home
  } do
    input = %{"kind" => "html", "spec" => %{"title" => "Totals", "html" => "<p>Old report</p>"}}

    tool = %{
      "type" => "tool_use",
      "id" => "old",
      "name" => "mcp__ontic__thread_show_part",
      "input" => input
    }

    pointer =
      jsonl!(home, [
        prompt("Compare the totals.", "2026-12-03T17:31:10Z"),
        said("msg_old", [tool], "2026-12-03T17:31:20Z"),
        result("old", Jason.encode!(%{part_ref: "p-0123456789abcdef"}))
      ])

    session = record!(pm, pointer: pointer)
    {:ok, view, _} = live(conn, ~p"/sessions/#{session.id}")
    page = render_async(view, 5_000)

    [src] =
      page
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#part-old iframe")
      |> LazyHTML.attribute("src")

    OnticWeb.DomainFocus.set(:personal)
    assert conn |> get(src) |> response(404) == ""
    OnticWeb.DomainFocus.set(:work)
    assert conn |> get(src) |> html_response(200) =~ "<p>Old report</p>"

    other = record!(pm, pointer: nil)
    next = ~p"/sessions/#{other.id}?call=example"
    assert {:error, {:live_redirect, %{to: ^next}}} = render_patch(view, next)
    assert conn |> get(src) |> response(404) == ""
  end

  ## The reader

  @tag spec: "ontic.web.threads.req.image_attachments"
  test "replays an image-only Grok turn and its inbox attachments at the original anchor", %{
    conn: conn,
    pm: pm,
    home: home
  } do
    id = Ecto.UUID.generate()
    path = Store.path(home, "/tmp/ontic-work", id)
    session = record!(pm, harness: :grok, pointer: %{"id" => id, "home" => home})
    first = ~U[2026-12-03 17:32:00.000000Z]
    second = DateTime.add(first, 60)
    third = DateTime.add(second, 60)

    png_data =
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+j2ZsAAAAASUVORK5CYII="

    svg = ~s(<svg xmlns="http://www.w3.org/2000/svg" width="1" height="1"></svg>)
    thread = {:work, session.id}
    assert {:ok, png} = Attachments.put(thread, Base.decode64!(png_data), "plot.png")
    assert {:ok, svg} = Attachments.put(thread, svg, "plot.svg")

    for {at, seq} <- [{first, 1}, {second, 2}, {third, 3}] do
      Repo.insert!(%Turn{session_id: session.id, seq: seq, by: :owner, started_at: at})
    end

    Repo.insert!(%Row{
      session_id: session.id,
      message_id: "image-prompt",
      by: :owner,
      delivered_at: second,
      attachments: %{"images" => [png, svg]}
    })

    image = %{type: "image", data: png_data, mimeType: "image/png"}

    records = [
      {first, "user_message_chunk", 0, %{text: "Before the image"}},
      {second, "user_message_chunk", 1, image},
      {second, "user_message_chunk", 1, image},
      {second, "agent_message_chunk", 1, %{text: "I see the plot."}},
      {third, "user_message_chunk", 2, %{text: "Tell me more"}}
    ]

    File.mkdir_p!(Path.dirname(path))

    File.write!(
      path,
      Enum.map_join(records, "\n", fn {at, update, index, content} ->
        Jason.encode!(%{
          timestamp: DateTime.to_unix(at),
          params: %{
            update: %{sessionUpdate: update, content: content, _meta: %{promptIndex: index}}
          }
        })
      end)
    )

    {:ok, view, _html} = live(conn, ~p"/sessions/#{session.id}")
    render_async(view)

    assert has_element?(
             view,
             ~s(#t-2-prompt-images img[src="#{Attachments.href(png)}?thumb=1"][loading=lazy])
           )

    assert has_element?(
             view,
             ~s(#t-2-prompt-images a[href="#{Attachments.href(svg)}"][download="plot.svg"])
           )

    assert has_element?(view, "#t-2", "I see the plot.")
    assert has_element?(view, "#t-3", "Tell me more")
    refute has_element?(view, "#t-1-prompt-images")
    refute has_element?(view, "#t-4")
  end

  @tag spec: [
         "ontic.web.threads.req.session_reader",
         "ontic.web.threads.req.pages_copy_nothing",
         "ontic.web.threads.scenario.reader_unredacted"
       ]
  test "shows the record and the conversation exactly as Claude stored it, and writes nothing",
       %{conn: conn, pm: pm, home: home, log: log} do
    session =
      record!(pm,
        harness_session_id: "h-1731",
        effort: :xhigh,
        pointer: jsonl!(home, conversation())
      )

    before = snapshot()

    test_pid = self()
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:ontic, :session_reader, :history],
      &__MODULE__.on_history/4,
      test_pid
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    {:ok, view, html} = live(conn, ~p"/sessions/#{session.id}")

    loading = html |> LazyHTML.from_document() |> LazyHTML.query("#reader-loading")

    assert loading |> LazyHTML.text() |> String.replace(~r/\s+/, " ") =~
             "Loading the conversation from Claude"

    render_async(view)

    assert has_element?(view, "#record-agent", "Triage PM")
    assert has_element?(view, "#record-harness", "Claude")
    assert has_element?(view, "#record-why", "Idle")
    assert has_element?(view, "#record-usage", "12k in, 3k out")
    assert has_element?(view, "#record-version[href='/agents/triage-pm#version-1']", "v1")
    assert has_element?(view, "#record-model", session.model)
    assert has_element?(view, "#record-effort", "Extra high")
    assert has_element?(view, "#record-profile", "work")
    assert has_element?(view, "#record-profile [data-domain=work]", "Work")
    assert has_element?(view, "#record-started", local_clock(session.started_at))
    assert has_element?(view, "#record-ended", local_clock(session.ended_at))
    assert has_element?(view, "#record-started-by", "You")
    refute has_element?(view, "#session-record", session.pointer["store"])

    assert has_element?(view, "#t-1", "Where are we on the write switch?")
    assert has_element?(view, "#t-2 #call-toolu_env", "cat .env.test")

    id = session.id
    assert_received {:history_read, ^id}

    # The call's detail opens over the reader with the output as stored.
    render_patch(view, ~p"/sessions/#{session.id}?call=toolu_env")
    render_async(view)
    assert text_of(view, "#call-detail-raw") == @key
    refute_received {:history_read, ^id}
    assert has_element?(view, "#t-4", "Turn four: nothing else waits.")

    # Claude can resume it, so the page ends with the composer; opening
    # the page starts nothing.
    assert has_element?(view, "#composer-input[placeholder='Ask Triage PM']")
    refute has_element?(view, "#reader-note")
    assert snapshot() == before
    assert FakeHarness.starts(log) == []
    assert Ontic.DataCase.owned_sessions(self()) == []
  end

  @tag spec: [
         "ontic.web.threads.req.one_line_tool_rows",
         "ontic.web.threads.req.rendered_markdown",
         "ontic.web.threads.req.entries_and_chips",
         "ontic.web.threads.scenario.reader_rows_without_json"
       ]
  test "a closed MCP row shows no JSON, opens to its pretty output, and the reply renders as HTML",
       %{conn: conn, pm: pm, home: home} do
    code = Enum.map_join(1..31, "\n", &"IO.puts(#{&1})")

    records = [
      prompt("Search the facts on the poller.", "2026-12-03T17:31:10Z"),
      said(
        "msg_1",
        [
          %{
            "type" => "tool_use",
            "id" => "toolu_mcp",
            "name" => "mcp__ontic__ontology.search",
            "input" => %{"filters" => %{"project" => "triage"}, "limit" => 5}
          }
        ],
        "2026-12-03T17:31:20Z"
      ),
      result("toolu_mcp", ~s({"total":1,"results":[{"ref":"f-7k2q9mx"}]})),
      said(
        "msg_2",
        text("""
        ## Found

        - **one** fact, [[f-7k2q9mx]]

        | Ref | State |
        |---|---|
        | f-7k2q9mx | confirmed |

        ```elixir
        #{code}
        ```
        """),
        "2026-12-03T17:31:30Z"
      )
    ]

    session = record!(pm, harness_session_id: "h-1731", pointer: jsonl!(home, records))
    {:ok, view, _html} = live(conn, ~p"/sessions/#{session.id}")
    render_async(view)

    line = text_of(view, "#t-1 #call-toolu_mcp")
    assert line =~ "Searched the graph"
    assert line =~ "1 hit"
    refute line =~ "{"
    refute line =~ "mcp__"
    assert has_element?(view, "#t-1 a#call-toolu_mcp[href$='?call=toolu_mcp']")

    {:ok, view, _html} = live(conn, ~p"/sessions/#{session.id}?call=toolu_mcp")
    render_async(view)
    assert has_element?(view, "#call-detail #call-detail-name", "mcp__ontic__ontology.search")
    assert text_of(view, "#call-detail-returned-json pre") =~ ~s({\n  "total": 1,)

    assert has_element?(view, "#t-1 .md-prose h2", "Found")
    assert has_element?(view, "#t-1 .md-prose li strong", "one")
    assert has_element?(view, "#t-1 .md-prose .md-table > table td", "confirmed")

    assert has_element?(
             view,
             "#t-1 .md-prose li span[data-chip=unknown]",
             "Unknown fact f-7k2q9mx"
           )

    refute text_of(view, "#t-1 .md-prose") =~ "[[f-"
    assert has_element?(view, "#t-1 .md-code code.language-elixir .l.md-x", "IO.puts(31)")
    assert has_element?(view, "#t-1 .md-code button[data-copy-code]", "Copy")
    assert has_element?(view, "#t-1 .md-code button[data-show-all]", "Show all 31 lines")
  end

  @tag spec: ["ontic.web.threads.req.shown_files", "ontic.web.threads.req.image_attachments"]
  test "files and images shown by calls stand in the turn where they ran", %{
    conn: conn,
    pm: pm,
    home: home
  } do
    repo = Ontic.TestTmp.dir!("reader-shown")
    short = Path.join(repo, "short.ex")
    File.write!(short, "defmodule Short do\n  def hi, do: :hi\nend\n")

    output =
      Jason.encode!(%{
        shown: "Shown to Owner: 1 file, 3 lines. Do not repeat their text.",
        files: [%{path: short, name: "short.ex", lines: "1-3"}],
        errors: ["gone.ex: no such file."]
      })

    image = %{
      id: "work-00000000-0000-0000-0000-000000000000-" <> String.duplicate("a", 64) <> ".png",
      name: "Preview",
      mime: "image/png",
      width: 1,
      height: 1
    }

    records = [
      prompt("Show me short.ex and the preview.", "2026-12-03T17:31:10Z"),
      said(
        "msg_1",
        [
          %{
            "type" => "tool_use",
            "id" => "toolu_show",
            "name" => "mcp__ontic__thread_show_file",
            "input" => %{"files" => [%{"path" => "short.ex"}, %{"path" => "gone.ex"}]}
          },
          %{
            "type" => "tool_use",
            "id" => "toolu_image",
            "name" => "mcp__ontic__thread_show_image",
            "input" => %{"path" => "preview.png"}
          }
        ],
        "2026-12-03T17:31:20Z"
      ),
      result("toolu_show", output),
      result("toolu_image", Jason.encode!(%{image: image, caption: "Preview of the result"})),
      said("msg_2", text("That is the whole file."), "2026-12-03T17:31:30Z")
    ]

    session = record!(pm, harness_session_id: "h-1731", pointer: jsonl!(home, records))
    {:ok, view, _html} = live(conn, ~p"/sessions/#{session.id}")
    render_async(view)

    block = "#t-1 #files-toolu_show-0"
    assert has_element?(view, block <> " [data-path]", "short.ex")
    assert has_element?(view, block <> " [data-range]", "3 lines")
    assert has_element?(view, block <> " [data-lang]", "elixir")
    assert has_element?(view, block <> " button[data-copy-code]", "Copy")
    assert text_of(view, block) =~ "def hi, do: :hi"
    assert has_element?(view, "#t-1 #files-toolu_show", "Could not show gone.ex: no such file.")
    assert has_element?(view, "#t-1 #call-toolu_show")
    assert has_element?(view, "#t-1 #images-toolu_image-images img[loading=lazy]")
    assert has_element?(view, "#t-1 figure figcaption", "Preview of the result")
  end

  @tag spec: [
         "ontic.web.threads.req.turn_anchors",
         "ontic.web.threads.scenario.source_open_lands_on_turn"
       ]
  test "Open on a harness_turn source in the fact panel lands on that turn's anchor",
       %{conn: conn, pm: pm, home: home} do
    session = record!(pm, harness_session_id: "h-1731", pointer: jsonl!(home, conversation()))
    triage = Projects.get_by_slug("triage", as: :owner)

    {:ok, subject} =
      Ontology.create_node(:owner, %{
        kind: :decision,
        name: "Write switch",
        project_id: triage.id
      })

    {:ok, %{fact: fact}} =
      Ontology.assert({:agent, pm.id, session.id, 4}, %{
        subject_id: subject.id,
        predicate: "note",
        value: "Nothing else waits",
        project_id: triage.id
      })

    {:ok, %{sources: [%{source: source}]}} = Ontology.explain(fact.id, as: :owner)
    assert source.kind == :harness_turn

    {:ok, panel, _html} = live(conn, ~p"/projects/triage?fact=#{fact.ref}")
    render_async(panel)

    assert {:error, {:redirect, %{to: to}}} =
             panel |> element("#source-open-#{source.id}") |> render_click()

    assert to == "/sessions/#{session.id}#t-4"
    assert SessionComponents.turn_href(source) == to

    {:ok, view, _html} = live(conn, to)
    render_async(view)

    assert has_element?(view, "#turns[phx-hook]")
    assert has_element?(view, "#t-4", "Turn four: nothing else waits.")
    assert has_element?(view, "#t-4 a[href='#t-4']", "4")
  end

  @tag spec: ["ontic.web.threads.req.session_reader", "ontic.web.threads.req.turn_anchors"]
  test "loads the newest 25, finds its starter, and pages around a followed turn",
       %{conn: conn, pm: pm, home: home} do
    at = "2026-12-03T17:31:10Z"

    records =
      [prompt("[Ontic: nightly review]\n\nStart the review.", at)] ++
        for seq <- 2..50, do: prompt("Review checkpoint #{seq}", at)

    session = record!(pm, harness_session_id: "h-window", pointer: jsonl!(home, records))
    {:ok, view, _html} = live(conn, "/sessions/#{session.id}#t-15")
    render_async(view)

    assert turn_sequences(view) == Enum.to_list(26..50)
    assert has_element?(view, "#record-started-by", "Ontic")
    assert has_element?(view, "#session-earlier")
    refute has_element?(view, "#session-more")

    render_hook(view, "jump", %{"seq" => "15"})
    render_async(view)
    assert turn_sequences(view) == Enum.to_list(3..27)
    assert has_element?(view, "#session-earlier")
    assert has_element?(view, "#session-more")

    view |> element("#session-earlier") |> render_click()
    render_async(view)
    assert turn_sequences(view) == Enum.to_list(1..27)
    refute has_element?(view, "#session-earlier")

    view |> element("#session-more") |> render_click()
    render_async(view)
    assert turn_sequences(view) == Enum.to_list(1..50)
    refute has_element?(view, "#session-more")
  end

  def on_history(_event, _measurements, %{session_id: id}, pid),
    do: send(pid, {:history_read, id})

  defp turn_sequences(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#turns > article")
    |> LazyHTML.attribute("id")
    |> Enum.map(fn "t-" <> seq -> String.to_integer(seq) end)
  end

  @tag spec: "ontic.web.threads.req.turn_anchors"
  test "a session that resumed another by id numbers only its own turns", %{
    pm: pm,
    home: home,
    conn: conn
  } do
    pointer = jsonl!(home, conversation())
    first = record!(pm, harness_session_id: "h-1", pointer: pointer)
    for seq <- 1..3, do: Ontic.ToolsHelpers.turn!(first, seq)

    second =
      record!(pm,
        harness_session_id: "h-1",
        pointer: pointer,
        parent_session_id: first.id,
        started_at: ~U[2026-12-03 18:19:00.000000Z]
      )

    {:ok, view, _html} = live(conn, ~p"/sessions/#{second.id}")
    render_async(view)

    assert has_element?(view, "#t-1", "Turn four: nothing else waits.")
    refute has_element?(view, "#t-2")

    {:ok, messages} = History.read(pointer)
    assert Enum.map(SessionComponents.turns(messages), & &1.seq) == [1, 2, 3, 4]
    assert [%{seq: 1, prompt: %{text: "Anything else?"}}] = SessionComponents.turns(messages, 3)
    assert has_element?(view, "#reader-resumed a[href='/sessions/#{first.id}']")

    # The file second resumed holds second's turn after first's three; the
    # first reader stops at its own last turn and links to second.
    {:ok, view, _html} = live(conn, ~p"/sessions/#{first.id}")
    render_async(view)

    assert has_element?(view, "#t-3", "Drafted.")
    refute has_element?(view, "#t-4")
    refute has_element?(view, "#turns", "Turn four")

    assert has_element?(
             view,
             "#reader-next[href='/sessions/#{second.id}']",
             "Continued in the next session."
           )
  end

  ## Storage states

  @tag spec: [
         "ontic.web.threads.req.gone_from_storage",
         "ontic.web.threads.scenario.gone_from_storage",
         "ontic.web.threads.scenario.read_error_keeps_record"
       ]
  test "a JSONL Claude no longer holds reads as gone, names its path and keeps the record",
       %{conn: conn, pm: pm, home: home} do
    pointer = jsonl!(home, conversation())
    File.rm!(pointer["store"])
    session = record!(pm, harness_session_id: "h-gone", pointer: pointer)
    before = snapshot()

    {:ok, view, _html} = live(conn, ~p"/sessions/#{session.id}")
    render_async(view)

    assert has_element?(view, "#reader-gone", "Claude no longer has this conversation.")
    assert has_element?(view, "#reader-gone code", pointer["store"])
    assert has_element?(view, "#session-record #record-why", "Idle")
    refute has_element?(view, "#session-record", pointer["store"])
    assert Repo.get!(Session, session.id) == session
    assert snapshot() == before
  end

  @tag spec: ["ontic.web.threads.req.call_detail", "ontic.web.threads.req.session_reader"]
  test "a stored call's detail keeps its hint, times and stopped status, and its link encodes the id",
       %{conn: conn, pm: pm, home: home} do
    records = [
      prompt("Read the poller.", "2026-12-03T17:31:10Z"),
      said(
        "msg_1",
        [
          %{
            "type" => "tool_use",
            "id" => "toolu_a+b",
            "name" => "Read",
            "input" => %{"file_path" => "/tmp/ontic-work/lib/poller.ex"}
          }
        ],
        "2026-12-03T17:31:20Z"
      ),
      Map.put(result("toolu_a+b", "one\ntwo\nthree\n"), "timestamp", "2026-12-03T17:31:24Z"),
      said(
        "msg_2",
        [
          %{
            "type" => "tool_use",
            "id" => "toolu_sleep",
            "name" => "Bash",
            "input" => %{"command" => "sleep 600", "description" => "Wait for the poller"}
          }
        ],
        "2026-12-03T17:31:30Z"
      ),
      said("msg_3", text("Stopped waiting."), "2026-12-03T17:32:00Z")
    ]

    session = record!(pm, harness_session_id: "h-plus", pointer: jsonl!(home, records))
    {:ok, view, _html} = live(conn, ~p"/sessions/#{session.id}")
    render_async(view)

    href = "/sessions/#{session.id}?call=toolu_a%2Bb"
    assert has_element?(view, "[id='call-toolu_a+b'][href='#{href}']")

    {:ok, view, _html} = live(conn, href)
    render_async(view)
    assert text_of(view, "#call-detail-title") =~ "Read lib/poller.ex: 3 lines"
    caption = text_of(view, "#call-detail-caption")
    assert caption =~ local_clock(~U[2026-12-03 17:31:20Z])
    assert caption =~ "4.0s"
    assert caption =~ "Done"

    {:ok, view, _html} = live(conn, ~p"/sessions/#{session.id}?call=toolu_sleep")
    render_async(view)
    assert text_of(view, "#call-detail-caption") =~ "Stopped"
  end

  ## Live sessions and Resume

  @tag spec: [
         "ontic.web.threads.req.session_reader",
         "ontic.web.threads.scenario.reader_on_each_harness",
         "ontic.web.threads.req.continue_session",
         "ontic.web.threads.scenario.continue_elsewhere",
         "ontic.web.shell.req.worker_pick"
       ]
  test "a live worker session has no composer and points to its thread", %{conn: conn} do
    worker = Agents.get("worker")

    session =
      record!(worker,
        kind: :worker,
        ticket_ref: "bw-9k1",
        status: :running,
        end_reason: nil,
        ended_at: nil
      )

    {:ok, view, _html} = live(conn, ~p"/sessions/#{session.id}")

    refute has_element?(view, "#composer")
    assert has_element?(view, "#way-on-line", "This worker takes messages in its thread.")
    assert has_element?(view, "#way-on-go[href='/chat/bw-9k1']", "Open thread")
    assert has_element?(view, "#open-thread[href='/chat/bw-9k1']", "Open thread")
    refute has_element?(view, "#resume")

    session
    |> Ecto.Changeset.change(status: :ended, ended_at: DateTime.utc_now())
    |> Repo.update!()

    Phoenix.PubSub.broadcast(
      Ontic.PubSub,
      Runtime.topic(session.id),
      {:session, session.id, {:status, :ended}}
    )

    render(view)

    refute has_element?(view, "#composer")

    assert has_element?(
             view,
             "#way-on-line",
             "This worker isn't running, so it can't take a message."
           )

    assert has_element?(view, "#way-on-go[href='/chat/bw-9k1']", "Open thread")
  end

  describe "Resume" do
    setup do
      FakeHarness.put_env(Ontic.Harness,
        modules: Map.new(~w(claude codex antigravity grok)a, &{&1, FakeHarness})
      )

      :ok
    end

    @tag spec: [
           "ontic.web.threads.req.session_reader",
           "ontic.web.threads.scenario.reader_resume"
         ]
    test "Resume runs the agent's current version, so a permission taken away since stays away",
         %{conn: conn, log: log} do
      {:ok, _} = Agents.update(:owner, "triage-pm", %{permission: :ask}, 1)
      {:ok, _} = Agents.update(:owner, "triage-pm", %{permission: :run_free}, 2)

      ended =
        record!(Agents.get("triage-pm"),
          harness_session_id: "h-pm-v2",
          pointer: %{"id" => "h-pm-v2"}
        )

      {:ok, _} = Agents.restore_version(:owner, "triage-pm", 2, 3)
      current = Agents.current_version(Agents.get("triage-pm"))
      assert %{n: 4, permission: :ask} = current

      {:ok, view, _html} = live(conn, ~p"/sessions/#{ended.id}")
      render_async(view)

      assert {:error, {:live_redirect, %{to: "/chat/triage-pm"}}} =
               view |> element("#resume") |> render_click()

      assert Ontic.RuntimeCase.eventually(fn -> FakeHarness.starts(log) != [] end)
      assert [%{"resume" => "h-pm-v2"}] = FakeHarness.starts(log)

      resumed = Repo.get_by!(Session, parent_session_id: ended.id)
      assert resumed.agent_version_id == current.id
      assert %{launch: %{permission: :ask}} = :sys.get_state(Runtime.whereis(resumed.id))
    end
  end

  describe "Continue" do
    setup do
      FakeHarness.put_env(Ontic.Harness,
        modules: Map.new(~w(claude codex antigravity grok)a, &{&1, FakeHarness})
      )

      :ok
    end

    defp wait(fun), do: assert(Ontic.RuntimeCase.eventually(fun))

    defp prompted?(log, text),
      do: Enum.any?(FakeHarness.prompts(log), &(&1["text"] =~ text))

    defp send_from(view, mid, text) do
      view
      |> element("#composer")
      |> render_hook("send", %{"text" => text, "message_id" => mid})
    end

    # The thread the session page opened, sending the handed-off draft as
    # the .Composer hook's take does on load: their bubble shows there at once
    # and the composer:sent push pins it under the header.
    defp landed(conn, path, mid, text) do
      {:ok, thread, _html} = live(conn, path)
      assert has_element?(thread, "#composer[data-in-thread='true']")
      send_from(thread, mid, text)
      assert has_element?(thread, "#entry-you-#{mid}", text)
      assert_push_event(thread, "composer:sent", %{message_id: ^mid})
      thread
    end

    @tag spec: [
           "ontic.web.threads.req.continue_session",
           "ontic.web.threads.scenario.continue_live_session"
         ]
    test "a live session's composer opens its thread, which sends the message at its end",
         %{conn: conn, pm: pm, log: log} do
      {:ok, id} = Runtime.start_session(pm)
      wait(fn -> FakeHarness.starts(log) != [] end)
      rows = Repo.aggregate(Session, :count)

      {:ok, other, _html} = live(conn, ~p"/chat/triage-pm")
      {:ok, view, _html} = live(conn, ~p"/sessions/#{id}")
      render_async(view)

      assert has_element?(view, "#composer-input[placeholder='Ask Triage PM']")
      assert has_element?(view, "#composer[data-thread='triage-pm'][data-in-thread='false']")
      assert has_element?(view, "#open-thread[href='/chat/triage-pm']", "Open thread")
      refute has_element?(view, "#resume")
      refute has_element?(view, "#reader-note")
      refute has_element?(view, "#way-on")

      send_from(view, "m-cs-live", "Plan the week")

      # The page hands the draft to the thread and opens it; the thread
      # sends it, so their bubble is on the page they land on.
      assert_push_event(view, "composer:handoff", %{message_id: "m-cs-live"})
      assert_redirect(view, "/chat/triage-pm")
      refute prompted?(log, "Plan the week")

      thread = landed(conn, "/chat/triage-pm", "m-cs-live", "Plan the week")

      wait(fn -> prompted?(log, "Plan the week") end)
      assert has_element?(other, "#entry-you-m-cs-live", "Plan the week")

      assert [%{"session" => ^id}] =
               Enum.filter(FakeHarness.prompts(log), &(&1["id"] == "m-cs-live"))

      assert has_element?(thread, "#entry-you-m-cs-live", "Plan the week")
      assert Repo.aggregate(Session, :count) == rows
    end

    @tag spec: [
           "ontic.web.threads.req.continue_session",
           "ontic.web.threads.scenario.continue_ended_session"
         ]
    test "an ended session's composer resumes it by id with the message as the next turn",
         %{conn: conn, pm: pm, log: log} do
      ended = record!(pm, harness_session_id: "h-pm-1731", pointer: %{"id" => "h-pm-1731"})

      {:ok, other, _html} = live(conn, ~p"/chat/triage-pm")
      {:ok, view, _html} = live(conn, ~p"/sessions/#{ended.id}")
      render_async(view)

      assert has_element?(view, "#composer-input[placeholder='Ask Triage PM']")
      assert has_element?(view, "#resume", "Resume")
      refute has_element?(view, "#open-thread")
      assert FakeHarness.starts(log) == []

      send_from(view, "m-cs-end", "Pick up the write switch")

      assert_push_event(view, "composer:handoff", %{message_id: "m-cs-end"})
      assert_redirect(view, "/chat/triage-pm")
      wait(fn -> FakeHarness.starts(log) != [] end)
      assert [%{"resume" => "h-pm-1731"}] = FakeHarness.starts(log)

      resumed = Repo.get_by!(Session, parent_session_id: ended.id)
      assert resumed.status != :ended

      # The resumed session has no turn yet, so the thread would open on its
      # since card alone; the hand-off puts their message there.
      thread = landed(conn, "/chat/triage-pm", "m-cs-end", "Pick up the write switch")

      wait(fn -> prompted?(log, "Pick up the write switch") end)
      assert [%{"session" => session}] = FakeHarness.prompts(log)
      assert session == resumed.id
      assert has_element?(thread, "#entry-you-m-cs-end", "Pick up the write switch")
      assert has_element?(other, "#entry-you-m-cs-end", "Pick up the write switch")
    end
  end

  @tag spec: [
         "ontic.web.threads.req.discoverable",
         "ontic.web.threads.scenario.nav_finds_threads_and_sessions"
       ]
  test "the reader's crumb names the harness and its local start time", %{conn: conn, pm: pm} do
    zone = Ontic.Ops.LocalZone.name()

    started =
      ~D[2026-12-04]
      |> DateTime.new!(~T[06:41:00.000000], zone, Ontic.Ops.LocalZone)
      |> DateTime.shift_zone!("Etc/UTC", Ontic.Ops.LocalZone)

    session = record!(pm, started_at: started, ended_at: DateTime.add(started, 77, :minute))

    {:ok, view, _html} = live(conn, ~p"/sessions/#{session.id}")

    assert has_element?(view, "#crumbs a[href='/sessions']", "Sessions")
    # Its start reads through the one stamp helper: the clock alone today,
    # the day before then.
    title = "Claude, #{Ontic.Stamp.stamp(started)}"
    assert title =~ "06:41"
    assert has_element?(view, "#crumbs [aria-current=page]", title)
    assert page_title(view) =~ title

    assert Nav.crumbs(SessionLive, :show, %{"id" => session.id}) == [
             %{label: "Sessions", path: "/sessions"},
             %{label: title, path: "/sessions/" <> session.id}
           ]
  end
end
