defmodule OnticWeb.ThreadFindTest do
  # Find in this thread (ontic.web.threads.req.thread_find) over a stored
  # Claude transcript, and the Session info line a handoff leaves
  # (ontic.runtime.session.req.handoff).
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.ClaudeTranscript
  import Ontic.RuntimeCase, only: [env_pm!: 0, env_slug: 0, eventually: 2]

  alias Ontic.{Agents, FakeHarness, Repo, ToolsHelpers}
  alias Ontic.Sessions.Session

  setup :register_and_log_in_owner

  setup do
    owner = self()
    ToolsHelpers.clean_secrets(%{})
    ToolsHelpers.seed!()
    FakeHarness.setup()
    # The reader reads Claude storage through the real Claude module.
    FakeHarness.put_env(Ontic.Harness, modules: %{})
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    %{agent: env_pm!().agent}
  end

  # Thirty turns: the thread loads the newest ten, so turns 1 to 20 sit
  # outside its first window. Each turn has `replies` messages.
  defp transcript(replies \\ 1) do
    for n <- 1..30 do
      at = "2026-12-09T07:#{String.pad_leading("#{n}", 2, "0")}:00Z"
      question = if n == 4, do: "Where is the needle?", else: "Turn #{n} asks"

      answer =
        case n do
          3 -> "The needle sits in poller.ex."
          25 -> "Another needle, in the newest page."
          _ -> "Turn #{n} answers."
        end

      more = for k <- 2..replies//1, do: said("m-#{n}-#{k}", "Step #{k}.", at)
      [prompt(question, at, "u-#{n}"), said("m-#{n}", answer, at) | more]
    end
    |> List.flatten()
    |> write!("thread-find")
  end

  defp row!(agent, attrs) do
    version = Agents.current_version(agent)

    Repo.insert!(
      struct!(
        Session,
        Map.merge(
          %{
            agent_id: agent.id,
            agent_version_id: version.id,
            kind: :chat,
            harness: :claude,
            model: "opus",
            profile: "personal",
            domain: :personal,
            project_id: agent.project_id,
            status: :ended,
            end_reason: :idle,
            started_at: ~U[2026-12-09 07:00:00.000000Z],
            ended_at: ~U[2026-12-09 08:00:00.000000Z]
          },
          attrs
        )
      )
    )
  end

  defp page(conn) do
    {:ok, view, _html} = live(conn, ~p"/chat/#{env_slug()}")

    assert eventually(
             fn -> :sys.get_state(view.pid).socket.assigns[:loading_history] == nil end,
             5_000
           )

    view
  end

  defp search(view, query) do
    view |> element("#thread-find-form") |> render_change(%{"find" => %{"q" => query}})
    render_async(view)
  end

  @tag spec: "ontic.web.shell.req.palette_transcripts"
  test "Cmd K finds transcript hits and ?find= opens Find on the newest match",
       %{conn: conn, agent: agent} do
    {hsid, pointer} = transcript()

    row!(agent, %{
      harness_session_id: hsid,
      pointer: pointer,
      started_at: DateTime.add(DateTime.utc_now(), -1, :day)
    })

    {:ok, palette, _html} = live(conn, ~p"/instances")
    palette |> element("#palette-form") |> render_change(%{"q" => "needle"})
    render_async(palette)
    assert has_element?(palette, "#palette-messages-0 a[href='/chat/#{env_slug()}?find=needle']")
    assert has_element?(palette, "#palette-messages-0 mark", "needle")
    assert has_element?(palette, "#palette-searched", "last 30 days on this machine")

    # A thread's hit is named by its title, with the agent before what it said.
    {:ok, thread} = Ontic.Threads.create_standalone(%{title: "Bank file import"})
    plain = Ontic.Agents.get("plain")

    row!(plain, %{
      thread_id: thread.id,
      harness_session_id: hsid,
      pointer: pointer,
      started_at: DateTime.utc_now()
    })

    {:ok, palette, _html} = live(conn, ~p"/instances")
    palette |> element("#palette-form") |> render_change(%{"q" => "needle"})
    render_async(palette, 5_000)

    assert has_element?(
             palette,
             "#palette-messages-0 a[href='/chat/#{thread.id}?find=needle']",
             "Bank file import"
           )

    assert has_element?(palette, "#palette-messages-0", plain.name <> ": ")

    {:ok, view, _html} = live(conn, ~p"/chat/#{env_slug()}?find=needle")
    render_async(view)
    assert has_element?(view, "#thread-find-input[value=needle]")
    assert eventually(fn -> has_element?(view, "#thread-find-count", "1 of 3") end, 5_000)
    assert_push_event(view, "thread-find:reveal", %{id: "entry-msg-m-25", query: "needle"})

    # A hit opens by the search's rule, and what they type there is a text as typed.
    {:ok, view, _html} = live(conn, ~p"/chat/#{env_slug()}?find=eedle")
    render_async(view)
    assert eventually(fn -> has_element?(view, "#thread-find-count", "No matches") end, 5_000)
    search(view, "eedle")
    assert has_element?(view, "#thread-find-count", "1 of 3")
  end

  @tag spec: [
         "ontic.web.threads.req.thread_find",
         "ontic.web.threads.scenario.find_jumps_to_an_older_turn"
       ]
  test "Find counts the matches, lands on the newest and loads an older turn's window in one go",
       %{conn: conn, agent: agent} do
    {hsid, pointer} = transcript()
    row!(agent, %{harness_session_id: hsid, pointer: pointer})
    view = page(conn)

    assert has_element?(view, "#thread-find-keys[data-open=false]")
    refute has_element?(view, "#entry-msg-m-3")
    assert has_element?(view, "#show-earlier")

    view |> element("#thread-find-toggle") |> render_click()
    assert has_element?(view, "#thread-top #thread-find[data-band=top] #thread-find-input")
    assert has_element?(view, "#thread-find-toggle[aria-expanded=true]")
    assert has_element?(view, "#thread-find-keys[data-open=true]")

    search(view, "needle")
    assert has_element?(view, "#thread-find-count", "1 of 3")
    assert_push_event(view, "thread-find:reveal", %{id: "entry-msg-m-25", query: "needle"})

    # The prompt of turn 4 and the reply of turn 3 sit outside the window.
    view |> element("#thread-find-older") |> render_click()
    render_async(view)
    assert has_element?(view, "#thread-find-count", "2 of 3")
    assert_push_event(view, "thread-find:reveal", %{id: "entry-you-s-u-4"})
    assert has_element?(view, "#entry-you-s-u-4")

    # Enter steps older; the reply is now in a bounded centered window with Show newer.
    view |> element("#thread-find-form") |> render_submit(%{"dir" => "older"})
    assert has_element?(view, "#thread-find-count", "3 of 3")
    assert_push_event(view, "thread-find:reveal", %{id: "entry-msg-m-3"})
    assert has_element?(view, "#entry-msg-m-3")
    assert has_element?(view, "#show-newer")
    refute has_element?(view, "#show-earlier")

    # Shift+Enter steps back to the newest, which is already there.
    view |> element("#thread-find-form") |> render_submit(%{"dir" => "newer"})
    assert has_element?(view, "#thread-find-count", "2 of 3")

    search(view, "nothing like this")
    assert has_element?(view, "#thread-find-count", "No matches")
    assert has_element?(view, "#thread-find-older[disabled]")

    view |> element("#thread-find-input") |> render_keydown(%{"key" => "Escape"})
    refute has_element?(view, "#thread-find")
    assert has_element?(view, "#thread-find-toggle[aria-expanded=false]")

    # On phone Find opens from Session info, which More carries.
    view |> element("#thread-info") |> render_click()
    assert has_element?(view, "#session-info #thread-find-phone.desk\\:hidden")
    view |> element("#thread-find-phone") |> render_click()
    assert has_element?(view, "#thread-top #thread-find #thread-find-input")
    refute has_element?(view, "#session-info")
  end

  @tag spec: "ontic.web.threads.req.thread_find"
  test "Find lands on a match whose later turns are long, and on one the page has dropped",
       %{conn: conn, agent: agent} do
    {hsid, pointer} = transcript(14)
    row!(agent, %{harness_session_id: hsid, pointer: pointer})
    view = page(conn)
    view |> element("#thread-find-toggle") |> render_click()

    # Turn 22 is in the first window, but the page keeps only the end of it.
    for {query, id} <- [
          {"Turn 22 answers", "entry-msg-m-22"},
          {"Turn 9 answers", "entry-msg-m-9"},
          {"where is the", "entry-you-s-u-4"}
        ] do
      search(view, query)
      render_async(view)
      assert_push_event(view, "thread-find:reveal", %{id: ^id})
      assert has_element?(view, "#" <> id)
    end
  end

  @tag spec: "ontic.web.threads.req.linked_find"
  test "a linked machine's Find gets the ids of the entries and not their words",
       %{agent: agent} do
    {hsid, pointer} = transcript()
    row!(agent, %{harness_session_id: hsid, pointer: pointer})
    thread = OnticWeb.ThreadLive.Thread.load(env_slug())
    find = &OnticWeb.ThreadLive.Act.run(thread, "find", %{"query" => &1}, [:personal])

    assert {:ok, found} = find.("needle")

    assert found == %{
             "ids" => ["entry-msg-m-25", "entry-you-s-u-4", "entry-msg-m-3"],
             "more" => false
           }

    assert {:ok, %{"ids" => []}} = find.("n")
  end

  @tag spec: "ontic.runtime.session.req.handoff"
  test "Session info says a session started with a handoff and links the one before it",
       %{conn: conn, agent: agent} do
    {hsid, pointer} = transcript()

    first =
      row!(agent, %{harness_session_id: hsid, pointer: pointer, end_reason: :harness_switched})

    row!(agent, %{
      harness: :codex,
      model: "gpt-5.2",
      handoff_from_id: first.id,
      started_at: ~U[2026-12-09 08:10:00.000000Z],
      ended_at: ~U[2026-12-09 08:30:00.000000Z]
    })

    view = page(conn)
    view |> element("#thread-info") |> render_click()

    assert has_element?(
             view,
             "#session-info-handoff a#session-info-handoff-link[href='/sessions/#{first.id}']"
           )

    assert has_element?(view, "#session-info-handoff", "Continued from the one before.")
    assert has_element?(view, "#session-info-handoff-link", "Open previous session")
  end
end
