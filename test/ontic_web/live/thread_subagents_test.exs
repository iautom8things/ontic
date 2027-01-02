defmodule OnticWeb.ThreadSubagentsTest do
  # A harness's subagents on a thread, on the fake harness: in Lineage while
  # they run, kept after their turn ends with the thread working, restored
  # on a reload, and settled into their turn's Evidence when they finish
  # or the session ends. The thread draws no row for one that runs.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [await_event: 2, eventually: 2]

  alias Ontic.{Agents, FakeHarness, Projects, Runtime}

  setup :register_and_log_in_owner

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    Ontic.ToolsHelpers.seed!()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)

    dir = Ontic.TestTmp.dir!("thread-subagents")

    started =
      fixture!(dir, "started.jsonl", [
        %{
          event: "tool_started",
          call_id: "c-a",
          name: "Agent",
          input: %{"description" => "Read the sources", "subagent_type" => "Explore"}
        },
        %{
          event: "work_started",
          work_id: "w1",
          name: "Read the sources",
          agent_type: "Explore",
          call_id: "c-a",
          background: true
        },
        %{event: "tool_updated", call_id: "c-a", status: "completed", output: "launched"},
        %{
          event: "work_updated",
          work_id: "w1",
          tool_uses: 2,
          tokens: 17_187,
          last_action: "Bash"
        },
        %{event: "text_delta", message_id: "m-1", text: "An explorer is reading the sources."},
        %{event: "message_done", message_id: "m-1"}
      ])

    done =
      fixture!(dir, "done.jsonl", [
        %{
          event: "work_done",
          work_id: "w1",
          status: "completed",
          summary: "Three sources read.",
          tool_uses: 4,
          duration_ms: 42_000
        }
      ])

    %{agent: agent!(), started: started, done: done}
  end

  defp fixture!(dir, name, lines) do
    path = Path.join(dir, name)
    File.write!(path, Enum.map_join(lines, "\n", &Jason.encode!/1) <> "\n")
    path
  end

  defp agent! do
    u = System.unique_integer([:positive])
    pm = Agents.current_version(Agents.get("triage-pm"))

    {:ok, project} =
      Projects.create(:owner, %{name: "Subagents #{u}", slug: "subagents-#{u}", domain: :work})

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        # Keep the slug longer than a raw UUID regardless of the counter.
        slug: "subagents-fixture-#{u}",
        name: "Subagents #{u}",
        kind: :chat,
        project_id: project.id,
        harness: pm.harness,
        model: pm.model,
        profile: pm.profile,
        permission: pm.permission,
        tools: pm.tools
      })

    agent
  end

  defp page(conn, agent, query \\ "") do
    {:ok, view, _html} = live(conn, "/chat/" <> agent.slug <> query)

    assert eventually(
             fn -> :sys.get_state(view.pid).socket.assigns[:loading_history] == nil end,
             5_000
           )

    view
  end

  @row "#thread-workbench[data-state=open] #lineage-native-w1"

  defp workbench(view) do
    view |> element("#workbench-toggle") |> render_click()
    view
  end

  defp running?(view), do: has_element?(view, @row <> " .o-live-dot")

  defp say(view, text, mid),
    do:
      view |> element("#composer") |> render_hook("send", %{"text" => text, "message_id" => mid})

  defp live_session!(agent) do
    {:ok, id} = Runtime.start_session(agent, kind: :chat)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    await_event(id, {:session_started, _})
    id
  end

  @tag spec: [
         "ontic.web.threads.req.subagents_live",
         "ontic.web.threads.req.subagent_evidence",
         "ontic.runtime.session.req.subagent_state"
       ]
  test "a background subagent stays in Lineage after its turn, keeps the thread working, survives a reload, and settles into its turn's Evidence",
       %{conn: conn, agent: agent, started: started, done: done} do
    id = live_session!(agent)
    view = page(conn, agent)

    say(view, "!replay #{started}", "m-start")
    await_event(id, {:turn_done, _})

    workbench(view)
    assert eventually(fn -> running?(view) end, 5_000)
    assert has_element?(view, @row, "Read the sources")
    assert has_element?(view, @row, "Explore · 2 tools · 17k tokens")
    assert has_element?(view, "#lineage-native-w1-clock")
    assert has_element?(view, "#thread-state[data-presence=working]")

    # The thread itself has no row for it.
    refute has_element?(view, "#subagent-strip")
    refute has_element?(view, "#thread-col", "Explore")

    # Unfolded it says what it does in words, never a tool's wire name.
    view |> element(@row) |> render_click()
    assert has_element?(view, "#lineage-native-w1-more", "Running a command")

    # The turn's Evidence row names the subagent, and its Agent call is not
    # counted again as a command.
    assert has_element?(view, "#run-c-a-evidence", "Evidence · 1 subagent")

    # Its progress redraws its row and inserts no entry.
    test = self()
    pid = view.pid
    handler = "subagent-inserts-#{inspect(test)}"

    :telemetry.attach(
      handler,
      [:ontic, :thread, :insert],
      fn _event, _measure, meta, _ ->
        if self() == pid, do: send(test, {:inserted, meta.type})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    seq = :sys.get_state(view.pid).socket.assigns.state.seq + 1

    stamped = %{
      seq: seq,
      at: DateTime.utc_now(),
      event:
        {:work_updated, %{work_id: "w1", tool_uses: 5, last_action: "mcp__slack__slack_search"}}
    }

    Phoenix.PubSub.broadcast(Ontic.PubSub, Runtime.topic(id), {:session, id, {:event, stamped}})
    assert eventually(fn -> has_element?(view, @row, "5 tools") end, 5_000)
    refute has_element?(view, "#lineage-native-w1-more", "mcp__")
    refute_received {:inserted, _}

    # A reload reads the live subagent from the session.
    reloaded = conn |> page(agent) |> workbench()
    assert running?(reloaded)
    assert has_element?(reloaded, @row, "Read the sources")
    assert has_element?(reloaded, "#thread-state[data-presence=working]")

    say(view, "!replay #{done}", "m-done")
    await_event(id, {:work_done, %{work_id: "w1"}})

    for v <- [view, reloaded] do
      assert eventually(fn -> not running?(v) end, 5_000)
    end

    await_event(id, {:turn_done, _})
    assert eventually(fn -> has_element?(view, "#thread-state[data-presence=idle]") end, 5_000)

    view |> element("#run-c-a-evidence") |> render_click()
    assert has_element?(view, "#evidence-subagent-w1 [data-lamp=done]", "Done")
    assert has_element?(view, "#evidence-subagent-w1", "Three sources read.")
    assert has_element?(view, "#evidence-subagent-w1", "42s")
  end

  @tag spec: "ontic.web.threads.req.subagents_live"
  test "a session that ends stops the subagent still running",
       %{conn: conn, agent: agent, started: started} do
    id = live_session!(agent)
    view = page(conn, agent)

    say(view, "!replay #{started}", "m-start")
    await_event(id, {:turn_done, _})
    workbench(view)
    assert eventually(fn -> running?(view) end, 5_000)

    :ok = Runtime.end_session(id)
    assert eventually(fn -> not running?(view) end, 5_000)

    view |> element("#run-c-a-evidence") |> render_click()
    assert has_element?(view, "#evidence-subagent-w1 [data-lamp=quiet]", "Stopped")
  end

  @tag spec: "ontic.web.threads.req.own_work"
  test "a background command shows in Activity while it runs, opens to its output, and settles",
       %{conn: conn, agent: agent} do
    dir = Ontic.TestTmp.dir!("thread-jobs")

    started =
      fixture!(dir, "job.jsonl", [
        %{event: "tool_started", call_id: "c-b", name: "Bash", input: %{"command" => "make"}},
        %{
          event: "job_started",
          job_id: "b1",
          kind: "local_bash",
          shows: "command",
          name: "Build it",
          command: "make",
          call_id: "c-b"
        },
        %{event: "tool_updated", call_id: "c-b", status: "completed", output: "started"},
        %{event: "text_delta", message_id: "m-1", text: "It builds."},
        %{event: "message_done", message_id: "m-1"}
      ])

    done =
      fixture!(dir, "job_done.jsonl", [
        %{event: "job_done", job_id: "b1", status: "failed", summary: "exit code 2"}
      ])

    id = live_session!(agent)
    view = page(conn, agent)
    say(view, "!replay #{started}", "m-start")
    await_event(id, {:turn_done, _})

    assert eventually(fn -> has_element?(view, "#run-c-b-evidence") end, 5_000)

    # Lineage lists agents only.
    workbench(view)
    refute has_element?(view, "#lineage-native")
    view |> element("#run-c-b-evidence") |> render_click()
    assert has_element?(view, "#evidence-job-b1 [data-lamp=live]", "Running")
    assert has_element?(view, "#evidence-job-b1", "Background command")

    view |> element("#evidence-job-b1-open") |> render_click()
    assert eventually(fn -> has_element?(view, "#job-command", "make") end, 5_000)
    assert eventually(fn -> has_element?(view, "#job-no-output") end, 5_000)

    say(view, "!replay #{done}", "m-done")
    await_event(id, {:job_done, %{job_id: "b1"}})
    assert eventually(fn -> has_element?(view, "#job-summary", "exit code 2") end, 5_000)
    assert has_element?(view, "#subagent-drawer-caption", "Failed")
  end

  ## The transcript drawer

  defp transcript(truncated?) do
    {:ok,
     %{
       truncated?: truncated?,
       messages: [
         %{message_id: "u1", role: :user, text: "Read the **sources**.", tools: [], at: nil},
         %{
           message_id: "a1",
           role: :assistant,
           text: "Reading them now.",
           at: nil,
           tools: [
             %{
               call_id: "t1",
               name: "Bash",
               input: %{"command" => "ls lib"},
               output: "a.ex",
               error: false
             },
             %{
               call_id: "t2",
               name: "Read",
               input: %{"file_path" => "/x/missing.ex"},
               output: "No such file",
               error: true
             }
           ]
         },
         %{message_id: "a2", role: :assistant, text: "Three sources read.", tools: [], at: nil}
       ]
     }}
  end

  defp drawer_state(view, state),
    do: has_element?(view, "#subagent-drawer-body[data-state=#{state}]")

  @tag spec: "ontic.web.threads.req.subagent_transcript"
  test "a Lineage row opens the subagent's transcript in its own drawer, read lazily, through each state and again when it finishes",
       %{conn: conn, agent: agent, started: started, done: done} do
    FakeHarness.put_env(FakeHarness, subagents: %{"w1" => {:error, :gone}})
    id = live_session!(agent)
    view = page(conn, agent)

    say(view, "!replay #{started}", "m-start")
    await_event(id, {:turn_done, _})
    workbench(view)
    assert eventually(fn -> running?(view) end, 5_000)

    view |> element(@row) |> render_click()
    view |> element("#lineage-native-w1-open", "Open transcript") |> render_click()
    assert_patch(view, "/chat/#{agent.slug}?subagent=w1")
    render_async(view)

    # Nothing saved yet: what comes next, and a way to look again.
    assert has_element?(view, "#subagent-drawer[role=dialog]")
    assert has_element?(view, "#subagent-drawer-title", "Read the sources")
    assert has_element?(view, "#subagent-drawer-caption [data-lamp=live]", "Running")
    assert drawer_state(view, "unavailable")
    assert has_element?(view, "#subagent-unavailable", "once the subagent saves it")
    assert has_element?(view, "#subagent-refresh")
    refute has_element?(view, "#evidence-drawer")

    # Saved: the brief, the replies in prose and each call one line.
    FakeHarness.put_env(FakeHarness, subagents: %{"w1" => transcript(true)})
    view |> element("#subagent-check") |> render_click()
    render_async(view)
    assert drawer_state(view, "ok")
    assert has_element?(view, "#subagent-truncated")
    assert has_element?(view, "#subagent-message-0[data-role=user]", "Brief")
    assert has_element?(view, "#subagent-message-0 strong", "sources")
    assert has_element?(view, "#subagent-message-1-tool-0 summary", "ls lib")
    assert has_element?(view, "#subagent-message-1-tool-0-output", "a.ex")
    assert has_element?(view, "#subagent-message-1-tool-1[data-failed=true] summary", "Failed")

    # A read that fails offers Retry and Diagnose.
    FakeHarness.put_env(FakeHarness, subagents: %{"w1" => {:error, :eacces}})
    view |> element("#subagent-refresh") |> render_click()
    render_async(view)
    assert drawer_state(view, "error")
    assert has_element?(view, "#subagent-failure #subagent-retry")
    assert has_element?(view, "#subagent-failure-diagnose")

    # Its end reads the transcript again with no tap, and the head settles.
    FakeHarness.put_env(FakeHarness, subagents: %{"w1" => transcript(false)})
    say(view, "!replay #{done}", "m-done")
    await_event(id, {:work_done, %{work_id: "w1"}})
    assert eventually(fn -> render_async(view) && drawer_state(view, "ok") end, 5_000)
    assert has_element?(view, "#subagent-drawer-caption [data-lamp=done]", "Done")
    refute has_element?(view, "#subagent-truncated")
    refute has_element?(view, "#subagent-refresh")

    # On the phone both are sheets, so the workbench waits under the transcript.
    refute has_element?(view, "#thread-workbench[data-under]")
    render_hook(view, "workbench_room", %{"room" => "phone"})
    assert has_element?(view, "#thread-workbench[data-state=open][data-under]")

    view |> element("#subagent-close") |> render_click()
    assert_patch(view, "/chat/#{agent.slug}")
    refute has_element?(view, "#subagent-drawer")
    assert has_element?(view, "#thread-workbench[data-state=open]:not([data-under])")

    # Opening from Evidence drawer shows Back, and a deep link loads the transcript directly.
    view |> element("#run-c-a-evidence") |> render_click()
    view |> element("#evidence-subagent-w1-open") |> render_click()
    assert_patch(view, "/chat/#{agent.slug}?evidence=run-c-a&subagent=w1")
    render_async(view)
    assert has_element?(view, "#evidence-drawer #subagent-messages")
    assert has_element?(view, "#subagent-back[href='/chat/#{agent.slug}?evidence=run-c-a']")

    view |> element("#subagent-back") |> render_click()
    assert has_element?(view, "#evidence-subagents")

    {:ok, cold, _html} = live(conn, "/chat/#{agent.slug}?subagent=w1")

    assert eventually(
             fn -> render_async(cold) && has_element?(cold, "#subagent-messages") end,
             5_000
           )

    assert has_element?(cold, "#subagent-drawer #subagent-message-0", "Brief")
  end

  @tag spec: "ontic.web.threads.req.own_work"
  test "a background command counts and lists in Activity, and the thread rests when it ends", %{
    conn: conn,
    agent: agent
  } do
    id = live_session!(agent)
    view = page(conn, agent)

    say(view, "!tool c-j Bash\n!tool_done c-j\n!job_started j1 local_bash", "m-start")
    await_event(id, {:turn_done, _})
    assert eventually(fn -> has_element?(view, "#thread-more-activity", "1") end, 5_000)
    assert has_element?(view, "#thread-state[data-presence=working]")

    render_click(view, "toggle_inspector")
    assert has_element?(view, "#inspector-jobs #inspector-job-j1", "Running")

    view |> element("#inspector-job-j1-open") |> render_click()
    assert has_element?(view, "#evidence-drawer #subagent-drawer-title", "Background command")
    view |> element("#subagent-back") |> render_click()

    # It ends between turns, so no turn's end tells the page.
    line = ~s({"event": "job_done", "job_id": "j1"}\n)
    send(Runtime.whereis(id), {:stdout, Runtime.info(id).os_pid, line})
    assert eventually(fn -> has_element?(view, "#thread-state[data-presence=idle]") end, 5_000)
    refute has_element?(view, "#inspector-jobs")
  end
end
