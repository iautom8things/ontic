defmodule OnticWeb.RemoteThreadLiveTest do
  # Another machine's live thread on this machine's page (FC3c): the
  # peer's Req stub answers its thread routes, and its stream's chunks go
  # straight to the page, as a socket would hand them over. Each test's
  # fleet, topic and stub are its own.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, ToolsHelpers}
  alias Ontic.Fleet.Store
  alias OnticWeb.{Nav, ThreadLive}

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!(thread_backoff: [20])
    %{s: ToolsHelpers.seed!()}
  end

  defp sse(event, data), do: "event: #{event}\ndata: #{Jason.encode!(data)}\n\n"

  defp page(fields \\ %{}) do
    Map.merge(
      %{
        "thread" => %{
          "slug" => "triage-pm",
          "kind" => "chat",
          "name" => "Triage PM",
          "mark" => %{"shape" => 2, "hue" => 3},
          "harness" => "claude",
          "model" => "opus",
          "profile" => "work",
          "domain" => "work",
          "permission" => "ask"
        },
        "entries" => [
          %{
            "id" => "you-m-0",
            "type" => "you",
            "text" => "Where is the tunnel fix?",
            "at" => "2026-12-09T09:00:00Z"
          },
          %{
            "id" => "msg-a-0",
            "type" => "agent",
            "text" => "It ships tonight on annex.",
            "head" => true,
            "done" => true,
            "at" => "2026-12-09T09:00:05Z"
          },
          %{
            "id" => "run-a-0",
            "type" => "run",
            "label" => "Evidence · 2 commands",
            "head" => false,
            "at" => "2026-12-09T09:00:06Z"
          }
        ],
        "cursor" => "older",
        "status" => "idle",
        "mode" => nil
      },
      fields
    )
  end

  # annex online with the stub's snapshot. Its thread stream sends `page`
  # first and stays open; the test gets {:stream, stub, owner, ref, query}
  # for each and closes one by sending the stub :close_stream.
  defp annex!(
         page \\ page(),
         earlier \\ [%{"id" => "you-m-old", "type" => "you", "text" => "An older question"}]
       ) do
    test = self()

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      case {conn.method, conn.request_path} do
        {"GET", "/peer/v1/operator/threads/" <> rest}
        when rest in ["triage-pm/stream", "bw-ev4/stream"] ->
          {owner, ref} = conn.private.req_private.ontic_thread
          send(test, {:stream, self(), owner, ref, conn.query_string})
          send(owner, {:remote_thread, ref, {:data, sse("page", page)}})

          receive do
            :close_stream -> Plug.Conn.send_resp(conn, 200, "")
          end

        # An older Ontic has no page for one item.
        {"GET", "/peer/v1/operator/threads/triage-pm/holds/" <> _ref} ->
          Plug.Conn.send_resp(conn, 404, "")

        {"GET", "/peer/v1/operator/threads/triage-pm"} ->
          send(test, {:read, conn.query_string})

          Req.Test.json(conn, %{
            "entries" => earlier,
            "cursor" => nil
          })

        {"POST", path} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          body = Jason.decode!(body)
          send(test, {:posted, path, body})

          mid = body["message_id"]

          case path do
            "/peer/v1/operator/threads/triage-pm/cancel" ->
              Req.Test.json(conn, %{"outcome" => "cancelled", "text" => "Edit me"})

            "/peer/v1/operator/threads/triage-pm/act/find" ->
              ids =
                case body["query"] do
                  "tunnel" -> ~w(entry-msg-a-0 entry-you-m-old)
                  "passkeys" -> ~w(entry-you-s-u-9 entry-you-s-u-8 entry-you-s-u-1)
                  _other -> []
                end

              Req.Test.json(conn, %{"ids" => ids, "more" => false})

            "/peer/v1/operator/threads/triage-pm/act/message" when mid == "m-gone" ->
              answer = %{"entry" => "you-m-old", "turn" => 3, "session" => "s-1"}
              Req.Test.json(conn, answer)

            "/peer/v1/operator/threads/triage-pm/permission" ->
              Req.Test.json(conn, %{"permission" => body["permission"], "mode" => "gate_answered"})

            "/peer/v1/operator/approvals/" <> _ ->
              Req.Test.json(conn, %{"outcome" => "decided"})

            "/peer/v1/operator/threads/triage-pm/send" when mid == "refused" ->
              send(test, {:refusing, self()})

              receive do
                :refuse -> Plug.Conn.send_resp(conn, 409, "")
              end

            "/peer/v1/operator/threads/triage-pm/send" when mid in ["m-broke", "m-off"] ->
              broke = if mid == "m-broke", do: "enoent"

              conn
              |> Plug.Conn.put_status(422)
              |> Req.Test.json(%{"error" => "No session on annex.", "broke" => broke})

            "/peer/v1/operator/threads/triage-pm/send" when mid == "m-start" ->
              receipt = "Accepted ced-1. Its PM starts it."
              Req.Test.json(conn, %{"outcome" => "duplicate", "receipt" => receipt})

            "/peer/v1/operator/threads/triage-pm/send" when mid == "m-decides" ->
              saved = %{"value" => "We're going with passkeys.", "change" => "c-1"}
              Req.Test.json(conn, %{"outcome" => "ok", "saved" => saved})

            _send_or_stop ->
              Req.Test.json(conn, %{"outcome" => "ok"})
          end
      end
    end)
  end

  defp open!(conn, path \\ "/instances/annex/chat/triage-pm") do
    {:ok, view, _html} = live(conn, path)
    assert_receive {:stream, stub, owner, ref, "limit=50&visits=page"}
    {view, %{stub: stub, owner: owner, ref: ref}}
  end

  defp emit(stream, event, data),
    do: send(stream.owner, {:remote_thread, stream.ref, {:data, sse(event, data)}})

  @thread_id "0197a000-0000-7000-8000-000000000001"

  # An act a test does not answer is one annex does not know.
  defp answered(answer, act) do
    answer.(act)
  rescue
    FunctionClauseError -> {404, ""}
  end

  # annex with one project thread. `answer` gets the act's name and body.
  defp annex_thread!(answer) do
    record = %{"id" => @thread_id, "title" => "Fix the tunnel"}

    annex_thread!(answer, record, %{
      "slug" => @thread_id,
      "name" => "Fix the tunnel",
      "record" => record,
      "project" => %{"name" => "Triage", "slug" => "triage", "domain" => "work"}
    })
  end

  defp annex_thread!(answer, record, fields) do
    test = self()
    thread = Map.merge(page()["thread"], fields)
    page = page(%{"thread" => thread})
    base = "/peer/v1/operator/threads/" <> thread["slug"]

    snapshot = Map.put(FleetStub.snapshot(), "capabilities", %{})

    FleetStub.online!("annex", snapshot, fn conn ->
      case {conn.method, String.replace_prefix(conn.request_path, base, "")} do
        {"GET", "/peer/v1/operator/tickets/one"} ->
          Req.Test.json(conn, answer.({:ticket, Plug.Conn.fetch_query_params(conn).query_params}))

        {"GET", "/stream"} ->
          {owner, ref} = conn.private.req_private.ontic_thread
          send(test, {:stream, self(), owner, ref, conn.query_string})
          send(owner, {:remote_thread, ref, {:data, sse("page", page)}})

          receive do
            :close_stream -> Plug.Conn.send_resp(conn, 200, "")
          end

        {"GET", "/activity"} ->
          Plug.Conn.send_resp(conn, 404, "")

        {"GET", "/turns/" <> seq} ->
          {status, body} = answer.({seq, Plug.Conn.fetch_query_params(conn).query_params})
          Plug.Conn.send_resp(conn, status, body)

        {"POST", "/switch"} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test, {:posted_switch, Jason.decode!(body)})
          Req.Test.json(conn, %{"outcome" => "switched"})

        {"POST", "/act/" <> act} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test, {:act, act, Jason.decode!(body)})

          case answered(answer, act) do
            %{} = changed -> Req.Test.json(conn, %{"record" => Map.merge(record, changed)})
            {status, body} -> Plug.Conn.send_resp(conn, status, body)
          end
      end
    end)
  end

  @tag spec: "ontic.web.threads.req.linked_lines"
  test "a dropped reply goes, and the lines of annex open their threads there", %{conn: conn} do
    annex!(page())
    {view, stream} = open!(conn)
    at = "2026-12-30T09:00:00Z"
    system = %{"type" => "system", "at" => at}

    emit(stream, "status", %{"status" => "running"})

    emit(stream, "entries", %{
      "entries" => [
        %{"id" => "msg-try-1", "type" => "agent", "text" => "First try.", "at" => at},
        Map.merge(system, %{"id" => "w-1", "text" => "It stopped early.", "open" => "crane-1"}),
        Map.merge(system, %{"id" => "s-1", "text" => "A swarm.", "icon" => "x\" onclick"}),
        %{
          "id" => "compact-1",
          "type" => "compact",
          "pre_tokens" => 182_000,
          "post_tokens" => 24_000,
          "at" => at
        }
      ]
    })

    assert has_element?(view, "#entry-msg-try-1", "First try.")
    emit(stream, "dropped", %{"ids" => ["msg-try-1", "made-up-try-1"]})
    refute has_element?(view, "#entry-msg-try-1")

    line = "#entry-w-1[data-row=traffic] a[href='/instances/annex/chat/crane-1']"
    assert has_element?(view, line, "Open thread")
    assert has_element?(view, "#entry-s-1", "A swarm.")
    refute has_element?(view, "#entry-s-1 a")
    assert has_element?(view, "#entry-compact-1", "182k → 24k")
    # Its summary stays there, so nothing opens it.
    refute has_element?(view, "#entry-compact-1 button")
  end

  @tag spec: "ontic.web.threads.req.seen_while_visible"
  test "a turn that ends while the window is hidden is read once it is in view", %{conn: conn} do
    annex!(Map.put(page(), "at", "2026-12-30T09:00:00Z"))
    {view, stream} = open!(conn)
    read = "/peer/v1/operator/threads/triage-pm/act/read"
    seen = element(view, "#thread [id^=thread-seen-][hidden][phx-hook$=InView]")
    hidden = &render_hook(seen, "visibility", %{"hidden" => &1})

    hidden.(false)
    assert_receive {:posted, ^read, %{"at" => "2026-12-30T09:00:00Z"}}, 2_000

    hidden.(true)
    emit(stream, "status", %{"status" => "running", "at" => "2026-12-30T09:01:00Z"})
    emit(stream, "status", %{"status" => "idle", "at" => "2026-12-30T09:02:00Z"})
    render(view)
    refute_receive {:posted, ^read, _}, 50

    hidden.(false)
    assert_receive {:posted, ^read, %{"at" => "2026-12-30T09:02:00Z"}}, 2_000
    hidden.(true)
    hidden.(false)
    refute_receive {:posted, ^read, %{"at" => "2026-12-30T09:02:00Z"}}, 50
  end

  @tag spec: "ontic.web.threads.req.quiet_answers"
  test "a change that no part of a thread on annex shows sends the browser nothing", %{conn: conn} do
    annex!()
    {view, _stream} = open!(conn)
    assert render(view) =~ "It ships tonight on annex."
    assert OnticWeb.QuietView.answers(view) == []

    assert OnticWeb.QuietView.answers(view, &OnticWeb.QuietView.new_snapshot/1) == []
  end

  @tag spec: ["ontic.web.threads.req.one_socket", "ontic.web.shell.req.live_rail"]
  test "Home after a thread on annex keeps the sidebar that stands there", %{conn: conn} do
    annex!()
    {view, _stream} = open!(conn)

    rail = fn ->
      :sys.get_state(view.pid).components |> elem(1) |> get_in([OnticWeb.Rail, "rail"])
    end

    before = rail.()
    assert is_integer(before)

    render_patch(view, "/")
    assert has_element?(view, "#home-lead")
    assert rail.() == before

    render_patch(view, "/instances/annex/chat/triage-pm")
    assert has_element?(view, "#nav-home:not([aria-current])")
    assert rail.() == before
  end

  @tag spec: "ontic.web.threads.req.thread_acts"
  test "a thread on annex is renamed, settled and archived there, each with its Undo", %{
    conn: conn
  } do
    now = DateTime.to_iso8601(DateTime.utc_now())

    annex_thread!(fn
      "rename" -> %{"title" => "Tunnel is back"}
      "settle" -> %{"settled_at" => now}
      "archive" -> %{"archived_at" => now}
      _undo -> %{}
    end)

    path = "/instances/annex/chat/" <> @thread_id
    {view, _stream} = open!(conn, path)
    assert has_element?(view, "#thread-copy-link[data-copy='#{path}']")

    view |> form("#thread-title-form", %{title: "Tunnel is back"}) |> render_submit()
    render_async(view)
    assert_received {:act, "rename", %{"title" => "Tunnel is back"}}
    assert view |> element("#thread-title") |> render() =~ "Tunnel is back"

    render_click(view, "archive_thread")
    render_async(view)
    assert has_element?(view, "#thread-archived")
    assert has_element?(view, "#thread-archived-line")
    render_click(view, "unarchive_thread")
    render_async(view)
    refute has_element?(view, "#thread-archived")

    render_click(view, "thread_settle")
    render_async(view)
    assert_patch(view, "/")
    assert render(view) =~ "Settled"

    render_click(view, "shell_linked_undo", %{
      instance: "annex",
      slug: @thread_id,
      act: "unsettle",
      to: path
    })

    assert_receive {:act, "unsettle", _}
    assert_redirect(view, path)
  end

  @tag spec: "ontic.web.threads.req.place_button"
  test "the place button opens its menu at itself, and the move runs on annex", %{conn: conn} do
    place = %{
      "projects" => [
        %{"id" => "p-1", "name" => "Triage", "domain" => "work"},
        %{"id" => "p-2", "name" => "Billing", "domain" => "work"}
      ],
      "project" => "p-1",
      "path" => "/src/triage",
      "name" => "triage",
      "own" => false,
      "comes" => "The whole conversation comes along."
    }

    folders = [%{"path" => "/src/billing", "name" => "billing", "branch" => "main"}]
    note = "2 files with uncommitted changes stay behind in triage."

    annex_thread!(fn
      "place" -> {200, Jason.encode!(place)}
      "place_folders" -> {200, Jason.encode!(%{"repo" => true, "folders" => folders})}
      "place_left" -> {200, Jason.encode!(%{"notes" => [note]})}
      "place_go" -> %{"project_id" => "p-2"}
    end)

    {view, stream} = open!(conn, "/instances/annex/chat/" <> @thread_id)
    # An older Ontic there cannot move it.
    refute has_element?(view, "#composer-place-button")

    json = %{
      "slug" => @thread_id,
      "kind" => "chat",
      "name" => "Fix the tunnel",
      "takes" => ["place"],
      "record" => %{"id" => @thread_id, "title" => "Fix the tunnel"},
      "project" => %{"name" => "Triage", "slug" => "triage", "domain" => "work"}
    }

    emit(stream, "thread", json)
    assert has_element?(view, "#composer-place-button", "Triage on annex")

    view |> element("#composer-place-button") |> render_click()
    render_async(view)
    assert has_element?(view, "#place-project-p-1[aria-current=true]")
    view |> element("#place-project-p-2") |> render_click()
    render_async(view)
    assert has_element?(view, "#place-folder-0", "main")
    view |> element("#place-folder-0") |> render_click()
    render_async(view)
    assert has_element?(view, "#place-confirm", note)
    refute_received {:act, "place_go", _}
    view |> element("#place-move") |> render_click()
    render_async(view)
    assert_received {:act, "place_go", %{"project" => "p-2", "path" => "/src/billing"}}
    refute has_element?(view, "#place-sheet")

    # This machine has no project of that repo.
    view |> element("#composer-place-button") |> render_click()
    render_async(view)
    assert has_element?(view, "#place-machine-annex[aria-current=true]")
    here = "#place-machine-" <> Ontic.Instances.name()
    assert has_element?(view, here <> "[disabled]")
    render_click(view, "close_composer_picker")

    # What waits for the turn there says so here, and only while it runs.
    words = "Moves to Billing, folder billing after this turn."
    waits = %{"kind" => "after_turn", "words" => words}
    emit(stream, "thread", Map.put(json, "place", waits))
    refute has_element?(view, "#composer-place-line")
    emit(stream, "status", %{"status" => "running", "session_id" => "s-1"})
    assert has_element?(view, "#composer-place-line", words)
    assert has_element?(view, "#place-stop-now")
  end

  @tag spec: "ontic.web.threads.req.went_on"
  test "when a linked thread moves here the page opens it here, with what was sent on the way", %{
    conn: conn
  } do
    annex_thread!(fn _act -> %{} end)
    {view, stream} = open!(conn, "/instances/annex/chat/" <> @thread_id)
    new = Ecto.UUID.generate()
    here = Ontic.Instances.name()
    away = %{"move" => new, "instance" => here, "project" => "Triage", "at" => DateTime.utc_now()}

    thread = fn away ->
      %{
        "slug" => @thread_id,
        "kind" => "chat",
        "name" => "Fix the tunnel",
        "record" => %{"id" => @thread_id, "title" => "Fix the tunnel", "away" => away}
      }
    end

    emit(stream, "thread", thread.(Map.put(away, "state", "moving")))
    assert has_element?(view, "#composer-place-line", "Moving to Triage on #{here}.")
    render_hook(view, "send", %{"text" => "Where do you run?", "message_id" => "m-where"})
    refute has_element?(view, "#entries", "Where do you run?")

    emit(stream, "thread", thread.(Map.merge(away, %{"state" => "gone", "slug" => new})))
    assert_push_event(view, "composer:carry", %{to: ^new, sent: [%{text: "Where do you run?"}]})
    assert_redirect(view, "/chat/" <> new)
  end

  @tag spec: "ontic.web.threads.req.thread_acts"
  test "Stop and send, the queue's keys and Retry go to annex, and End says it stops the watches",
       %{
         conn: conn
       } do
    annex_thread!(fn
      "send_now" ->
        {200, ~s({"outcome":"sent"})}

      "take_back" ->
        {200, ~s({"message_id":"m-9","text":"Edit me"})}

      "retry_list" ->
        {200, Jason.encode!(%{allowed: [retry_row("work"), retry_row("personal")], refused: []})}

      "retry" ->
        {200, ~s({"on":"Claude, personal"})}
    end)

    {view, stream} = open!(conn, "/instances/annex/chat/" <> @thread_id)

    queued = %{
      "id" => "you-m-9",
      "type" => "you",
      "text" => "Then this",
      "queued" => true,
      "message_id" => "m-9"
    }

    emit(stream, "status", %{"status" => "running"})
    emit(stream, "entries", %{"entries" => [queued]})
    view |> element("#send-now-m-9") |> render_click()
    assert_receive {:act, "send_now", %{"message_id" => "m-9"}}

    render_hook(view, "pull_latest_queued", %{})
    render_async(view)
    assert_receive {:act, "take_back", _}
    assert_push_event(view, "composer:restore", %{text: "Edit me"})
    render_hook(view, "send_oldest_queued", %{})
    assert_receive {:act, "send_now", body} when body == %{}

    render_click(view, "info")
    assert has_element?(view, "#session-info-danger", "stops its timers and PR watches")
    assert has_element?(view, "#end-session", "End and stop timers")

    emit(stream, "status", %{"status" => "ended"})
    assert has_element?(view, "#thread-state[data-presence=off]")

    emit(stream, "ended", %{
      "id" => "ended-s-1",
      "reason" => "quota",
      "title" => "Claude hit its quota",
      "next" => "Your next message starts a new session.",
      "retryable" => true
    })

    assert_receive {:act, "retry_list", _}
    render_async(view)
    assert has_element?(view, "#thread-state[data-presence=stuck]")
    # This machine names no Operator that a page here reaches.
    refute has_element?(view, "#ended-s-1-diagnose")
    view |> element("#ended-s-1-retry-form") |> render_change(%{pair: "claude:personal"})
    view |> element("#ended-s-1-retry") |> render_click()
    assert_receive {:act, "retry", %{"pair" => "claude:personal"}}
    render_async(view)
    assert render(view) =~ "Running the interrupted turn again on Claude, personal."
  end

  @tag spec: "ontic.web.threads.req.linked_commands"
  test "/btw, /decide and /remember run on annex, and a refusal keeps the words", %{conn: conn} do
    test = self()
    view_json = &%{thread_id: @thread_id, status: &1, error: nil, turns: &2}
    turn = &%{id: "t-1", question: "How many tests?", answer: &1, status: &2}

    annex_thread!(fn
      "decide" ->
        send(test, {:deciding, self()})

        receive do
          answer -> answer
        end

      "side_ask" ->
        {200, Jason.encode!(view_json.("thinking", [turn.("", "thinking")]))}

      "remember" ->
        {200, ~s({"words":"Remembered as a trap","value":"Large files.","change":"c-2"})}

      _undo_or_close ->
        {200, "{}"}
    end)

    {view, stream} = open!(conn, "/instances/annex/chat/" <> @thread_id)
    assert has_element?(view, "#composer-slash")
    say = &render_hook(view, "send", %{"text" => &1, "message_id" => &2})

    # A side chat someone else asked for opens nothing here.
    emit(stream, "side", view_json.("ready", [turn.("Four", "done")]))
    refute has_element?(view, "#side-chat")

    say.("/btw How many tests?", "m-1")
    assert_receive {:act, "side_ask", %{"question" => "How many tests?"}}
    render_async(view)
    assert_push_event(view, "composer:sent", %{message_id: "m-1"})
    assert has_element?(view, "#side-chat article", "How many tests?")
    emit(stream, "side", view_json.("ready", [turn.("Four tests.", "done")]))
    assert has_element?(view, "#side-chat [data-status=done]", "Four tests.")

    view |> form("#side-chat-form", %{question: "And now?"}) |> render_submit()
    assert_receive {:act, "side_ask", %{"question" => "And now?"}}
    render_async(view)
    assert_push_event(view, "side:asked", %{})
    view |> element("#side-chat-close") |> render_click()
    assert_receive {:act, "side_close", _}
    refute has_element?(view, "#side-chat")

    say.("/decide Login: Use passkeys", "m-2")
    assert_receive {:act, "decide", %{"text" => "Login: Use passkeys", "message_id" => "m-2"}}
    assert_receive {:deciding, stub}
    send(stub, {422, ~s({"error":"Decision not saved. Use a new topic."})})
    render_async(view)
    assert_push_event(view, "composer:refused", %{message_id: "m-2"})
    assert has_element?(view, "#composer-error", "Decision not saved.")

    say.("/decide Login: Use passkeys", "m-3")
    assert_receive {:deciding, stub}
    send(stub, {200, ~s({"value":"Login: Use passkeys","change":"c-1"})})
    render_async(view)
    assert_push_event(view, "composer:sent", %{message_id: "m-3"})
    assert has_element?(view, "#decision-receipt", "Use passkeys")
    effects = "#decision-effects[href='/instances/annex/projects/triage?tab=truth']"
    assert has_element?(view, effects, "See effects")
    view |> element("#decision-undo") |> render_click()
    assert_receive {:act, "undo_saved", %{"change" => "c-1"}}
    render_async(view)
    refute has_element?(view, "#decision-receipt")

    say.("/remember trap: The test inbox drops large files.", "m-4")
    assert_receive {:act, "remember", %{"text" => "trap: The test inbox drops large files."}}
    render_async(view)
    assert has_element?(view, "#memory-receipt", "Remembered as a trap")
    view |> element("#memory-undo") |> render_click()
    assert_receive {:act, "undo_saved", %{"change" => "c-2"}}
    render_async(view)
    refute has_element?(view, "#memory-receipt")
  end

  @tag spec: "ontic.web.threads.req.linked_find"
  test "Find looks on annex, lands on the newest match and reads back to an older one", %{
    conn: conn
  } do
    annex!()
    {view, _stream} = open!(conn)
    assert has_element?(view, "#thread-find-keys[data-open=false]")
    view |> element("#thread-find-toggle") |> render_click()
    assert has_element?(view, "#thread-top #thread-find-input")
    look = &(view |> element("#thread-find-form") |> render_change(%{"find" => %{"q" => &1}}))

    # One letter looks for nothing.
    look.("t")
    refute_received {:posted, _path, _body}

    look.("tunnel")

    assert_receive {:posted, "/peer/v1/operator/threads/triage-pm/act/find",
                    %{"query" => "tunnel"}}

    render_async(view)
    assert has_element?(view, "#thread-find-count", "1 of 2")
    assert_push_event(view, "thread-find:reveal", %{id: "entry-msg-a-0", query: "tunnel"})
    refute_received {:read, _query}

    view |> element("#thread-find-older") |> render_click()
    assert_receive {:read, _query}
    render_async(view)
    assert has_element?(view, "#thread-find-count", "2 of 2")
    assert_push_event(view, "thread-find:reveal", %{id: "entry-you-m-old"})
    assert has_element?(view, "#entry-you-m-old")

    look.("nothing like this")
    render_async(view)
    assert has_element?(view, "#thread-find-count", "No matches")
    view |> element("#thread-find-close") |> render_click()
    refute has_element?(view, "#thread-find")

    render_click(view, "info")
    view |> element("#thread-find-phone") |> render_click()
    assert has_element?(view, "#thread-find")
    refute has_element?(view, "#session-info")
  end

  @tag spec: "ontic.web.threads.req.linked_find"
  test "Find lands on what the owner wrote while the page was open", %{conn: conn} do
    annex!()
    {view, stream} = open!(conn)

    for {text, mid} <- [{"Use passkeys", "m-1"}, {"And tests", "m-2"}, {"Passkeys only", "m-3"}] do
      render_hook(view, "send", %{"text" => text, "message_id" => mid})
      render_async(view)
      said = %{"id" => "you-" <> mid, "type" => "you", "message_id" => mid, "text" => text}
      emit(stream, "entries", %{"entries" => [said]})
    end

    view |> element("#thread-find-toggle") |> render_click()
    view |> element("#thread-find-form") |> render_change(%{"find" => %{"q" => "passkeys"}})
    render_async(view)
    assert has_element?(view, "#thread-find-count", "1 of 3")
    assert_push_event(view, "thread-find:reveal", %{id: "entry-you-m-3"})
    view |> element("#thread-find-older") |> render_click()
    assert_push_event(view, "thread-find:reveal", %{id: "entry-you-m-1"})
    refute_received {:read, _query}
    refute render(view) =~ "Could not find that message here."
  end

  @tag spec: "ontic.web.threads.req.linked_messages"
  test "a reference to a message by the id it was sent with asks annex where it is", %{conn: conn} do
    annex!()
    {view, _stream} = open!(conn, "/instances/annex/chat/triage-pm?message=you-m-gone")
    path = "/peer/v1/operator/threads/triage-pm/act/message"
    assert_receive {:posted, ^path, %{"message_id" => "m-gone"}}
    render_async(view)
    assert_receive {:read, query}
    assert query =~ "seq=3"
    render_async(view)
    assert has_element?(view, "#entry-you-m-old")
  end

  @tag spec: "ontic.web.threads.req.linked_states"
  test "a session that ended by a switch reads Off at once", %{conn: conn} do
    annex_thread!(fn _act -> {200, "{}"} end)
    {view, stream} = open!(conn, "/instances/annex/chat/" <> @thread_id)
    emit(stream, "status", %{"status" => "idle"})
    assert has_element?(view, "#thread-state[data-presence=idle]")

    text = "This session ended at 9:35 PM when you switched."
    line = %{"id" => "sys-end-s-1", "type" => "system", "text" => text}
    emit(stream, "entries", %{"entries" => [line]})
    emit(stream, "status", %{"status" => "ended"})
    assert has_element?(view, "#thread-state[data-presence=off]")
    assert has_element?(view, "#entry-sys-end-s-1", text)
  end

  @tag spec: "ontic.web.threads.req.linked_info"
  test "Session info moves annex's thread, starts it fresh and says what stays there", %{
    conn: conn,
    s: s
  } do
    annex_thread!(fn
      "projects" ->
        projects = [%{id: s.triage.id, name: "Triage there", domain: "work"}]
        {200, Jason.encode!(%{projects: projects, current: nil})}

      "attach_project" ->
        %{}

      "fresh" ->
        {200, ~s({"outcome":"fresh"})}

      "refresh_models" ->
        {200, ~s({"on":"Claude, work"})}
    end)

    {view, stream} = open!(conn, "/instances/annex/chat/" <> @thread_id)

    row = &%{"value" => &1, "label" => &2, "harness" => &3}

    emit(stream, "thread", %{
      "slug" => @thread_id,
      "name" => "Fix the tunnel",
      "cwd" => "/srv/tunnel",
      "harness" => "claude",
      "profile" => "work",
      "domain" => "work",
      "record" => %{"id" => @thread_id, "title" => "Fix the tunnel"},
      "switch" => %{
        "label" => "Opus",
        "models" => [
          Map.merge(row.("claude:work:opus", "Opus", "claude"), %{"current" => true}),
          Map.merge(row.("claude:work:sol", "Sol", "claude"), %{"daybreak" => true})
        ],
        "others" => [row.("codex:work:gpt", "Codex", "codex")],
        "tiers" => [%{"id" => "fast", "name" => "Fast"}],
        "tier" => nil,
        "daybreak" => false
      }
    })

    emit(stream, "status", %{"status" => "idle"})
    view |> element("#composer-fast") |> render_click()
    assert_receive {:posted_switch, %{"tier" => "fast"}}

    mark = &"#composer-model-picker-menu [data-value='claude:work:#{&1}'] [data-daybreak-glyph]"
    assert has_element?(view, mark.("sol"))
    refute has_element?(view, mark.("opus"))
    toggle = "#composer-daybreak[data-no-optimistic][aria-pressed=false]"
    view |> element(toggle) |> render_click()
    assert_receive {:posted_switch, %{"daybreak" => "on"}}

    render_click(view, "info")
    render_async(view)
    assert has_element?(view, "#session-info-elsewhere", "active timers show on annex")
    assert has_element?(view, "#session-info-folder-copy")
    refute has_element?(view, "#session-info-folder-open")

    view |> element("#session-info-project-" <> s.triage.id) |> render_click()
    assert_receive {:act, "attach_project", %{"id" => id}} when id == s.triage.id
    view |> element("#session-info-group-new") |> render_click()
    assert Ontic.ThreadGroups.group_of({:peer, "annex", "thread:" <> @thread_id})
    view |> element("#session-info-group-leave") |> render_click()
    refute Ontic.ThreadGroups.group_of({:peer, "annex", "thread:" <> @thread_id})

    view |> element("#harness-select-phone-menu [data-value='codex:work:gpt']") |> render_click()
    assert_receive {:posted_switch, %{"pick" => "codex:work:gpt"}}
    view |> element("#refresh-models") |> render_click()
    render_async(view)
    assert render(view) =~ "Checking which models Claude, work offers."
    view |> element("#session-rotate") |> render_click()
    render_async(view)
    assert render(view) =~ "Fresh session ready"
    refute has_element?(view, "#session-info")
  end

  @tag spec: "ontic.web.threads.req.thread_place"
  test "a folder that annex tells by its name alone shows with no Copy", %{conn: conn} do
    annex_thread!(fn _act -> {200, "{}"} end)
    {view, stream} = open!(conn, "/instances/annex/chat/" <> @thread_id)
    render_click(view, "info")

    emit(stream, "thread", %{
      "slug" => @thread_id,
      "name" => "Fix the tunnel",
      "cwd" => nil,
      "folder" => "tunnel",
      "record" => %{"id" => @thread_id, "title" => "Fix the tunnel"}
    })

    render_async(view)
    assert has_element?(view, "span#thread-cwd", "tunnel")
    assert has_element?(view, "#session-info-folder", "tunnel")
    refute has_element?(view, "#session-info-folder-copy")
  end

  @tag spec: "ontic.web.threads.req.linked_messages"
  test "a message of annex has its menu and Copy reply, and a reference opens the thread on it",
       %{conn: conn} do
    annex_thread!(fn "decide" -> {200, ~s({"value":"It ships tonight.","change":"c-1"})} end)
    path = "/instances/annex/chat/" <> @thread_id
    {view, stream} = open!(conn, path)
    refute has_element?(view, "[data-msg-more]")

    reply = %{
      "id" => "msg-a-1",
      "type" => "agent",
      "text" => "It ships **tonight**.",
      "head" => true,
      "done" => true,
      "reply" => true,
      "at" => "2026-12-09T09:00:05Z"
    }

    emit(stream, "entries", %{"entries" => [reply]})
    assert has_element?(view, "#msg-a-1-copy[data-run='msg-a-1']")
    view |> element("#msg-a-1-copy") |> render_hook("copy_reply", %{"id" => "msg-a-1"})
    assert_reply(view, %{text: "It ships **tonight**."})

    open = &render_hook(view, "msg_ctx_open", %{"kind" => &1, "id" => &2, "x" => 10, "y" => 20})
    open.("run", "msg-a-1")
    reference = path <> "?message=msg-a-1"
    assert has_element?(view, "#msg-ctx-reference[data-copy-menu='#{reference}']")
    for item <- ~w(quote comment copy side), do: assert(has_element?(view, "#msg-ctx-" <> item))

    render_hook(view, "msg_ctx_pick", %{"do" => "decision"})
    assert_receive {:act, "decide", %{"side" => "run", "message_id" => "msg-a-1"} = body}
    assert body["at"] == "2026-12-09T09:00:05Z"
    render_async(view)
    assert has_element?(view, "#decision-receipt", "It ships tonight.")

    # Send to another agent goes to a thread of this machine, with the quote.
    open.("you", "you-m-0")
    render_hook(view, "msg_ctx_pick", %{"do" => "forward"})
    assert has_element?(view, "#forward-message-sheet", "Where is the tunnel fix?")
    render_hook(view, "msg_forward_pick", %{"slug" => "triage-pm"})
    render_hook(view, "msg_forward_send", %{"note" => ""})
    assert_patch(view, "/chat/triage-pm")

    {:ok, view, _html} = live(conn, path <> "?message=msg-a-0")
    assert_push_event(view, "thread-find:reveal", %{id: "entry-msg-a-0"})
  end

  @tag spec: "ontic.web.threads.req.image_copy"
  test "an image of annex copies whole through this machine, from the thread and the viewer", %{
    conn: conn
  } do
    annex_thread!(fn _act -> {200, "{}"} end)
    {view, stream} = open!(conn, "/instances/annex/chat/" <> @thread_id)
    file = %{"id" => "abc", "name" => "Pier.jpg", "mime" => "image/jpeg"}
    file = Map.merge(file, %{"width" => 1200, "height" => 800})
    you = %{"id" => "you-m-9", "type" => "you", "text" => "", "at" => "2026-12-09T09:00:05Z"}
    emit(stream, "entries", %{"entries" => [Map.put(you, "attachments", [file])]})

    src = "/instances/annex/files/a/abc"
    assert has_element?(view, "#entries button[data-image='#{src}'] img[src='#{src}?thumb=1']")
    assert has_element?(view, "#entries [role=dialog] [data-copy-image='#{src}']")
    assert has_element?(view, "#entries [role=dialog] a[download='Pier.jpg'][href='#{src}']")

    # It has no words, so the menu holds what goes with the image.
    image = %{"src" => src, "name" => "Pier.jpg", "open" => nil}
    params = %{"kind" => "you", "id" => "you-m-9", "text" => "", "x" => 1, "y" => 2}
    render_hook(view, "msg_ctx_open", Map.put(params, "image", image))
    assert has_element?(view, "#msg-ctx-image-copy[data-copy-image='#{src}']")
    refute has_element?(view, "#msg-ctx-quote")
  end

  @tag spec: "ontic.web.threads.req.entity_links"
  test "what a message of annex links opens on annex", %{conn: conn} do
    annex_thread!(fn _act -> {404, ""} end)
    {view, stream} = open!(conn, "/instances/annex/chat/" <> @thread_id)

    links = [
      {"/projects/triage", "/instances/annex/projects/triage"},
      {"/chat/triage-pm", "/instances/annex/chat/triage-pm"},
      {"/sessions/" <> @thread_id, "/instances/annex/sessions/" <> @thread_id},
      {"/artifacts?item=p-0011aabb", "/artifacts?item=annex--p-0011aabb"},
      {"/artifacts?q=draws", "/artifacts?machine=annex&q=draws"},
      {"/prs?state=ready", "/prs?instance=annex&state=ready"},
      {"/schedules", "/schedules"},
      {"/files/a/work-1.png", "/instances/annex/files/a/work-1.png"},
      {"/agents/triage-pm", "/instances/annex/agents/triage-pm"}
    ]

    text =
      Enum.map_join(links, " ", fn {url, _href} -> "[it](#{url})" end) <>
        " [its use](/usage) and triage-pm"

    emit(stream, "entries", %{
      "entries" => [
        %{
          "id" => "msg-a-1",
          "type" => "agent",
          "text" => text,
          "head" => true,
          "done" => true,
          "at" => "2026-12-09T09:00:05Z"
        }
      ]
    })

    message = view |> element("#msg-a-1-text") |> render() |> LazyHTML.from_fragment()

    assert message |> LazyHTML.query("a") |> LazyHTML.attribute("href") ==
             Enum.map(links, &elem(&1, 1))

    # Nobody gets to its use page from here, and a bare slug of it is known by its names alone.
    assert message |> LazyHTML.text() =~ "its use Not reachable from here and triage-pm"
  end

  @tag spec: "ontic.web.threads.req.ticket_chips"
  test "a ticket a message of annex names opens in the drawer, read from annex", %{conn: conn} do
    annex_thread!(fn
      {:ticket, %{"board" => "harbour", "id" => "ab-12x", "domain" => "work"}} ->
        %{
          "board" => %{
            "slug" => "harbour",
            "name" => "Harbour",
            "domain" => "work",
            "state" => "ready"
          },
          "ticket" => %{
            "id" => "ab-12x",
            "title" => "Paint the pier",
            "status" => "open",
            "description" => "The **north** side first."
          },
          "blockers" => ["ab-9z"]
        }

      {:ticket, _gone} ->
        %{"ticket" => nil}
    end)

    {view, stream} = open!(conn, "/instances/annex/chat/" <> @thread_id)

    ticket = &%{"id" => &1, "board" => "harbour", "title" => "Paint the pier"}

    emit(stream, "entries", %{
      "entries" => [
        %{
          "id" => "msg-a-1",
          "type" => "agent",
          "text" => "See ab-12x, ab-77y, ab-5q, ab-xyz and [the pier](/tickets/harbour/ab-pqr).",
          "tickets" => [
            ticket.("ab-12x"),
            ticket.("ab-77y"),
            ticket.("ab-xyz"),
            Map.put(ticket.("ab-pqr"), "repo", "/tickets/harbour")
          ],
          "head" => true,
          "done" => true,
          "at" => "2026-12-09T09:00:05Z"
        }
      ]
    })

    # annex did not send ab-5q, which the link may not read, so it stays a word.
    refute has_element?(view, "#msg-a-1-text [data-ticket='ab-5q']")
    # No board here has the prefix. annex named the tickets, on its own board.
    there = "[phx-value-board='annex--harbour']"
    assert has_element?(view, "#msg-a-1-text button[data-ticket='ab-xyz']#{there}")
    assert has_element?(view, "#msg-a-1-text button[data-ticket='ab-pqr']#{there}", "the pier")
    view |> element("#msg-a-1-text button[data-ticket='ab-12x']") |> render_click()
    render_async(view)
    assert has_element?(view, "#ticket-drawer-title", "Paint the pier")
    assert has_element?(view, "#ticket-drawer-description strong", "north")
    assert has_element?(view, "#ticket-drawer-open[href='/tickets/annex--harbour/ab-12x']")

    view |> element("#msg-a-1-text button[data-ticket='ab-77y']") |> render_click()
    render_async(view)
    assert has_element?(view, "#ticket-drawer-missing")
    view |> element("#ticket-drawer-close") |> render_click()
    refute has_element?(view, "#ticket-drawer")
  end

  @tag spec: "ontic.web.threads.req.ticket_chips"
  test "in a session of annex the ticket leads to its page" do
    said = %{
      "id" => "msg-1",
      "type" => "agent",
      "text" => "See ab-12x.",
      "tickets" => [%{"id" => "ab-12x", "board" => "harbour", "title" => "Paint the pier"}]
    }

    assert [%{entries: [%{facts: facts}]}] =
             OnticWeb.SessionLive.Linked.turns(
               %{"turns" => [%{"seq" => 1, "entries" => [said]}]},
               "annex"
             )

    assert %{{:ticket, "ab-12x"} => %{href: "/tickets/annex--harbour/ab-12x"}} = facts
  end

  @tag spec: "ontic.web.threads.req.linked_turn"
  test "?turn= asks annex where the turn is and lands on it", %{conn: conn} do
    session = Ecto.UUID.generate()

    annex_thread!(fn
      {"3", %{"session" => ^session}} -> {200, ~s({"entry":"msg-a-0"})}
      {"4", _params} -> {200, ~s({"session":"#{session}"})}
      {"5", _params} -> {404, ~s({"error":"This thread has no such turn."})}
      {"6", _older} -> {404, ""}
    end)

    path = "/instances/annex/chat/" <> @thread_id <> "?turn="
    {:ok, view, _html} = live(conn, path <> "3&session=" <> session)
    assert_push_event(view, "thread-find:reveal", %{id: "entry-msg-a-0"}, 5_000)

    # The same on a page that is open already.
    render_patch(view, path <> "3&session=" <> session)
    assert_push_event(view, "thread-find:reveal", %{id: "entry-msg-a-0"}, 5_000)

    render_patch(view, path <> "5")
    render_async(view)
    assert render(view) =~ "That turn is not in this thread"
    render_patch(view, path <> "6")
    render_async(view)
    assert render(view) =~ "annex could not say where that turn is."
    render_patch(view, path <> "nonsense")

    render_patch(view, path <> "4")
    assert_redirect(view, "/instances/annex/sessions/#{session}#t-4", 5_000)
  end

  @tag spec: "ontic.web.threads.req.linked_header"
  test "the header opens annex's project, or this machine's own, and draws nothing that annex cannot do",
       %{conn: conn, s: s} do
    annex_thread!(fn _act -> {404, ""} end)
    path = "/instances/annex/chat/" <> @thread_id
    {view, stream} = open!(conn, path)

    project = fn slug, domain ->
      emit(stream, "thread", %{
        "slug" => @thread_id,
        "name" => "Fix the tunnel",
        "kind" => "chat",
        "record" => %{"id" => @thread_id, "title" => "Fix the tunnel"},
        "project" => %{"name" => "Triage", "slug" => slug, "domain" => domain}
      })
    end

    here = to_string(s.triage.domain)
    there = if here == "work", do: "personal", else: "work"
    href = &has_element?(view, "#thread-project[href='#{&1}']", "Triage")

    project.("triage", here)
    assert href.("/projects/triage")
    project.("only-there", here)
    assert href.("/instances/annex/projects/only-there")
    # A project of the other domain is another one that only has the same name.
    project.("triage", there)
    assert href.("/instances/annex/projects/triage")

    gone = ~w(thread-definition-phone thread-watch-pr thread-more-diff thread-more-preview
              artifacts-more)

    for id <- gone, do: refute(has_element?(view, "#" <> id))

    # An agent's own chat has no button by its name either.
    emit(stream, "thread", %{"slug" => "triage-pm", "name" => "Triage PM", "kind" => "chat"})
    refute has_element?(view, "#thread-definition")

    # The keys of a thread here: no Diff to open, and no words about one.
    render_hook(view, "toggle_diff", %{})
    refute has_element?(view, "#toast-info, #toast-error")
    render_hook(view, "toggle_inspector", %{})
    assert_patch(view, path <> "?evidence=overview")
  end

  defp retry_row(profile),
    do: %{
      harness: "claude",
      profile: profile,
      label: "Claude, " <> profile,
      domain: profile,
      headroom: 40.0
    }

  @tag spec: "ontic.web.threads.req.thread_acts"
  test "a snooze goes to annex as a moment by this machine's clock", %{conn: conn} do
    annex_thread!(fn "snooze" -> %{"snoozed_until" => "2099-01-01T09:00:00Z"} end)
    {view, _stream} = open!(conn, "/instances/annex/chat/" <> @thread_id)
    render_click(view, "thread_snooze", %{pick: "hour"})
    render_async(view)
    assert_received {:act, "snooze", %{"at" => at}}
    {:ok, at, 0} = DateTime.from_iso8601(at)
    assert_in_delta DateTime.diff(at, DateTime.utc_now()), 3600, 30
  end

  @tag spec: "ontic.web.threads.req.thread_section"
  test "a right click and More put a thread on annex away, Archive included", %{conn: conn} do
    now = DateTime.to_iso8601(DateTime.utc_now())
    annex_thread!(fn "archive" -> %{"archived_at" => now} end)
    {view, _stream} = open!(conn, "/instances/annex/chat/" <> @thread_id)
    right_click(view)
    assert has_element?(view, "#thread-section #thread-snooze-archive", "Archive thread")
    view |> element("#page-ctx-archive") |> render_click()
    render_async(view)
    assert_received {:act, "archive", _}
    assert has_element?(view, "#thread-archived")
  end

  @tag spec: "ontic.web.threads.req.thread_section"
  test "an agent's own chat on annex settles there, and has no Archive", %{conn: conn} do
    now = DateTime.to_iso8601(DateTime.utc_now())
    settled = Jason.encode!(%{chat: %{settled_at: now, snoozed_until: nil}})
    chat = %{"chat" => %{"settled_at" => nil, "snoozed_until" => nil}}
    annex_thread!(fn "chat_settle" -> {200, settled} end, %{}, chat)
    {view, _stream} = open!(conn)
    right_click(view)
    refute has_element?(view, "#page-ctx-archive")
    view |> element("#page-ctx-settle", "Settle thread") |> render_click()
    render_async(view)
    assert_received {:act, "chat_settle", _}
    assert_patch(view, "/")
    assert has_element?(view, "#toast-info", "Settled “Triage PM”.")
    assert has_element?(view, "#toast-info-undo[phx-value-act=chat_unsettle]")
  end

  @tag spec: "ontic.web.threads.req.thread_section"
  test "an older annex says so for an agent's own chat, and one that never settles offers none",
       %{
         conn: conn
       } do
    annex_thread!(fn "none" -> %{} end, %{}, %{})
    {view, stream} = open!(conn)
    right_click(view)
    view |> element("#page-ctx-tomorrow") |> render_click()
    render_async(view)
    assert_received {:act, "chat_snooze", %{"at" => _}}
    assert render(view) =~ "annex runs an older Ontic"

    emit(stream, "thread", Map.put(page()["thread"], "chat", nil))
    right_click(view)
    refute has_element?(view, "#page-ctx-settle")
    refute has_element?(view, "#thread-section")
  end

  defp right_click(view),
    do:
      view
      |> element("#page-snap")
      |> render_hook("menu", %{"x" => 700, "y" => 300, "href" => nil, "thread" => true})

  @tag spec: "ontic.web.threads.req.thread_acts"
  test "an older annex says so for one act, a refusal reads its words, and no tap is silent", %{
    conn: conn
  } do
    annex_thread!(fn
      "settle" -> {404, ""}
      "archive" -> {422, Jason.encode!(%{error: "This thread is gone."})}
    end)

    {view, _stream} = open!(conn, "/instances/annex/chat/" <> @thread_id)
    render_click(view, "thread_settle")
    render_async(view)
    assert render(view) =~ "annex runs an older Ontic"
    render_click(view, "archive_thread")
    render_async(view)
    assert render(view) =~ "This thread is gone."
    ExUnit.CaptureLog.capture_log(fn -> render_click(view, "no_such_tap") end)
    assert has_element?(view, "#toast-error", "That does not work on a thread of annex yet.")
  end

  @tag spec: ["ontic.web.threads.req.worker_card", "ontic.workers.federated_list"]
  test "a peer worker thread takes its card and stop action from that machine", %{conn: conn} do
    annex!(
      page(%{
        "thread" => %{
          "kind" => "worker",
          "ref" => "bw-ev4",
          "name" => "Fix the tunnel",
          "permission" => "ask"
        }
      })
    )

    assert %{ref: "bw-ev4"} = Ontic.Fleet.Remote.worker("annex", "bw-ev4")
    refute Ontic.Fleet.Remote.worker("annex", "bw-other")
    {view, _stream} = open!(conn, "/instances/annex/chat/bw-ev4")
    refute has_element?(view, "#thread-body[data-top]")

    assert has_element?(
             view,
             "#thread-top #thread-worker details[open] #worker-annex--bw-ev4",
             "ran mix test"
           )

    refute has_element?(view, "#thread-worker [id^=peer-session-row-]")
    assert has_element?(view, "#permission-switch[aria-checked=false]")

    Store.update("annex", fn peer ->
      update_in(peer.snapshot["workers"], fn [worker] ->
        [%{worker | "stage" => "checks", "last_action" => "ran mix precommit"}]
      end)
    end)

    Phoenix.PubSub.broadcast(
      Ontic.PubSub,
      Ontic.Fleet.Peer.topic(),
      {:fleet_changed, "annex", :snapshot}
    )

    assert Ontic.RuntimeCase.eventually(fn ->
             has_element?(view, "#worker-annex--bw-ev4-last", "ran mix precommit")
           end)

    refute has_element?(view, "#worker-annex--bw-ev4-track")
    view |> element("#worker-annex--bw-ev4-stop:not([data-confirm])") |> render_click()
    assert_receive {:posted, "/peer/v1/operator/workers/stop", %{"ticket_ref" => "bw-ev4"}}

    Store.update("annex", &Map.put(&1, :status, :offline))
    send(view.pid, :fleet_refreshed)
    assert has_element?(view, "#worker-annex--bw-ev4-stop[disabled]")
    assert has_element?(view, "#worker-annex--bw-ev4-down", "out of reach")
  end

  @tag spec: "ontic.web.threads.req.queued_mid_turn"
  test "what the running turn on annex adds stands over the messages that wait", %{conn: conn} do
    you = fn id, at, queued? ->
      %{
        "id" => "you-" <> id,
        "message_id" => id,
        "type" => "you",
        "text" => "Message " <> id,
        "at" => at,
        "queued" => queued?
      }
    end

    said = fn id ->
      %{
        "id" => id,
        "type" => "agent",
        "text" => id,
        "at" => "2026-12-09T09:05:00Z",
        "done" => true
      }
    end

    annex!(
      page(%{"entries" => [you.("a", "2026-12-09T09:00:00Z", false)], "status" => "running"})
    )

    {view, stream} = open!(conn)
    first = you.("b", "2026-12-09T09:01:00Z", true)
    second = you.("c", "2026-12-09T09:02:00Z", true)
    emit(stream, "entries", %{"entries" => [first]})
    emit(stream, "entries", %{"entries" => [second]})
    emit(stream, "entries", %{"entries" => [said.("msg-1")]})

    rows = fn ->
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#entries > *")
      |> LazyHTML.attribute("id")
      |> Enum.reject(&String.starts_with?(&1, "entry-day-"))
    end

    assert rows.() == ~w(entry-you-a entry-msg-1 entry-you-b entry-you-c)

    # Sent ahead of the older one, so its answer goes under it and the older one waits below.
    emit(stream, "entries", %{"entries" => [%{second | "queued" => false}]})
    emit(stream, "entries", %{"entries" => [said.("msg-2")]})
    assert rows.() == ~w(entry-you-a entry-msg-1 entry-you-c entry-msg-2 entry-you-b)

    emit(stream, "unsaid", %{"message_id" => "b"})
    emit(stream, "entries", %{"entries" => [said.("msg-3")]})
    assert rows.() == ~w(entry-you-a entry-msg-1 entry-you-c entry-msg-2 entry-msg-3)
  end

  @tag spec: "ontic.web.threads.req.remote_thread"
  test "Cancel on a peer restores the withdrawn text to the peer thread", %{conn: conn} do
    entry = %{
      "id" => "you-pending",
      "message_id" => "pending",
      "type" => "you",
      "text" => "Edit me",
      "queued" => true
    }

    annex!(page(%{"entries" => [entry], "status" => "running"}))
    {view, _} = open!(conn)
    view |> element("#cancel-queued-pending") |> render_click()

    assert_receive {:posted, "/peer/v1/operator/threads/triage-pm/cancel",
                    %{"message_id" => "pending"}}

    assert_push_event(view, "composer:restore", %{
      thread: "peer:annex--triage-pm",
      text: "Edit me"
    })

    refute has_element?(view, "#entry-you-pending")
  end

  @tag spec: ["ontic.web.threads.req.remote_thread", "ontic.web.shell.req.document_title"]
  test "the window says New chat, never an id, then the name the first message gives", %{
    conn: conn
  } do
    id = Ecto.UUID.generate()
    test = self()
    thread = %{"slug" => id, "kind" => "chat", "name" => "New thread"}

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      {owner, ref} = conn.private.req_private.ontic_thread
      send(test, {:stream, owner, ref})

      receive do
        :close_stream -> Plug.Conn.send_resp(conn, 200, "")
      end
    end)

    {:ok, view, _html} = live(conn, "/instances/annex/chat/" <> id)
    assert page_title(view) =~ "New chat"
    assert has_element?(view, "#thread-title", "New chat")

    assert_receive {:stream, owner, ref}
    say = &send(owner, {:remote_thread, ref, {:data, sse(&1, &2)}})
    say.("page", %{"thread" => thread, "entries" => [], "status" => nil})
    assert has_element?(view, "#thread-title", "New chat")
    assert page_title(view) =~ "New chat"

    say.("thread", %{thread | "name" => "Plan the winter backup"})
    assert has_element?(view, "#thread-title", "Plan the winter backup")
    assert page_title(view) =~ "Plan the winter backup"
  end

  @tag spec: "ontic.web.threads.req.remote_activity"
  test "Activity opens the newest turn and a call, and the turn's own line opens it too", %{
    conn: conn
  } do
    call = %{
      "call_id" => "c-1",
      "tool" => "Bash",
      "verb" => "Checked free space",
      "running" => "Checking free space",
      "clause" => "checked free space",
      "icon" => "hero-command-line-micro",
      "status" => "completed"
    }

    turn = %{
      "id" => "run-a-0",
      "done" => true,
      "calls" => [call],
      "subagents" => [],
      "sources" => []
    }

    raw = %{
      "name" => "Bash",
      "input" => %{"command" => "df -h"},
      "output" => "300G free",
      "status" => "completed"
    }

    page = page() |> put_in(["thread", "takes"], ["files", "activity"])

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      case conn.request_path do
        "/peer/v1/operator/threads/triage-pm/activity" ->
          Req.Test.json(conn, %{"turn" => turn})

        "/peer/v1/operator/threads/triage-pm/calls/c-1" ->
          Req.Test.json(conn, raw)

        "/peer/v1/operator/threads/triage-pm/stream" ->
          {owner, ref} = conn.private.req_private.ontic_thread
          send(owner, {:remote_thread, ref, {:data, sse("page", page)}})

          receive do
            :close_stream -> Plug.Conn.send_resp(conn, 200, "")
          end
      end
    end)

    {:ok, view, _html} = live(conn, "/instances/annex/chat/triage-pm")
    assert has_element?(view, "#composer-add-image")
    assert has_element?(view, "#entry-run-a-0 a[href$='?evidence=run-a-0']", "2 commands")

    render_click(view, "toggle_inspector")
    render_async(view)
    # The thread's work, where the newest turn stands open, and no turn alone.
    refute has_element?(view, "#evidence-drawer-title")
    assert has_element?(view, "#activity-turns #call-c-1", "Checked free space")
    render_patch(view, "/instances/annex/chat/triage-pm?evidence=latest")
    render_async(view)
    assert has_element?(view, "#evidence-drawer #call-c-1", "Checked free space")
    # A machine that answers neither Ledger nor Context has no tab for them.
    assert has_element?(view, "#evidence-drawer #inspector-tabs", "Usage")
    refute has_element?(view, "#evidence-drawer #inspector-tabs", "Ledger")
    refute has_element?(view, "#evidence-drawer #inspector-tabs", "Context")
    # What an older Ontic does not send is named with what that machine needs.
    line =
      "To see subagent transcripts, council rooms, helpers, the turn's diff, names as links and lines of cited files here, annex needs a newer Ontic."

    assert has_element?(view, "#activity-elsewhere", line)
    refute has_element?(view, "#linked-helpers")

    view |> element("#call-c-1") |> render_click()
    render_async(view)
    assert has_element?(view, "#call-detail-body", "300G free")

    render_click(view, "toggle_inspector")
    refute has_element?(view, "#evidence-drawer")
  end

  describe "other work of a thread on annex" do
    @describetag spec: "ontic.web.threads.req.linked_started"

    test "an idle thread reads Working while a helper owes its answer, with no row for it in the thread",
         %{conn: conn} do
      id = Ecto.UUID.generate()

      waits = [
        %{"id" => id, "label" => "Codex Sol", "harness" => "codex"},
        %{"id" => "../x", "label" => "Not an id"}
      ]

      live = %{"text" => "", "work" => [], "works" => true, "waits" => waits}
      annex!(page(%{"status" => "idle", "live" => live}))
      # Nothing of it waits for the owner, which would read before Working.
      Store.update("annex", &put_in(&1, [:snapshot, "waiting"], []))
      {view, stream} = open!(conn)

      assert has_element?(view, "#thread-state", "Working")

      # Lineage has it. The thread has no row for it, in a turn or after one.
      refute has_element?(view, "#helper-waits")
      emit(stream, "status", %{"status" => "running", "live" => live})
      assert has_element?(view, "#work-row")
      refute has_element?(view, "#thread-col", "Codex Sol")

      emit(stream, "status", %{
        "status" => "idle",
        "live" => %{live | "waits" => [], "works" => false}
      })

      refute has_element?(view, "#thread-state", "Working")
    end

    test "Activity lists its helpers, each with a link and Stop, and leads to its workers and flows",
         %{conn: conn} do
      helper = Ecto.UUID.generate()
      test = self()

      answer = %{
        "turn" => nil,
        "helpers" => [%{"id" => helper, "label" => "Claude Opus", "state" => "running"}]
      }

      page = page() |> put_in(["thread", "takes"], ["files", "activity"])

      FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
        case {conn.method, conn.request_path} do
          {"GET", "/peer/v1/operator/threads/triage-pm/activity"} ->
            Req.Test.json(conn, answer)

          {"GET", "/peer/v1/operator/threads/triage-pm/stream"} ->
            {owner, ref} = conn.private.req_private.ontic_thread
            send(owner, {:remote_thread, ref, {:data, sse("page", page)}})
            send(owner, {:remote_thread, ref, {:data, sse("counts", %{"active" => 2})}})
            receive do: (:close_stream -> Plug.Conn.send_resp(conn, 200, ""))

          {"POST", path} ->
            {:ok, body, conn} = Plug.Conn.read_body(conn)
            send(test, {:posted, path, Jason.decode!(body)})
            Req.Test.json(conn, %{"status" => "stopped", "outcome" => "ended"})
        end
      end)

      {:ok, view, _html} = live(conn, "/instances/annex/chat/triage-pm?evidence=latest")
      render_async(view)

      assert has_element?(view, "#activity-started", "2")

      view |> element("#linked-helper-stop-#{helper}") |> render_click()
      ended = "/peer/v1/operator/threads/#{helper}/end"
      assert_receive {:posted, ^ended, _body}
      render_async(view)

      # A name the list does not hold is not sent.
      render_click(view, "stop_linked_helper", %{"id" => Ecto.UUID.generate()})
      refute_receive {:posted, _path, _body}, 200
    end
  end

  describe "what a thread on annex started" do
    @describetag spec: "ontic.web.threads.req.stop_what_it_started"

    test "is offered after Stop, and stopped or kept", %{conn: conn} do
      test = self()
      left = start_supervised!({Agent, fn -> ["Read the tides", "the worker on pier-4"] end})

      FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
        case conn.request_path do
          "/peer/v1/operator/threads/triage-pm/stream" ->
            {owner, ref} = conn.private.req_private.ontic_thread
            send(test, {:stream, self(), owner, ref, conn.query_string})
            page = page(%{"status" => "running", "live" => %{"work" => [], "works" => false}})
            send(owner, {:remote_thread, ref, {:data, sse("page", page)}})

            receive do
              :close_stream -> Plug.Conn.send_resp(conn, 200, "")
            end

          "/peer/v1/operator/threads/triage-pm/stop" ->
            names = Agent.get(left, & &1)
            Req.Test.json(conn, %{"outcome" => "stopped", "started" => names})

          "/peer/v1/operator/threads/triage-pm/act/" <> act ->
            send(test, {:act, act})
            names = if act == "started", do: ["the worker on pier-4"], else: []
            Req.Test.json(conn, %{"stopped" => 1, "started" => names})
        end
      end)

      {view, stream} = open!(conn)
      refute has_element?(view, "#composer-stop-offer")
      view |> element("#composer-stop") |> render_click()
      render_async(view)
      assert has_element?(view, "#composer-stop-offer", "2 agents it started still run")
      view |> element("#keep-started") |> render_click()
      refute has_element?(view, "#composer-stop-offer")

      view |> element("#composer-stop") |> render_click()
      render_async(view)

      # A helper ends there, and the offer follows.
      waits = [%{"id" => Ecto.UUID.generate(), "label" => "Codex Sol", "harness" => "codex"}]
      live = %{"text" => "", "work" => [], "works" => true, "waits" => waits}
      emit(stream, "status", %{"status" => "running", "live" => live})
      assert_receive {:act, "started"}
      render_async(view)
      assert has_element?(view, "#composer-stop-offer", "An agent it started still runs")

      view |> element("#stop-started", "Stop it too") |> render_click()
      assert_receive {:act, "stop_started"}
      render_async(view)
      refute has_element?(view, "#composer-stop-offer")
      assert render(view) =~ "Stopped 1 agent."
    end

    @tag spec: "ontic.web.threads.req.linked_started"
    test "is counted in its header, with what waits and failed in its Ledger", %{conn: conn} do
      takes = ["activity", "ledger"]
      annex!(put_in(page(), ["thread", "takes"], takes))
      {view, stream} = open!(conn)
      refute has_element?(view, "#thread-more-activity span.tabular-nums")
      refute has_element?(view, "#ledger-attention")
      render_hook(view, "workbench_room", %{"room" => "one"})
      assert has_element?(view, "#panel-tabs-logs[title=Logs]")

      emit(stream, "counts", %{"active" => 2, "waiting" => 1, "failed" => "x"})
      # What stands in the workbench does not count beside Activity.
      refute has_element?(view, "#thread-more-activity span.tabular-nums")
      assert has_element?(view, "#ledger-attention[aria-label='Ledger, 1 waiting, 0 failed']")
      assert has_element?(view, "#panel-tabs-logs [data-tone=turn]", "1")
      refute has_element?(view, "#panel-tabs-logs [data-failed]")

      # Each helper it waits on counts.
      waits = [%{"id" => Ecto.UUID.generate(), "label" => "Codex Sol", "harness" => "codex"}]
      live = %{"text" => "", "work" => [], "works" => true, "waits" => waits}
      emit(stream, "status", %{"status" => "idle", "live" => live})
      assert has_element?(view, "#thread-more-activity", "1")

      # Logs leads to what waits there.
      emit(stream, "counts", %{"active" => 0, "waiting" => 0, "failed" => 2})
      assert has_element?(view, "#panel-tabs-logs [data-failed]", "2 failed")
      view |> element("#panel-tabs-logs") |> render_click()
      assert has_element?(view, "#inspector-tabs-ledger[aria-checked=true]")
    end
  end

  describe "an ask to move a thread on annex" do
    @describetag spec: "ontic.web.threads.req.linked_move"

    defp move_json(fields \\ %{}) do
      Map.merge(
        %{
          "id" => "proposal-p-1",
          "type" => "move",
          "item" => "p-1",
          "at" => "2026-12-09T09:00:07Z",
          "status" => "pending",
          "project" => %{"name" => "Shed", "domain" => "personal"},
          "reason" => "This is about the shed.",
          "repo" => "shed",
          "branch" => "thread/abc123"
        },
        fields
      )
    end

    test "is answered from here, and the card says how it ended there", %{conn: conn} do
      annex_thread!(fn
        "accept_move" ->
          {200, Jason.encode!(%{"move" => move_json(%{"status" => "setting_up"})})}

        "decline_move" ->
          {200, Jason.encode!(%{"move" => move_json(%{"notice" => "Look again."})})}

        "retry_move" ->
          {422, Jason.encode!(%{"error" => "Nothing to set up again."})}
      end)

      {view, stream} = open!(conn, "/instances/annex/chat/" <> @thread_id)

      emit(stream, "entries", %{
        "entries" => [move_json(), move_json(%{"id" => "x", "item" => 1})]
      })

      card = "#entries #proposal-p-1"
      assert has_element?(view, card <> "[data-status=pending]", "This is about the shed.")
      assert has_element?(view, card <> "-facts", "thread/abc123")

      view |> element("#proposal-p-1-stay") |> render_click()
      assert_receive {:act, "decline_move", %{"item" => "p-1"}}
      render_async(view)
      assert has_element?(view, "#proposal-p-1-notice", "Look again.")

      view |> element("#proposal-p-1-accept", "Move into Shed") |> render_click()
      assert_receive {:act, "accept_move", body}
      assert body == %{"item" => "p-1"}
      render_async(view)
      assert has_element?(view, card <> "[data-status=setting_up]", "Setting up the worktree")

      # The setup failed there, which is no failure for the Operator here.
      failed = %{"status" => "failed", "error" => "The setup stopped."}
      emit(stream, "entries", %{"entries" => [move_json(failed)]})
      assert has_element?(view, "#proposal-p-1-failure", "The setup stopped.")
      refute has_element?(view, "#proposal-p-1-failure-diagnose")
      view |> element("#proposal-p-1-retry") |> render_click()
      assert_receive {:act, "retry_move", %{"item" => "p-1"}}
      assert render_async(view) =~ "Nothing to set up again."

      moved = %{"status" => "moved", "settled_at" => "2026-12-09T09:01:00Z"}
      emit(stream, "entries", %{"entries" => [move_json(moved)]})
      assert has_element?(view, "#proposal-p-1-receipt", "Moved into Shed")
    end

    test "waits on the owner in the header, as in its own thread", %{conn: conn} do
      ask = %{
        "id" => "item-2",
        "group" => "decide",
        "kind" => "note",
        "title" => "Move this thread into Shed",
        "detail" => %{"in_thread" => true}
      }

      annex_thread!(fn _act -> {404, ""} end)

      for {thread, words} <- [{@thread_id, "Waiting"}, {Ecto.UUID.generate(), "Idle"}] do
        waiting = [Map.put(ask, "thread", thread)]
        Store.update("annex", &put_in(&1, [:snapshot, "waiting"], waiting))
        {view, _stream} = open!(conn, "/instances/annex/chat/" <> @thread_id)
        assert has_element?(view, "#thread-state", words)
      end
    end

    test "offers the logins annex allows when the thread's own is off", %{conn: conn} do
      annex_thread!(fn "accept_move" ->
        {200, Jason.encode!(%{"move" => move_json(%{"status" => "moved"})})}
      end)

      {view, stream} = open!(conn, "/instances/annex/chat/" <> @thread_id)

      off = %{
        "refusal" => "Claude work is disabled.",
        "current" => %{"harness" => "claude", "profile" => "work", "domain" => "work"},
        "choices" => [
          %{"harness" => "codex", "profile" => "home", "domain" => "personal"},
          %{"harness" => "unknown", "profile" => "home", "domain" => "personal"}
        ]
      }

      emit(stream, "entries", %{"entries" => [move_json(off)]})
      assert has_element?(view, "#proposal-p-1-refusal", "Claude work is disabled.")
      refute has_element?(view, "#proposal-p-1-accept")
      refute has_element?(view, "#proposal-p-1-on-unknown-home")
      view |> element("#proposal-p-1-on-codex-home") |> render_click()
      assert_receive {:act, "accept_move", %{"item" => "p-1", "pair" => "codex:home"}}
    end
  end

  @tag spec: "ontic.web.threads.req.remote_activity"
  test "Activity lists the running helpers of annex's thread, with and without a turn", %{
    conn: conn
  } do
    [running, answered, seat] = for _ <- 1..3, do: Ecto.UUID.generate()
    now = DateTime.to_iso8601(DateTime.utc_now())

    helpers = [
      %{
        "id" => running,
        "title" => "Check the rounding",
        "label" => "Claude Opus",
        "harness" => "claude",
        "state" => "running",
        "since" => now
      },
      %{
        # An older Ontic sends those that answered too.
        "id" => answered,
        "label" => "Claude Opus",
        "state" => "answered",
        "ended_at" => now
      },
      %{"id" => seat, "label" => "Codex", "council" => "Which ledger?", "state" => "running"},
      %{"id" => "../x", "label" => "Not an id", "state" => "running"}
    ]

    turn = %{"id" => "run-a-0", "done" => true, "calls" => [], "subagents" => [], "sources" => []}
    page = page() |> put_in(["thread", "takes"], ["files", "activity"])

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      case conn.request_path do
        "/peer/v1/operator/threads/triage-pm/activity" ->
          turn = if conn.query_string =~ "run-a-0", do: turn
          Req.Test.json(conn, %{"turn" => turn, "helpers" => helpers})

        "/peer/v1/operator/threads/triage-pm/stream" ->
          {owner, ref} = conn.private.req_private.ontic_thread
          send(owner, {:remote_thread, ref, {:data, sse("page", page)}})

          receive do
            :close_stream -> Plug.Conn.send_resp(conn, 200, "")
          end
      end
    end)

    for asked <- ["latest", "run-a-0"] do
      {:ok, view, _html} = live(conn, "/instances/annex/chat/triage-pm?evidence=#{asked}")
      render_async(view)

      assert has_element?(
               view,
               "#linked-helper-#{running}[href='/instances/annex/chat/#{running}']",
               "Check the rounding"
             )

      assert has_element?(view, "#linked-helper-#{running}", "Working")
      assert has_element?(view, "#linked-helper-#{seat}", "Council: Which ledger?")
      refute has_element?(view, "#linked-helper-#{answered}")
      refute has_element?(view, "#linked-helpers", "Not an id")
    end
  end

  @tag spec: "ontic.web.threads.req.remote_activity"
  test "what annex's program runs by itself shows, opens, and keeps the thread working", %{
    conn: conn
  } do
    test = self()
    agent = %{"work_id" => "a-1", "name" => "Count files", "status" => "running"}

    job = %{
      "work_id" => "b-1",
      "kind" => "command",
      "name" => "Start the server",
      "command" => "make serve",
      "status" => "running"
    }

    turn = %{
      "id" => "run-a-0",
      "done" => true,
      "calls" => [],
      "subagents" => [agent],
      "jobs" => [job],
      "sources" => []
    }

    live = %{"text" => nil, "waiting" => false, "work" => [agent], "works" => true}
    page = page() |> put_in(["thread", "takes"], ["files", "activity", "work"])
    page = Map.put(page, "live", live)

    snapshot = Map.put(FleetStub.snapshot(), "waiting", [])

    FleetStub.online!("annex", snapshot, fn conn ->
      case conn.request_path do
        "/peer/v1/operator/threads/triage-pm/activity" ->
          Req.Test.json(conn, %{"turn" => turn})

        "/peer/v1/operator/threads/triage-pm/work/" <> id ->
          send(test, {:work, id, conn.query_string})

          if id == "b-1",
            do: Req.Test.json(conn, %{"state" => "ok", "output" => "listening on 4000"}),
            else:
              Req.Test.json(conn, %{
                "state" => "ok",
                "messages" => [%{"role" => "assistant", "text" => "Twelve files.", "tools" => []}]
              })

        "/peer/v1/operator/threads/triage-pm/stream" ->
          {owner, ref} = conn.private.req_private.ontic_thread
          send(owner, {:remote_thread, ref, {:data, sse("page", page)}})
          send(test, {:stream, owner, ref})

          receive do
            :close_stream -> Plug.Conn.send_resp(conn, 200, "")
          end
      end
    end)

    {:ok, view, _html} = live(conn, "/instances/annex/chat/triage-pm")
    assert_receive {:stream, owner, ref}
    assert has_element?(view, "#thread-header", "Working")

    refute has_element?(view, "#thread-col", "Count files")
    view |> element("#workbench-toggle") |> render_click()
    view |> element("#lineage-native-a-1", "Count files") |> render_click()
    view |> element("#lineage-native-a-1-open", "Open transcript") |> render_click()
    render_async(view)
    assert has_element?(view, "#subagent-messages", "Twelve files.")
    assert_receive {:work, "a-1", "kind=agent"}

    view |> element("#subagent-back") |> render_click()
    view |> element("#evidence-job-b-1-open") |> render_click()
    render_async(view)
    assert has_element?(view, "#subagent-drawer-title", "Start the server")
    assert has_element?(view, "#evidence-drawer", "listening on 4000")
    assert_receive {:work, "b-1", "kind=job"}

    done = %{"status" => "idle", "live" => %{live | "work" => [], "works" => false}}
    send(owner, {:remote_thread, ref, {:data, sse("status", done)}})
    assert has_element?(view, "#thread-header", "Idle")
  end

  @tag spec: "ontic.web.threads.req.remote_activity"
  test "a turn that annex has not saved says so, and only the newest one says no tool was used",
       %{
         conn: conn
       } do
    page = page() |> put_in(["thread", "takes"], ["files", "activity"])

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      case conn.request_path do
        "/peer/v1/operator/threads/triage-pm/activity" ->
          Req.Test.json(conn, %{"turn" => nil})

        "/peer/v1/operator/threads/triage-pm/stream" ->
          {owner, ref} = conn.private.req_private.ontic_thread
          send(owner, {:remote_thread, ref, {:data, sse("page", page)}})

          receive do
            :close_stream -> Plug.Conn.send_resp(conn, 200, "")
          end
      end
    end)

    {:ok, view, _html} = live(conn, "/instances/annex/chat/triage-pm")

    view |> element("#entry-run-a-0 a") |> render_click()
    render_async(view)
    assert has_element?(view, "#remote-activity-state", "annex has no steps saved for this turn.")
    refute has_element?(view, "#remote-activity-state", "No turn here has used a tool")

    render_patch(view, "/instances/annex/chat/triage-pm?evidence=latest")
    render_async(view)
    assert has_element?(view, "#remote-activity-state", "No turn here has used a tool yet.")
  end

  @tag spec: "ontic.web.threads.req.remote_files"
  test "a file of annex's thread comes through this machine, a picture inline and others as a download",
       %{conn: conn} do
    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      case conn.request_path do
        "/peer/v1/operator/files/work-a.png" ->
          conn
          |> Plug.Conn.put_resp_header("content-type", "image/png")
          |> Plug.Conn.send_resp(200, "PNG")

        "/peer/v1/operator/files/work-b.html" ->
          conn
          |> Plug.Conn.put_resp_header("content-type", "text/html")
          |> Plug.Conn.send_resp(200, "<b>")

        _other ->
          Plug.Conn.send_resp(conn, 404, "")
      end
    end)

    picture = get(conn, "/instances/annex/files/a/work-a.png")
    assert response(picture, 200) == "PNG"
    assert get_resp_header(picture, "content-type") == ["image/png"]

    page = get(conn, "/instances/annex/files/a/work-b.html?name=b.html")
    assert response(page, 200) == "<b>"
    assert get_resp_header(page, "content-type") == ["application/octet-stream"]
    assert ["attachment" <> _] = get_resp_header(page, "content-disposition")

    assert get(conn, "/instances/annex/files/a/work-c.png").status == 404
    assert get(build_conn(), "/instances/annex/files/a/work-a.png").status == 302
  end

  @tag spec: [
         "ontic.web.threads.req.remote_activity",
         "ontic.web.threads.req.remote_files",
         "ontic.web.threads.req.file_not_taken"
       ]
  test "a machine on an older Ontic offers neither Activity nor attach", %{conn: conn} do
    annex!()
    {:ok, view, _html} = live(conn, "/instances/annex/chat/triage-pm")
    assert has_element?(view, "#composer")
    refute has_element?(view, "#composer-add-image")
    # What a dropped file is told.
    why = "annex takes no files from here. It needs a newer Ontic."
    assert has_element?(view, "#composer[data-no-files='#{why}'] #composer-refused[hidden]")
    refute has_element?(view, "#thread-more-activity")
    refute has_element?(view, "#entry-run-a-0 a")
  end

  @tag spec: ["ontic.web.threads.req.remote_thread", "ontic.web.shell.req.active_state"]
  test "a patch from this machine's Triage PM to annex's switches threads and lights annex's row",
       %{conn: conn} do
    annex!()
    {:ok, view, _html} = live(conn, "/chat/triage-pm")
    assert has_element?(view, "#thread-title", "Triage PM")
    refute has_element?(view, "#thread-instance")

    render_patch(view, "/instances/annex/chat/triage-pm")
    assert_receive {:stream, _stub, owner, _ref, "limit=50&visits=page"}
    assert owner == view.pid

    assert has_element?(view, "#thread-header #thread-instance[data-instance=annex]")
    assert has_element?(view, "#entry-msg-a-0", "It ships tonight on annex.")
    assert has_element?(view, "#entry-run-a-0", "Evidence · 2 commands")
    assert has_element?(view, "#rail #peer-thread-annex--triage-pm[aria-current=page]")
    refute has_element?(view, "#rail [aria-current=page]:not(#peer-thread-annex--triage-pm)")
    assert page_title(view) =~ "Triage PM"

    # A login that counts for another domain now is read again, on this page too.
    send(view.pid, {:ledger_changed, %{tables: ["profile_domains"]}})
    render_async(view)
    assert has_element?(view, "#thread-instance[data-instance=annex]")

    render_patch(view, "/chat/triage-pm")
    refute has_element?(view, "#thread-instance")
    refute has_element?(view, "#entry-msg-a-0")
    refute has_element?(view, "#peer-thread-annex--triage-pm[aria-current]")

    assert Nav.active(ThreadLive, :remote_show, %{"instance" => "annex", "slug" => "triage-pm"}) ==
             {:thread, "peer:annex--triage-pm"}
  end

  @tag spec: "ontic.web.threads.req.remote_thread"
  test "a waiting message on annex says when it will be read, then when it was", %{conn: conn} do
    entry = %{
      "id" => "you-m",
      "message_id" => "m",
      "type" => "you",
      "text" => "Look at 79",
      "queued" => true
    }

    annex!(page(%{"entries" => [entry], "status" => "running"}))
    {view, stream} = open!(conn)
    assert has_element?(view, "#entry-you-m", "Read after this turn")

    emit(stream, "thread", Map.put(page()["thread"], "next_step", true))
    emit(stream, "entries", %{"entries" => [entry]})
    assert has_element?(view, "#entry-you-m", "Read at the agent's next step")

    read = Map.merge(entry, %{"queued" => false, "read_at" => "2026-12-09T09:05:00Z"})
    emit(stream, "entries", %{"entries" => [read]})
    assert has_element?(view, "#entry-you-m [data-read]", "Read ")
  end

  @tag spec: "ontic.web.threads.req.remote_thread"
  test "the model and effort of annex's thread change from here", %{conn: conn} do
    # A machine whose Ontic sends no rows shows no menus.
    annex!()
    {view, stream} = open!(conn)
    refute has_element?(view, "#composer-model-picker")

    switch = %{
      "label" => "Opus 5.6",
      "models" => [
        %{"value" => "claude:work:opus", "label" => "Opus 5.6", "current" => true},
        %{"value" => "claude:work:sonnet", "label" => "Sonnet 5.6", "current" => false}
      ],
      "others" => [
        %{
          "value" => "codex:work:gpt-6.3-astra",
          "harness" => "codex",
          "label" => "Codex",
          "note" => "GPT-6.3 Astra"
        }
      ],
      "effort" => nil,
      "efforts" => ["low", "high"],
      "default_effort" => "high"
    }

    thread = Map.put(page()["thread"], "switch", switch)
    emit(stream, "thread", thread)
    assert has_element?(view, "#composer-model-picker-button", "Opus 5.6")
    # The phone's short name, as in a thread of this machine.
    assert view |> element("#composer-model-picker-button > [data-model-word]") |> render() =~
             ~r/>\s*Opus\s*</

    view |> element("#composer-model-picker-menu button", "Codex") |> render_click()

    assert_receive {:posted, "/peer/v1/operator/threads/triage-pm/switch",
                    %{"pick" => "codex:work:gpt-6.3-astra"}}

    view |> element("#composer-effort-picker-menu button", "Low") |> render_click()

    assert_receive {:posted, "/peer/v1/operator/threads/triage-pm/switch", %{"effort" => "low"}}

    emit(stream, "status", %{"status" => "running"})
    emit(stream, "thread", Map.put(thread, "switching", "Codex, work, GPT-6.3 Astra"))

    assert has_element?(
             view,
             "#composer-switching",
             "Switches to Codex, work, GPT-6.3 Astra after this turn."
           )

    view |> element("#switch-stop-now") |> render_click()
    assert_receive {:posted, "/peer/v1/operator/threads/triage-pm/stop", _}

    emit(stream, "status", %{"status" => "ended"})
    refute has_element?(view, "#composer-switching")
  end

  # annex's thread with a saved pick its last session did not run on, or nil for none.
  @tag spec: "ontic.web.threads.req.helper_switch"
  test "annex's helper has a thread's pickers, without another login or Fast", %{conn: conn} do
    annex!()
    {view, stream} = open!(conn)

    model = &%{"value" => "codex:work:" <> &1, "id" => &1, "label" => &2, "daybreak" => &3}

    models = [
      model.("gpt-6.3-astra", "GPT-6.3 Astra", false),
      model.("gpt-6-sol", "GPT-6 Sol", true)
    ]

    thread =
      Map.merge(page()["thread"], %{
        "kind" => "helper",
        "harness" => "codex",
        "model" => "gpt-6-sol",
        "switch" => %{
          "label" => "GPT-6 Sol",
          "models" => models,
          "others" => [],
          "logins" => [
            %{"harness" => "codex", "profile" => "work", "own" => true, "models" => models}
          ],
          "efforts" => ["low", "high"],
          "tiers" => [],
          "daybreak" => false
        }
      })

    emit(stream, "thread", thread)
    emit(stream, "status", %{"status" => "running"})
    menu = "#composer-model-picker-menu"
    assert has_element?(view, menu, "Applies on the next turn.")
    refute has_element?(view, menu, "Switching ends")
    refute has_element?(view, "#composer-fast")
    assert has_element?(view, "#permission-switch")

    for {control, body} <- [
          {menu <> " [data-value='codex:work:gpt-6.3-astra']",
           %{"pick" => "codex:work:gpt-6.3-astra"}},
          {"#composer-effort-picker-menu [data-value=low]", %{"effort" => "low"}},
          {"#composer-daybreak", %{"daybreak" => "on"}}
        ] do
      view |> element(control) |> render_click()
      assert_receive {:posted, "/peer/v1/operator/threads/triage-pm/switch", ^body}
    end

    emit(stream, "thread", Map.put(thread, "switching", "GPT-6.3 Astra"))
    assert has_element?(view, "#composer-switching", "Switches to GPT-6.3 Astra after this turn.")

    render_click(view, "info")
    render_async(view)
    refute has_element?(view, "#harness-select-phone")
  end

  defp picked_thread(next), do: Map.put(page()["thread"], "next_switch", next)

  defp next_switch(fields \\ %{}),
    do: "s-0" |> switch_json(fields) |> Map.drop(["id", "type", "at"])

  defp dividers(view), do: for("entry-switch-" <> _ = id <- drawn(view), do: id)

  defp switch_json(id, fields) do
    Map.merge(
      %{
        "id" => "switch-" <> id,
        "type" => "switch",
        "harness" => "claude",
        "profile" => "work",
        "model" => "opus",
        "effort" => nil,
        "service_tier" => nil,
        "at" => "2026-12-09T09:01:00Z"
      },
      fields
    )
  end

  # The entries of the page in their order, by id.
  defp drawn(view) do
    for {"div", attrs, _} <-
          view
          |> render()
          |> LazyHTML.from_fragment()
          |> LazyHTML.query("#entries > div")
          |> Enum.flat_map(&LazyHTML.to_tree/1),
        {"id", id} <- attrs,
        not String.contains?(id, "day"),
        do: id
  end

  @tag spec: "ontic.web.threads.req.switch_dividers"
  test "a switch annex stored shows its divider, and one this Ontic does not know shows nothing",
       %{conn: conn} do
    known = switch_json("s-2", %{"harness" => "codex", "model" => nil, "effort" => "high"})
    unknown = switch_json("s-3", %{"harness" => "abacus"})
    annex!(page(%{"entries" => page()["entries"] ++ [known, unknown]}))
    {view, _stream} = open!(conn)

    assert has_element?(
             view,
             "#entry-switch-s-2 [data-entry=switch-divider][data-harness=codex][data-stamp]",
             "High"
           )

    refute has_element?(view, "#entry-switch-s-3")
  end

  @tag spec: "ontic.web.threads.req.switch_dividers"
  test "a switch with fields that are no text draws without them, and an unreadable one not at all" do
    odd = for value <- [7, %{"a" => 1}, ["high"], true], do: value

    for value <- odd, field <- ~w(effort service_tier model profile) do
      json = switch_json("s-2", %{field => value})
      assert [entry] = ThreadLive.Remote.decoded([json], "annex")
      assert %{id: "switch-s-2", type: :switch, harness: :claude} = entry
      assert Map.fetch!(entry, String.to_existing_atom(field)) == nil
    end

    for value <- odd, field <- ~w(harness at) do
      assert ThreadLive.Remote.decoded([switch_json("s-2", %{field => value})], "annex") == []
    end
  end

  @tag spec: "ontic.web.threads.req.switch_dividers"
  test "a pick on annex's thread draws one divider, which its next session takes over",
       %{conn: conn} do
    page = page(%{"thread" => picked_thread(nil), "session_id" => "s-1", "status" => "ended"})
    annex!(page)
    {view, stream} = open!(conn)
    divider = "#entries [data-entry=switch-divider]"

    # Another project, domain or permission is no switch.
    moved = Map.merge(picked_thread(nil), %{"domain" => "personal", "permission" => "run_free"})
    emit(stream, "thread", moved)
    assert dividers(view) == []

    emit(stream, "thread", picked_thread(next_switch(%{"effort" => "low"})))
    assert has_element?(view, divider, "Low")
    emit(stream, "thread", picked_thread(next_switch(%{"effort" => "high"})))
    assert [_only] = dividers(view)
    assert has_element?(view, divider, "High")

    # Back to what ran before.
    emit(stream, "thread", picked_thread(nil))
    assert dividers(view) == []

    # It outlives a stream that ends.
    picked = picked_thread(next_switch(%{"harness" => "codex"}))
    emit(stream, "thread", picked)
    emit(stream, "page", %{page | "thread" => picked})
    assert has_element?(view, divider <> "[data-harness=codex]")

    said = %{"id" => "you-m-1", "type" => "you", "text" => "Go on", "message_id" => "m-1"}
    next = switch_json("s-2", %{"harness" => "codex"})
    emit(stream, "entries", %{"entries" => [next]})
    emit(stream, "status", %{"status" => "idle", "session_id" => "s-2"})
    emit(stream, "entries", %{"entries" => [said]})
    assert ["entry-switch-live-" <> _, "entry-you-m-1"] = Enum.take(drawn(view), -2)
    assert [_only] = dividers(view)

    # A new read has the stored one alone.
    entries = page["entries"] ++ [next, said]
    emit(stream, "page", %{page | "entries" => entries, "session_id" => "s-2"})
    assert Enum.take(drawn(view), -2) == ["entry-switch-s-2", "entry-you-m-1"]
    assert dividers(view) == ["entry-switch-s-2"]
  end

  @tag spec: "ontic.web.threads.req.switch_dividers"
  test "a pick made before the page opened has its divider, and picking back takes it away",
       %{conn: conn} do
    picked = picked_thread(next_switch(%{"harness" => "codex"}))
    annex!(page(%{"thread" => picked, "session_id" => "s-1", "status" => "ended"}))
    {view, stream} = open!(conn)
    assert ["entry-switch-live-" <> _] = dividers(view)

    emit(stream, "thread", picked_thread(nil))
    assert dividers(view) == []

    # The next session runs as the last one did, so it brings none.
    emit(stream, "status", %{"status" => "running", "session_id" => "s-2"})
    assert dividers(view) == []
  end

  @tag spec: "ontic.web.threads.req.switch_dividers"
  test "the line of a switch to come has no time and no day, and gets its time once it happens",
       %{conn: conn} do
    ended = %{"session_id" => "s-1", "status" => "ended"}
    pick = next_switch(%{"harness" => "codex"})
    annex!(page(Map.put(ended, "thread", picked_thread(nil))))
    {view, stream} = open!(conn)

    line = fn ->
      doc = view |> render() |> LazyHTML.from_fragment()
      line = LazyHTML.query(doc, "#entries [data-entry=switch-divider]")

      %{
        stamp: LazyHTML.attribute(line, "data-stamp"),
        said: LazyHTML.attribute(line, "aria-label"),
        days: doc |> LazyHTML.query("#entries > div[id*=day]") |> LazyHTML.attribute("id")
      }
    end

    days = line.().days

    # Also when that machine sends a time.
    for json <- [pick, Map.put(pick, "at", "2026-12-11T09:01:00Z")] do
      emit(stream, "thread", picked_thread(json))
      assert line.() == %{stamp: [], said: ["Switched to Codex, Claude Opus"], days: days}
    end

    # The session that slept wakes on the pick.
    emit(stream, "status", %{"session_id" => "s-1", "status" => "running"})
    assert %{stamp: [_time], days: ^days} = line.()

    # Or the next one takes over.
    emit(stream, "page", page(Map.put(ended, "thread", picked_thread(pick))))
    assert %{stamp: []} = line.()
    emit(stream, "entries", %{"entries" => [switch_json("s-2", %{"harness" => "codex"})]})
    {:ok, at, _} = DateTime.from_iso8601("2026-12-09T09:01:00Z")
    assert line.().stamp == [Ontic.Stamp.stamp(at)]
  end

  @tag spec: "ontic.web.threads.req.switch_dividers"
  test "a session wakes under a pick after a rename, and after the pick went away", %{conn: conn} do
    annex_thread!(fn "rename" -> %{"title" => "Tunnel is back"} end)
    {view, stream} = open!(conn, "/instances/annex/chat/" <> @thread_id)

    record = %{"id" => @thread_id, "title" => "Fix the tunnel"}
    fields = %{"slug" => @thread_id, "name" => "Fix the tunnel", "record" => record}
    thread = fn next -> next |> picked_thread() |> Map.merge(fields) end
    ended = %{"session_id" => "s-1", "status" => "ended"}
    picked = page(Map.put(ended, "thread", thread.(next_switch(%{"harness" => "codex"}))))
    wakes = %{"session_id" => "s-1", "status" => "running"}

    emit(stream, "page", picked)
    assert [line] = dividers(view)
    view |> form("#thread-title-form", %{title: "Tunnel is back"}) |> render_submit()
    render_async(view)
    refute has_element?(view, "##{line} [data-stamp]")
    emit(stream, "status", wakes)
    assert dividers(view) == [line]
    assert has_element?(view, "##{line} [data-stamp]")

    emit(stream, "page", picked)
    assert [_line] = dividers(view)
    emit(stream, "thread", thread.(nil))
    assert dividers(view) == []
    emit(stream, "status", wakes)
    assert dividers(view) == []
  end

  @tag spec: "ontic.web.threads.req.switch_dividers"
  test "a message sent on the pick stands under its divider before annex says it back",
       %{conn: conn} do
    next = next_switch(%{"harness" => "codex"})

    page = page(%{"thread" => picked_thread(next), "session_id" => "s-1", "status" => "ended"})

    send_one = fn view, mid ->
      render_hook(view, "send", %{"text" => "Go on", "message_id" => mid})
      "entry-you-" <> mid
    end

    # The page opened after the pick.
    annex!(page)
    {view, stream} = open!(conn)
    bubble = send_one.(view, "m-1")
    assert ["entry-switch-live-" <> _, ^bubble] = Enum.take(drawn(view), -2)
    emit(stream, "entries", %{"entries" => [switch_json("s-2", %{"harness" => "codex"})]})
    emit(stream, "status", %{"status" => "running", "session_id" => "s-2"})
    assert ["entry-switch-live-" <> _, ^bubble] = Enum.take(drawn(view), -2)
    said = %{"id" => "you-m-1", "type" => "you", "text" => "Go on", "message_id" => "m-1"}
    emit(stream, "entries", %{"entries" => [said]})
    assert ["entry-switch-live-" <> _, ^bubble] = Enum.take(drawn(view), -2)
    assert [_only] = dividers(view)

    # One it said back stays where it is when another switch comes.
    emit(stream, "status", %{"status" => "ended", "session_id" => "s-2"})
    emit(stream, "thread", picked_thread(next_switch()))
    assert [^bubble, "entry-switch-live-" <> _] = Enum.take(drawn(view), -2)
  end

  # The pick is named first, then the session joins. Or only the session does.
  for named? <- [true, false] do
    @tag spec: "ontic.web.threads.req.switch_dividers", named?: named?
    test "a message sent before annex named the pick goes under its divider too, named: #{named?}",
         %{conn: conn, named?: named?} do
      page = page(%{"thread" => picked_thread(nil), "session_id" => "s-1", "status" => "ended"})
      annex!(page)
      next = %{"harness" => "codex"}
      {view, stream} = open!(conn)

      for mid <- ["m-2", "m-1"],
          do: render_hook(view, "send", %{"text" => "Go on", "message_id" => mid})

      if named?, do: emit(stream, "thread", picked_thread(next_switch(next)))
      emit(stream, "entries", %{"entries" => [switch_json("s-2", next)]})

      assert ["entry-switch-" <> _, "entry-you-m-2", "entry-you-m-1"] =
               Enum.take(drawn(view), -3)

      assert [_only] = dividers(view)
    end
  end

  @tag spec: "ontic.web.threads.req.switch_dividers"
  test "a pick during annex's turn draws its divider after it, over the message that waited",
       %{conn: conn} do
    annex!(page(%{"session_id" => "s-1", "status" => "running"}))
    {view, stream} = open!(conn)
    said = %{"id" => "you-m-1", "type" => "you", "text" => "Go on", "message_id" => "m-1"}
    emit(stream, "entries", %{"entries" => [Map.put(said, "queued", true)]})

    picked = picked_thread(next_switch(%{"harness" => "codex"}))
    emit(stream, "thread", Map.put(picked, "switching", "Codex"))
    assert has_element?(view, "#composer-switching", "Switches to Codex after this turn.")
    assert dividers(view) == []

    emit(stream, "status", %{"status" => "ended", "session_id" => "s-1"})
    assert ["entry-switch-live-" <> _] = dividers(view)

    next = switch_json("s-2", %{"harness" => "codex"})
    emit(stream, "entries", %{"entries" => [next, said]})
    assert ["entry-switch-live-" <> _, "entry-you-m-1"] = Enum.take(drawn(view), -2)
    assert [_only] = dividers(view)
  end

  @tag spec: "ontic.web.threads.req.switch_dividers"
  test "a switch from before the last reply never comes in at the end", %{conn: conn} do
    # An older Ontic sends it again when its session wakes. The reply is from 09:00:05.
    old = switch_json("s-2", %{"at" => "2026-12-08T19:30:00Z"})
    said = %{"id" => "you-m-1", "type" => "you", "text" => "Go on", "message_id" => "m-1"}
    ended = page(%{"session_id" => "s-2", "status" => "ended"})

    # It is on an earlier page.
    annex!(ended)
    {view, stream} = open!(conn)
    before = drawn(view)
    emit(stream, "entries", %{"entries" => [old, said]})
    assert drawn(view) == before ++ ["entry-you-m-1"]

    # Coming back draws the thread from what this machine kept.
    ids = for %{"id" => id} <- Ontic.Fleet.Store.page("annex", "triage-pm")["entries"], do: id
    assert "you-m-1" in ids
    refute "switch-s-2" in ids

    # It is drawn already, and stays in its place.
    emit(stream, "page", %{ended | "entries" => [old | ended["entries"]]})
    before = drawn(view)
    assert "entry-switch-s-2" in before
    emit(stream, "entries", %{"entries" => [old, said]})
    assert drawn(view) == before ++ ["entry-you-m-1"]

    # A pick that waits keeps its own.
    picked = picked_thread(next_switch(%{"harness" => "codex"}))
    emit(stream, "page", %{ended | "thread" => picked})
    assert ["entry-switch-s-2" = drawn, pending] = dividers(view)
    emit(stream, "entries", %{"entries" => [old, said]})
    assert dividers(view) == [drawn, pending]

    # The session that slept wakes on the pick, so the line stays above the message.
    emit(stream, "status", %{"session_id" => "s-2", "status" => "running"})
    assert [^pending, "entry-you-m-1"] = Enum.take(drawn(view), -2)
  end

  @tag spec: "ontic.web.threads.req.switch_dividers"
  test "an annex on an older Ontic, which names no switch, draws none", %{conn: conn} do
    annex!(page(%{"session_id" => "s-1", "status" => "ended"}))
    {view, stream} = open!(conn)
    emit(stream, "thread", Map.put(page()["thread"], "harness", "codex"))
    emit(stream, "thread", Map.put(page()["thread"], "next_switch", "codex"))
    assert has_element?(view, "#entry-msg-a-0")
    assert dividers(view) == []
  end

  @tag spec: ["ontic.web.threads.req.remote_thread", "ontic.web.threads.req.remote_thread_api"]
  test "a remote helper shows its topic and model at both widths and its label only once", %{
    conn: conn
  } do
    helper = %ThreadLive.Thread{
      slug: "triage-pm",
      kind: :helper,
      name: "GPT-6.3 Astra high",
      helper_title: "Review the rollback",
      runs: %{harness: :codex, model: "gpt-6.3-astra", effort: :high}
    }

    named = ThreadLive.Remote.thread_json(helper, nil)
    annex!(page(%{"thread" => named}))
    {view, stream} = open!(conn)

    assert has_element?(view, "#thread-header #thread-title", "Review the rollback")
    assert has_element?(view, "#thread-header #thread-helper-model", "GPT-6.3 Astra high")

    refute has_element?(
             view,
             "#thread-header [class*=hidden]#thread-helper-model, #thread-header [class*=hidden] #thread-helper-model"
           )

    refute has_element?(view, "#thread-runs [data-slot=model]")

    unnamed = ThreadLive.Remote.thread_json(%{helper | helper_title: nil}, nil)
    emit(stream, "thread", unnamed)
    assert has_element?(view, "#thread-title", "GPT-6.3 Astra high")
    refute has_element?(view, "#thread-helper-model")
    refute has_element?(view, "#thread-runs [data-slot=model]")

    emit(stream, "thread", Map.delete(named, "helper_label"))
    assert has_element?(view, "#thread-title", "Review the rollback")
    refute has_element?(view, "#thread-helper-model")
    assert has_element?(view, "#thread-runs [data-slot=model]")
  end

  @tag spec: "ontic.web.threads.req.linked_header"
  test "a helper's thread says whose helper it is, and leads back there", %{conn: conn} do
    annex!(put_in(page(), ["thread", "parent"], %{"slug" => "tunnel-pm", "name" => "Tunnel PM"}))
    {view, stream} = open!(conn)
    there = "/instances/annex/chat/tunnel-pm"
    assert has_element?(view, "#thread-parent[href='#{there}']", "Helper of Tunnel PM")
    assert has_element?(view, "#thread-back[href='#{there}']", "Tunnel PM")
    refute has_element?(view, "#thread-back[href='/threads']")

    # An older Ontic names none.
    emit(stream, "page", page())
    refute has_element?(view, "#thread-parent")
    assert has_element?(view, "#thread-back[href='/threads']")
  end

  @tag spec: "ontic.web.threads.req.linked_lines"
  test "a notice that a fresh session would help has the button, which goes to annex", c do
    notice = %{text: "It went bad.", severity: :info, hand_off?: true}
    stamped = %{seq: 1, at: DateTime.utc_now(), event: {:notice, notice}}
    {_state, [line]} = ThreadLive.Remote.step(ThreadLive.Entries.new(), stamped)
    assert line["hand_off"]

    annex!(page())
    {view, stream} = open!(c.conn)
    emit(stream, "entries", %{"entries" => [line]})
    view |> element("#entries button", "Hand off to a fresh session") |> render_click()
    assert_receive {:posted, "/peer/v1/operator/threads/triage-pm/act/fresh", _body}
  end

  @tag spec: "ontic.web.threads.req.thread_place"
  @tag spec: "ontic.web.threads.req.phone_nav"
  test "the header and Session info show annex and the folder it works in there", %{conn: conn} do
    folder = "/Users/example/dev/app"
    annex!(put_in(page(), ["thread", "cwd"], folder))
    {view, stream} = open!(conn)

    assert has_element?(view, "#thread-header [data-instance=annex]")

    # The phone header is one row: no history row above it, its chevron
    # opens Threads, and Session info and Search stand in More there, so the
    # name keeps the width.
    refute has_element?(view, "#phone-history")
    assert has_element?(view, "#thread-header #thread-back[href='/threads']")
    assert has_element?(view, "#thread-header #thread-info.max-desk\\:hidden")
    refute has_element?(view, "#thread-search")
    assert has_element?(view, "#thread-more #thread-more-search")
    assert has_element?(view, "#thread-more #more-thread-info")

    assert has_element?(
             view,
             "#thread-header #thread-cwd[title='#{folder}'][data-copy='#{folder}']",
             "~/dev/app"
           )

    view |> element("#thread-info") |> render_click()
    assert has_element?(view, "#session-info-folder", folder)
    assert has_element?(view, "#session-info-folder-copy[data-copy='#{folder}']")

    # A machine whose Ontic sends no folder yet shows its name alone.
    emit(stream, "page", page())
    refute has_element?(view, "#thread-cwd")
    refute has_element?(view, "#session-info-folder")
    assert has_element?(view, "#thread-header [data-instance=annex]")
  end

  @tag spec: "ontic.domains.req.one_domain_messages"
  test "what the owner writes from a page goes over a link for one domain", %{conn: conn} do
    annex!()
    assert Store.get("annex").allowed_domains == [:work]
    {view, _stream} = open!(conn)

    view
    |> element("#composer")
    |> render_hook("send", %{"text" => "Dinner at eight", "message_id" => "m-own"})

    assert_receive {:posted, "/peer/v1/operator/threads/triage-pm/send",
                    %{"text" => "Dinner at eight"}}

    assert has_element?(view, "#entry-you-m-own", "Dinner at eight")
    refute Ontic.Repo.exists?(Ontic.Fleet.Outbox)
  end

  @tag spec: "ontic.web.shell.req.diagnose_thread"
  test "a message that starts no session on annex asks the Operator there", %{conn: conn} do
    annex!()
    {view, _stream} = open!(conn)

    say = fn mid ->
      view
      |> element("#composer")
      |> render_hook("send", %{"text" => "Dig on.", "message_id" => mid})

      render_async(view)
      assert has_element?(view, "#composer-error", "No session on annex.")
    end

    # An Operator that takes nothing from here is not asked.
    say.("m-broke")
    refute has_element?(view, "#composer-error-diagnose")

    said = %{"operator" => "operator"}
    Store.update("annex", &put_in(&1, [:snapshot, "capabilities"], said))
    say.("m-off")
    refute has_element?(view, "#composer-error-diagnose")

    say.("m-broke")

    assert {:error, {:live_redirect, %{to: "/instances/annex/chat/operator?diagnose=" <> token}}} =
             view |> element("#composer-error-diagnose") |> render_click()

    assert {:ok, %{error: "No session on annex. Reason: enoent", there: "annex"}} =
             token |> URI.decode_www_form() |> OnticWeb.Live.Diagnose.verify()
  end

  @tag spec: "ontic.web.threads.req.linked_owner_words"
  test "the page shows what annex recorded and what it saved from the owner's words", %{
    conn: conn
  } do
    annex!()
    {view, _stream} = open!(conn)
    say = &render_hook(element(view, "#composer"), "send", %{"text" => &2, "message_id" => &1})

    say.("m-start", "start ced-1")
    render_async(view)
    assert_push_event(view, "composer:sent", %{message_id: "m-start"})
    assert render(view) =~ "Accepted ced-1. Its PM starts it."

    refute has_element?(view, "#decision-receipt")
    say.("m-decides", "We're going with passkeys.")
    render_async(view)
    assert_push_event(view, "composer:sent", %{message_id: "m-decides"})
    assert has_element?(view, "#decision-receipt", "passkeys")
  end

  @tag spec: "ontic.web.threads.req.remote_thread"
  test "a send goes to annex with its message id, its reply streams in, and Stop stops the turn",
       %{conn: conn} do
    annex!()
    {view, stream} = open!(conn)

    view
    |> element("#composer")
    |> render_hook("send", %{"text" => "Ship it?", "message_id" => "m-1"})

    assert_receive {:posted, "/peer/v1/operator/threads/triage-pm/send",
                    %{"text" => "Ship it?", "message_id" => "m-1"}}

    assert has_element?(view, "#entry-you-m-1", "Ship it?")
    assert_push_event(view, "composer:sent", %{message_id: "m-1"}, 1_000)

    emit(stream, "status", %{"status" => "running", "live" => %{"text" => "Reading the plan"}})

    emit(stream, "entries", %{
      "entries" => [
        %{
          "id" => "msg-r-1",
          "type" => "agent",
          "text" => "Shipping it",
          "head" => true,
          "done" => false
        }
      ],
      "live" => %{"text" => "Running mix test"}
    })

    assert render(view) =~ "Shipping it"
    assert render(view) =~ "Running mix test"
    # The Triage PM's ask on annex wins over its running turn, as on every page.
    assert has_element?(view, "#thread-state[data-presence=waiting]")

    view |> element("#composer-stop") |> render_click()
    assert_receive {:posted, "/peer/v1/operator/threads/triage-pm/stop", _body}

    emit(stream, "status", %{"status" => "idle"})
    refute render(view) =~ "Running mix test"
  end

  describe "the evidence of a turn on annex" do
    @describetag spec: "ontic.web.threads.req.linked_evidence"

    test "the line marks what it cited and the drawer names the facts", %{conn: conn} do
      view = evidence!(conn, %{})
      assert has_element?(view, "#context-facts", "Quay: Open")
      assert has_element?(view, "#citation-context [data-brief]", "2")
      refute has_element?(view, "#citation-cited-only")
    end

    test "an old turn shows what it cited and counts nothing else", %{conn: conn} do
      view = evidence!(conn, %{"cited_only" => true, "context_refs" => []})
      assert has_element?(view, "#citation-cited-only", "Facts it did not cite are kept")
      refute has_element?(view, "#citation-context")
    end

    defp evidence!(conn, changes) do
      fact = &%{"text" => &1, "state" => "current", "marks" => []}

      receipt = %{
        "cited" => 1,
        "decisions" => 1,
        "changed" => 1,
        "cited_refs" => ["f-aaaaaaa"],
        "context_refs" => ["f-ccccccc"],
        "changed_cited_refs" => ["f-aaaaaaa"],
        "changed_context_refs" => [],
        "brief" => 2,
        "read" => 0,
        "retained" => 0
      }

      receipt = Map.merge(receipt, changes)
      call = %{"call_id" => "w1", "verb" => "Recorded", "status" => "completed"}

      turn = %{
        "id" => "run-a-0",
        "done" => true,
        "calls" => [Map.put(call, "refs", ["f-bbbbbbb"])],
        "receipt" => receipt,
        "facts" => %{
          "f-aaaaaaa" => fact.("Pier: Closed"),
          "f-bbbbbbb" => fact.("Crane: Rented"),
          "f-ccccccc" => fact.("Quay: Open")
        }
      }

      page =
        page()
        |> put_in(["thread", "takes"], ["files", "activity"])
        |> update_in(["entries", Access.at(2)], &Map.put(&1, "receipt", receipt))

      FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
        case conn.request_path do
          "/peer/v1/operator/threads/triage-pm/activity" ->
            Req.Test.json(conn, %{"turn" => turn})

          "/peer/v1/operator/threads/triage-pm/stream" ->
            {owner, ref} = conn.private.req_private.ontic_thread
            send(owner, {:remote_thread, ref, {:data, sse("page", page)}})

            receive do
              :close_stream -> Plug.Conn.send_resp(conn, 200, "")
            end
        end
      end)

      {:ok, view, _html} = live(conn, "/instances/annex/chat/triage-pm")
      words = "1 fact cited (1 decision) · 1 changed since"
      assert has_element?(view, "#run-a-0-evidence [data-citation-receipt]", words)
      view |> element("#run-a-0-evidence a") |> render_click()
      render_async(view)
      assert has_element?(view, "#citation-receipt h3", words)
      assert has_element?(view, "#cited-facts", "Pier: Closed")
      assert has_element?(view, "#evidence-facts", "Crane: Rented")
      view
    end

    test "the work row counts the steps, and an older Ontic sends none", %{conn: conn} do
      last = %{"verb" => "Ran", "target" => "mix test", "status" => "completed"}
      live = %{"text" => "Thinking", "done" => 3, "last" => last}

      running(%{"live" => live})
      |> page()
      |> put_in(["thread", "takes"], ["files", "activity"])
      |> annex!()

      {view, stream} = open!(conn)
      assert has_element?(view, "#work-row", "Last · Ran mix test")
      assert has_element?(view, "#work-evidence[href$='?evidence=latest']", "3 steps")

      emit(stream, "status", running(%{"live" => %{"text" => "Thinking"}}))
      refute has_element?(view, "#work-evidence")
      assert has_element?(view, "#work-row", "Thinking")
    end

    test "a line of what it thinks shows, and a tap reads all of it", %{conn: conn} do
      test = self()
      thought = &%{"id" => "thought-1", "live" => true, "line" => &1}
      page = page(running(%{"thought" => thought.("Is the tide in?")}))

      FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
        case conn.request_path do
          "/peer/v1/operator/threads/triage-pm/work/thought-1" ->
            send(test, {:asked, conn.query_string})

            Req.Test.json(conn, %{
              "state" => "ok",
              "output" => "The pier is wet.\nIs the tide in?"
            })

          "/peer/v1/operator/threads/triage-pm/stream" ->
            {owner, ref} = conn.private.req_private.ontic_thread
            send(owner, {:remote_thread, ref, {:data, sse("page", page)}})
            send(test, {:stream, self(), owner, ref, "limit=50&visits=page"})

            receive do
              :close_stream -> Plug.Conn.send_resp(conn, 200, "")
            end
        end
      end)

      {view, stream} = open!(conn)
      assert has_element?(view, "#linked-thought-preview", "Is the tide in?")
      refute_received {:asked, _query}
      assert has_element?(view, "#linked-thought-body.hidden")

      view |> element("#linked-thought-toggle") |> render_click()
      render_async(view)
      assert_received {:asked, "kind=thought"}
      assert has_element?(view, "#linked-thought-body:not(.hidden)", "The pier is wet.")

      emit(stream, "thought", %{"thought" => %{thought.("Yes.") | "live" => false}})
      assert has_element?(view, "#linked-thought-toggle[aria-expanded=true]", "Thoughts")
      emit(stream, "thought", %{"thought" => nil})
      refute has_element?(view, "#linked-thought")
    end
  end

  describe "the plan of a turn on annex" do
    @plan_bar "#thread-plan-bar"

    defp plan(statuses),
      do:
        for(
          {s, n} <- Enum.with_index(statuses, 1),
          do: %{"content" => "Pier #{n}", "status" => s}
        )

    defp running(fields),
      do: Map.merge(%{"status" => "running", "live" => %{"text" => "On it"}}, fields)

    @tag spec: "ontic.web.threads.req.linked_plan"
    test "shows over the work row, follows each list and goes when the list is empty or the turn over",
         %{conn: conn} do
      annex!(page(running(%{"plan" => plan(~w(in_progress pending))})))
      {view, stream} = open!(conn)
      assert has_element?(view, @plan_bar, "Step 1 of 2 · Pier 1")

      emit(stream, "plan", %{"plan" => plan(~w(done failed))})
      assert has_element?(view, @plan_bar, "1 of 2 done, 1 failed")
      emit(stream, "plan", %{"plan" => "no list"})
      assert has_element?(view, @plan_bar, "1 of 2 done, 1 failed")
      emit(stream, "plan", %{"plan" => []})
      refute has_element?(view, @plan_bar)

      emit(stream, "plan", %{"plan" => plan(~w(pending))})
      assert has_element?(view, @plan_bar)
      emit(stream, "status", %{"status" => "idle"})
      refute has_element?(view, @plan_bar)
    end

    @tag spec: "ontic.web.threads.req.linked_plan"
    test "a machine on an older Ontic sends none, and the page draws none", %{conn: conn} do
      annex!(page(running(%{})))
      {view, _stream} = open!(conn)
      assert has_element?(view, "#work-row", "On it")
      refute has_element?(view, @plan_bar)
    end

    @tag spec: "ontic.web.threads.req.linked_plan"
    test "out of reach, the bar and the clock go and nothing says Working in green", %{conn: conn} do
      began = "2026-12-01T10:00:00.000000Z"
      annex!(page(running(%{"turn_at" => began, "plan" => plan(~w(in_progress))})))
      {view, _stream} = open!(conn)
      assert has_element?(view, "#work-row-clock[data-since='#{began}']")

      Store.update("annex", &Map.put(&1, :status, :offline))
      send(view.pid, :fleet_refreshed)
      assert has_element?(view, "#remote-offline")
      refute has_element?(view, @plan_bar)
      refute has_element?(view, "#work-row-clock[data-since]")
      refute has_element?(view, "#thread-state.text-live-ink")
    end

    # An open Activity whose reads the test answers: {:activity, reader} for each.
    defp follow!(conn) do
      test = self()
      page = page(running(%{"plan" => plan(~w(in_progress))}))
      page = put_in(page, ["thread", "takes"], ["files", "activity"])

      call = %{
        "call_id" => "c1",
        "verb" => "Ran",
        "running" => "Running",
        "status" => "completed"
      }

      FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
        case conn.request_path do
          "/peer/v1/operator/threads/triage-pm/activity" ->
            send(test, {:activity, self()})

            receive do
              {:answer, done} ->
                turn = %{"id" => "run-1", "done" => done, "calls" => [call]}
                turn = Map.put(turn, "plan", if(done, do: plan(~w(done)), else: []))
                Req.Test.json(conn, %{"turn" => turn})
            end

          "/peer/v1/operator/threads/triage-pm/stream" ->
            {owner, ref} = conn.private.req_private.ontic_thread
            send(owner, {:remote_thread, ref, {:data, sse("page", page)}})
            send(test, {:stream, owner, ref})
            receive do: (:close_stream -> Plug.Conn.send_resp(conn, 200, ""))
        end
      end)

      {:ok, view, _html} = live(conn, "/instances/annex/chat/triage-pm?evidence=latest")
      assert_receive {:stream, owner, ref}
      {view, %{owner: owner, ref: ref}}
    end

    @tag spec: "ontic.web.threads.req.linked_plan"
    test "an open Activity reads the turn when that machine says a change, and once at its end",
         %{conn: conn} do
      {view, stream} = follow!(conn)
      assert_receive {:activity, first}

      # What comes during a read starts no second one beside it.
      emit(stream, "status", running(%{"live" => %{"text" => "Next"}}))
      refute_receive {:activity, _}, 1_200
      send(first, {:answer, false})
      assert_receive {:activity, second}, 3_000
      assert has_element?(view, "#activity-plan-bar", "Step 1 of 1 · Pier 1")

      # A quiet turn is not read every second. A change does not wait for the quiet read.
      send(second, {:answer, false})
      refute_receive {:activity, _}, 1_500
      emit(stream, "plan", %{"plan" => plan(~w(done))})
      assert_receive {:activity, third}, 3_000

      # The turn ends during the third, so one more reads the end, and then none.
      emit(stream, "status", %{"status" => "idle"})
      refute has_element?(view, "#work-row")
      send(third, {:answer, false})
      assert_receive {:activity, last}, 3_000
      send(last, {:answer, true})
      refute_receive {:activity, _}, 1_500
      refute has_element?(view, "#activity-plan-bar")
      assert has_element?(view, "#activity-plan h3", "Plan 1 of 1")
    end

    @tag spec: "ontic.web.threads.req.linked_plan"
    test "an open Activity of a quiet turn reads now and then until it is over", %{conn: conn} do
      FleetStub.use_stub!(thread_backoff: [20], quiet_read_ms: 50)
      {_view, stream} = follow!(conn)

      for _quiet <- 1..3 do
        assert_receive {:activity, reader}
        send(reader, {:answer, false})
      end

      assert_receive {:activity, reader}
      emit(stream, "status", %{"status" => "idle"})
      send(reader, {:answer, true})
      refute_receive {:activity, _}, 1_500
    end
  end

  @tag spec: "ontic.web.threads.req.remote_thread"
  test "a turn's clock counts from when it began on annex, not from when the page opened", %{
    conn: conn
  } do
    began = "2026-12-01T10:00:00.000000Z"
    running = %{"status" => "running", "live" => %{"text" => "Reading the plan"}}
    annex!(page(Map.put(running, "turn_at", began)))
    {view, stream} = open!(conn)

    assert has_element?(view, "#work-row-clock[data-since='#{began}']")
    # Another word of the same turn leaves its clock alone.
    emit(stream, "status", running)
    assert has_element?(view, "#work-row-clock[data-since='#{began}']")

    # The next turn begins while the page is open.
    emit(stream, "status", %{"status" => "idle"})
    emit(stream, "status", running)
    assert has_element?(view, "#work-row-clock[data-since]")
    refute has_element?(view, "#work-row-clock[data-since='#{began}']")
  end

  @tag spec: "ontic.web.threads.req.remote_thread"
  test "a machine whose release does not say when the turn began shows no clock", %{conn: conn} do
    annex!(page(%{"status" => "running", "live" => %{"text" => "Reading the plan"}}))
    {view, _stream} = open!(conn)

    assert render(view) =~ "Reading the plan"
    refute has_element?(view, "#work-row-clock[data-since]")
  end

  @tag spec: ["ontic.web.threads.req.remote_thread", "ontic.attention.remote_approvals"]
  test "the Triage PM's ask on annex stands in its thread, and Allow once goes to annex", %{
    conn: conn
  } do
    annex!()
    {view, _stream} = open!(conn)

    assert has_element?(view, "#remote-holds #object-peer-annex--ask-h-7")
    refute has_element?(view, "#remote-holds #object-peer-annex--card-c1")

    render_click(view, "att_remote", %{"row" => "peer-annex--card-c1", "decision" => "approve"})
    render_async(view)
    refute_received {:posted, _, _}

    card = open_item(view, "#object-peer-annex--ask-h-7")
    view |> element(card <> "-allow-once") |> render_click()

    assert_receive {:posted, "/peer/v1/operator/approvals/ask/ask-h-7",
                    %{"decision" => "allow_once"}}

    render_async(view)
    refute has_element?(view, card <> "-allow-once")
    assert has_element?(view, card, "Allowed once at")
  end

  defp turn_json(fields) do
    Map.merge(
      %{
        "id" => "run-a-9",
        "type" => "run",
        "label" => "Evidence · 2 commands",
        "evidence" => "Evidence · 2 commands",
        "tally" => %{"refs" => 0, "commands" => 2, "facts" => 0, "plan" => ["done", "pending"]},
        "at" => "2026-12-09T09:00:06Z"
      },
      fields
    )
  end

  @tag spec: "ontic.web.threads.req.linked_turn_line"
  test "a turn there says whom it wrote to, what failed last and what it holds", %{conn: conn} do
    reader = Ecto.UUID.generate()
    sent = %{"call_id" => "c-1", "name" => "Garden PM", "verb" => "Sent to", "tracked" => true}
    sent = Map.merge(sent, %{"session_id" => reader, "mark" => %{"shape" => 2, "hue" => 3}})
    state = %{"kind" => "failed", "words" => "Offline 24h"}

    away = %{"call_id" => "c-2", "name" => "Till PM", "verb" => "Not delivered to"}
    away = Map.merge(away, %{"instance" => "shed", "state" => state})

    failed = %{
      "call_id" => "c-3",
      "name" => "Bash",
      "verb" => "Ran",
      "target" => "mix test",
      "family" => "shell",
      "status" => "failed",
      "error" => "2 tests failed"
    }

    # One on a machine that is not linked here has no page here, and one that the link may not
    # name comes without its machine.
    far = %{"call_id" => "c-4", "name" => "Pier PM", "instance" => "shed", "session_id" => reader}
    hidden = %{"call_id" => "c-5", "name" => "Another agent", "verb" => "Not delivered to"}
    hidden = Map.put(hidden, "state", %{"kind" => "failed", "words" => nil})

    run = turn_json(%{"sent" => [sent, away, far, hidden], "pinned" => failed})
    page = put_in(page(), ["thread", "takes"], ["activity"])
    annex!(update_in(page["entries"], &(&1 ++ [run])))
    {view, stream} = open!(conn)

    assert has_element?(view, "#sent-c-1", "Sent to")
    assert has_element?(view, "#sent-c-1", "Garden PM")
    assert has_element?(view, "#sent-c-1", "Not read yet")
    refute has_element?(view, "#sent-c-1 a")
    view |> element("#sent-c-1 button") |> render_click()
    jump = "#sent-c-1 [data-opened] a[href='/instances/annex/chat/#{reader}']"
    assert has_element?(view, jump <> "[aria-label='Open thread: Garden PM']")
    assert has_element?(view, "[data-chips] #sent-c-1 [data-name=rest]", "Garden PM")
    refute has_element?(view, "[data-chips] #sent-c-2, [data-chips] #sent-c-5")
    refute has_element?(view, "#sent-c-4 [data-read]")
    # What went on to a third machine says where it stands. Its failure is looked into there.
    assert has_element?(view, "#sent-c-2", "Offline 24h")
    assert has_element?(view, "#sent-c-2", "shed")
    refute has_element?(view, "#sent-c-2 a, #sent-c-2-diagnose")
    assert has_element?(view, "#sent-c-4", "Pier PM")
    refute has_element?(view, "#sent-c-4 a")
    assert has_element?(view, "#sent-c-5", "Failed")
    refute has_element?(view, "#sent-c-5 a, #sent-c-5 [data-instance]")
    assert has_element?(view, "#pinned-c-3", "2 tests failed")
    assert has_element?(view, "#run-a-9-evidence", "Stopped at step 2 of 2")

    # Once it is read there, the same line says when.
    read = Map.put(sent, "read_at", "2026-12-09T09:05:00Z")
    emit(stream, "entries", %{"entries" => [turn_json(%{"sent" => [read]})]})
    assert has_element?(view, "#sent-c-1", "Read ")
    refute has_element?(view, "#sent-c-1", "Not read yet")

    # The failed call opens in Activity.
    assert has_element?(view, "#run-a-9-evidence[href*='evidence=run-a-9']")
  end

  @tag spec: "ontic.web.threads.req.linked_turn_line"
  test "a turn there counts the questions it asked that still wait", %{conn: conn} do
    [ask | rest] = Ontic.FleetStub.snapshot()["waiting"]
    detail = put_in(ask["detail"]["hold"]["kind"], "question")["detail"]
    question = %{"id" => "question-h-7", "kind" => "question", "detail" => detail}
    question = Map.merge(ask, Map.put(question, "digest", Ontic.Fleet.Remote.digest(detail)))
    page = put_in(page(), ["thread", "takes"], ["activity"])
    annex!(Map.put(page, "entries", [turn_json(%{"asked" => ["h-7", "h-6"]})]))
    Store.update("annex", &put_in(&1.snapshot["waiting"], [question | rest]))
    {view, _stream} = open!(conn)
    assert has_element?(view, "#run-a-9-questions", "1 open question")

    Store.update("annex", &put_in(&1.snapshot["waiting"], rest))
    :ok = Ontic.Attention.broadcast()
    gone? = fn -> not has_element?(view, "#run-a-9-questions") end
    assert Ontic.RuntimeCase.eventually(gone?)
    assert has_element?(view, "#run-a-9-evidence")
  end

  @tag spec: "ontic.web.threads.req.linked_turn_line"
  test "a turn there that only cited facts has its line", %{conn: conn} do
    cited = %{"label" => nil, "evidence" => nil, "tally" => nil, "receipt" => %{"cited" => 1}}
    page = put_in(page(), ["thread", "takes"], ["activity"])
    annex!(update_in(page["entries"], &(&1 ++ [turn_json(cited)])))
    {view, _stream} = open!(conn)
    assert has_element?(view, "#run-a-9-evidence", "1 fact cited")
  end

  @tag spec: ["ontic.web.threads.req.linked_states", "ontic.attention.remote_approvals"]
  test "an ask they denied on annex's thread stays with its answer once annex sends it no more",
       %{conn: conn} do
    annex!()
    {view, stream} = open!(conn)
    marker = "#object-peer-annex--ask-h-7"
    card = open_item(view, marker)
    view |> element(card <> "-deny") |> render_click()
    assert_receive {:posted, "/peer/v1/operator/approvals/ask/ask-h-7", %{"decision" => "deny"}}
    render_async(view)
    assert has_element?(view, card, "Denied at")

    Store.update("annex", &put_in(&1.snapshot["waiting"], []))
    :ok = Ontic.Attention.broadcast()
    assert Ontic.RuntimeCase.eventually(fn -> not (render(view) =~ "peer-annex--card-c1") end)
    assert has_element?(view, "#remote-holds " <> marker)
    refute has_element?(view, "#remote-holds #{marker}[data-status=pending]")
    assert has_element?(view, card, "Denied at")
    refute has_element?(view, "#item-missing")

    # Nothing of it stays once annex no longer shows the thread here.
    send(stream.owner, {:remote_thread, stream.ref, {:closed, {:status, 403}}})
    assert has_element?(view, "#remote-closed")
    refute render(view) =~ "Denied at"
    refute has_element?(view, marker)
  end

  @tag spec: "ontic.web.threads.req.remote_thread"
  test "a thread annex does not share says that its waiting cards are answered on Home", %{
    conn: conn
  } do
    annex!()
    {view, stream} = open!(conn)
    send(stream.owner, {:remote_thread, stream.ref, {:closed, {:status, 403}}})

    closed = "annex does not share this thread with this machine."
    assert has_element?(view, "#remote-holds #object-peer-annex--ask-h-7")
    assert closed_words(view) == closed <> " You can answer its waiting cards on Home."

    waits!(fn waiting -> Enum.filter(waiting, &(&1["id"] == "ask-h-7")) end)
    one = closed <> " You can answer its waiting card on Home."
    assert Ontic.RuntimeCase.eventually(fn -> closed_words(view) == one end)
    assert has_element?(view, "#remote-holds #object-peer-annex--ask-h-7")

    waits!(fn _waiting -> [] end)
    assert Ontic.RuntimeCase.eventually(fn -> closed_words(view) == closed end)
    refute has_element?(view, "#remote-holds")
  end

  defp waits!(change) do
    Store.update("annex", &update_in(&1.snapshot["waiting"], change))
    :ok = Ontic.Attention.broadcast()
  end

  defp closed_words(view) do
    view
    |> element("#remote-closed")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  @tag spec: "ontic.web.threads.req.deep_links"
  test "?item= lands on the ask after annex's newest message, or says that nothing matches", %{
    conn: conn
  } do
    annex!()
    path = "/instances/annex/chat/triage-pm"

    {view, _stream} = open!(conn, path <> "?item=h-7")
    assert_push_event(view, "thread-item:reveal", %{id: "object-peer-annex--ask-h-7"})
    assert has_element?(view, "#entries ~ #remote-holds #object-peer-annex--ask-h-7")
    refute has_element?(view, "#item-missing")

    {view, _stream} = open!(conn, path <> "?item=h-999")
    assert_push_event(view, "thread-item:reveal", %{id: "remote-item"})

    assert has_element?(
             view,
             "#entries ~ #remote-item #item-missing",
             "This was answered already, or it is gone."
           )
  end

  @tag spec: "ontic.web.threads.req.remote_thread"
  test "a peer that drops out shows the calm strip, apart from the reconnect banner, and keeps a send",
       %{conn: conn} do
    annex!()
    {view, _stream} = open!(conn)
    refute has_element?(view, "#remote-offline")
    refute has_element?(view, "#composer-send[disabled]")

    Store.update("annex", &Map.put(&1, :status, :offline))
    send(view.pid, :fleet_refreshed)

    assert has_element?(
             view,
             "#remote-offline[data-instance=annex]",
             "Can't reach annex."
           )

    # Nobody here knows whether that machine's turns still run.
    assert has_element?(
             view,
             "#remote-offline-words",
             "What you send waits here until it is back."
           )

    refute has_element?(view, "#remote-offline", "keep going")

    # A reason that comes later shows too.
    Store.update("annex", &Map.put(&1, :error, "annex stopped answering."))
    send(view.pid, :fleet_refreshed)
    assert has_element?(view, "#remote-offline-words", "annex stopped answering.")

    refute has_element?(view, "#thread-info[disabled]")
    assert has_element?(view, "#remote-offline #remote-retry", "Retry annex")
    refute has_element?(view, "#remote-offline[data-tone=stuck]")

    view
    |> element("#composer")
    |> render_hook("send", %{"text" => "Hi", "message_id" => "m-off"})

    refute_received {:posted, _path, _body}
    assert has_element?(view, "#entry-you-m-off", "Sends when annex is back")
    assert_push_event(view, "composer:sent", %{message_id: "m-off"})
  end

  @tag spec: "ontic.platform.database_gone"
  test "an open thread says that the peer's database is down, and reads again once it is back",
       %{conn: conn} do
    annex!()
    {view, _stream} = open!(conn)

    # The thread's own stream reads no database there, so it stays open.
    gone = %{status: :degraded, database_gone: DateTime.utc_now()}
    Store.update("annex", &Map.merge(&1, gone))
    send(view.pid, :fleet_refreshed)
    assert has_element?(view, "#remote-offline-lamp", "Database down")
    assert has_element?(view, "#remote-offline-words", "annex's database has not answered since")
    refute has_element?(view, "#remote-offline-words", "Can't reach")

    Store.update("annex", &Map.merge(&1, %{status: :online, database_gone: nil}))
    send(view.pid, :fleet_refreshed)
    assert Ontic.RuntimeCase.eventually(fn -> not has_element?(view, "#remote-offline") end)
  end

  @tag spec: "ontic.web.threads.req.remote_first_page"
  test "a thread opens with the messages kept from the last read, until its machine answers",
       %{conn: conn} do
    annex!()
    test = self()

    # The machine takes its time: the stream answers when the test says so.
    kept = page()
    Store.put_page("annex", "triage-pm", kept)

    Req.Test.stub(Ontic.Req, fn %{request_path: "/peer/v1/operator/threads/triage-pm/stream"} =
                                  conn ->
      {owner, ref} = conn.private.req_private.ontic_thread
      send(test, {:stream, self(), owner, ref, conn.query_string})
      receive(do: (:close_stream -> Plug.Conn.send_resp(conn, 200, "")))
    end)

    {view, stream} = open!(conn)
    assert has_element?(view, "#entry-msg-a-0", "It ships tonight on annex.")
    assert has_element?(view, "#entries > :first-child [data-entry=divider]")
    refute has_element?(view, "#loading-history")
    assert has_element?(view, "#show-earlier[disabled]")

    said = %{"id" => "msg-b-0", "type" => "agent", "text" => "It shipped.", "done" => true}
    emit(stream, "page", %{kept | "entries" => kept["entries"] ++ [said]})
    assert has_element?(view, "#entry-msg-b-0", "It shipped.")
    assert has_element?(view, "#show-earlier:not([disabled])")

    # What arrives while it is open is kept too, a message still being written is not.
    open = %{"id" => "msg-d-0", "type" => "agent", "text" => "And", "done" => false}
    emit(stream, "entries", %{"entries" => [%{said | "id" => "msg-c-0"}, open]})
    render(view)
    ids = for entry <- Store.page("annex", "triage-pm")["entries"], do: entry["id"]
    assert ids == ~w(you-m-0 msg-a-0 run-a-0 msg-b-0 msg-c-0)
  end

  @tag spec: "ontic.web.threads.req.remote_thread"
  test "a fact of annex reads its text, and one it did not send reads unknown", %{conn: conn} do
    annex!()
    {view, stream} = open!(conn)

    emit(stream, "entries", %{
      "entries" => [
        %{
          "id" => "msg-a-1",
          "type" => "agent",
          "text" => "It follows [[f-aaaa111]] and [[f-bbbb222]].",
          "facts" => %{
            "f-aaaa111" => %{
              "text" => "Import plan: Daily",
              "now" => nil,
              "state" => "unreviewed",
              "marks" => ["unreviewed"]
            }
          }
        }
      ]
    })

    assert has_element?(view, "#entry-msg-a-1 span[data-chip=unreviewed]", "Import plan: Daily")
    assert has_element?(view, "#entry-msg-a-1 [data-chip=unknown]", "f-bbbb222")

    # That one came from an older Ontic, which has no answer for it. A fact that is gone says so.
    refute has_element?(view, "#entry-msg-a-1 a[data-chip]")
    render_patch(view, "/instances/annex/chat/triage-pm?fact=f-aaaa111")
    render_async(view)
    assert has_element?(view, "#fact-panel #fact-close")
  end

  @tag spec: "ontic.web.threads.req.remote_find"
  test "a search hit lands on its message, in the newest page or an older one", %{conn: conn} do
    annex!()
    {view, _stream} = open!(conn, "/instances/annex/chat/triage-pm?find=Ships")
    assert has_element?(view, "#thread-find-reveal")
    assert_push_event(view, "thread-find:reveal", %{id: "entry-msg-a-0"})
    refute_received {:read, _query}

    {view, _stream} = open!(conn, "/instances/annex/chat/triage-pm?find=question older")
    assert_receive {:read, query}
    assert URI.decode_query(query) == %{"before" => "older", "limit" => "200"}
    assert_push_event(view, "thread-find:reveal", %{id: "entry-you-m-old"})

    {view, _stream} = open!(conn, "/instances/annex/chat/triage-pm?find=never said")
    # The older page read just now is still kept, back to the thread's start.
    refute_received {:read, _query}
    render_async(view)
    assert render(view) =~ "Could not find that message here."
  end

  @tag spec: ["ontic.web.threads.req.remote_thread", "ontic.web.shell.req.stamps"]
  test "a line names each day, once where pages meet, and a message of today brings its own", %{
    conn: conn
  } do
    now = DateTime.utc_now()
    day = &DateTime.add(now, -&1, :day)
    line = &ThreadLive.day_entry(DateTime.to_date(day.(&1)), DateTime.to_date(now)).label

    entry = fn id, days ->
      %{"id" => id, "type" => "agent", "head" => true, "text" => "Said #{id}", "at" => day.(days)}
    end

    annex!(
      page(%{"entries" => [entry.("a", 9), entry.("b", 8), entry.("c", 8)]}),
      [entry.("y", 10), entry.("z", 9)]
    )

    {view, stream} = open!(conn)

    lines = fn ->
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[data-entry=divider]")
      |> Enum.map(&String.trim(LazyHTML.text(&1)))
    end

    assert lines.() == [line.(9), line.(8)]
    assert has_element?(view, "#entry-c time", ~r/\w+ \d+, \d+:\d+/)

    emit(stream, "entries", %{"entries" => [entry.("a", 9), entry.("d", 0)]})
    assert lines.() == [line.(9), line.(8), "Today"]

    view |> element("#show-earlier") |> render_click()
    render_async(view)
    assert lines.() == [line.(10), line.(9), line.(8), "Today"]
  end

  @tag spec: "ontic.web.threads.req.linked_swarm"
  test "a swarm there has its card, which follows it and stays unfolded", %{conn: conn} do
    id = Ecto.UUID.generate()

    member = fn handle, more ->
      Map.merge(
        %{
          "handle" => handle,
          "title" => "Work of " <> handle,
          "ref" => "pay-" <> handle,
          "harness" => "claude",
          "presence" => "idle"
        },
        more
      )
    end

    members =
      [
        member.("rates", %{"presence" => "working"}),
        # Its program is not known yet.
        member.("far", %{"machine" => "shed", "presence" => "stuck", "harness" => nil})
      ] ++ for n <- 1..5, do: member.("idle#{n}", %{})

    swarm = %{"id" => id, "goal" => "prices in francs", "status" => "running"}
    swarm = Map.merge(swarm, %{"members" => members, "newest" => nil})

    line = %{
      "id" => "swarm-" <> id,
      "type" => "system",
      "text" => "Started a swarm of 7 agents on prices in francs",
      "at" => "2026-12-09T09:10:00Z",
      "swarm" => swarm
    }

    annex!(update_in(page()["entries"], &(&1 ++ [line])))
    {view, stream} = open!(conn)
    card = "#swarm-" <> id
    assert has_element?(view, card, "Swarm on prices in francs")
    refute has_element?(view, card <> "-open")
    refute has_element?(view, "#entry-swarm-" <> id, "Started a swarm")
    assert has_element?(view, ~s(#{card}-rates a[href="/instances/annex/chat/pay-rates"]))
    assert has_element?(view, "#{card}-rates [data-lamp=live]", "Working")
    # One on a machine that is not linked here has no page here.
    assert has_element?(view, "#{card}-far", "shed")
    refute has_element?(view, "#{card}-far a")

    refute has_element?(view, "#{card}-idle5")
    view |> element("#{card}-more", "2 more") |> render_click()
    assert has_element?(view, "#{card}-idle5")

    # It comes again with what changed.
    now = %{
      swarm
      | "status" => "finished",
        "newest" => %{"handle" => "rates", "text" => "At six."}
    }

    emit(stream, "entries", %{"entries" => [%{line | "swarm" => now}]})
    assert has_element?(view, card, "Finished")
    assert has_element?(view, "#{card}-newest", "@rates")
    assert has_element?(view, "#{card}-newest", "At six.")
    assert has_element?(view, "#{card}-idle5")

    emit(stream, "dropped", %{"ids" => ["swarm-" <> id]})
    refute has_element?(view, card)

    # One that cannot be read is the line in words.
    emit(stream, "entries", %{"entries" => [%{line | "id" => "swarm-x", "swarm" => %{}}]})
    assert has_element?(view, "#entry-swarm-x", "Started a swarm of 7 agents")
  end

  defp said_json(id, clock),
    do: %{"id" => id, "type" => "you", "text" => id, "at" => "2026-12-09T#{clock}:00Z"}

  @tag spec: "ontic.web.threads.req.linked_since"
  test "New since stands over the first message after their last visit there", %{conn: conn} do
    entries = [said_json("you-a", "09:00"), said_json("you-b", "09:10")]
    annex!(page(%{"entries" => entries, "last_visit" => "2026-12-09T09:05:00Z"}))
    {view, stream} = open!(conn)
    assert has_element?(view, "#thread-body[data-last-visit='2026-12-09T09:05:00Z']")
    assert has_element?(view, "#entry-you-a ~ #entry-new", "New since")
    assert has_element?(view, "#entry-new ~ #entry-you-b")

    # What comes while they read, and a stream that comes back, move nothing.
    emit(stream, "entries", %{"entries" => [said_json("you-c", "09:20")]})
    late = page(%{"entries" => entries, "last_visit" => "2026-12-09T09:30:00Z"})
    emit(stream, "page", late)
    assert has_element?(view, "#thread-body[data-last-visit='2026-12-09T09:05:00Z']")
    assert has_element?(view, "#entry-you-a ~ #entry-new ~ #entry-you-b")
  end

  @tag spec: "ontic.web.threads.req.linked_since"
  test "New since moves up with the older messages that are new too", %{conn: conn} do
    older = [said_json("you-old", "08:00"), said_json("you-mid", "08:30")]
    entries = [said_json("you-a", "09:00")]
    annex!(page(%{"entries" => entries, "last_visit" => "2026-12-09T08:15:00Z"}), older)
    {view, _stream} = open!(conn)
    assert has_element?(view, "#entry-new ~ #entry-you-a")

    view |> element("#show-earlier") |> render_click()
    render_async(view)
    assert has_element?(view, "#entry-you-old ~ #entry-new ~ #entry-you-mid ~ #entry-you-a")
  end

  @tag spec: "ontic.web.threads.req.linked_since"
  test "a thread there with no messages says what happened since they were here", %{conn: conn} do
    last = Ecto.UUID.generate()

    since = %{
      "from" => "2026-12-09T09:00:00Z",
      "items" => [%{"id" => "since-pending", "text" => "2 holds wait on you", "ref" => nil}],
      "last" => %{"id" => last, "harness" => "claude", "at" => "2026-12-08T09:00:00Z"}
    }

    visit = since["from"]
    fields = %{"entries" => [], "cursor" => nil, "since" => since, "last_visit" => visit}
    annex!(page(fields))
    {view, stream} = open!(conn)
    assert has_element?(view, "#since-card", "Since you were here")
    assert has_element?(view, "#since-card #since-pending", "2 holds wait on you")
    assert has_element?(view, ~s(#since-last-session[href="/instances/annex/sessions/#{last}"]))
    refute has_element?(view, "#since-first")
    refute has_element?(view, "#thread-empty")
    assert has_element?(view, "#thread-body[data-last-visit]")

    # Nothing of it stays once annex no longer shows the thread here.
    send(stream.owner, {:remote_thread, stream.ref, {:closed, {:status, 403}}})
    assert has_element?(view, "#remote-closed")
    refute has_element?(view, "#since-card")
    refute has_element?(view, "#thread-body[data-last-visit]")
  end

  @tag spec: "ontic.web.threads.req.remote_thread"
  test "a stream that ends reconnects on a fresh bounded page, and Show earlier reads 50 before the cursor",
       %{conn: conn} do
    annex!()
    {view, stream} = open!(conn)
    assert has_element?(view, "#entry-msg-a-0")
    # The page that machine sent, not a kept one, is where the hook finds the last seen spot.
    assert has_element?(view, "#thread-body[data-history-seq='2']")
    assert has_element?(view, "#palette-here button", "Last turn")
    refute has_element?(view, "#thread-header button[aria-label='Last turn']")
    view |> element("#thread-body") |> render_hook("last_sent_missing", %{"why" => "none"})
    assert has_element?(view, "#toast-info", "You have not sent a message in this thread.")

    send(stream.stub, :close_stream)
    assert_receive {:stream, _stub, owner, _ref, "limit=50&visits=page"}, 2_000
    assert owner == view.pid
    assert has_element?(view, "#entry-msg-a-0")

    view |> element("#show-earlier") |> render_click()
    assert_receive {:read, query}
    assert URI.decode_query(query) == %{"before" => "older", "limit" => "50"}
    render_async(view)
    assert has_element?(view, "#entries > :first-child#entry-you-m-old", "An older question")
    refute has_element?(view, "#show-earlier")
  end

  @tag spec: "ontic.web.threads.req.remote_first_page"
  test "a stream that comes back leaves the older messages they loaded, however many", %{
    conn: conn
  } do
    said = fn id, minute ->
      at = DateTime.add(~U[2026-12-09 00:00:00Z], minute, :minute)
      %{"id" => id, "type" => "agent", "text" => "Said #{id}", "head" => true, "at" => at}
    end

    # More than what is kept of a thread.
    older = for n <- 1..240, do: said.("old-#{n}", n)
    # The other machine's newest page, which changes while the link is down.
    {:ok, newest} =
      Agent.start_link(fn -> [said.("a", 300), said.("b", 301), said.("c", 302)] end)

    test = self()

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      case conn.private.req_private do
        %{ontic_thread: {owner, ref}} ->
          page = page(%{"entries" => Agent.get(newest, & &1), "cursor" => "older"})
          send(owner, {:remote_thread, ref, {:data, sse("page", page)}})
          send(test, {:stream, self()})

          receive do
            :close_stream -> Plug.Conn.send_resp(conn, 200, "")
          end

        _read ->
          Req.Test.json(conn, %{"entries" => older, "cursor" => nil})
      end
    end)

    {:ok, view, _html} = live(conn, "/instances/annex/chat/triage-pm")
    assert_receive {:stream, stub}
    assert has_element?(view, "#thread-body[data-earlier='0']")
    view |> element("#show-earlier") |> render_click()
    render_async(view)
    # So the page knows that older messages came, and scrolling up can ask for the next ones.
    assert has_element?(view, "#thread-body[data-earlier='1']")

    Agent.update(newest, fn [a, _b, c] -> [a, %{c | "text" => "Said again"}, said.("d", 303)] end)
    send(stub, :close_stream)
    assert_receive {:stream, _stub}, 2_000

    ids =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#entries > [id^=entry-]:not([id^=entry-day-])")
      |> LazyHTML.attribute("id")

    assert ids == for(%{"id" => id} <- older, do: "entry-" <> id) ++ ~w(entry-a entry-c entry-d)
    assert has_element?(view, "#entry-c", "Said again")
    # The start of the thread is still on the page.
    refute has_element?(view, "#show-earlier")
  end

  @tag spec: "ontic.web.threads.req.turn_provenance"
  test "a switch that a later page brings stands above the turn it began", %{conn: conn} do
    row = fn id, type, minute ->
      at = DateTime.add(~U[2026-12-09 00:00:00Z], minute, :minute)
      %{"id" => id, "type" => type, "text" => "Said #{id}", "at" => at}
    end

    before = [row.("a", "agent", 1), row.("b", "you", 2), row.("c", "agent", 3)]
    line = %{"id" => "switch-turn-1", "type" => "switch", "harness" => "claude"}
    line = Map.merge(line, %{"model" => "claude-opus-5-6", "reroute" => true})
    line = Map.put(line, "at", ~U[2026-12-09 00:02:00Z])
    test = self()

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      %{ontic_thread: {owner, ref}} = conn.private.req_private
      say = &send(owner, {:remote_thread, ref, {:data, sse("page", page(%{"entries" => &1}))}})
      say.(before)
      send(test, {:stream, self()})

      receive do
        :moved ->
          say.(List.insert_at(before, 1, line))
          from = [{~U[2026-12-09 00:00:00Z], "Claude Opus 5.5"}, {~U[2026-12-09 00:02:00Z], nil}]
          from = for {at, note} <- from, do: %{"at" => at, "note" => note}
          send(owner, {:remote_thread, ref, {:data, sse("models", %{"from" => from})}})
      end

      receive do
        :close_stream -> Plug.Conn.send_resp(conn, 200, "")
      end
    end)

    {:ok, view, _html} = live(conn, "/instances/annex/chat/triage-pm")
    assert_receive {:stream, stub}
    assert has_element?(view, "#entry-c")
    send(stub, :moved)
    assert Ontic.RuntimeCase.eventually(fn -> has_element?(view, "#entry-switch-turn-1") end)

    ids =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#entries > [id^=entry-]:not([id^=entry-day-])")
      |> LazyHTML.attribute("id")

    assert ids == ~w(entry-a entry-switch-turn-1 entry-b entry-c)
    assert_push_event(view, "turn-models", %{rows: rows})
    assert %{id: "entry-a", note: "Claude Opus 5.5"} in rows
    assert %{id: "entry-c", note: nil} in rows
    send(stub, :close_stream)
  end

  # Opened by a link, it has no row in the sidebar to take a mark from.
  @tag spec: ["ontic.web.threads.req.remote_thread", "ontic.web.threads.req.turn_provenance"]
  test "a linked plain thread wears its program's mark, and each turn the one that answered", %{
    conn: conn
  } do
    thread =
      Map.merge(page()["thread"], %{"slug" => "tides", "name" => "Claude", "mark" => "harness"})

    answer = %{"harness" => "codex", "name" => "Codex", "note" => "GPT-6.2 Sol"}
    said = %{"id" => "a", "type" => "agent", "text" => "Low at noon", "head" => true}
    said = Map.merge(said, %{"answer" => answer, "at" => "2026-12-09T09:00:05Z"})

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      %{ontic_thread: {owner, ref}} = conn.private.req_private
      page = page(%{"thread" => thread, "entries" => [said]})
      send(owner, {:remote_thread, ref, {:data, sse("page", page)}})

      receive do
        :close_stream -> Plug.Conn.send_resp(conn, 200, "")
      end
    end)

    {:ok, view, _html} = live(conn, "/instances/annex/chat/tides")
    assert Ontic.RuntimeCase.eventually(fn -> has_element?(view, "#entry-a") end)
    assert has_element?(view, "#entry-a svg[data-harness=codex]")
    assert has_element?(view, "#thread-mark[data-mark=harness] svg[data-harness=claude]")
  end
end
