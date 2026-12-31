defmodule OnticWeb.LinkedLateAnswersTest do
  # A linked machine answers after the page moved on to another thread. Its answer belongs to
  # the thread that asked. Each test's fleet, topic and stub are its own.
  use OnticWeb.ConnCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :web_threads

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, ToolsHelpers}
  alias OnticWeb.ThreadLive.Kept

  setup :register_and_log_in_owner

  @asked "/instances/annex/chat/triage-pm"
  @elsewhere ["/instances/annex/chat/bw-ev4", "/chat/triage-pm"]

  setup do
    FleetStub.use_stub!(thread_backoff: [20])
    ToolsHelpers.seed!()
    :ok
  end

  # annex holds each call until the test says what it answers.
  defp annex!(entries \\ []) do
    test = self()

    FleetStub.online!("annex", FleetStub.snapshot(), fn
      %{method: "POST"} = conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:asked, List.last(conn.path_info), Jason.decode!(body)})
        send(test, {:held, List.last(conn.path_info), self()})

        receive do
          {:answer, :timeout} -> Req.Test.transport_error(conn, :timeout)
          {:answer, status, body} -> conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
        end

      conn ->
        case conn.path_info do
          [_, _, _, "threads", slug, "stream"] ->
            {owner, ref} = conn.private.req_private.ontic_thread
            data = "event: page\ndata: #{Jason.encode!(page(slug, entries))}\n\n"
            send(owner, {:remote_thread, ref, {:data, data}})
            send(test, {:page, owner, ref})
            send(test, {:streams, slug})

            receive do
              :close_stream -> Plug.Conn.send_resp(conn, 200, "")
            end

          _other ->
            Plug.Conn.send_resp(conn, 404, "")
        end
    end)
  end

  defp page(slug, entries) do
    %{
      "thread" => %{
        "slug" => slug,
        "kind" => "chat",
        "name" => "Thread #{slug}",
        "harness" => "claude",
        "model" => "opus",
        "profile" => "work",
        "domain" => "work",
        "permission" => "ask",
        "takes" => ["take_back"]
      },
      "entries" => if(slug == "triage-pm", do: entries, else: []),
      "cursor" => nil,
      "status" => "idle",
      "mode" => nil
    }
  end

  defp open!(conn) do
    {:ok, view, _html} = live(conn, @asked)
    assert_receive {:streams, "triage-pm"}
    render(view)
    view
  end

  defp say(view, text, mid) do
    view |> element("#composer") |> render_hook("send", %{"text" => text, "message_id" => mid})
    assert_receive {:held, "send", call}
    call
  end

  # The call's task and the page both have the answer once this returns.
  defp answer(view, call, answer) do
    ref = Process.monitor(call)
    send(call, answer)
    assert_receive {:DOWN, ^ref, :process, ^call, _reason}
    render_async(view)
  end

  defp kept(slug), do: for(entry <- Kept.entries({"annex", slug}), do: entry.text)

  @tag spec: "ontic.web.threads.req.linked_late_answers"
  test "a message that annex did not take in time waits for the thread it was written in", %{
    conn: conn
  } do
    annex!()

    for {elsewhere, n} <- Enum.with_index(@elsewhere) do
      view = open!(conn)
      {text, mid} = {"Only for triage #{n}", "m-late-#{n}"}
      call = say(view, text, mid)
      render_patch(view, elsewhere)
      answer(view, call, {:answer, :timeout})

      assert text in kept("triage-pm")
      assert kept("bw-ev4") == []
      refute has_element?(view, "#entry-you-#{mid}")
      assert_push_event(view, "draft:sent", %{thread: "peer:annex--triage-pm", message_id: ^mid})
      for job <- Ontic.Repo.all(Oban.Job), do: Ontic.Repo.delete!(job)
    end
  end

  @tag spec: "ontic.web.threads.req.linked_late_answers"
  test "a late yes or no to a message says nothing on the open thread's composer", %{conn: conn} do
    annex!()
    [linked, _here] = @elsewhere

    view = open!(conn)
    taken = say(view, "Ship it?", "m-taken")
    render_patch(view, linked)
    saved = %{"value" => "We're going with passkeys.", "change" => "c-1"}
    answer(view, taken, {:answer, 200, %{"outcome" => "ok", "saved" => saved}})
    refute has_element?(view, "#decision-receipt")

    assert_push_event(view, "draft:sent", %{
      thread: "peer:annex--triage-pm",
      message_id: "m-taken"
    })

    for {elsewhere, n} <- Enum.with_index(@elsewhere) do
      view = open!(conn)
      refused = say(view, "Ship it?", "m-refused-#{n}")
      render_patch(view, elsewhere)
      answer(view, refused, {:answer, 409, %{}})

      refute has_element?(view, "#composer-error")

      assert render(view) =~
               "annex did not take your message for Thread triage-pm. It waits there."

      assert kept("triage-pm") == []
    end
  end

  @tag spec: "ontic.web.threads.req.linked_late_answers"
  test "words taken back late go to the draft of their own thread", %{conn: conn} do
    entry = %{
      "id" => "you-pending",
      "message_id" => "pending",
      "type" => "you",
      "text" => "Edit me",
      "queued" => true
    }

    annex!([entry])

    for elsewhere <- @elsewhere do
      view = open!(conn)
      view |> element("#cancel-queued-pending") |> render_click()
      assert_receive {:held, "cancel", call}
      render_patch(view, elsewhere)
      answer(view, call, {:answer, 200, %{"outcome" => "cancelled", "text" => "Edit me"}})

      assert_push_event(view, "composer:restore", %{
        thread: "peer:annex--triage-pm",
        text: "Edit me"
      })
    end
  end

  @tag spec: "ontic.web.threads.req.linked_late_answers"
  test "words taken back come home when the first answer is lost", %{conn: conn} do
    entry = %{
      "id" => "you-pending",
      "message_id" => "pending",
      "type" => "you",
      "text" => "Edit me",
      "queued" => true
    }

    annex!([entry])
    view = open!(conn)
    view |> element("#cancel-queued-pending") |> render_click()
    assert_receive {:held, "cancel", lost}
    send(lost, {:answer, :timeout})
    assert_receive {:held, "cancel", again}, 1_000
    answer(view, again, {:answer, 200, %{"outcome" => "cancelled", "text" => "Edit me"}})
    assert_push_event(view, "composer:restore", %{text: "Edit me"})

    # The same ref, so annex does not take the message before it back too.
    render_hook(view, "pull_latest_queued", %{})
    assert_receive {:held, "take_back", lost}
    assert_receive {:asked, "take_back", %{"ref" => ref}}
    send(lost, {:answer, :timeout})
    assert_receive {:held, "take_back", again}, 1_000
    assert_receive {:asked, "take_back", %{"ref" => ^ref}}
    answer(view, again, {:answer, 200, %{"message_id" => "m-9", "text" => "Me too"}})
    assert_push_event(view, "composer:restore", %{text: "Me too"})
  end

  @tag spec: "ontic.web.threads.req.linked_late_answers"
  test "words taken back while annex is away come home once it is back", %{conn: conn} do
    annex!([])
    view = open!(conn)
    render_hook(view, "cancel_queued", %{"message_id" => "pending"})

    for _ask <- 1..3 do
      assert_receive {:held, "cancel", lost}, 1_000
      send(lost, {:answer, :timeout})
    end

    render_async(view)
    assert render(view) =~ "The words come back here once it does."

    assert_received {:page, owner, ref}
    data = "event: page\ndata: #{Jason.encode!(page("triage-pm", []))}\n\n"
    send(owner, {:remote_thread, ref, {:data, data}})
    assert_receive {:held, "cancel", back}, 1_000
    answer(view, back, {:answer, 200, %{"outcome" => "cancelled", "text" => "Edit me"}})
    assert_push_event(view, "composer:restore", %{text: "Edit me"})
  end

  # The page is gone, as when the owner opens Settings.
  defp leave(view) do
    ref = Process.monitor(view.pid)
    Process.flag(:trap_exit, true)
    Process.exit(view.pid, :kill)
    assert_receive {:DOWN, ^ref, :process, _pid, :killed}
  end

  @tag spec: "ontic.web.threads.req.linked_late_answers"
  test "words taken back wait in their thread when the page is gone before the answer", %{
    conn: conn
  } do
    annex!()
    :ok = Kept.subscribe({"annex", "triage-pm"})

    # Cancel by the message, Option Up by the tap. annex did not answer the page at all, or it
    # was out of reach for a while.
    for {event, params, call, away} <- [
          {"cancel_queued", %{"message_id" => "m-9"}, "cancel", 0},
          {"pull_latest_queued", %{}, "take_back", 2}
        ] do
      view = open!(conn)
      render_hook(view, event, params)
      assert_receive {:held, ^call, _lost}
      assert_receive {:asked, ^call, asked}
      leave(view)

      for n <- 0..away do
        assert_receive {:held, ^call, again}, 1_000
        assert_receive {:asked, ^call, ^asked}
        answer = %{"outcome" => "cancelled", "message_id" => "m-9", "text" => "Edit me"}
        send(again, if(n < away, do: {:answer, :timeout}, else: {:answer, 200, answer}))
      end

      assert_receive {:kept, _place, {:said, %{message_id: mid, kept: words}}}, 1_000
      assert words == "Not sent. You took it back."

      # They stand in the thread, go nowhere, and come into the field on a tap.
      view = open!(conn)
      assert has_element?(view, "#entry-you-#{mid}", "Edit me")
      run_jobs()
      refute_received {:held, "send", _call}
      render_hook(view, "cancel_queued", %{"message_id" => mid})
      assert_push_event(view, "composer:restore", %{text: "Edit me"})
      assert kept("triage-pm") == []
    end
  end

  @tag spec: "ontic.web.threads.req.linked_late_answers"
  test "words that a page has do not wait in the thread too", %{conn: conn} do
    annex!()
    view = open!(conn)
    render_hook(view, "cancel_queued", %{"message_id" => "m-9"})
    assert_receive {:held, "cancel", call}
    answer(view, call, {:answer, 200, %{"outcome" => "cancelled", "text" => "Edit me"}})
    assert_push_event(view, "composer:restore", %{text: "Edit me"})
    leave(view)
    refute_receive {:held, "cancel", _again}, 100
    assert kept("triage-pm") == []
  end

  # Each job once, newest first, so only the jobs themselves can keep the order.
  defp run_jobs do
    for job <- Enum.sort_by(all_enqueued(worker: Kept), & &1.id, :desc) do
      with :ok <- Kept.perform(job), do: Ontic.Repo.delete!(job)
    end
  end

  # annex takes each message that a job brings, and the test hears the ids in order.
  defp taken_by_jobs(times) do
    run = Task.async(fn -> for _ <- 1..times, do: run_jobs() end)

    mids =
      for _ <- 1..times do
        assert_receive {:held, "send", call}, 1_000
        assert_receive {:asked, "send", %{"message_id" => mid}}
        send(call, {:answer, 200, %{"outcome" => "ok"}})
        mid
      end

    Task.await(run)
    mids
  end

  defp write_three(view) do
    first = say(view, "First", "m-1")
    assert_receive {:asked, "send", %{"message_id" => "m-1"}}

    for {text, mid} <- [{"Second", "m-2"}, {"Third", "m-3"}] do
      view
      |> element("#composer")
      |> render_hook("send", %{"text" => text, "message_id" => mid})
    end

    first
  end

  @tag spec: "ontic.web.threads.req.linked_late_answers"
  test "messages behind one with no answer wait for it, and go in order", %{conn: conn} do
    annex!()
    view = open!(conn)
    first = write_three(view)
    assert has_element?(view, "#entry-you-m-2 + #entry-you-m-3", "Third")
    assert kept("triage-pm") == ["Second", "Third"]
    run_jobs()
    refute_received {:held, "send", _call}

    answer(view, first, {:answer, 200, %{"outcome" => "ok"}})
    assert taken_by_jobs(2) == ["m-2", "m-3"]
    assert kept("triage-pm") == []
  end

  @tag spec: "ontic.web.threads.req.linked_late_answers"
  test "all messages that wait go under the divider of a switch, in order", %{conn: conn} do
    annex!()

    # annex says the switch at once, or it took the first two messages before.
    for sent? <- [false, true] do
      view = open!(conn)
      assert_received {:page, owner, ref}
      first = write_three(view)

      if sent? do
        answer(view, first, {:answer, 200, %{"outcome" => "ok"}})
        run = Task.async(&run_jobs/0)
        assert_receive {:held, "send", call}, 1_000
        send(call, {:answer, 200, %{"outcome" => "ok"}})
        Task.await(run)
      end

      switch = %{
        "id" => "switch-s-2",
        "type" => "switch",
        "session_id" => "s-2",
        "harness" => "codex",
        "model" => "gpt-6-astra",
        "profile" => "work",
        "domain" => "work",
        "at" => DateTime.to_iso8601(DateTime.utc_now())
      }

      data = "event: entries\ndata: #{Jason.encode!(%{"entries" => [switch]})}\n\n"
      send(owner, {:remote_thread, ref, {:data, data}})

      assert ["entry-switch-" <> _, "entry-you-m-1", "entry-you-m-2", "entry-you-m-3"] =
               view
               |> render()
               |> then(&Regex.scan(~r/id="(entry-(?:you|switch)-[^"]+)"/, &1))
               |> Enum.map(&List.last/1)

      for job <- all_enqueued(worker: Kept), do: Ontic.Repo.delete!(job)
      unless sent?, do: send(first, {:answer, 200, %{"outcome" => "ok"}})
    end
  end

  @tag spec: "ontic.web.threads.req.linked_late_answers"
  test "messages that wait behind another arrive when the page is gone", %{conn: conn} do
    annex!()
    view = open!(conn)
    # annex has the first. The page ends before it hears so.
    write_three(view)
    ref = Process.monitor(view.pid)
    Process.flag(:trap_exit, true)
    Process.exit(view.pid, :kill)
    assert_receive {:DOWN, ^ref, :process, _pid, :killed}

    assert taken_by_jobs(2) == ["m-2", "m-3"]
    assert kept("triage-pm") == []
  end

  @tag spec: "ontic.web.threads.req.linked_late_answers"
  test "a first message that annex did not take in time goes before those behind it", %{
    conn: conn
  } do
    annex!()

    for {elsewhere, n} <- Enum.with_index([nil | @elsewhere]) do
      view = open!(conn)
      first = write_three(view)
      if elsewhere, do: render_patch(view, elsewhere)
      answer(view, first, {:answer, :timeout})
      assert {n, kept("triage-pm")} == {n, ["First", "Second", "Third"]}
      assert taken_by_jobs(3) == ["m-1", "m-2", "m-3"]
    end
  end

  @tag spec: "ontic.web.threads.req.linked_late_answers"
  test "a late answer to Run free leaves the switch of the open thread alone", %{conn: conn} do
    annex!()

    for elsewhere <- @elsewhere do
      view = open!(conn)
      render_hook(view, "pick_permission", %{"permission" => "run_free"})
      assert_receive {:held, "permission", call}
      render_patch(view, elsewhere)
      before = view |> element("#composer") |> render()
      answer(view, call, {:answer, 200, %{"permission" => "run_free", "mode" => "run_free"}})
      assert view |> element("#composer") |> render() == before
      refute render(view) =~ "did not take that"
    end
  end
end
