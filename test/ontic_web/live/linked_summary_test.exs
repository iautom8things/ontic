defmodule OnticWeb.LinkedSummaryTest do
  # What a helper told a thread on another machine, and the summary of a compaction there. annex
  # is this machine behind its own peer routes, so both ends are read together.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Ontic.ClaudeTranscript, only: [prompt: 2, said: 3, write!: 1]
  import Ontic.ToolsHelpers, only: [session!: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, ToolsHelpers}
  alias OnticWeb.Peer.ThreadTabsController
  alias OnticWeb.ThreadLive.{Remote, Thread}

  @base "/peer/v1/operator/threads/triage-pm"
  @path "/instances/annex/chat/triage-pm"

  setup :register_and_log_in_owner

  setup do
    ToolsHelpers.clean_secrets(%{})
    FleetStub.use_stub!(thread_backoff: [20])
    s = ToolsHelpers.seed!()

    helper =
      session!(Ontic.Agents.get("helper"), %{kind: :helper, harness: :codex, status: :ended})

    answer = """
    [Ontic: Codex, session #{helper.id}, sent this with helpers.answer. Not from Owner.]

    Codex answered:

    The slots hold.

    Its thread: http://ontic.test/sessions/#{helper.id}
    """

    at = "2026-12-09T08:00:00Z"

    {id, pointer} =
      write!([
        prompt("Count the slots.", at),
        said("a-1", "I count.", at),
        %{
          "type" => "system",
          "subtype" => "compact_boundary",
          "uuid" => "cb-1",
          "timestamp" => at,
          "compactMetadata" => %{"trigger" => "auto", "preTokens" => 182_400}
        },
        %{
          "type" => "user",
          "uuid" => "cs-1",
          "isCompactSummary" => true,
          "timestamp" => at,
          "message" => %{"content" => "The owner wants the **slots** counted."}
        },
        prompt(answer, at),
        said("a-2", "Done.", at)
      ])

    attrs = %{harness: :claude, harness_session_id: id, pointer: pointer, status: :ended}
    session!(s.pm, attrs)
    %{helper: helper.id}
  end

  # annex with this machine's own Triage PM. `status` answers a summary in its place.
  defp annex!(change \\ & &1, status \\ nil) do
    test = self()
    {page, _state, _id} = Remote.page(Thread.load("triage-pm"))
    page = page |> Jason.encode!() |> Jason.decode!() |> Map.update!("entries", change)

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      case String.replace_prefix(conn.request_path, @base, "") do
        "/stream" ->
          {owner, ref} = conn.private.req_private.ontic_thread
          sse = "event: page\ndata: #{Jason.encode!(page)}\n\n"
          send(owner, {:remote_thread, ref, {:data, sse}})

          receive do
            :close_stream -> Plug.Conn.send_resp(conn, 200, "")
          end

        "/compactions/" <> _ when status != nil ->
          Plug.Conn.send_resp(conn, status, "")

        "/compactions/" <> id = path ->
          send(test, {:read, path})

          %{conn | params: %{"slug" => "triage-pm", "id" => id}}
          |> Plug.Conn.assign(:peer_domains, [:work, :personal])
          |> ThreadTabsController.call(:compaction)

        _other ->
          Req.Test.json(conn, %{"rows" => []})
      end
    end)
  end

  @tag spec: "ontic.web.threads.req.linked_summary"
  test "the divider there opens its summary, read when it opens", %{conn: conn} do
    annex!()
    {:ok, view, _html} = live(conn, @path)
    refute_received {:read, _path}
    view |> element("#compact-open-cb-1", "Context compacted") |> render_click()
    assert_patch(view, @path <> "?compact=cb-1")
    render_async(view)
    assert_received {:read, "/compactions/cb-1"}
    assert has_element?(view, "#compact-summary strong", "slots")
    assert has_element?(view, "#compact-title", "Compacted on its own")
    assert has_element?(view, "#compact-before", "182,400")
    assert has_element?(view, "#compact-after", "Not reported")

    view |> element("#compact-back") |> render_click()
    assert_patch(view, @path)
    refute has_element?(view, "#compact-view")
    assert has_element?(view, "#inspector-tabs [aria-checked=true]", "Context")

    # One the thread does not keep says so.
    render_patch(view, @path <> "?compact=cb-9")
    render_async(view)
    assert has_element?(view, "#compact-gone")
  end

  @tag spec: "ontic.web.threads.req.linked_summary"
  test "a summary that did not come says why, and an older Ontic's divider opens nothing",
       %{conn: conn} do
    annex!(fn entries -> Enum.map(entries, &Map.delete(&1, "summary")) end, 503)
    {:ok, view, _html} = live(conn, @path)
    assert has_element?(view, "[data-entry=compact-divider]")
    refute has_element?(view, "[data-entry=compact-divider] a")
    render_patch(view, @path <> "?compact=cb-1")
    render_async(view)
    assert has_element?(view, "#compact-error")
  end

  @tag spec: "ontic.web.threads.req.linked_lines"
  test "a fresh session there says what it carried and leads to Context", %{conn: conn} do
    annex!(&[fresh(%{"carried" => "Carried 3 facts"}) | &1])
    {:ok, view, _html} = live(conn, @path)
    divider = "#entries [data-row=other] [id^=continuity-divider]"
    assert has_element?(view, divider, "Carried 3 facts")
    view |> element(divider <> " button", "View memory") |> render_click()
    assert has_element?(view, "#inspector-tabs [aria-checked=true]", "Context")
  end

  @tag spec: "ontic.web.threads.req.linked_lines"
  test "an older Ontic's line of a fresh session is its words alone", %{conn: conn} do
    annex!(&[fresh(%{}) | &1])
    {:ok, view, _html} = live(conn, @path)
    assert has_element?(view, "#entries [data-entry=system]", "Fresh session. Carried 3 facts.")
    refute has_element?(view, "#entries [id^=continuity-divider]")
  end

  defp fresh(more) do
    Map.merge(
      %{
        "id" => "continuity-s-1",
        "type" => "system",
        "text" => "Fresh session. Carried 3 facts.",
        "at" => DateTime.utc_now()
      },
      more
    )
  end

  @tag spec: "ontic.web.threads.req.linked_lines"
  test "a helper that answered there has its program's mark and counts as a message", c do
    annex!()
    {:ok, view, _html} = live(c.conn, @path)
    # The hook counts a system line with data-helper as a message.
    line = "#entries [data-entry=system][data-helper=answered]"
    assert has_element?(view, line, "Codex answered.")
    assert has_element?(view, "#{line} [data-harness=codex], #{line} svg")
    assert has_element?(view, "#{line} a[href='/instances/annex/chat/#{c.helper}']")
  end
end
