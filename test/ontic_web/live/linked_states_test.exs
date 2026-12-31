defmodule OnticWeb.LinkedStatesTest do
  # What the page of a thread on another machine says while it starts, waits or fails
  # (ontic.web.threads.req.linked_states).
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.linked_states"

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, ToolsHelpers}

  @slug "/peer/v1/operator/threads/triage-pm"

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!(thread_backoff: [10])
    ToolsHelpers.seed!()
    :ok
  end

  defp page(fields \\ %{}) do
    Map.merge(
      %{
        "thread" => %{
          "slug" => "triage-pm",
          "kind" => "chat",
          "name" => "Triage PM",
          "harness" => "claude",
          "model" => "opus",
          "profile" => "work",
          "domain" => "work",
          "permission" => "ask"
        },
        "entries" => [%{"id" => "you-m-0", "type" => "you", "text" => "Where is the fix?"}],
        "cursor" => "older",
        "status" => "idle"
      },
      fields
    )
  end

  # annex, whose thread stream sends `page` or closes with that status. `answer` gives the status
  # and the JSON of every other call.
  defp annex!(page, answer \\ fn _method, _path -> {200, %{"outcome" => "ok"}} end) do
    test = self()

    FleetStub.online!("annex", Process.get(:snapshot, FleetStub.snapshot()), fn conn ->
      if String.ends_with?(conn.request_path, "/stream") do
        {owner, ref} = conn.private.req_private.ontic_thread
        send(test, {:stream, owner, ref})
        if is_integer(page), do: Plug.Conn.send_resp(conn, page, ""), else: stay(conn, page)
      else
        {status, json} = answer.(conn.method, conn.request_path <> "?" <> conn.query_string)
        conn |> Plug.Conn.put_status(status) |> Req.Test.json(json)
      end
    end)
  end

  defp stay(conn, page) do
    {owner, ref} = conn.private.req_private.ontic_thread
    send(owner, {:remote_thread, ref, {:data, sse("page", page)}})
    receive do: (:close_stream -> Plug.Conn.send_resp(conn, 200, ""))
  end

  defp sse(event, data), do: "event: #{event}\ndata: #{Jason.encode!(data)}\n\n"

  # Nothing waits for the owner there, since that would win in the header.
  defp nothing_asked!,
    do: Process.put(:snapshot, Map.merge(FleetStub.snapshot(), %{"waiting" => [], "holds" => []}))

  defp header(view), do: view |> element("#thread-header") |> render()

  defp open!(conn, slug \\ "triage-pm") do
    {:ok, view, _html} = live(conn, "/instances/annex/chat/" <> slug)
    assert_receive {:stream, owner, ref}
    {view, &send(owner, {:remote_thread, ref, {:data, sse(&1, &2)}})}
  end

  test "a session that starts there says so, and a call that waits shows the orange lamp", %{
    conn: conn
  } do
    annex!(page(%{"status" => "starting", "begins" => true}))
    {view, emit} = open!(conn)
    assert has_element?(view, "#starting", "Starting a session on")

    # Triage PM on annex has an ask open, so its thread waits for the owner.
    live = %{"text" => "Waiting on you", "waiting" => true}
    emit.("status", %{"status" => "running", "live" => live})
    refute has_element?(view, "#starting")
    assert has_element?(view, "#work-row-text .o-lamp, #work-row-text [data-lamp]")
    refute has_element?(view, "#work-row .o-live-dot")

    # The agent works on beside the ask.
    emit.("status", %{"status" => "running", "live" => %{"text" => "Reading the plan"}})
    assert has_element?(view, "#work-row .o-live-dot")
  end

  for {who, begins} <- [{"there", %{"begins" => false}}, {"on an older Ontic", %{}}] do
    @begins begins
    test "a session that only started #{who} reads Idle until a message is on its way", %{
      conn: conn
    } do
      nothing_asked!()
      annex!(page(Map.put(@begins, "status", "starting")))
      {view, emit} = open!(conn)
      assert header(view) =~ "Idle"
      refute has_element?(view, "#starting")

      said = %{"id" => "you-m-1", "type" => "you", "text" => "Go on", "message_id" => "m-1"}
      emit.("entries", %{"entries" => [said]})
      assert header(view) =~ "Working"
      assert has_element?(view, "#starting", "Starting a session on")

      # That machine took it back, and later its session starts again with none.
      emit.("unsaid", %{"message_id" => "m-1"})
      assert header(view) =~ "Idle"
      emit.("status", %{"status" => "running"})
      assert header(view) =~ "Working"
      emit.("status", Map.put(@begins, "status", "starting"))
      assert header(view) =~ "Idle"
    end
  end

  test "a started session whose program works on reads Working", %{conn: conn} do
    nothing_asked!()
    annex!(page(%{"status" => "starting", "begins" => false}))
    {view, emit} = open!(conn)
    live = %{"work" => [], "works" => true}
    emit.("status", %{"status" => "starting", "begins" => false, "live" => live})
    assert header(view) =~ "Working"
    refute has_element?(view, "#starting")
    emit.("status", %{"status" => "starting", "live" => %{live | "works" => false}})
    assert header(view) =~ "Idle"
  end

  test "a first message that is refused there leaves the session Idle", %{conn: conn} do
    nothing_asked!()

    annex!(page(%{"status" => "starting", "begins" => false}), fn
      "POST", _path -> {422, %{"error" => "That login is not signed in."}}
      _method, _path -> {200, %{}}
    end)

    {view, _emit} = open!(conn)
    render_hook(view, "send", %{"text" => "Go on", "message_id" => "m-2"})
    render_async(view)
    assert header(view) =~ "Idle"
    refute has_element?(view, "#starting")
  end

  test "a message to a live session there does not say that one starts", %{conn: conn} do
    annex!(page())
    {view, emit} = open!(conn)
    assert has_element?(view, "#composer [data-session=true], #composer[data-session=true]")
    emit.("status", %{"status" => "ended"})
    assert has_element?(view, "#composer [data-session=false], #composer[data-session=false]")
  end

  test "a thread that is stuck as the page opens says so at once, unless they settled it since",
       %{
         conn: conn
       } do
    nothing_asked!()
    ended = %{"id" => "ended-s-1", "at" => "2026-12-09T09:00:00Z", "reason" => "crashed"}
    settled = %{"settled_at" => "2026-12-09T10:00:00Z"}
    annex!(page(%{"status" => nil, "ended" => Map.put(ended, "title", "Crashed")}))
    {view, emit} = open!(conn)
    assert header(view) =~ "Stuck"

    emit.("page", page(%{"status" => "idle"}))
    assert header(view) =~ "Idle"
    seen = put_in(page(%{"status" => nil, "ended" => ended}), ["thread", "chat"], settled)
    emit.("page", seen)
    refute header(view) =~ "Stuck"
  end

  test "a linked thread that something will wake has the alarm clock on its row", %{conn: conn} do
    agents =
      for agent <- FleetStub.snapshot()["agents"],
          do: if(agent["slug"] == "triage-pm", do: Map.put(agent, "guard_count", 1), else: agent)

    Process.put(:snapshot, Map.put(FleetStub.snapshot(), "agents", agents))
    annex!(page())
    {view, _emit} = open!(conn)
    assert has_element?(view, "#rail [data-guarded='1']", "1 timer, routine or pull request")
  end

  test "earlier messages that do not come say so in place, and Retry reads them", %{conn: conn} do
    fails = :atomics.new(1, [])

    annex!(page(), fn "GET", @slug <> _ ->
      if :atomics.add_get(fails, 1, 1) == 1,
        do: {500, %{}},
        else: {200, %{"entries" => [%{"id" => "you-m-1", "type" => "you", "text" => "Older"}]}}
    end)

    {view, _emit} = open!(conn)
    view |> element("#show-earlier") |> render_click()
    render_async(view)
    assert has_element?(view, "#earlier-failure", "Could not load earlier messages from annex.")
    refute has_element?(view, "#show-earlier")

    view |> element("#retry-earlier") |> render_click()
    render_async(view)
    refute has_element?(view, "#earlier-failure")
    assert has_element?(view, "#entry-you-m-1", "Older")
  end

  test "a thread that is gone there says so, and nothing asks for it again", %{conn: conn} do
    annex!(404)
    {view, _emit} = open!(conn, "crane-9")
    assert has_element?(view, "#remote-gone", "annex has no thread called crane-9.")
    refute has_element?(view, "#loading-history")
    refute_receive {:stream, _owner, _ref}, 100
  end

  test "a thread that fails to load there offers Retry after a few tries", %{conn: conn} do
    # Quick for the tries it counts, then slow, or it redraws faster than the test can read.
    FleetStub.use_stub!(thread_backoff: [10, 10, 10, 5_000])
    annex!(500)
    {view, _emit} = open!(conn, "crane-8")
    for _try <- 1..3, do: assert_receive({:stream, _owner, _ref})
    assert has_element?(view, "#history-failure", "Could not load messages from annex.")
    refute has_element?(view, "#loading-history")
    assert has_element?(view, "#retry-history")
  end

  test "a switch that is refused there says why by the pickers, until the next pick", %{
    conn: conn
  } do
    picks = :atomics.new(1, [])

    annex!(page(), fn "POST", @slug <> "/switch?" ->
      if :atomics.add_get(picks, 1, 1) == 1,
        do: {422, %{"error" => "Claude, spare has no quota left."}},
        else: {200, %{"outcome" => "switched", "note" => "This chat stays personal."}}
    end)

    {view, _emit} = open!(conn)
    render_hook(view, "pick_effort", %{"effort" => "high"})
    render_async(view)
    assert has_element?(view, "#composer-refusal", "Claude, spare has no quota left.")
    refute has_element?(view, "#toast-error")

    render_hook(view, "pick_effort", %{"effort" => "low"})
    render_async(view)
    refute has_element?(view, "#composer-refusal")
    assert has_element?(view, "#toast-info", "This chat stays personal.")
  end
end
