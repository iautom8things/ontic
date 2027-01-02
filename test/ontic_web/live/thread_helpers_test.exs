defmodule OnticWeb.ThreadHelpersTest do
  # A parent's thread and its helpers (ontic.web.threads, ontic.helpers): the
  # helpers.ask line with what it asked and a link to the helper's thread,
  # live, after a reattach and after a reload; the work row that waits on a
  # running helper; the answered line; a live helper's holds named as the
  # parent's helper; the helper's own live thread; its rail row and its
  # /sessions row. On the fake harness.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [await_event: 2, eventually: 1, eventually: 2]

  alias Ontic.{Agents, FakeHarness, Helpers, Paths, Repo, Runtime, Tools}
  alias Ontic.Agents.Presence
  alias Ontic.Runtime.{Gate, Records}
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Sessions.Session

  setup [:register_and_log_in_owner, :rail_by_attention]

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    seeded = Ontic.ToolsHelpers.seed!()
    fake = FakeHarness.setup()

    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)

    %{s: seeded, log: fake.log}
  end

  defp start!(agent, opts \\ []) do
    {:ok, id} = Runtime.start_session(agent, [kind: :chat] ++ opts)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    id
  end

  defp ask(parent_id, args),
    do: Tools.call(Ontic.ToolsHelpers.ctx(Repo.get!(Session, parent_id)), "helpers.ask", args)

  # Opens a finished turn's evidence drawer, where its calls are listed.
  defp drawer?(view, run_id) do
    render_patch(view, "/chat/triage-pm?evidence=" <> run_id)
    has_element?(view, "#evidence-drawer")
  end

  defp replay!(lines) do
    path = Path.join(Ontic.TestTmp.dir!("helper-replay"), "turn.jsonl")
    File.write!(path, Enum.map_join(lines, "\n", &Jason.encode!/1) <> "\n")
    path
  end

  @tag spec: ["ontic.helpers.daybreak", "ontic.web.threads.req.daybreak"]
  test "a helper's thread shows the Daybreak mark after its model while it runs with it", %{
    conn: conn,
    s: s
  } do
    Ontic.Harness.Models.Catalog.put_for_test(:codex, "work", [
      %{id: "gpt-6-sol", daybreak: "daybreakBlue"}
    ])

    pm = start!(s.pm)
    args = %{"brief" => "!hang", "harness" => "codex", "profile" => "work"}

    # The model is the title of a helper without a topic, and stands under that of one with it.
    for {more, mark} <- [
          {%{"daybreak" => true}, "#thread-title-line [data-daybreak-glyph]"},
          {%{"daybreak" => true, "topic" => "The gate"},
           "#thread-helper-model + [title=Daybreak] [data-daybreak-glyph]"}
        ] do
      {:ok, %{session_id: id}} = ask(pm, Map.merge(args, more))
      {:ok, view, _html} = live(conn, ~p"/chat/#{id}")
      assert has_element?(view, mark)
      render_click(view, "info", %{})
      assert has_element?(view, "#session-info-runs-line [data-daybreak-glyph]")
    end

    {:ok, %{session_id: id}} = ask(pm, args)
    {:ok, view, _html} = live(conn, ~p"/chat/#{id}")
    refute has_element?(view, "#thread-title-line [data-daybreak-glyph]")
    assert has_element?(view, "#composer-daybreak[aria-pressed=false]")

    call = Helpers.call_words(%{tool: "helpers.ask"}, Map.put(args, "daybreak", true))
    assert call.target =~ "Codex · Daybreak"
    refute call.target =~ "Astra"
  end

  @tag spec: "ontic.web.threads.req.helper_lines"
  test "the ask's line names what it asked and opens the helper's thread, and its answer reads as a line",
       %{conn: conn, s: s} do
    pm = start!(s.pm)
    await_event(pm, {:session_started, _})
    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")

    {:ok, %{session_id: hid, thread: url}} =
      ask(pm, %{"brief" => "!reply The claims hold.", "harness" => "claude", "effort" => "xhigh"})

    file =
      replay!([
        %{
          event: "tool_started",
          call_id: "c-ask",
          name: "mcp__ontic__helpers.ask",
          input: %{"brief" => "Check it.", "harness" => "claude", "effort" => "xhigh"}
        },
        %{
          event: "tool_updated",
          call_id: "c-ask",
          status: "completed",
          output: Jason.encode!(%{thread: url, helper: "Claude Opus xhigh"})
        }
      ])

    :ok = Runtime.send_message(pm, "m-1", "!replay " <> file)
    await_event(pm, {:turn_done, _})

    # The finished turn's evidence drawer lists the call.
    assert eventually(fn -> drawer?(view, "run-c-ask") end, 5_000)
    assert has_element?(view, "#evidence-drawer", "Asked")
    assert has_element?(view, "#evidence-drawer", "Claude Opus xhigh · Claude · opus · xhigh")
    assert has_element?(view, ~s(#evidence-drawer a[href="/chat/#{hid}"]))

    assert eventually(
             fn ->
               has_element?(view, ~s([data-helper="answered"] a[href="/chat/#{hid}"]))
             end,
             5_000
           )

    assert has_element?(view, "[data-helper=answered]", "Claude Opus xhigh answered.")
  end

  @tag spec: ["ontic.tools.wire_names", "ontic.tools.scn.thread_reads_both_names"]
  test "a stored turn with dotted tool names and a new turn with wire names read the same", %{
    conn: conn,
    s: s
  } do
    pm = start!(s.pm)
    await_event(pm, {:session_started, _})
    search = Jason.encode!(%{nodes: [], facts: []})

    FakeHarness.put_env(FakeHarness,
      history: [
        %{message_id: "u-1", role: :user, text: "What do we know?", tools: [], at: nil},
        %{
          message_id: "a-1",
          role: :assistant,
          text: "Nothing yet.",
          at: nil,
          tools: [
            %{
              call_id: "c-old",
              name: "mcp__ontic__ontology.search",
              input: %{"q" => "poller"},
              output: search
            }
          ]
        }
      ]
    )

    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    render_async(view, 5_000)
    assert drawer?(view, "run-c-old")
    assert has_element?(view, "#evidence-drawer", "Searched the graph for “poller”")

    {:ok, %{session_id: hid, thread: url}} =
      ask(pm, %{"brief" => "!reply The claims hold.", "harness" => "claude"})

    file =
      replay!([
        %{
          event: "tool_started",
          call_id: "c-ask",
          name: "mcp__ontic__helpers_ask",
          input: %{"brief" => "Check it.", "harness" => "claude"}
        },
        %{
          event: "tool_updated",
          call_id: "c-ask",
          status: "completed",
          output: Jason.encode!(%{thread: url})
        },
        %{
          event: "tool_started",
          call_id: "c-new",
          name: "mcp__ontic__ontology_search",
          input: %{"q" => "triage"}
        },
        %{event: "tool_updated", call_id: "c-new", status: "completed", output: search}
      ])

    :ok = Runtime.send_message(pm, "m-2", "!replay " <> file)
    await_event(pm, {:turn_done, _})

    assert eventually(fn -> drawer?(view, "run-c-ask") end, 5_000)
    assert has_element?(view, "#evidence-drawer", "Asked")
    assert has_element?(view, ~s(#evidence-drawer a[href="/chat/#{hid}"]))
    assert has_element?(view, "#evidence-drawer", "Searched the graph for “triage”")
    refute has_element?(view, "#evidence-drawer", "mcp__ontic__")
  end

  @tag spec: ["ontic.web.threads.req.helper_lines", "ontic.helpers.parent_waits"]
  test "a running helper stands in the parent's Lineage and never in its thread, also while the parent's turn runs",
       %{conn: conn, s: s} do
    pm = start!(s.pm)
    await_event(pm, {:session_started, _})
    {:ok, %{session_id: hid}} = ask(pm, %{"brief" => "!hang", "harness" => "claude"})

    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    render_async(view, 5_000)
    assert has_element?(view, "#thread-state[data-presence=working]")

    view |> element("#workbench-toggle") |> render_click()
    row = ~s(#lineage-running [data-lineage="helper:#{hid}"][href^="/chat/#{hid}"])
    assert eventually(fn -> has_element?(view, row) end, 5_000)
    refute has_element?(view, "#helper-waits")
    refute has_element?(view, "#thread-col", "Waiting on Claude")

    :ok = Runtime.send_message(pm, "m-busy", "!hang")
    assert eventually(fn -> has_element?(view, "#work-row") end, 5_000)
    assert has_element?(view, row)
    refute has_element?(view, "#thread-col", "Waiting on Claude")

    :ok = Runtime.end_session(hid)
    assert eventually(fn -> not has_element?(view, row) end, 10_000)
    assert has_element?(view, ~s([data-helper="ended"] a[href="/chat/#{hid}"]))
  end

  @tag spec: ["ontic.helpers.helper_holds_in_parent", "ontic.helpers.parent_permission"]
  test "an ask-me helper's floor hold waits on the owner in its parent's thread and counts there",
       %{conn: conn, s: s} do
    # Run free holds nothing, so the parent asks and its helper follows it.
    pm = start!(s.pm, permission: :ask)
    await_event(pm, {:session_started, _})
    {:ok, %{session_id: hid}} = ask(pm, %{"brief" => "!hang", "harness" => "claude"})
    row = Rows.get(hid)

    rm = %{
      tool: "Bash",
      input: %{"command" => "rm -rf /Users/example/dev/home/other"},
      cwd: row.cwd,
      tool_use_id: "toolu_1"
    }

    assert {:hold, _held} = Gate.check(row, rm)
    assert Presence.waiting({:chat, s.pm.id}) == 1
    assert Presence.waiting({:chat, Agents.get("helper").id}) == 0

    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    render_async(view, 5_000)
    assert render(view) =~ "Claude Opus (helper of Triage PM)"
    assert has_element?(view, "#thread-row-triage-pm[data-presence=waiting]")
  end

  @tag spec: ["ontic.web.threads.req.one_line_tool_rows", "ontic.web.threads.req.evidence_fold"]
  test "a helper opened between calls shows its finished work before the turn ends", %{
    conn: conn,
    s: s
  } do
    pm = start!(s.pm)
    await_event(pm, {:session_started, _})

    file =
      replay!([
        %{
          event: "tool_started",
          call_id: "check",
          name: "Bash",
          input: %{"command" => "git status"}
        },
        %{event: "tool_updated", call_id: "check", status: "completed", output: "clean"}
      ])

    brief = "!replay #{file}\n!hang"
    {:ok, %{session_id: hid}} = ask(pm, %{"brief" => brief, "harness" => "claude"})
    {:ok, view, _} = live(conn, "/chat/" <> hid)
    assert eventually(fn -> has_element?(view, "#work-evidence", "1 step") end)
    assert has_element?(view, "#work-row-text", "git")
    refute has_element?(view, "#entries #entry-run-check")

    view |> element("#work-evidence") |> render_click()
    assert has_element?(view, "#evidence-work h3", "In progress")
    view |> element("#evidence-work #call-check[data-status=completed]") |> render_click()
    assert has_element?(view, "#call-detail-body", "clean")
    view |> element("#call-back") |> render_click()
    assert has_element?(view, "#evidence-work #call-check")
    :ok = Runtime.stop_turn(hid)
    assert eventually(fn -> not Helpers.answering?(hid) end)
    assert eventually(fn -> has_element?(view, "#entries #run-check-evidence") end)
    refute has_element?(view, "#work-row")
    assert has_element?(view, "#evidence-work #call-check")
    refute has_element?(view, "#evidence-work h3", "In progress")
  end

  @tag spec: "ontic.web.threads.req.helper_thread"
  test "a stored helper pages earlier turns and attributes the brief to the parent", %{
    conn: conn,
    s: s
  } do
    FakeHarness.put_env(Ontic.Harness, modules: %{})
    parent = Ontic.ToolsHelpers.session!(s.pm, %{status: :ended})
    home = Ontic.TestTmp.dir!("helper-history")
    store = Path.join(home, "projects/helper/fixture.jsonl")
    File.mkdir_p!(Path.dirname(store))

    session =
      Ontic.ToolsHelpers.session!(Agents.get("helper"), %{
        kind: :helper,
        status: :ended,
        end_reason: :finished,
        parent_session_id: parent.id,
        harness_session_id: "fixture",
        pointer: %{"home" => home, "id" => "fixture", "harness" => "claude", "store" => store},
        turn: 0
      })

    base = ~U[2026-12-01 00:00:00.000000Z]

    lines =
      for seq <- 1..13 do
        at = DateTime.add(base, seq, :second)

        Repo.insert!(%Ontic.Sessions.Turn{
          session_id: session.id,
          seq: seq,
          by: if(seq <= 3, do: :peer, else: :owner),
          started_at: at,
          project_id: s.triage.id
        })

        Jason.encode!(%{
          type: "user",
          uuid: "helper-#{seq}",
          timestamp: DateTime.to_iso8601(at),
          message: %{content: "Fixture prompt #{seq}"}
        }) <> "\n"
      end

    File.write!(store, lines)

    page = OnticWeb.ThreadLive.Thread.window(session, nil, nil)
    assert page.prompts == 10
    assert OnticWeb.ThreadLive.Thread.window_offset(session, page) == 3

    {:ok, view, _html} = live(conn, "/chat/" <> session.id)
    render_async(view, 5_000)

    assert has_element?(view, "#show-earlier")
    assert has_element?(view, "#entries", "Fixture prompt 13")
    assert has_element?(view, "#entry-you-s-helper-4")
    refute has_element?(view, "#entries [data-from]")
    refute has_element?(view, "#entries", "Fixture prompt 2")

    view |> element("#show-earlier") |> render_click()
    render_async(view, 5_000)
    assert has_element?(view, "#entries", "Fixture prompt 2")
    assert has_element?(view, "#entry-you-s-helper-1 [data-from]", "From Triage PM")
    refute has_element?(view, "#entry-you-s-helper-4 [data-from]")
    refute has_element?(view, "#show-earlier")
  end

  @tag spec: [
         "ontic.web.threads.req.helper_thread",
         "ontic.helpers.first_class",
         "ontic.web.shell.req.helper_rows",
         "ontic.web.threads.req.paced_page"
       ]
  test "a helper's thread opens live with its stream, a link back to its parent, their composer and its own switch",
       %{conn: conn, s: s, log: log} do
    pm = start!(s.pm)
    await_event(pm, {:session_started, _})

    # The turn runs until the page has shown it.
    seen = Path.join(Ontic.TestTmp.dir!("helper-seen"), "seen")

    file =
      replay!([
        %{event: "thinking_delta", message_id: "h1", text: "Checking the source."},
        %{event: "text_delta", message_id: "h1", text: "Checking the three claims now."},
        %{event: "message_done", message_id: "h1"},
        %{until: seen}
      ])

    {:ok, %{session_id: hid}} = ask(pm, %{"brief" => "!replay " <> file, "harness" => "claude"})

    assert eventually(fn ->
             Enum.any?(Runtime.info(hid).ring, &match?(%{event: {:message_done, _}}, &1))
           end)

    {:ok, view, _html} = live(conn, "/chat/" <> hid)

    render_async(view, 5_000)
    assert has_element?(view, "#thread-title", "Claude Opus")
    refute has_element?(view, "#thread-helper-model")
    assert has_element?(view, ~s(#thread-parent[href="/chat/triage-pm"]), "Helper of Triage PM")
    assert has_element?(view, "#entries", "Checking the three claims now.")
    assert has_element?(view, "#entries [data-entry=thought] button[aria-expanded=false]")
    assert has_element?(view, "#entries [data-entry=thought] .hidden", "Checking the source.")
    assert has_element?(view, "#entries > [data-row=thought] + [data-row=agent-head]")
    assert has_element?(view, "#work-row")
    assert has_element?(view, "#thread-state[data-presence=working]")
    assert has_element?(view, "#composer[data-placeholder='Ask Claude Opus']")
    refute has_element?(view, "#way-on-line")
    assert page_title(view) =~ "Claude Opus"

    # Its switch moves the helper alone while the first turn runs.
    view |> element("#permission-switch") |> render_click()
    assert eventually(fn -> :sys.get_state(Runtime.whereis(hid)).core.mode == :ask end)
    assert Agents.current_version(Agents.get("helper")).permission == :run_free

    # Their message reaches the helper as their own turn.
    view
    |> element("#composer")
    |> render_hook("send", %{"text" => "!reply Steered.", "message_id" => "m-steer"})

    File.touch!(seen)

    assert eventually(
             fn ->
               Enum.any?(
                 FakeHarness.prompts(log),
                 &(&1["session"] == hid and &1["text"] =~ "Steered.")
               )
             end,
             8_000
           )

    assert eventually(fn -> Runtime.whereis(hid) == nil end, 5_000)
    assert eventually(fn -> not has_element?(view, "#thread-row-" <> hid) end, 5_000)

    view
    |> element("#composer")
    |> render_hook("send", %{"text" => "!hang", "message_id" => "m-follow-up"})

    assert eventually(fn ->
             has_element?(view, "#thread-row-#{hid}[data-presence=working]")
           end)

    # A close request that arrives after the reply must leave its turn running.
    assert %{turn: turn} = Runtime.info(hid)
    assert is_integer(turn)
    GenServer.cast(Runtime.whereis(hid), :helper_answered)
    assert %{status: :running, turn: ^turn} = Runtime.info(hid)

    # The link back is a patch on the same socket.
    view |> element("#thread-parent") |> render_click()
    assert_patch(view, "/chat/triage-pm")
  end

  @tag spec: [
         "ontic.helpers.switch",
         "ontic.web.threads.req.helper_switch",
         "ontic.web.threads.req.daybreak"
       ]
  test "a helper's composer picks its model, effort and Daybreak for its next turn, on its own login",
       %{conn: conn, s: s, log: log} do
    Ontic.HostCatalog.put_for_test(%{profiles: %{codex: ["work", "personal"], claude: ["work"]}})

    Ontic.Harness.Models.Catalog.put_for_test(:codex, "work", [
      %{id: "gpt-6.3-astra", efforts: ["low", "high"], tiers: [%{id: "fast", name: "Fast"}]},
      %{id: "gpt-6-sol", efforts: ["low", "high"], daybreak: "daybreakBlue"}
    ])

    pm = start!(s.pm)
    dir = Ontic.TestTmp.dir!("helper-pick")
    [seen, drawn] = for name <- ~w(seen drawn), do: Path.join(dir, name)

    file =
      replay!([
        %{event: "text_delta", message_id: "h1", text: "On the first model."},
        %{event: "message_done", message_id: "h1"},
        %{until: seen}
      ])

    {:ok, %{session_id: id}} =
      ask(pm, %{
        "brief" => "!replay " <> file,
        "harness" => "codex",
        "profile" => "work",
        "model" => "gpt-6.3-astra"
      })

    assert eventually(fn ->
             Enum.any?(Runtime.info(id).ring, &match?(%{event: {:message_done, _}}, &1))
           end)

    {:ok, view, _html} = live(conn, ~p"/chat/#{id}")
    render_async(view, 5_000)
    menu = "#composer-model-picker"
    assert has_element?(view, menu, "Applies on the next turn.")
    refute has_element?(view, menu, "Switching ends")
    assert has_element?(view, menu <> " [data-value='codex:work:gpt-6-sol']")
    refute has_element?(view, menu <> " [data-value^='claude:']")
    refute has_element?(view, menu <> " [data-value^='codex:personal:']")
    assert has_element?(view, "#composer-effort-picker")
    assert has_element?(view, "#permission-switch")
    # Another speed starts a new conversation, and this model has no Daybreak.
    refute has_element?(view, "#composer-fast")
    refute has_element?(view, "#composer-daybreak")

    for {event, pick} <- [
          {"pick_model", %{"pick" => "claude:work:opus"}},
          {"pick_model", %{"pick" => "codex:personal:gpt-6-sol"}},
          {"pick_harness", %{"pair" => "claude:work"}},
          {"pick_tier", %{"tier" => "fast"}}
        ] do
      render_click(view, event, pick)
      refute has_element?(view, "#composer-switching")
    end

    render_click(view, "pick_model", %{"pick" => "codex:work:gpt-6-sol"})
    render_click(view, "pick_effort", %{"effort" => "high"})
    view |> element("#composer-daybreak[aria-pressed=false]") |> render_click()
    assert has_element?(view, "#composer-daybreak[aria-pressed=true]")

    assert has_element?(
             view,
             "#composer-switching",
             "GPT-6 Sol · High · Daybreak after this turn."
           )

    assert has_element?(view, "#thread-title", "GPT-6.3 Astra")
    assert %{model: "gpt-6.3-astra", access_program: nil} = Repo.get!(Session, id)

    # A page opened now reads the same.
    {:ok, other, _html} = live(conn, ~p"/chat/#{id}")
    render_async(other, 5_000)
    assert has_element?(other, "#composer-switching", "GPT-6 Sol · High · Daybreak")

    # The fake keeps no transcript, so the reply shows only while its turn runs. The turn
    # waits until the page drew it, or the helper can answer and close before the page attaches.
    second =
      replay!([
        %{event: "text_delta", message_id: "h2", text: "On the second model."},
        %{event: "message_done", message_id: "h2"},
        %{until: drawn}
      ])

    view
    |> element("#composer")
    |> render_hook("send", %{"text" => "!replay " <> second, "message_id" => "m-2"})

    File.touch!(seen)
    heads = fn view -> view |> element("#entries") |> render() |> heads() end
    assert eventually(fn -> has_element?(view, "#entries", "On the second model.") end, 10_000)
    assert eventually(fn -> has_element?(view, "#thread-title", "GPT-6 Sol high") end)
    refute has_element?(view, "#composer-switching")
    assert eventually(fn -> heads.(view) == ["GPT-6.3 Astra", "GPT-6 Sol high"] end)
    File.touch!(drawn)

    assert %{model: "gpt-6-sol", effort: :high, access_program: "daybreakBlue"} =
             Repo.get!(Session, id)

    # It owed its parent an answer, and the turn on the new model gave it.
    assert eventually(
             fn ->
               Enum.any?(
                 FakeHarness.prompts(log),
                 &(&1["session"] == pm and &1["text"] =~ "answered:\n\nOn the second model.")
               )
             end,
             8_000
           )

    assert eventually(fn -> Runtime.whereis(id) == nil end, 8_000)
    {:ok, later, _html} = live(conn, ~p"/chat/#{id}")
    render_async(later, 5_000)

    # It has ended, so its row takes the pick at once for the next message.
    render_click(later, "pick_model", %{"pick" => "codex:work:gpt-6.3-astra"})
    refute has_element?(later, "#composer-switching")
    refute has_element?(later, "#composer-daybreak")
    assert %{model: "gpt-6.3-astra", access_program: nil} = Repo.get!(Session, id)
  end

  @tag spec: ["ontic.helpers.switch", "ontic.web.threads.req.turn_provenance"]
  test "a pick renames no reply from before it, also on a page opened later", %{conn: conn, s: s} do
    FakeHarness.put_env(Ontic.Harness, modules: %{})
    home = Ontic.TestTmp.dir!("helper-renamed")
    store = Path.join(home, "projects/helper/fixture.jsonl")
    File.mkdir_p!(Path.dirname(store))

    session =
      Ontic.ToolsHelpers.session!(Agents.get("helper"), %{
        kind: :helper,
        status: :ended,
        end_reason: :finished,
        model: "opus",
        effort: :high,
        parent_session_id: Ontic.ToolsHelpers.session!(s.pm, %{status: :ended}).id,
        harness_session_id: "fixture",
        pointer: %{"home" => home, "id" => "fixture", "harness" => "claude", "store" => store},
        turn: 0
      })

    say = fn seq ->
      at = DateTime.add(~U[2026-12-01 00:00:00.000000Z], seq, :minute)

      Repo.insert!(%Ontic.Sessions.Turn{
        session_id: session.id,
        seq: seq,
        by: :owner,
        started_at: at,
        ended_at: DateTime.add(at, 5),
        project_id: s.triage.id
      })

      prompt = %{type: "user", uuid: "p-#{seq}", timestamp: at, message: %{content: "Ask #{seq}"}}
      content = [%{type: "text", text: "Reply #{seq}"}]
      message = %{id: "r-#{seq}", role: "assistant", content: content}
      reply = %{type: "assistant", uuid: "r-#{seq}", timestamp: DateTime.add(at, 2)}
      lines = [prompt, Map.put(reply, :message, message)]
      File.write!(store, Enum.map(lines, &(Jason.encode!(&1) <> "\n")), [:append])
    end

    page = fn ->
      {:ok, view, _html} = live(conn, ~p"/chat/#{session.id}")
      render_async(view, 5_000)
      view
    end

    say.(1)
    view = page.()
    assert view |> render() |> heads() == ["Claude Opus high"]
    render_click(view, "pick_model", %{"pick" => "claude:#{session.profile}:sonnet"})
    assert has_element?(view, "#thread-title", "Claude Sonnet high")
    assert view |> render() |> heads() == ["Claude Opus high"]

    say.(2)
    view = page.()
    assert view |> render() |> heads() == ["Claude Opus high", "Claude Sonnet high"]
    assert has_element?(view, "#entries [data-entry=switch-divider]", "Sonnet")
    refute has_element?(view, "#entries [data-entry=switch-divider]", "rerouted")
  end

  defp heads(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[data-row=agent-head] b")
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  @tag spec: [
         "ontic.web.shell.req.helper_rows",
         "ontic.web.threads.req.sessions_list",
         "ontic.web.threads.req.continue_session"
       ]
  test "a running helper shows in the rail under its parent and on /sessions with its parent, and leaves the rail when it ends",
       %{conn: conn, s: s} do
    pm = start!(s.pm)
    await_event(pm, {:session_started, _})
    {:ok, %{session_id: hid}} = ask(pm, %{"brief" => "!hang", "harness" => "claude"})

    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    row = "#rail-quiet #thread-row-" <> hid

    # Its parent's row counts it, and draws it once it is unfolded.
    assert has_element?(
             view,
             "#rail-quiet #tree-count-thread-row-triage-pm[title='1 helper']",
             "1"
           )

    refute has_element?(view, row)
    view |> element("#tree-count-thread-row-triage-pm") |> render_click()
    assert has_element?(view, row <> " [data-name]", "Claude Opus")
    refute has_element?(view, row <> " [data-meta]")

    assert has_element?(
             view,
             ~s(#{row}[href="/chat/#{hid}"][data-presence=working]),
             "Claude Opus"
           )

    {:ok, sessions, _html} = live(conn, ~p"/sessions")
    render_async(sessions)
    assert has_element?(sessions, "#session-row-#{hid} b", "Claude Opus")
    assert has_element?(sessions, "#session-row-" <> hid, "Helper of Triage PM")

    {:ok, reader, _html} = live(conn, "/sessions/" <> hid)
    render_async(reader, to_timeout(second: 15))
    assert has_element?(reader, "#composer[data-placeholder='Ask Claude Opus']")
    assert has_element?(reader, ~s(#open-thread[href="/chat/#{hid}"]))

    assert has_element?(
             reader,
             "#helper-of",
             "Helper of Triage PM. Its answer goes to that thread."
           )

    assert has_element?(reader, ~s(#helper-of #helper-parent[href="/chat/triage-pm"]))
    assert has_element?(reader, "#record-started-by", "Triage PM")
    assert has_element?(reader, "#session-record dt", "Status")
    refute has_element?(reader, "#session-record dt", "Why it ended")

    :ok = Runtime.end_session(hid)
    assert eventually(fn -> not has_element?(view, "#thread-row-" <> hid) end, 5_000)
  end

  @tag spec: ["ontic.web.threads.req.session_reader", "ontic.web.threads.req.continue_session"]
  test "an ended helper's page names its parent, reads the brief as the parent's message and says where to go on",
       %{conn: conn, s: s} do
    pm = start!(s.pm)
    template = Agents.get("helper")

    helper =
      Records.create!(%{
        agent_id: template.id,
        agent_version_id: Agents.current_version(template).id,
        kind: :helper,
        harness: :claude,
        model: "opus",
        profile: "work",
        domain: :work,
        project_id: s.triage.id,
        cwd: Paths.workdir("triage"),
        status: :ended,
        end_reason: :finished,
        parent_session_id: pm,
        pointer: %{"id" => "h-2"},
        started_at: DateTime.utc_now()
      })

    Repo.insert!(%Ontic.Sessions.Turn{
      session_id: helper.id,
      seq: 1,
      by: :peer,
      started_at: DateTime.utc_now()
    })

    FakeHarness.put_env(FakeHarness,
      histories: %{
        "h-2" => [
          %{
            message_id: "u-1",
            role: :user,
            text:
              "[Ontic: Triage PM, session #{pm}, sent this with helpers.ask. Not from Owner.]\n\nCheck the claims.",
            tools: [],
            at: nil
          },
          %{message_id: "a-1", role: :assistant, text: "Two claims hold.", tools: [], at: nil}
        ]
      }
    )

    {:ok, view, _html} = live(conn, "/sessions/" <> helper.id)
    render_async(view)

    assert has_element?(view, "#t-1 [data-who=pick]", "Triage PM")
    refute has_element?(view, "#t-1", "[Ontic:")
    assert has_element?(view, "#t-1 p.text-body", "Check the claims.")
    refute has_element?(view, "#t-1 p.font-mono")
    assert has_element?(view, "#record-started-by", "Triage PM")
    assert has_element?(view, "#session-record dt", "Why it ended")
    assert has_element?(view, "#helper-of #helper-parent[href='/chat/triage-pm']")
    assert has_element?(view, "#way-on-line", "Claude can't resume this helper.")
    refute has_element?(view, "#composer")
  end
end
