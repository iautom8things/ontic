defmodule OnticWeb.KeptMessagesTest do
  use OnticWeb.ConnCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.kept_messages"

  import Ontic.RuntimeCase, only: [eventually: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{FakeHarness, FleetStub, Runtime, Threads}
  alias Ontic.Fleet.Store
  alias OnticWeb.ThreadLive.{Kept, Thread}

  setup :register_and_log_in_owner

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    seeded = Ontic.ToolsHelpers.seed!()
    fake = FakeHarness.setup()
    state = Path.join(Ontic.TestTmp.dir!("kept-messages"), "state")
    File.mkdir_p!(state)
    Ontic.TestEnv.put(Ontic.Paths, Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :state, state))
    Ontic.TestEnv.put(Ontic.Watches, ready: true)
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)

    {:ok, thread} = Threads.create(seeded.triage, %{title: "Update night"}, by: :owner)
    %{thread: thread, log: fake.log}
  end

  defp say(view, text, mid),
    do:
      view |> element("#composer") |> render_hook("send", %{"text" => text, "message_id" => mid})

  defp update_starts!, do: File.write!(Ontic.Ops.Quiet.drain_file(), "draining")
  defp update_ends!, do: File.rm!(Ontic.Ops.Quiet.drain_file())

  defp no_answer! do
    config = Ontic.Env.get(FakeHarness, [])
    FakeHarness.put_env(FakeHarness, Keyword.put(config, :answers, false))
  end

  defp running?(thread) do
    id = Runtime.lookup({:thread, thread.id})
    match?(%{current_turn: %{seq: 1}}, id && Runtime.info(id))
  end

  defp bubbles(view, text),
    do: length(String.split(view |> element("#entries") |> render(), text)) - 1

  # A thread's stream stays open and says nothing. One that ends at once makes the page connect
  # again every 20 ms, and the test's client falls behind the updates of a busy run.
  defp read(conn) do
    if List.last(conn.path_info) == "stream" do
      receive do
        :close_stream -> :ok
      end
    end

    Plug.Conn.send_resp(conn, 200, "")
  end

  # Each job once, newest first, so only the job itself can keep the order.
  defp run_jobs do
    for job <- Enum.sort_by(all_enqueued(worker: Kept), & &1.id, :desc) do
      with :ok <- Kept.perform(job), do: Ontic.Repo.delete!(job)
    end
  end

  test "messages sent while Ontic updates go out after the restart, once and in order", %{
    conn: conn,
    thread: thread,
    log: log
  } do
    update_starts!()
    {:ok, view, _html} = live(conn, ~p"/chat/#{thread.id}")
    render_async(view)

    say(view, "First, check the backups.", "m-1")
    assert render_async(view) =~ "Sends after the update"
    assert_push_event(view, "composer:sent", %{message_id: "m-1"}, 1_000)
    say(view, "Then tell me.", "m-2")
    assert_push_event(view, "composer:sent", %{message_id: "m-2"}, 1_000)
    refute has_element?(view, "#composer-error")
    refute has_element?(view, "#send-now-m-1")

    # A page opened later still shows both, and a repeated send adds nothing.
    {:ok, other, _html} = live(conn, ~p"/chat/#{thread.id}")
    render_async(other)
    assert has_element?(other, "#entry-you-m-1 + #entry-you-m-2", "Then tell me.")
    view |> element("#composer") |> render_hook("send", again("Then tell me.", "m-2"))

    run_jobs()
    assert Runtime.lookup({:thread, thread.id}) == nil

    update_ends!()
    for _ <- 1..3, do: run_jobs()
    assert all_enqueued(worker: Kept) == []

    assert eventually(fn -> length(FakeHarness.prompts(log)) == 2 end, 5_000)
    assert [first, second] = Enum.map(FakeHarness.prompts(log), &inspect/1)
    assert first =~ "check the backups"
    assert second =~ "Then tell me."

    assert eventually(fn -> not (render(view) =~ "Sends after the update") end, 5_000)
    view |> element("#composer") |> render_hook("send", again("Then tell me.", "m-2"))
    render_async(view)
    assert length(FakeHarness.prompts(log)) == 2
  end

  test "a message its agent has, but has not answered, stands once and waits for no update", %{
    conn: conn,
    thread: thread
  } do
    no_answer!()
    update_starts!()
    {:ok, view, _html} = live(conn, ~p"/chat/#{thread.id}")
    render_async(view)
    say(view, "Check the backups.\n!hang", "m-1")
    assert has_element?(view, "#entry-you-m-1", "Sends after the update")

    # The page hears of the session, and reads it only once the message runs there.
    :sys.suspend(view.pid)
    update_ends!()
    run_jobs()
    assert eventually(fn -> running?(thread) end, 5_000)
    :sys.resume(view.pid)

    assert eventually(fn -> not (render_async(view) =~ "Sends after the update") end, 5_000)
    assert bubbles(view, "Check the backups.") == 1
  end

  test "Cancel takes a kept message back into the composer", %{conn: conn, thread: thread} do
    update_starts!()
    {:ok, view, _html} = live(conn, ~p"/chat/#{thread.id}")
    say(view, "Never mind", "m-1")
    render_async(view)
    view |> element("#cancel-queued-m-1") |> render_click()

    assert_push_event(view, "composer:restore", %{text: "Never mind"}, 1_000)
    refute has_element?(view, "#entry-you-m-1")
    assert all_enqueued(worker: Kept) == []
  end

  test "a message the thread refuses stays, with the reason", %{thread: thread} do
    Kept.keep(thread.id, "m-1", "Hello?")
    Phoenix.PubSub.subscribe(Ontic.PubSub, Thread.topic(Thread.load(thread.id)))
    {:ok, _} = Threads.update(thread, %{profile: "gone"}, by: :owner)
    Ontic.TestEnv.put(Ontic.Runtime.Profiles, check_installed: true)

    assert [{:snooze, _}] = run_jobs()
    assert_receive {:thread, _topic, {:said, %{kept: "Not sent yet. " <> _}}}
    assert [%{kept: "Not sent yet. " <> _, text: "Hello?"}] = Kept.entries(thread.id)
  end

  test "a message for a machine that is away goes there in order once it answers", %{conn: conn} do
    FleetStub.use_stub!(thread_backoff: [20])
    test = self()

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      case conn.method do
        "GET" ->
          read(conn)

        "POST" ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test, {:posted, Jason.decode!(body)["message_id"]})
          Req.Test.json(conn, %{"outcome" => "ok"})
      end
    end)

    Store.update("annex", &Map.put(&1, :status, :offline))
    {:ok, view, _html} = live(conn, "/instances/annex/chat/triage-pm")

    say(view, "One", "m-1")
    say(view, "Two", "m-2")
    assert has_element?(view, "#entry-you-m-2", "Sends when annex is back")
    run_jobs()
    refute_received {:posted, _}

    Store.update("annex", &Map.put(&1, :status, :online))
    for _ <- 1..2, do: run_jobs()
    assert_received {:posted, "m-1"}
    assert_received {:posted, "m-2"}
    refute has_element?(view, "#entry-you-m-2", "Sends when annex is back")
  end

  test "a message behind a refused one says what it waits for, and can cancel that one", %{
    conn: conn
  } do
    FleetStub.use_stub!(thread_backoff: [20])

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      case conn.method do
        "GET" ->
          read(conn)

        "POST" ->
          conn |> Plug.Conn.put_status(422) |> Req.Test.json(%{"error" => "Its folder is gone."})
      end
    end)

    Store.update("annex", &Map.put(&1, :status, :offline))
    {:ok, view, _html} = live(conn, "/instances/annex/chat/triage-pm")
    for {text, mid} <- [{"One", "m-1"}, {"Two", "m-2"}], do: say(view, text, mid)
    refute has_element?(view, "#cancel-before-m-2")

    Store.update("annex", &Map.put(&1, :status, :online))
    run_jobs()
    assert has_element?(view, "#entry-you-m-1", "Not sent yet. Its folder is gone.")
    waits = "Waits for the message before it, which annex refused"
    assert has_element?(view, "#entry-you-m-2", waits)

    # One said later waits for the same message.
    say(view, "Three", "m-3")
    assert has_element?(view, "#entry-you-m-3", waits)

    view |> element("#cancel-before-m-2") |> render_click()
    assert_push_event(view, "composer:restore", %{text: "One"}, 1_000)
    refute has_element?(view, "#entry-you-m-1")
    refute has_element?(view, "#entry-you-m-2", waits)
    assert has_element?(view, "#entry-you-m-3", "Sending to annex")
  end

  test "a worker that cannot go on for its worktree says so" do
    worker = %Thread{kind: :worker}
    assert Thread.start_refusal(worker, :worktree_gone) =~ "worktree is gone"
    assert Thread.start_refusal(worker, :no_worktree) =~ "worktree is gone"
    assert Thread.start_refusal(worker, :worktree_busy) =~ "Another live session"
  end

  defp again(text, mid), do: %{"text" => text, "message_id" => mid, "again" => true}
end
