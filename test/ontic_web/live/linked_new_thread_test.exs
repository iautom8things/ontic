defmodule OnticWeb.LinkedNewThreadTest do
  # "Send in a new thread" on a thread of another machine. annex is this machine behind its own
  # peer controllers, so both ends are read together.
  use OnticWeb.ConnCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.linked_new_thread"

  import Ontic.RuntimeCase, only: [eventually: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{Attachments, FleetStub, Threads, ToolsHelpers}
  alias Ontic.Runtime.Inbox.Row
  alias Ontic.Threads.Child
  alias OnticWeb.Peer.{ChildController, OperatorController}
  alias OnticWeb.ThreadLive.{Kept, Remote, Thread}

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!(thread_backoff: [20])
    ToolsHelpers.clean_secrets(%{})
    s = ToolsHelpers.seed!()
    {:ok, thread} = Threads.create(s.triage, %{title: "Release"}, by: :owner)
    %{s: s, thread: thread}
  end

  defp sse(event, data), do: "event: #{event}\ndata: #{Jason.encode!(data)}\n\n"

  # `change` changes what annex says of the thread, and `lose` drops its next answer.
  defp annex!(thread, change \\ & &1) do
    base = "/peer/v1/operator/threads/#{thread.id}"
    json = thread.id |> Thread.load() |> Remote.thread_json(nil) |> change.()
    page = %{"thread" => json, "entries" => [], "cursor" => nil, "status" => "idle"}
    lose = :atomics.new(1, [])

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      case String.replace_prefix(conn.request_path, base, "") do
        "/stream" ->
          {owner, ref} = conn.private.req_private.ontic_thread
          send(owner, {:remote_thread, ref, {:data, sse("page", page)}})

          receive do
            :close_stream -> Plug.Conn.send_resp(conn, 200, "")
          end

        "/artifacts" ->
          Req.Test.json(conn, %{"rows" => []})

        path ->
          answer = ask(conn, String.split(path, "/", trim: true), thread.id)

          if :atomics.exchange(lose, 1, 0) == 1,
            do: Req.Test.transport_error(conn, :timeout),
            else: answer
      end
    end)

    fn -> :atomics.put(lose, 1, 1) end
  end

  defp ask(conn, path, slug) do
    conn = Plug.Conn.fetch_query_params(conn)
    body = if is_struct(conn.body_params, Plug.Conn.Unfetched), do: %{}, else: conn.body_params

    {controller, action, params} =
      case path do
        ["files"] -> {OperatorController, :thread_file, %{}}
        ["children"] -> {ChildController, :create, %{}}
        ["children", mid] -> {ChildController, :show, %{"message_id" => mid}}
      end

    params = conn.query_params |> Map.merge(body) |> Map.merge(params) |> Map.put("slug", slug)

    %{conn | params: params}
    |> Plug.Conn.assign(:peer_domains, [:work, :personal])
    |> controller.call(action)
  end

  defp open!(conn, thread) do
    {:ok, view, _html} = live(conn, "/instances/annex/chat/#{thread.id}")
    render_async(view)
    assert eventually(fn -> has_element?(view, "#composer") end, 5_000)
    view
  end

  defp hook(view, event, params) do
    view |> element("#composer") |> render_hook(event, params)
    render_async(view)
  end

  defp send_new(view, text, mid),
    do: hook(view, "send_new", %{"text" => text, "message_id" => mid})

  test "that machine opens one thread under its own, and this page stays", %{
    conn: conn,
    thread: thread
  } do
    annex!(thread)
    view = open!(conn, thread)
    assert has_element?(view, "#composer[data-new-thread] #composer-send-new")

    for _ <- 1..2, do: send_new(view, "Check the changelog.", "m-1")
    slug = "peer:" <> Ontic.Fleet.Remote.key("annex", thread.id)
    assert_push_event(view, "draft:sent", %{message_id: "m-1", thread: ^slug})

    assert %{parent_thread_id: parent, title: "Check the changelog."} = child = Child.of("m-1")
    assert parent == thread.id
    assert [%{args: %{"opens" => true}}] = all_enqueued(worker: Kept)
    assert has_element?(view, "#child-toast", "Sent in “Check the changelog.”")

    view |> element("#child-toast-open") |> render_click()
    assert_patch(view, "/instances/annex/chat/#{child.id}")
  end

  test "its files go along", %{conn: conn, thread: thread} do
    annex!(thread)
    view = open!(conn, thread)
    view |> element("#composer") |> render_hook("allow_files", %{})

    upload =
      file_input(view, "#composer-image-upload", :files, [
        %{name: "app.log", content: "line\n", type: "text/plain"}
      ])

    render_upload(upload, "app.log")
    assert eventually(fn -> has_element?(view, "#composer-chips [data-chip=file]") end, 5_000)

    send_new(view, "Read the log.", "m-file")
    refute has_element?(view, "#composer-chips")
    child = Child.of("m-file")
    assert [%{args: %{"attachments" => attachments}}] = all_enqueued(worker: Kept)
    assert [file] = Row.images(attachments)
    assert Attachments.in_scope?(file, child.id |> Thread.load() |> Thread.image_scope(nil))
    assert File.read!(file.path) == "line\n"
  end

  test "an answer that got lost keeps the text, and the page finds the thread again", %{
    conn: conn,
    thread: thread
  } do
    lose = annex!(thread)
    view = open!(conn, thread)

    lose.()
    send_new(view, "Check the changelog.", "m-1")
    assert_push_event(view, "composer:refused", %{message_id: "m-1"})
    assert has_element?(view, "#composer-error", "annex did not answer.")
    refute has_element?(view, "#child-toast")

    hook(view, "sent_new", %{"message_id" => "m-never"})
    assert_push_event(view, "composer:refused", %{message_id: "m-never"})
    refute has_element?(view, "#composer-error")

    hook(view, "sent_new", %{"message_id" => "m-1"})
    assert_push_event(view, "draft:sent", %{message_id: "m-1"})
    assert has_element?(view, "#child-toast", "Sent in “Check the changelog.”")
    assert [_one] = all_enqueued(worker: Kept)
  end

  test "a machine that cannot open one does not offer it", %{conn: conn, thread: thread} do
    annex!(thread, &Map.delete(&1, "new_thread"))
    view = open!(conn, thread)
    refute has_element?(view, "#composer-more")
    send_new(view, "Check the changelog.", "m-1")
    assert Child.of("m-1") == nil
  end

  test "in a worktree there it says so first, and a command stays here", %{
    conn: conn,
    thread: thread
  } do
    annex!(thread, &Map.put(&1, "new_thread", "worktree"))
    view = open!(conn, thread)
    assert has_element?(view, "#composer-send-new", "In its own worktree, from main.")
    send_new(view, "/remember We ship on Friday.", "m-1")
    assert has_element?(view, "#composer-error", "That command works in this thread only.")
    assert Child.of("m-1") == nil
  end

  test "the machine answers only for the thread it was asked about", %{
    s: s,
    thread: thread
  } do
    body = %{"text" => "Check the changelog.", "message_id" => "m-1"}

    call = fn method, path, slug ->
      method |> Plug.Test.conn("/", %{}) |> Map.put(:body_params, body) |> ask(path, slug)
    end

    assert %{status: 200, resp_body: json} = call.(:post, ["children"], thread.id)
    assert %{"slug" => id, "title" => "Check the changelog."} = Jason.decode!(json)
    assert Child.of("m-1").id == id

    {:ok, other} = Threads.create(s.triage, %{title: "Other"}, by: :owner)
    assert call.(:get, ["children", "m-1"], thread.id).status == 200
    assert call.(:get, ["children", "m-1"], other.id).status == 404
  end
end
