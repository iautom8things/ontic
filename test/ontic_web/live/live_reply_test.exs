defmodule OnticWeb.LiveReplyTest do
  # The reply an agent is writing: its pieces go to its own component, and whatever
  # overtakes them stands (ontic.web.threads.req.live_reply).
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.live_reply"

  import Ontic.RuntimeCase, only: [await_event: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{FakeHarness, FleetStub, Runtime, ToolsHelpers}
  alias OnticWeb.QuietView

  setup :register_and_log_in_owner

  describe "in a thread of this machine" do
    setup %{conn: conn} do
      owner = self()
      seeded = ToolsHelpers.seed!()
      FakeHarness.setup()
      on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)

      {:ok, id} = Runtime.start_session(seeded.pm, kind: :chat)
      Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
      await_event(id, {:session_started, _})
      {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
      render_async(view)

      say = fn events ->
        fn pid ->
          seq = :sys.get_state(pid).socket.assigns.state.seq
          :sys.suspend(pid)

          for {event, n} <- Enum.with_index(events, 1) do
            stamped = %{seq: seq + n, at: DateTime.utc_now(), event: event}
            send(pid, {:session, id, {:event, stamped}})
          end

          :sys.resume(pid)
          # The piece reaches its component in a message of its own.
          :sys.get_state(pid)
        end
      end

      say.([piece("The shelf ")]).(view.pid)
      %{view: view, say: say}
    end

    test "a further piece sends its reply and nothing else of the page", %{view: view, say: say} do
      assert [%{c: _} = answer] = QuietView.answers(view, say.([piece("holds the parts.")]))
      assert Map.keys(answer) == [:c]
      assert has_element?(view, "#entry-msg-r1 #msg-r1-text", "The shelf holds the parts.")
    end

    test "a piece brings its new paragraphs", %{view: view, say: say} do
      say.([piece("holds the parts.\n\nThe box is")]).(view.pid)
      say.([piece(" empty.\n\nThat is all.")]).(view.pid)

      for text <- ["The shelf holds the parts.", "The box is empty.", "That is all."],
          do: assert(has_element?(view, "#msg-r1-text .reply-block > p", text))
    end

    test "the finished reply stands when it overtakes its last pieces", %{view: view, say: say} do
      say.([piece("holds "), piece("the parts."), {:message_done, %{message_id: "r1"}}]).(
        view.pid
      )

      assert has_element?(view, "#msg-r1-text", ~r/^\s*The shelf holds the parts\.\s*$/)
    end

    @tag spec: "ontic.harness.acp.req.made_up_messages"
    test "what the model made up stands in its own line below the reply", %{view: view, say: say} do
      say.([
        piece("holds the parts."),
        {:made_up_delta, %{message_id: "r1", text: "Now sweep the floor."}},
        {:message_done, %{message_id: "r1"}}
      ]).(view.pid)

      assert has_element?(view, "#msg-r1-text", ~r/^\s*The shelf holds the parts\.\s*$/)
      assert has_element?(view, "#entry-msg-r1 + #entry-made-up-r1", "Now sweep the floor.")
    end

    test "a reply the program takes back is gone, and one more piece brings its row", %{
      view: view,
      say: say
    } do
      say.([piece("holds "), {:message_dropped, %{message_id: "r1"}}]).(view.pid)
      refute has_element?(view, "#entry-msg-r1")

      say.([piece("Again: "), piece("nothing.")]).(view.pid)
      assert has_element?(view, "#entry-msg-r1 #msg-r1-text", "nothing.")
    end
  end

  test "a further piece in a linked thread sends its reply and nothing else", %{conn: conn} do
    FleetStub.use_stub!(thread_backoff: [20])
    ToolsHelpers.seed!()
    test = self()

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      {owner, ref} = conn.private.req_private.ontic_thread
      send(test, {:stream, owner, ref})
      send(owner, {:remote_thread, ref, {:data, sse("page", page())}})
      receive(do: (:close_stream -> Plug.Conn.send_resp(conn, 200, "")))
    end)

    {:ok, view, _html} = live(conn, "/instances/annex/chat/triage-pm")
    assert_receive {:stream, owner, ref}

    say = fn text, done? ->
      fn pid ->
        entry = %{"id" => "msg-r1", "type" => "agent", "text" => text, "done" => done?}
        chunk = sse("entries", %{"entries" => [entry]})
        send(owner, {:remote_thread, ref, {:data, chunk}})
        # The page reads the chunk first, and the piece is a message of its own after that.
        :sys.get_state(pid)
        :sys.get_state(pid)
      end
    end

    say.("The shelf ", false).(view.pid)
    render(view)
    assert has_element?(view, "#entry-msg-r1")

    assert [%{c: _} = answer] =
             QuietView.answers(view, say.("The shelf holds the parts.", false))

    assert Map.keys(answer) == [:c]
    assert has_element?(view, "#msg-r1-text", "The shelf holds the parts.")

    say.("The shelf holds all the parts.", true).(view.pid)
    assert has_element?(view, "#msg-r1-text", "The shelf holds all the parts.")
  end

  defp piece(text), do: {:text_delta, %{message_id: "r1", text: text}}

  defp sse(event, data), do: "event: #{event}\ndata: #{Jason.encode!(data)}\n\n"

  defp page do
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
          "text" => "What holds the shelf?",
          "at" => "2026-12-09T09:00:00Z"
        }
      ],
      "cursor" => nil,
      "status" => "running",
      "mode" => nil
    }
  end
end
