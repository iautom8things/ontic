defmodule OnticWeb.LinkedFirstLineTest do
  # A thread on another machine before its first message, its long prompts, and how its Inspector
  # opens, closes and comes back. annex sends what this machine tells of a thread of its own, so
  # both ends are read together.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.linked_first_line"

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, HostCatalog, ToolsHelpers}
  alias OnticWeb.ThreadLive.{Remote, Thread}

  setup :register_and_log_in_owner

  @base "/peer/v1/operator/threads/triage-pm"
  @path "/instances/annex/chat/triage-pm"

  setup do
    FleetStub.use_stub!(thread_backoff: [20])
    HostCatalog.put_for_test(%{profiles: %{claude: ["work", "personal"]}})
    {:ok, s: ToolsHelpers.seed!(), turns: start_supervised!({Agent, fn -> [] end})}
  end

  defp sse(event, data), do: "event: #{event}\ndata: #{Jason.encode!(data)}\n\n"

  # annex holds this machine's own Triage PM. The turns it has stand in `turns`, newest first.
  defp annex!(c, thread, page \\ %{}) do
    test = self()
    thread = Map.merge(Remote.thread_json(Thread.load("triage-pm"), nil), thread)
    page = Map.merge(%{"thread" => thread, "entries" => [], "cursor" => nil}, page)

    FleetStub.online!("annex", Map.put(FleetStub.snapshot(), "waiting", []), fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)

      case String.replace_prefix(conn.request_path, @base, "") do
        "/stream" ->
          {owner, ref} = conn.private.req_private.ontic_thread
          send(test, {:stream, owner, ref})
          send(owner, {:remote_thread, ref, {:data, sse("page", page)}})
          receive do: (:close_stream -> Plug.Conn.send_resp(conn, 200, ""))

        "/activity" ->
          Req.Test.json(conn, %{"turn" => turn(c.turns, conn.params["run"])})

        "/work/" <> _id ->
          Req.Test.json(conn, %{"messages" => [], "meta" => nil})

        _other ->
          Req.Test.json(conn, %{"outcome" => "ok"})
      end
    end)

    {:ok, view, _html} = live(c.conn, @path)
    assert_receive {:stream, owner, ref}
    {view, &send(owner, {:remote_thread, ref, &1})}
  end

  defp turn(turns, asked) do
    turns = Agent.get(turns, & &1)

    if asked in [nil, "latest"],
      do: List.first(turns),
      else: Enum.find(turns, &(&1["id"] == asked))
  end

  defp ran!(turns, id) do
    call = %{"call_id" => "c-" <> id, "tool" => "Bash", "verb" => "Ran", "status" => "completed"}
    Agent.update(turns, &[%{"id" => id, "done" => true, "calls" => [call]} | &1])
    %{"id" => id, "type" => "run", "label" => "Ran 1 command", "at" => at()}
  end

  defp at, do: DateTime.to_iso8601(DateTime.utc_now())

  defp said(view, selector) do
    view
    |> element(selector)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  test "an empty thread says here and over the link what it is and what comes first", c do
    {:ok, here, _html} = live(c.conn, "/chat/triage-pm")
    {there, send!} = annex!(c, %{})

    for part <- ["#thread-empty", "#thread-empty-runs", "#since-first"],
        do: assert(said(there, part) == said(here, part))

    refute has_element?(there, "[id^=thread-focus-]")

    row = %{"id" => "y1", "type" => "you", "text" => "Water the beds.", "at" => at()}
    send!.({:data, sse("entries", %{"entries" => [row]})})
    refute has_element?(there, "#thread-empty")
  end

  for status <- ["idle", "running"] do
    test "a thread without a word says the same with a session that is #{status}", c do
      page = %{"status" => unquote(status), "session_id" => Ecto.UUID.generate()}
      {view, _send} = annex!(c, %{}, page)
      assert has_element?(view, "#thread-empty #thread-empty-runs")
    end
  end

  @tag spec: "ontic.web.threads.req.linked_since"
  test "what happened since they were here takes the place of the empty page", c do
    waits = %{"id" => "since-pending", "text" => "2 holds wait on you", "ref" => nil}
    since = %{"items" => [waits], "from" => at(), "last" => nil}
    {view, _send} = annex!(c, %{}, %{"since" => since})
    assert has_element?(view, "#since-card", "2 holds wait on you")
    refute has_element?(view, "#thread-empty")
  end

  @tag spec: "ontic.web.threads.req.entries_stay_theirs"
  test "a linked thread whose connection came back leaves no row in the next one", c do
    row = %{"id" => "y1", "type" => "you", "text" => "Water the beds.", "at" => at()}
    {view, _send} = annex!(c, %{}, %{"entries" => [row]})
    assert has_element?(view, "#entries[data-stream] > #entry-y1")

    # LiveViewTest connects each page as a first visit, so the page is told that it came back.
    :sys.replace_state(view.pid, fn %{socket: socket} = state ->
      %{state | socket: Phoenix.Component.assign(socket, rejoining?: true)}
    end)

    # Before this machine's thread has read its own messages.
    refute render_patch(view, "/chat/triage-pm") =~ "Water the beds."
    assert has_element?(view, "#entries[data-stream]")
  end

  test "a new thread lands in its message field and says that the first message names it", c do
    record = %{"id" => Ecto.UUID.generate(), "title" => nil}
    {view, send!} = annex!(c, %{"new" => true, "record" => record, "project" => nil})
    assert has_element?(view, "#since-first", "Your first message names this thread.")
    assert has_element?(view, "[id^=thread-focus-][phx-mounted*=composer-input]")

    send!.({:closed, {:status, 403}})
    refute has_element?(view, "#thread-empty")
  end

  test "a long prompt is cut until Show all", c do
    text = String.duplicate("Water the beds. ", 400) <> "Then shut the gate."
    row = %{"id" => "y1", "type" => "you", "text" => text, "at" => at()}
    {view, send!} = annex!(c, %{}, %{"entries" => [row]})
    refute render(view) =~ "Then shut the gate."

    view |> element("[data-show-all]") |> render_click()
    assert render(view) =~ "Then shut the gate."
    refute has_element?(view, "[data-show-all]")

    # The row is drawn again with news, and stays open.
    send!.({:data, sse("entries", %{"entries" => [Map.put(row, "read_at", at())]})})
    assert render(view) =~ "Then shut the gate."
    refute has_element?(view, "[data-show-all]")

    send!.({:closed, {:status, 403}})
    render_click(view, "show_prompt", %{"id" => "y1"})
    refute render(view) =~ "Then shut the gate."
  end

  test "the key for Activity closes whatever stands in the Inspector's place", c do
    {view, _send} = annex!(c, %{})
    refute has_element?(view, "#thread[data-inspector-open]")

    for {event, params} <- [{"info", %{}}, {"inspect_tab", %{"tab" => "usage"}}] do
      render_click(view, event, params)
      assert has_element?(view, "#thread[data-inspector-open]")
      render_click(view, "toggle_inspector")
      refute has_element?(view, "#thread[data-inspector-open]")
    end

    render_click(view, "toggle_inspector")
    assert_patch(view, @path <> "?evidence=overview")
    render_click(view, "toggle_inspector")
    assert_patch(view, @path)
  end

  test "Activity comes back on the turn it was left on, with the way to the latest", c do
    rows = [ran!(c.turns, "run-1"), ran!(c.turns, "run-2")]
    {view, send!} = annex!(c, %{}, %{"entries" => rows})

    render_patch(view, @path <> "?evidence=run-2")
    render_async(view)
    refute has_element?(view, "#latest-evidence-portal")

    render_patch(view, @path <> "?evidence=run-1")
    render_async(view)
    assert has_element?(view, "#evidence-memory[data-run=run-1][data-view=list]")
    # An older Ontic names no helpers.
    assert has_element?(
             view,
             "#evidence-drawer",
             "To see helpers here, annex needs a newer Ontic."
           )

    assert has_element?(view, "#latest-evidence-portal")

    render_click(view, "inspect_tab", %{"tab" => "usage"})
    refute has_element?(view, "#latest-evidence-portal")
    render_click(view, "inspect_tab", %{"tab" => "evidence"})
    assert_patch(view, @path <> "?evidence=run-1")

    # Once more it shows the thread's work, which it comes back to as well, and then the turn.
    render_click(view, "inspect_tab", %{"tab" => "evidence"})
    assert_patch(view, @path <> "?evidence=overview")
    render_click(view, "inspect_tab", %{"tab" => "usage"})
    render_click(view, "inspect_tab", %{"tab" => "evidence"})
    assert_patch(view, @path <> "?evidence=overview")
    refute has_element?(view, "#latest-evidence-portal")
    render_click(view, "inspect_tab", %{"tab" => "evidence"})
    assert_patch(view, @path <> "?evidence=run-1")

    # What the page may no longer show is not come back to.
    send!.({:closed, {:status, 403}})
    render_click(view, "inspect_tab", %{"tab" => "evidence"})
    assert_patch(view, @path <> "?evidence=latest")
  end

  test "the open turn's line closes Activity", c do
    rows = [ran!(c.turns, "run-1"), ran!(c.turns, "run-2")]
    tally = %{"refs" => 0, "commands" => 1, "facts" => 0}
    rows = for row <- rows, do: Map.put(row, "tally", tally)
    {view, _send} = annex!(c, %{}, %{"entries" => rows})

    for id <- ["run-1", "run-2"] do
      view |> element("##{id}-evidence") |> render_click()
      assert_patch(view, @path <> "?evidence=" <> id)
      render_async(view)
      assert has_element?(view, "##{id}-evidence[aria-expanded=true]")
      assert has_element?(view, "[id$=-evidence][aria-expanded=true]")
    end

    assert has_element?(view, "#run-1-evidence[aria-expanded=false]")
    view |> element("#run-2-evidence") |> render_click()
    assert_patch(view, @path)
    refute has_element?(view, "#evidence-drawer")
    assert has_element?(view, "#run-2-evidence[aria-expanded=false]")

    # Latest opens the line of the turn it turns out to be.
    render_patch(view, @path <> "?evidence=latest")
    render_async(view)
    assert has_element?(view, "#run-2-evidence[aria-expanded=true]")

    # The thread's work is no turn, so no line is open.
    render_patch(view, @path <> "?evidence=overview")
    render_async(view)
    refute has_element?(view, "[id$=-evidence][aria-expanded=true]")
  end

  @tag spec: "ontic.web.threads.req.activity_turns"
  test "Activity names each turn there, and a line leads to its turn and back", c do
    tally = %{"refs" => 0, "commands" => 2, "facts" => 0}
    rows = [ran!(c.turns, "run-1"), ran!(c.turns, "run-2")]
    {view, _send} = annex!(c, %{}, %{"entries" => Enum.map(rows, &Map.put(&1, "tally", tally))})
    render_patch(view, @path <> "?evidence=overview")
    render_async(view)

    assert has_element?(view, "#activity-turns #call-c-run-2")
    refute has_element?(view, "#activity-turn-run-2")
    view |> element("#activity-older #activity-turn-run-1", "2 commands") |> render_click()
    assert_patch(view, @path <> "?evidence=run-1")
    render_async(view)
    assert has_element?(view, "#evidence-work #call-c-run-1")
    view |> element("#evidence-all") |> render_click()
    assert_patch(view, @path <> "?evidence=overview")
  end

  test "an agent's transcript opens on its own when no turn there has steps", c do
    {view, _send} = annex!(c, %{})
    render_patch(view, @path <> "?evidence=latest&work=w-1")
    render_async(view)
    assert has_element?(view, "#subagent-drawer")
    refute has_element?(view, "#evidence-drawer")
    assert has_element?(view, "#evidence-memory[data-view='subagent:w-1']")

    render_patch(view, @path)
    refute has_element?(view, "#subagent-drawer")
  end

  test "a fact in a line of prose reads as its value, or all of it from an older Ontic", _c do
    fact = %{"text" => "Pump, house, blue", "state" => "known", "marks" => []}
    label = &OnticWeb.ThreadComponents.prose_label(Remote.cited_facts(%{"f-1" => &1})["f-1"])
    assert label.(fact) == "Pump, house, blue"
    assert label.(Map.put(fact, "value", "blue")) == "blue"
    assert String.length(label.(Map.put(fact, "value", String.duplicate("b", 40)))) == 28
  end
end
