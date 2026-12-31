defmodule OnticWeb.LinkedActivityTest do
  # An open Activity on a thread of the machine annex stays as that thread's own page has it: it
  # follows the running turn, the open call and what the thread started.
  use OnticWeb.ConnCase, async: true

  import Ontic.RuntimeCase, only: [await_event: 2, eventually: 1, eventually: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{FakeHarness, FleetStreamAdapter, FleetStub, Helpers, Repo, Runtime, ToolsHelpers}
  alias Ontic.Workers.Promise

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.linked_activity_current"
  @base "/peer/v1/operator/threads/triage-pm"
  @path "/instances/annex/chat/triage-pm"

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!(thread_backoff: [20])
    {:ok, s: ToolsHelpers.seed!(), there: start_supervised!({Agent, fn -> %{} end})}
  end

  defp sse(event, data), do: "event: #{event}\ndata: #{Jason.encode!(data)}\n\n"

  # annex answers what `says` put there last: a map, or a status with a map.
  defp annex!(there, page) do
    test = self()

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      case String.replace_prefix(conn.request_path, @base, "") do
        "/stream" ->
          {owner, ref} = conn.private.req_private.ontic_thread
          send(test, {:stream, self(), owner, ref})
          send(owner, {:remote_thread, ref, {:data, sse("page", page)}})
          receive do: (:close_stream -> Plug.Conn.send_resp(conn, 200, ""))

        path ->
          send(test, {:read, path})

          case Agent.get(there, & &1[path]) do
            answer when is_function(answer) ->
              params = Plug.Conn.fetch_query_params(conn).query_params
              send(test, {:asked, params})
              Req.Test.json(conn, answer.(params))

            {status, body} ->
              conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)

            body ->
              Req.Test.json(conn, body)
          end
      end
    end)
  end

  defp says(there, path, answer), do: Agent.update(there, &Map.put(&1, path, answer))

  defp page(status) do
    %{
      "thread" => %{
        "slug" => "triage-pm",
        "kind" => "chat",
        "name" => "Triage PM",
        "harness" => "claude",
        "model" => "opus",
        "domain" => "work",
        "takes" => ["activity"]
      },
      "entries" => [],
      "status" => status
    }
  end

  defp open!(conn, there, status, query) do
    annex!(there, page(status))
    {:ok, view, _html} = live(conn, @path <> query)
    assert_receive {:stream, stub, owner, ref}
    render_async(view)
    {view, %{stub: stub, owner: owner, ref: ref}}
  end

  defp emit(stream, event, data),
    do: send(stream.owner, {:remote_thread, stream.ref, {:data, sse(event, data)}})

  defp turn(id, done, calls), do: %{"id" => id, "done" => done, "calls" => calls}

  defp call(id, status),
    do: %{
      "call_id" => id,
      "tool" => "Bash",
      "verb" => "Ran #{id}",
      "running" => "Running #{id}",
      "status" => status
    }

  defp record(status, output),
    do: %{
      "name" => "Bash",
      "input" => %{"command" => "df -h"},
      "output" => output,
      "status" => status
    }

  defp shows(view, selector, text),
    do: assert(eventually(fn -> has_element?(view, selector, text) end))

  # annex is this machine behind its own peer routes, so both ends run.
  defp both_ends! do
    test = self()
    ToolsHelpers.clean_secrets(%{})
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(test) end)
    # The page asks with the key it has for annex, and annex knows it as homebox's.
    FleetStub.write_key!("homebox", "key-for-annex")
    peers = Ontic.Instances.peers_path()
    domains = [:work, :personal]
    entry = %{name: "homebox", ssh_target: "me@homebox", allowed_domains: domains}
    File.write!(peers, Jason.encode!([entry]))
    File.chmod!(peers, 0o600)

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      conn = Plug.Conn.put_req_header(conn, "x-ontic-peer", "homebox")

      if String.ends_with?(conn.request_path, "/stream") do
        {owner, ref} = conn.private.req_private.ontic_thread
        passes_on = spawn_link(fn -> pass_on(owner, ref) end)
        conn |> FleetStreamAdapter.wrap(passes_on, 1) |> endpoint()
      else
        endpoint(conn)
      end
    end)
  end

  defp endpoint(conn), do: OnticWeb.AgentEndpoint.call(conn, OnticWeb.AgentEndpoint.init([]))

  defp pass_on(owner, ref) do
    receive do
      {:fleet_stream, 1, chunk} -> send(owner, {:remote_thread, ref, {:data, chunk}})
    end

    pass_on(owner, ref)
  end

  test "a thread reads the same here and over the link while it works", %{conn: conn, s: s} do
    both_ends!()
    {:ok, id} = Runtime.start_session(s.pm, kind: :chat)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))

    # The program waits for what the test writes into the pipe.
    pipe = Path.join(Ontic.TestTmp.dir!("linked-activity"), "pipe")
    {_, 0} = System.cmd("mkfifo", [pipe])
    :ok = Runtime.send_message(id, "m-1", "!tool Bash df -h\n!replay #{pipe}")
    %{event: {_, %{call_id: first}}} = await_event(id, {:tool_started, _})

    pages =
      for path <- ["/chat/triage-pm", @path] do
        {:ok, view, _html} = live(conn, path <> "?evidence=latest&call=#{first}")
        view
      end

    both = fn selector, text ->
      for view <- pages,
          do: assert(eventually(fn -> has_element?(view, selector, text) end, 8_000))
    end

    both.("#call-detail-caption", "Running")

    # The session reader opens at the turn, from here as from there.
    [here, there] = pages
    assert has_element?(here, "#call-detail-reader[href='/sessions/#{id}#t-1']")

    assert eventually(fn ->
             has_element?(
               there,
               "#call-detail-reader[href='/instances/annex/sessions/#{id}#t-1']"
             )
           end)

    over = %{
      event: "tool_updated",
      call_id: first,
      status: "completed",
      output: "300G free"
    }

    # What the program stores of the turn by its end.
    now = DateTime.to_iso8601(DateTime.utc_now())
    ran = %{call_id: first, name: "Bash", input: %{"command" => "df -h"}, output: "300G free"}

    FakeHarness.put_env(FakeHarness,
      history: [
        %{message_id: "q1", role: :user, text: "Space?", tools: [], at: now},
        %{message_id: "a1", role: :assistant, text: "Enough.", tools: [ran], at: now}
      ]
    )

    File.write!(pipe, Jason.encode!(over) <> "\n")
    both.("#call-detail-body", "300G free")
    both.("#call-detail-caption", "Done")
    await_event(id, {:turn_done, _})

    # Latest is the next turn as soon as it uses a tool.
    [here, there] = pages
    render_patch(there, @path <> "?evidence=latest")
    :ok = Runtime.send_message(id, "m-2", "!tool Bash uptime\n!hang")
    %{event: {_, %{call_id: second}}} = await_event(id, {:tool_started, _})
    assert eventually(fn -> has_element?(there, "#call-#{second}") end, 8_000)
    refute has_element?(there, "#call-#{first}")
    render_patch(here, "/chat/triage-pm?evidence=latest&call=#{second}")
    render_patch(there, @path <> "?evidence=latest&call=#{second}")
    both.("#call-detail-caption", "Running")
  end

  @tag spec: "ontic.web.threads.req.linked_started"
  test "Activity lists the running helpers alone, here and over the link", %{conn: conn, s: s} do
    both_ends!()
    {:ok, id} = Runtime.start_session(s.pm, kind: :chat)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    await_event(id, {:session_started, _})
    asker = Repo.get!(Ontic.Sessions.Session, id)

    [answered, running] =
      for brief <- ["Count the till.", "!hang"] do
        {:ok, %{session_id: helper}} = Helpers.ask(asker, %{brief: brief, harness: "claude"})
        helper
      end

    assert eventually(fn -> not Helpers.answering?(answered) end, 8_000)

    pages =
      for {path, row} <- [
            {"/chat/triage-pm", "#insp-helper-"},
            {@path <> "?evidence=overview", "#linked-helper-"}
          ] do
        {:ok, view, _html} = live(conn, path)
        render_async(view, 5_000)
        if row == "#insp-helper-", do: render_hook(view, "inspect_tab", %{"tab" => "work"})
        assert eventually(fn -> has_element?(view, row <> running, "Claude") end, 8_000)
        refute has_element?(view, row <> answered)
        {view, row}
      end

    [_here, {there, row}] = pages
    there |> element("#linked-helper-stop-#{running}") |> render_click()

    for {view, row} <- pages,
        do: assert(eventually(fn -> not has_element?(view, row <> running) end, 8_000))

    assert has_element?(there, "#inspector-work")
    refute has_element?(there, row <> answered)
  end

  @tag spec: "ontic.web.threads.req.linked_tabs"
  test "an open Ledger follows a change on annex", %{conn: conn, s: s} do
    FleetStub.use_stub!(thread_backoff: [20], tab_ms: 100)
    both_ends!()
    {:ok, view, _html} = live(conn, @path)
    render_async(view, 5_000)
    assert eventually(fn -> has_element?(view, "#inspector-toggle") end, 5_000)
    render_hook(view, "inspect_tab", %{"tab" => "ledger"})
    render_async(view, 5_000)
    refute has_element?(view, "#thread-inspector", "Tell the crew")

    promise =
      Repo.insert!(%Promise{
        agent_id: s.pm.id,
        domain: :work,
        summary: "Tell the crew",
        status: :open,
        wake_trigger: :manual
      })

    row = "#ledger-commitment-#{promise.id}"
    assert eventually(fn -> has_element?(view, row, "Tell the crew") end, 6_000)
  end

  test "Activity turns from the evidence to the thread's work and back", %{
    conn: conn,
    there: there
  } do
    now = DateTime.utc_now()
    helper = %{"id" => Ecto.UUID.generate(), "label" => "Codex", "state" => "running"}
    turn = turn("run-1", true, [call("c1", "completed")])
    says(there, "/activity", %{"turn" => turn, "helpers" => [Map.put(helper, "since", now)]})
    page = put_in(page("idle"), ["thread", "takes"], ["activity", "artifacts"])
    annex!(there, page)
    {:ok, view, _html} = live(conn, @path <> "?evidence=run-1")
    render_async(view)
    tab = "#evidence-drawer [data-value=evidence]"
    assert has_element?(view, "#evidence-drawer #call-c1")

    view |> element(tab) |> render_click()
    assert_patch(view, @path <> "?evidence=overview")
    render_async(view)
    refute has_element?(view, "#call-c1")
    assert has_element?(view, "#inspector-work #linked-helper-#{helper["id"]}", "Codex")

    view |> element("#inspector-open-evidence") |> render_click()
    assert_patch(view, @path <> "?evidence=latest")
    render_async(view)
    assert has_element?(view, "#evidence-drawer #call-c1")

    render_patch(view, @path <> "?evidence=overview")
    render_patch(view, @path <> "?evidence=run-1")
    render_async(view)
    assert has_element?(view, "#evidence-drawer #call-c1")

    view |> element(tab) |> render_click()
    render_async(view)
    view |> element("#inspector-open-artifacts") |> render_click()
    assert_patch(view, @path)
    refute has_element?(view, "#evidence-drawer")
    assert has_element?(view, "#artifacts-drawer")
  end

  @tag spec: "ontic.web.threads.req.entity_links"
  test "names, sources and a helper's call open the same thing here and over the link", %{
    conn: conn,
    s: s
  } do
    both_ends!()
    now = DateTime.utc_now()
    {:ok, thread} = Ontic.Threads.create(s.triage, %{title: "Release notes"}, by: :owner)

    session =
      ToolsHelpers.session!(s.pm, %{
        status: :ended,
        harness: :claude,
        domain: :work,
        pointer: %{"id" => "old"},
        started_at: DateTime.add(now, -60),
        ended_at: now
      })

    helper =
      ToolsHelpers.session!(s.pm, %{
        kind: :helper,
        parent_session_id: session.id,
        started_at: DateTime.add(now, -50)
      })

    asked = %{
      call_id: "c-ask",
      name: "mcp__ontic__helpers.ask",
      input: %{"brief" => "Check it."},
      output: Jason.encode!(%{session_id: helper.id})
    }

    {:ok, node} =
      Ontic.Ontology.create_node(:owner, %{
        kind: :decision,
        name: "Import plan",
        project_id: s.triage.id
      })

    source = %{
      kind: :slack_message,
      locator: %{channel: "C07TRIAGE", ts: "1.1"},
      title: "#triage-ops",
      url: "https://slack.example/archives/C07TRIAGE/p11",
      excerpt: "Every night, please"
    }

    {:ok, %{fact: %{ref: ref}}} =
      Ontic.Ontology.assert({:system, :fixture}, %{
        subject_id: node.id,
        predicate: "status",
        value: "Daily",
        project_id: s.triage.id,
        sources: [source]
      })

    text =
      "Check **triage** with triage-pm. See #{thread.id} and [the run](/sessions/#{session.id})" <>
        " as [[#{ref}]] says." <>
        "\n\n## Evidence\n- `#{thread.id}` - The notes\n- `/agents/triage-pm` - Who asked"

    said = %{at: DateTime.to_iso8601(now), tools: []}

    FakeHarness.put_env(FakeHarness,
      history: [
        Map.merge(said, %{message_id: "q1", role: :user, text: "Where?"}),
        Map.merge(said, %{message_id: "a1", role: :assistant, text: text, tools: [asked]})
      ]
    )

    [here, there] =
      for path <- ["/chat/triage-pm", @path] do
        {:ok, view, _html} = live(conn, path <> "?evidence=run-c-ask")

        # The turn and the messages come each on their own.
        for part <- ["#evidence-refs", "#entries"] do
          chip = part <> " [data-entity=thread]"
          assert eventually(fn -> has_element?(view, chip) end, 8_000)
        end

        view
      end

    # Each opens on its own machine. The page of a project that both have goes on to the own one.
    on = &("/instances/annex" <> &1)

    for {kind, path, name} <- [
          {"project", "/projects/triage", s.triage.name},
          {"agent", "/agents/triage-pm", s.pm.name},
          {"thread", "/chat/#{thread.id}", "Release notes"},
          {"session", "/sessions/#{session.id}", s.pm.name}
        ] do
      assert has_element?(here, "#entries a[data-entity=#{kind}][href='#{path}']", name)
      assert has_element?(there, "#entries a[data-entity=#{kind}][href='#{on.(path)}']", name)
    end

    [mark, mark] =
      for view <- [here, there] do
        view
        |> render()
        |> LazyHTML.from_document()
        |> LazyHTML.query("#entries a[data-entity=agent] [data-mark]")
        |> LazyHTML.attribute("data-mark")
      end

    assert mark != []

    for {kind, path} <- [{"thread", "/chat/#{thread.id}"}, {"agent", "/agents/triage-pm"}] do
      assert has_element?(here, "#evidence-refs a[data-entity=#{kind}][href='#{path}']")
      assert has_element?(there, "#evidence-refs a[data-entity=#{kind}][href='#{on.(path)}']")
    end

    assert has_element?(here, "#evidence-drawer a[href='/chat/#{helper.id}']")
    assert has_element?(there, "#evidence-drawer a[href='/instances/annex/chat/#{helper.id}']")
    refute has_element?(there, "#activity-elsewhere", "names as links")

    # A right click on a name offers the page it opens.
    for {view, path} <- [{here, "/chat/#{thread.id}"}, {there, on.("/chat/#{thread.id}")}] do
      click = %{"kind" => "run", "id" => nil, "entity" => path, "x" => 1, "y" => 2}
      view |> element("#dock-band") |> render_hook("msg_ctx_open", click)
      assert has_element?(view, "#msg-ctx-entity-open[href='#{path}']", "Open Release notes")
    end

    # The fact opens in the panel its project's page has.
    assert has_element?(here, "#entries a[data-chip][href='/projects/triage?fact=#{ref}']")
    there |> element("#entries a[data-chip]") |> render_click()
    assert_patch(there, @path <> "?fact=" <> ref)
    {:ok, page, _html} = live(conn, "/projects/triage?fact=" <> ref)

    for view <- [page, there] do
      assert eventually(fn -> has_element?(view, "#fact-statement", "Import plan") end, 8_000)
      assert has_element?(view, "#fact-sources", "#triage-ops")
      assert has_element?(view, "#fact-sources blockquote", "Every night, please")
      assert has_element?(view, "#fact-sources a[href='#{source.url}']")
    end

    assert has_element?(there, "#fact-open-memory[href='/memory?fact=#{ref}']")
    refute has_element?(there, "#fact-actions")
    there |> element("#fact-close") |> render_click()
    refute has_element?(there, "#fact-panel")
  end

  @tag spec: "ontic.web.threads.req.remote_activity"
  test "a cited file of the project shows its lines here and over the link, and no other", %{
    conn: conn,
    s: s
  } do
    both_ends!()
    root = Ontic.TestTmp.dir!("linked-files")
    dir = Path.join(root, "work")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "steps.ex"), "one\ntwo\nthree\n")
    File.write!(Path.join(dir, ".env"), "KEY=hidden-value\n")
    File.write!(Path.join(root, "outside.ex"), "hidden-value\n")

    n = System.unique_integer([:positive])

    {:ok, project} =
      Ontic.Projects.create(:owner, %{
        name: "Quay #{n}",
        slug: "quay-#{n}",
        domain: :work,
        workdir: dir
      })

    {:ok, thread} = Ontic.Threads.create(project, %{title: "Steps"}, by: :owner)
    now = DateTime.utc_now()

    ToolsHelpers.session!(%{id: thread.agent_id}, %{
      thread_id: thread.id,
      project_id: project.id,
      status: :ended,
      harness: :claude,
      domain: :work,
      pointer: %{"id" => "old"},
      started_at: DateTime.add(now, -60),
      ended_at: now
    })

    said = %{at: DateTime.to_iso8601(now), tools: []}
    ran = %{call_id: "c-1", name: "Bash", input: %{"command" => "ls"}, output: ""}

    text =
      "Done.\n\n## Evidence\n- `steps.ex:2` - The second step\n" <>
        "- `#{dir}/.env` - The key\n- `#{root}/outside.ex` - Not here"

    FakeHarness.put_env(FakeHarness,
      history: [
        Map.merge(said, %{message_id: "q1", role: :user, text: "Which?"}),
        Map.merge(said, %{message_id: "a1", role: :assistant, text: text, tools: [ran]})
      ]
    )

    for path <- ["/chat/#{thread.id}", "/instances/annex/chat/#{thread.id}"] do
      {:ok, view, _html} = live(conn, path <> "?evidence=run-c-1")
      file = "#evidence-item-1 a[data-phx-link=patch]"
      assert eventually(fn -> has_element?(view, file, "steps.ex:2") end, 8_000)
      refute has_element?(view, "#evidence-item-2 a, #evidence-item-3 a")

      view |> element(file) |> render_click()
      assert has_element?(view, "#file-title", "steps.ex")
      assert eventually(fn -> has_element?(view, "#file-body", "three") end, 8_000)
      refute has_element?(view, "#file-body", "one")
      view |> element("#file-back") |> render_click()
      assert has_element?(view, "#evidence-refs")

      # Nor does an address that names one of the others.
      for index <- ~w(2 3 9 x) do
        render_patch(view, path <> "?evidence=run-c-1&file=" <> index)
        refute has_element?(view, "#file-title")
      end
    end

    ask = &Ontic.Fleet.Remote.read_thread("annex", thread.id, ["sources", "run-c-1", &1])
    assert {:ok, %{"lines" => ["two" | _]} = shown} = ask.("1")
    refute Jason.encode!(shown) =~ root
    for index <- ~w(2 3), do: assert({:error, :not_found} = ask.(index))
  end

  @tag spec: "ontic.web.threads.req.linked_output"
  test "all of a long output can be read here and over the link", %{conn: conn, s: s} do
    both_ends!()
    # It is over the 256 KB of one piece twice, with letters of two bytes and an odd start.
    output = "x" <> Enum.map_join(1..80_000, "\n", &"é#{&1}")
    assert byte_size(output) > 2 * 256 * 1024
    now = DateTime.utc_now()
    ran = %{call_id: "c-long", name: "Bash", input: %{"command" => "seq"}, output: output}

    FakeHarness.put_env(FakeHarness,
      history: [
        %{message_id: "q1", role: :user, text: "Count", tools: [], at: DateTime.to_iso8601(now)},
        %{
          message_id: "a1",
          role: :assistant,
          text: "Done.",
          tools: [ran],
          at: DateTime.to_iso8601(now)
        }
      ]
    )

    ToolsHelpers.session!(s.pm, %{
      status: :ended,
      harness: :claude,
      domain: :work,
      pointer: %{"id" => "old"},
      started_at: DateTime.add(now, -60),
      ended_at: now
    })

    [here, there] =
      for path <- ["/chat/triage-pm", @path] do
        {:ok, view, _html} = live(conn, path <> "?evidence=run-c-long&call=c-long")
        assert eventually(fn -> has_element?(view, "#call-detail-returned") end, 8_000)
        view
      end

    assert has_element?(there, "#call-detail-cut", "This is the first 256 KB of")
    assert has_element?(there, "#call-detail-copy", "Copy this part")
    refute has_element?(there, "#call-detail-raw", "é80000")

    here |> element("#call-detail-show-output") |> render_click()
    there |> element("#call-detail-rest") |> render_click()

    for view <- [here, there] do
      render_async(view, 5_000)
      assert has_element?(view, "#call-detail-raw", "é80000")
      raw = view |> element("#call-detail-raw") |> render() |> LazyHTML.from_fragment()
      assert LazyHTML.text(raw) == output
      assert has_element?(view, "#call-detail-copy", "Copy output")
    end

    refute has_element?(there, "#call-detail-cut")
  end

  # A turn there that wrote to an agent, with the line of that message open or not yet.
  defp sent!(conn, there, takes) do
    sent = %{
      "call_id" => "m1",
      "name" => "Garden PM",
      "verb" => "Sent to",
      "session_id" => Ecto.UUID.generate(),
      "tracked" => true
    }

    # One that the link may not name has nothing to open.
    hidden = %{"call_id" => "m2", "name" => "Another agent", "verb" => "Sent to"}
    run = %{"id" => "run-1", "type" => "run", "at" => "2026-12-09T09:00:06Z"}
    page = put_in(page("idle"), ["thread", "takes"], takes)
    annex!(there, %{page | "entries" => [Map.put(run, "sent", [sent, hidden])]})
    {:ok, view, _html} = live(conn, @path)
    assert_receive {:stream, _stub, _owner, _ref}
    render_async(view)
    assert has_element?(view, "#sent-m1", "Garden PM")
    refute has_element?(view, "#sent-m2 button")
    view
  end

  defp message(text),
    do: %{"name" => "mcp__ontic__messages_send", "input" => %{"text" => text}, "output" => "{}"}

  defp tap_line(view) do
    view |> element("#sent-m1 button[aria-expanded]:first-child") |> render_click()
    render_async(view)
  end

  @tag spec: "ontic.web.threads.req.linked_turn_line"
  test "a message an agent there sent is read from annex when its line opens, not before", %{
    conn: conn,
    there: there
  } do
    long = String.duplicate("The beds are ready. ", 20) <> "Bring the seeds."
    says(there, "/calls/m1", message(long))
    view = sent!(conn, there, ["activity"])
    refute_received {:read, "/calls/m1"}

    tap_line(view)
    assert_received {:read, "/calls/m1"}
    assert has_element?(view, "#sent-m1 [data-opened]", "The beds are ready.")
    refute has_element?(view, "#sent-m1", "Bring the seeds.")

    # The rest is here already.
    view |> element("#sent-m1 button", "Show full message") |> render_click()
    assert has_element?(view, "#sent-m1", "Bring the seeds.")
    refute_received {:read, "/calls/m1"}
  end

  @tag spec: "ontic.web.threads.req.linked_turn_line"
  test "a message there without a text says why, and one that did not answer can be asked again",
       %{conn: conn, there: there} do
    says(there, "/calls/m1", {503, %{}})
    view = sent!(conn, there, ["activity"])
    tap_line(view)
    assert has_element?(view, "#sent-m1", "annex did not answer.")
    tap_line(view)
    refute has_element?(view, "#sent-m1 [data-opened]")

    for answer <- [
          {410, %{"error" => "gone"}},
          message(""),
          Map.put(message("Only the st"), "input_truncated", true)
        ] do
      says(there, "/calls/m1", answer)
      tap_line(view)
      assert has_element?(view, "#sent-m1", "The text cannot be read from here.")
      refute has_element?(view, "#sent-m1", "Only the st")
      tap_line(view)
    end

    says(there, "/calls/m1", message("The beds are ready."))
    tap_line(view)
    assert has_element?(view, "#sent-m1", "The beds are ready.")
  end

  @tag spec: "ontic.web.threads.req.linked_turn_line"
  test "a link that may not see the calls of a thread there asks for no text", %{
    conn: conn,
    there: there
  } do
    view = sent!(conn, there, [])
    tap_line(view)
    assert has_element?(view, "#sent-m1", "The text stays on annex.")
    refute_received {:read, "/calls/m1"}
  end

  @tag spec: "ontic.web.threads.req.linked_output"
  test "a part of an output says so when annex has no more, and when the rest fails", %{
    conn: conn,
    there: there
  } do
    says(there, "/activity", %{"turn" => turn("run-1", true, [call("c1", "completed")])})
    # As an older Ontic answers.
    old = Map.put(record("completed", "the start"), "truncated", true)
    says(there, "/calls/c1", old)
    {view, _stream} = open!(conn, there, "idle", "?evidence=run-1&call=c1")
    assert has_element?(view, "#call-detail-cut", "This is only a part of the output.")
    refute has_element?(view, "#call-detail-rest")
    assert has_element?(view, "#call-detail-copy", "Copy this part")

    says(there, "/activity", %{"turn" => turn("run-1", true, [call("c2", "completed")])})
    says(there, "/calls/c2", Map.merge(old, %{"size" => 1_258_291, "next" => 9}))
    render_patch(view, @path <> "?evidence=run-1&call=c2")
    render_async(view)
    assert has_element?(view, "#call-detail-cut", "This is the first 9 B of 1.2 MB.")
    says(there, "/calls/c2", {503, %{}})
    view |> element("#call-detail-rest") |> render_click()
    render_async(view)
    assert has_element?(view, "#call-detail-cut", "annex did not answer.")
    assert has_element?(view, "#call-detail-body", "the start")

    says(there, "/calls/c2", record("completed", " and the end"))
    view |> element("#call-detail-rest") |> render_click()
    render_async(view)
    assert has_element?(view, "#call-detail-raw", "the start and the end")
    refute has_element?(view, "#call-detail-cut")
  end

  @tag spec: "ontic.web.threads.req.remote_activity"
  test "an old turn is looked for once, and later reads ask for the helpers alone", %{
    conn: conn,
    there: there
  } do
    helper = %{"id" => Ecto.UUID.generate(), "label" => "Codex", "state" => "running"}
    state = start_supervised!({Agent, fn -> "running" end}, id: :helper)

    says(there, "/activity", fn
      %{"run" => "old", "before" => "2"} ->
        %{"turn" => turn("old", true, [call("c-old", "completed")])}

      %{"run" => "old", "before" => "1"} ->
        %{"turn" => nil, "next" => "2"}

      %{"run" => "old"} ->
        %{"turn" => nil, "next" => "1", "helpers" => [helper]}

      %{"run" => "gone"} ->
        %{"turn" => nil, "next" => nil, "helpers" => [helper]}

      _newest ->
        turn = turn("run-9", true, [call("c-9", "completed")])
        %{"turn" => turn, "helpers" => [%{helper | "state" => Agent.get(state, & &1)}]}
    end)

    {view, stream} = open!(conn, there, "idle", "?evidence=old")
    for _page <- 1..3, do: assert_received({:asked, %{"run" => "old"}})
    row = "#linked-helper-" <> helper["id"]

    for {run, shown} <- [{"old", "#call-c-old"}, {"gone", "#remote-activity-state"}] do
      render_patch(view, @path <> "?evidence=" <> run)
      render_async(view)
      if run == "gone", do: assert_received({:asked, %{"run" => "gone"}})
      assert has_element?(view, shown)
      assert has_element?(view, row, "Working")

      Agent.update(state, fn _ -> "answered" end)
      emit(stream, "counts", %{"active" => 1})
      assert eventually(fn -> not has_element?(view, row) end)
      assert has_element?(view, shown)
      refute has_element?(view, "#call-c-9")
      assert_received {:asked, params} when params == %{}
      refute_received {:asked, %{"run" => _}}
      Agent.update(state, fn _ -> "running" end)
    end
  end

  @tag spec: "ontic.web.threads.req.remote_activity"
  test "a transcript that annex could not read says why", %{conn: conn, there: there} do
    agent = %{
      "work_id" => "a-1",
      "kind" => "subagent",
      "name" => "Count",
      "status" => "completed"
    }

    turn = "run-1" |> turn(true, [call("c1", "completed")]) |> Map.put("subagents", [agent])
    says(there, "/activity", %{"turn" => turn})
    says(there, "/work/a-1", %{"state" => "error", "reason" => "denied"})
    {view, _stream} = open!(conn, there, "idle", "?evidence=run-1&work=a-1")
    assert render(view) =~ "That machine could not read it: permission denied."

    again = fn answer ->
      says(there, "/work/a-1", answer)
      render_patch(view, @path <> "?evidence=run-1")
      render_patch(view, @path <> "?evidence=run-1&work=a-1")
      render_async(view)
    end

    again.(%{"state" => "error", "reason" => "stalled", "ms" => 5000})
    assert render(view) =~ "no answer within 5"

    # An older Ontic gives no reason, and a reason that this one does not know reads the same.
    again.(%{"state" => "error", "reason" => "/srv/secret"})
    assert render(view) =~ "That machine could not read it. Try again."
    refute render(view) =~ "/srv/secret"

    # The Operator there can look at the file, and the one here cannot.
    refute has_element?(view, "#subagent-failure-diagnose")
    said = %{"diagnose" => true, "operator" => "operator"}
    Ontic.Fleet.Store.update("annex", &put_in(&1.snapshot["capabilities"], said))
    again.(%{"state" => "error", "reason" => "denied"})

    assert {:error, {:live_redirect, %{to: "/instances/annex/chat/operator?diagnose=" <> _}}} =
             view |> element("#subagent-failure-diagnose") |> render_click()
  end

  describe "an open call" do
    test "that ran when it opened shows its answer once it is over", %{conn: conn, there: there} do
      says(there, "/activity", %{"turn" => turn("run-1", false, [call("c1", "running")])})
      says(there, "/calls/c1", record("running", ""))
      {view, stream} = open!(conn, there, "running", "?evidence=latest&call=c1")
      assert has_element?(view, "#call-detail-caption", "Running")

      says(there, "/activity", %{"turn" => turn("run-1", false, [call("c1", "completed")])})
      says(there, "/calls/c1", record("completed", "300G free"))
      emit(stream, "status", %{"status" => "running"})

      shows(view, "#call-detail-body", "300G free")
      assert has_element?(view, "#call-detail-caption", "Done")
    end

    test "is read again only when it moved on", %{conn: conn, there: there} do
      says(there, "/activity", %{"turn" => turn("run-1", false, [call("c1", "completed")])})
      says(there, "/calls/c1", record("completed", "300G free"))
      {_view, stream} = open!(conn, there, "running", "?evidence=latest&call=c1")
      assert_received {:read, "/calls/c1"}
      assert_received {:read, "/activity"}

      emit(stream, "status", %{"status" => "running"})
      assert_receive {:read, "/activity"}, 3_000
      refute_receive {:read, "/calls/c1"}, 200
    end

    test "whose session ended with it reads Stopped and keeps what it printed", %{
      conn: conn,
      there: there
    } do
      says(there, "/activity", %{"turn" => turn("run-1", false, [call("c1", "running")])})
      says(there, "/calls/c1", record("running", "half of it"))
      {view, stream} = open!(conn, there, "running", "?evidence=latest&call=c1")

      says(there, "/activity", %{"turn" => turn("run-1", true, [call("c1", "stopped")])})
      says(there, "/calls/c1", {410, %{"error" => "gone"}})
      emit(stream, "status", %{"status" => "ended"})

      shows(view, "#call-detail-caption", "Stopped")
      assert has_element?(view, "#call-detail-body", "half of it")
    end

    test "keeps what was read of it when a later read fails", %{conn: conn, there: there} do
      says(there, "/activity", %{"turn" => turn("run-1", false, [call("c1", "running")])})
      says(there, "/calls/c1", record("running", "half of it"))
      {view, stream} = open!(conn, there, "running", "?evidence=latest&call=c1")
      assert has_element?(view, "#call-detail-body", "half of it")

      says(there, "/activity", %{"turn" => turn("run-1", false, [call("c1", "completed")])})
      says(there, "/calls/c1", {503, %{}})
      emit(stream, "status", %{"status" => "running"})
      shows(view, "#call-detail-error", "annex did not answer.")
      assert has_element?(view, "#call-detail-body", "half of it")
      assert has_element?(view, "#call-detail-caption", "Done")

      says(there, "/calls/c1", record("completed", "all of it"))
      view |> element("#call-detail-retry") |> render_click()
      render_async(view)
      assert has_element?(view, "#call-detail-body", "all of it")
      refute has_element?(view, "#call-detail-error")
    end

    test "that could not be read says why and has Retry, and one that is gone says so", %{
      conn: conn,
      there: there
    } do
      says(there, "/activity", %{"turn" => turn("run-1", true, [call("c1", "completed")])})
      says(there, "/calls/c1", {503, %{}})
      {view, _stream} = open!(conn, there, "idle", "?evidence=run-1&call=c1")

      assert has_element?(view, "#call-detail-error", "annex did not answer.")
      assert has_element?(view, "#call-detail-title", "Ran c1")
      refute has_element?(view, "#call-detail-gone")

      says(there, "/calls/c1", record("completed", "300G free"))
      view |> element("#call-detail-retry") |> render_click()
      render_async(view)
      assert has_element?(view, "#call-detail-body", "300G free")
      refute has_element?(view, "#call-detail-error")

      says(there, "/calls/c2", {410, %{"error" => "gone"}})
      render_patch(view, @path <> "?evidence=run-1&call=c2")
      render_async(view)
      assert has_element?(view, "#call-detail-gone")
    end
  end

  describe "a turn that is over" do
    test "gives Latest to the next turn, and stays where it was picked", %{
      conn: conn,
      there: there
    } do
      says(there, "/activity", %{"turn" => turn("run-1", true, [call("c1", "completed")])})
      {latest, stream} = open!(conn, there, "idle", "?evidence=latest")
      assert has_element?(latest, "#evidence-drawer #call-c1")

      # The next turn ran no tool yet, so annex still answers with the one before.
      emit(stream, "status", %{"status" => "running"})
      assert_receive {:read, "/activity"}
      assert_receive {:read, "/activity"}, 3_000

      says(there, "/activity", %{"turn" => turn("run-2", false, [call("c2", "running")])})
      emit(stream, "status", %{"status" => "running"})
      shows(latest, "#evidence-drawer #call-c2", "Running c2")
      refute has_element?(latest, "#call-c1")
    end

    test "that was picked is not read again for the next one", %{conn: conn, there: there} do
      says(there, "/activity", %{"turn" => turn("run-1", true, [call("c1", "completed")])})
      {_view, stream} = open!(conn, there, "idle", "?evidence=run-1")
      assert_received {:read, "/activity"}
      emit(stream, "status", %{"status" => "running"})
      refute_receive {:read, "/activity"}, 1_500
    end

    test "lists a helper no more once it answered, and one that started since", %{
      conn: conn,
      there: there
    } do
      [first, second] = for _ <- 1..2, do: Ecto.UUID.generate()
      over = turn("run-1", true, [call("c1", "completed")])
      helper = &%{"id" => &1, "label" => "Codex", "harness" => "codex", "state" => &2}
      waits = &%{"text" => "", "work" => [], "works" => &1 != [], "waits" => &1}

      says(there, "/activity", %{"turn" => over, "helpers" => [helper.(first, "running")]})
      {view, stream} = open!(conn, there, "idle", "?evidence=run-1")
      assert has_element?(view, "#linked-helper-#{first}", "Working")

      says(there, "/activity", %{"turn" => over, "helpers" => [helper.(first, "answered")]})
      emit(stream, "status", %{"status" => "idle", "live" => waits.([])})
      assert eventually(fn -> not has_element?(view, "#linked-helper-#{first}") end)

      # Nothing on the page runs now, and the thread asks one more.
      says(there, "/activity", %{
        "turn" => over,
        "helpers" => [helper.(second, "running"), helper.(first, "answered")]
      })

      asked = %{"id" => second, "label" => "Codex", "harness" => "codex"}
      emit(stream, "status", %{"status" => "idle", "live" => waits.([asked])})
      shows(view, "#linked-helper-#{second}", "Working")
    end

    test "lists what the thread started when annex counts it", %{conn: conn, there: there} do
      says(there, "/activity", %{"turn" => turn("run-1", true, [call("c1", "completed")])})
      {_view, stream} = open!(conn, there, "idle", "?evidence=run-1")
      assert_received {:read, "/activity"}
      emit(stream, "counts", %{"active" => 1, "waiting" => 0, "failed" => 0})
      assert_receive {:read, "/activity"}, 3_000
      refute_receive {:read, "/activity"}, 1_500
    end

    test "while the line was away shows its end", %{conn: conn, there: there} do
      says(there, "/activity", %{"turn" => turn("run-1", false, [call("c1", "running")])})
      {view, stream} = open!(conn, there, "idle", "?evidence=latest")
      assert has_element?(view, "#call-c1", "Running c1")

      says(there, "/activity", %{"turn" => turn("run-1", true, [call("c1", "completed")])})
      send(stream.stub, :close_stream)
      assert_receive {:stream, _stub, _owner, _ref}, 3_000
      shows(view, "#call-c1", "Ran c1")
    end
  end
end
