defmodule OnticWeb.LinkedSendKeepsTest do
  # What is attached to a message for a linked machine stays until that machine has all of it.
  use OnticWeb.ConnCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :web_threads

  import Phoenix.LiveViewTest

  alias Ontic.{Attachments, FleetStub, ToolsHelpers}
  alias OnticWeb.ThreadLive.Kept

  setup :register_and_log_in_owner

  @triage "/instances/annex/chat/triage-pm"
  @quote %{
    "kind" => "quote",
    "by" => "agent",
    "label" => "Triage PM",
    "body" => "Ship it on Friday."
  }

  setup do
    FleetStub.use_stub!(thread_backoff: [20])
    ToolsHelpers.seed!()
    :ok
  end

  # annex answers each post with what `answer` says of its last word, and tells the test.
  defp annex!(answer) do
    test = self()

    FleetStub.online!("annex", FleetStub.snapshot(), fn
      %{method: "POST"} = conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        what = List.last(conn.path_info)
        send(test, {:posted, what, body})
        {status, body} = answer.(what)
        Plug.Conn.send_resp(conn, status, body)

      conn ->
        if List.last(conn.path_info) == "stream" do
          {owner, ref} = conn.private.req_private.ontic_thread
          data = "event: page\ndata: #{Jason.encode!(page())}\n\n"
          send(owner, {:remote_thread, ref, {:data, data}})

          receive do
            :close_stream -> :ok
          end
        end

        Plug.Conn.send_resp(conn, 200, "")
    end)
  end

  defp page do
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
      "entries" => [],
      "cursor" => nil,
      "status" => "idle",
      "mode" => nil
    }
  end

  defp quoted!(conn) do
    {:ok, view, _html} = live(conn, @triage)
    render_hook(view, "chip-add", @quote)
    assert has_element?(view, "#composer-chips [data-chip=quote]", "Triage PM")
    view
  end

  defp say(view, text, mid) do
    view |> element("#composer") |> render_hook("send", %{"text" => text, "message_id" => mid})
    render_async(view)
  end

  @tag spec: "ontic.web.threads.req.linked_late_answers"
  test "a quote stays on the composer when annex refuses its message, and leaves once it goes", %{
    conn: conn
  } do
    answers = :counters.new(1, [])

    annex!(fn "send" ->
      :counters.add(answers, 1, 1)

      if :counters.get(answers, 1) == 1,
        do: {422, ~s({"error":"Its folder is gone."})},
        else: {200, ~s({"outcome":"ok"})}
    end)

    view = quoted!(conn)
    say(view, "Agreed?", "m-1")
    assert_push_event(view, "composer:refused", %{message_id: "m-1"})
    assert has_element?(view, "#composer-chips [data-chip=quote]", "Triage PM")

    say(view, "Agreed?", "m-1")
    assert_push_event(view, "composer:sent", %{message_id: "m-1"})
    refute has_element?(view, "#composer-chips [data-chip=quote]")

    for _ <- 1..2 do
      assert_received {:posted, "send", body}
      assert Jason.decode!(body)["text"] == "> Ship it on Friday.\n\nAgreed?"
    end
  end

  @tag spec: "ontic.web.threads.req.kept_messages"
  test "a quote leaves the composer with a message that waits for annex", %{conn: conn} do
    annex!(fn "send" -> {503, ""} end)
    view = quoted!(conn)
    say(view, "Agreed?", "m-1")
    assert has_element?(view, "#entry-you-m-1", "Ship it on Friday.")
    refute has_element?(view, "#composer-chips [data-chip=quote]")
  end

  defp file!(name) do
    path = Path.join(Ontic.TestTmp.dir!("linked-send"), name)
    File.write!(path, name)
    %{id: name, path: path, name: name, mime: MIME.from_path(name), width: 8, height: 8}
  end

  @tag spec: "ontic.web.threads.req.remote_files"
  test "a message with files goes only with all of them", %{conn: conn} do
    # Its Ontic is older until `updated` counts one.
    updated = :counters.new(1, [])

    annex!(fn
      "files" ->
        if :counters.get(updated, 1) == 0, do: {404, ""}, else: {200, ~s({"id":"kept"})}

      "send" ->
        {200, ~s({"outcome":"ok"})}
    end)

    {:ok, view, _html} = live(conn, @triage)
    files = [file!("plan.png"), file!("costs.csv")]
    assert Enum.map(files, &Attachments.image?/1) == [true, false]
    Kept.keep({"annex", "triage-pm"}, "m-files", "Read both.", files)
    [job] = all_enqueued(worker: Kept)

    assert {:snooze, _later} = Kept.perform(job)
    refute_received {:posted, "send", _body}
    assert has_element?(view, "#entry-you-m-files", "annex needs an update")

    :counters.add(updated, 1, 1)
    [job] = all_enqueued(worker: Kept)
    assert :ok = Kept.perform(job)
    assert_received {:posted, "send", body}
    assert length(Jason.decode!(body)["attachments"]) == 2
  end
end
