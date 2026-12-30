defmodule OnticWeb.ThreadLive.LinkedPartTest do
  # An older part of a thread on another machine, as this machine's page shows it. annex is a
  # thread of forty turns, whose newest page holds the last three.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.linked_part"

  import Ontic.RuntimeCase, only: [eventually: 1]
  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, ToolsHelpers}
  alias Ontic.Fleet.Store

  @path "/peer/v1/operator/threads/triage-pm"

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!(thread_backoff: [20])
    ToolsHelpers.seed!()
    {:ok, newest} = Agent.start_link(fn -> newest(38..40) end)
    %{newest: newest}
  end

  defp turn(n, text \\ nil) do
    at = DateTime.add(~U[2026-12-09 09:00:00Z], n, :minute)
    %{"id" => "you-m-#{n}", "type" => "you", "text" => text || "Turn #{n}.", "at" => at}
  end

  defp part(turns, fields), do: Map.merge(%{"entries" => Enum.map(turns, &turn/1)}, fields)

  defp newest(turns) do
    part(turns, %{
      "thread" => %{
        "slug" => "triage-pm",
        "kind" => "chat",
        "name" => "Triage PM",
        "harness" => "claude",
        "domain" => "work",
        "permission" => "ask"
      },
      "cursor" => "before-#{turns.first}",
      "earlier_turns" => turns.first - 1,
      "status" => "idle"
    })
  end

  # `answer` is what annex says to a read of a page, by its query.
  defp annex!(c, answer \\ &read/1) do
    test = self()

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      case {conn.method, String.replace_prefix(conn.request_path, @path, "")} do
        {"GET", "/stream"} ->
          {owner, ref} = conn.private.req_private.ontic_thread
          page = Agent.get(c.newest, & &1)
          send(owner, {:remote_thread, ref, {:data, sse("page", page)}})
          send(test, {:stream, self(), owner, ref})
          receive(do: (:close_stream -> Plug.Conn.send_resp(conn, 200, "")))

        {"GET", ""} ->
          query = conn.query_string |> URI.decode_query() |> Map.delete("limit")
          send(test, {:read, query})

          case answer.(query) do
            status when is_integer(status) -> Plug.Conn.send_resp(conn, status, "")
            page -> Req.Test.json(conn, page)
          end

        {"POST", "/act/find"} ->
          Req.Test.json(conn, %{"ids" => ["entry-you-m-39"], "more" => false})

        {"POST", path} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test, {:posted, path, Jason.decode!(body)})
          Req.Test.json(conn, %{"outcome" => "ok"})
      end
    end)

    {:ok, view, _html} = live(c.conn, "/instances/annex/chat/triage-pm")
    view |> tap(&stream!/1)
  end

  defp read(%{"turn" => "8"}),
    do:
      part(7..12, %{
        "turn" => "you-m-9",
        "cursor" => "before-7",
        "newer" => "after-12",
        "earlier_turns" => 6
      })

  defp read(%{"before" => "before-7"}),
    do: part(1..6, %{"cursor" => nil, "earlier_turns" => 0})

  defp read(%{"after" => "after-12"}), do: part(13..30, %{"newer" => "after-30"})
  defp read(%{"after" => "after-30"}), do: part(31..40, %{"newer" => nil})

  defp stream!(view) do
    assert_receive {:stream, stub, owner, ref}, 2_000
    render(view)
    %{stub: stub, owner: owner, ref: ref}
  end

  defp sse(event, data), do: "event: #{event}\ndata: #{Jason.encode!(data)}\n\n"

  defp emit(view, stream, event, data) do
    send(stream.owner, {:remote_thread, stream.ref, {:data, sse(event, data)}})
    render(view)
  end

  defp far!(view, n \\ 8) do
    render_hook(view, "go_to_turn", %{"n" => n})
    assert_receive {:read, %{"turn" => _}}
    render_async(view)
  end

  defp newer!(view, button \\ "#show-newer") do
    view |> element(button) |> render_click()
    assert_receive {:read, %{"after" => _}}
    render_async(view)
  end

  defp turns(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#entries > [id^=entry-you-m-]")
    |> LazyHTML.attribute("id")
    |> Enum.map(&(&1 |> String.replace_prefix("entry-you-m-", "") |> String.to_integer()))
  end

  test "one read opens a far turn, and the page goes on up and down from there", c do
    view = annex!(c)
    assert turns(view) == [38, 39, 40]

    far!(view)
    assert turns(view) == Enum.to_list(7..12)
    assert has_element?(view, "#thread-turn-reveal")
    assert_push_event(view, "thread-turn:reveal", %{id: "entry-you-m-9"})
    assert has_element?(view, "#thread-body[data-has-newer=true][data-earlier-turns='6']")
    refute_received {:read, _another}

    view |> element("#show-earlier") |> render_click()
    render_async(view)
    assert turns(view) == Enum.to_list(1..12)
    refute has_element?(view, "#show-earlier")

    newer!(view)
    assert turns(view) == Enum.to_list(1..30)
    assert has_element?(view, "#show-newer:not([disabled])")

    # What came at the end meanwhile comes with the newest page, after the last read.
    Agent.update(c.newest, fn _ -> newest(39..41) end)
    newer!(view)
    stream!(view)
    assert turns(view) == Enum.to_list(1..41)
    refute has_element?(view, "#show-newer")
    refute has_element?(view, "#show-earlier")
    assert has_element?(view, "#thread-body[data-earlier-turns='0']:not([data-has-newer])")
  end

  @tag spec: ["ontic.web.threads.req.linked_turn", "ontic.web.threads.req.remote_find"]
  test "a found message that names its turn opens the page around it at once", c do
    session = Ecto.UUID.generate()

    view =
      annex!(c, fn %{"seq" => "9", "session" => ^session} ->
        part(7..12, %{"turn" => "you-m-9", "cursor" => "before-7", "newer" => "after-12"})
      end)

    found = &"/instances/annex/chat/triage-pm?#{URI.encode_query(&1)}"
    render_patch(view, found.(find: "turn 11", turn: 9, session: session))
    stream!(view)
    render_async(view)
    assert_received {:read, %{"seq" => "9"}}
    refute_received {:read, _older}
    assert turns(view) == Enum.to_list(7..12)
    assert_push_event(view, "thread-find:reveal", %{id: "entry-you-m-11", query: "turn 11"})

    # Words that the part lacks land on the turn.
    render_patch(view, found.(find: "wombat", turn: 9, session: session))
    stream!(view)
    render_async(view)
    assert_push_event(view, "thread-turn:reveal", %{id: "entry-you-m-9"})
  end

  @tag spec: ["ontic.web.threads.req.linked_turn", "ontic.web.threads.req.remote_find"]
  test "an older build answers no turn, and the older pages lead to the message", c do
    view =
      annex!(c, fn
        %{"seq" => "9"} -> newest(38..40)
        %{"before" => "before-38"} -> part(7..37, %{"cursor" => "before-7"})
      end)

    query = URI.encode_query(find: "turn 9", turn: 9, session: Ecto.UUID.generate())
    render_patch(view, "/instances/annex/chat/triage-pm?" <> query)
    stream!(view)
    render_async(view)
    assert_push_event(view, "thread-find:reveal", %{id: "entry-you-m-9"}, 2_000)
    assert turns(view) == Enum.to_list(7..40)
  end

  test "a part that begins inside the newest page stays where it is", c do
    view =
      annex!(c, fn %{"turn" => "38"} ->
        part(39..40, %{
          "turn" => "you-m-39",
          "cursor" => "before-39",
          "newer" => nil,
          "earlier_turns" => 38
        })
      end)

    Agent.update(c.newest, fn _ -> newest(38..41) end)
    far!(view, 38)
    stream!(view)
    assert turns(view) == [39, 40, 41]
    assert has_element?(view, "#thread-body[data-earlier-turns='38']")
  end

  test "what happens at the end changes the rows of an older part and adds none", c do
    view = annex!(c)
    far!(view)
    # The page still listens to the stream that it opened with.
    %{pid: owner} = view
    ref = :sys.get_state(owner).socket.assigns.remote.ref
    stream = %{owner: owner, ref: ref}

    emit(view, stream, "entries", %{"entries" => [turn(41), turn(10, "Turn 10 again.")]})
    emit(view, stream, "status", %{"status" => "running"})

    ended = %{
      "id" => "ended-s",
      "reason" => "failed",
      "title" => "It broke",
      "retryable" => false
    }

    emit(view, stream, "ended", ended)
    assert turns(view) == Enum.to_list(7..12)
    assert has_element?(view, "#entry-you-m-10", "Turn 10 again.")
    refute render(view) =~ "It broke"

    # Nor does a stream that comes back.
    send(owner, {:remote_thread, ref, {:closed, :done}})
    stream!(view)
    assert turns(view) == Enum.to_list(7..12)
    assert has_element?(view, "#show-newer")
  end

  test "a question that comes in while they read an older part stands last on the page", c do
    view = annex!(c)
    asked = Store.get("annex").snapshot

    waits = fn rows ->
      Store.update("annex", &put_in(&1.snapshot["waiting"], rows))
      send(view.pid, {:fleet_changed, "annex", :snapshot})
    end

    waits.([])
    assert eventually(fn -> not has_element?(view, "#remote-holds") end)
    far!(view)

    waits.(asked["waiting"])
    ask = "#thread-body > #remote-holds #object-peer-annex--ask-h-7"
    assert eventually(fn -> has_element?(view, ask) end)
    # It is a card of its own under the rows, and none of those came or went.
    assert turns(view) == Enum.to_list(7..12)
    assert has_element?(view, "#show-newer")
  end

  test "a message they send from an older part takes the page to the end", c do
    view = annex!(c)
    far!(view)

    render_hook(view, "send", %{"text" => "Go on.", "message_id" => "m-41"})
    assert_receive {:posted, "/send", %{"text" => "Go on."}}
    stream!(view)
    render_async(view)
    assert turns(view) == [38, 39, 40, 41]
    assert has_element?(view, "#entries > :last-child#entry-you-m-41", "Go on.")
    refute has_element?(view, "#show-newer")
  end

  test "Find goes to a match at the end from an older part", c do
    view = annex!(c)
    far!(view)
    render_hook(view, "find_open", %{})
    render_hook(view, "find", %{"find" => %{"q" => "Turn"}})
    render_async(view)
    assert_push_event(view, "thread-find:reveal", %{id: "entry-you-m-39"})
    assert 39 in turns(view)
    refute has_element?(view, "#show-newer")
  end

  test "of two quick clicks the later one counts, whichever is answered first", c do
    test = self()

    view =
      annex!(c, fn
        %{"turn" => "20"} ->
          send(test, {:first, self()})
          receive(do: (:answer -> part(19..23, %{"turn" => "you-m-21", "newer" => "after-23"})))

        query ->
          read(query)
      end)

    render_hook(view, "go_to_turn", %{"n" => 20})
    assert_receive {:first, first}
    render_hook(view, "go_to_turn", %{"n" => 8})
    assert_push_event(view, "thread-turn:reveal", %{id: "entry-you-m-9"})
    send(first, :answer)
    render_async(view)
    assert turns(view) == Enum.to_list(7..12)
  end

  test "an older annex names no turn, so the strip reads back page by page", c do
    view = annex!(c, fn _query -> newest(38..40) end)
    far!(view)
    assert_push_event(view, "turn-elsewhere", %{n: 8})
    assert turns(view) == [38, 39, 40]
    refute has_element?(view, "#show-newer")
  end

  test "a page below that does not come says so and can be asked for again", c do
    {:ok, down?} = Agent.start_link(fn -> true end)

    view =
      annex!(c, fn
        %{"after" => _} = query -> if Agent.get(down?, & &1), do: 500, else: read(query)
        query -> read(query)
      end)

    far!(view)
    newer!(view)
    assert has_element?(view, "#newer-failure", "Could not load newer messages")
    assert turns(view) == Enum.to_list(7..12)

    Agent.update(down?, fn _ -> false end)
    newer!(view, "#retry-newer")
    assert turns(view) == Enum.to_list(7..30)
  end
end
