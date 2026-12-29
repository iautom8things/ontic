defmodule OnticWeb.ThreadHeaderAndBandTest do
  use ExUnit.Case, async: true

  @moduletag :web_threads

  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.LiveViewTest

  alias Ontic.Attention.Row
  alias OnticWeb.{QuickAct, ThreadComponents, ThreadGuard}
  alias OnticWeb.ThreadLive.Thread

  defp text(doc, selector) do
    doc |> LazyHTML.query(selector) |> LazyHTML.text() |> String.trim()
  end

  defp attr(doc, selector, name) do
    [value] = doc |> LazyHTML.query(selector) |> LazyHTML.attribute(name)
    value
  end

  @tag spec: "ontic.web.threads.req.thread_place"
  test "a guarded project thread keeps its identity, Ledger schedule and copyable folder" do
    at = DateTime.add(DateTime.utc_now(), 1, :day)

    thread = %Thread{
      kind: :chat,
      name: "Harbor PM",
      mark: %{shape: 2, hue: 3, dup: false},
      agent: %{slug: "harbor-pm"},
      project: %{name: "Harbor", slug: "harbor"},
      record: %Ontic.Threads.Thread{title: "Check arrivals"}
    }

    doc =
      render_component(&ThreadComponents.thread_header/1,
        thread: thread,
        presence: :working,
        instance: "atelier",
        cwd: "arrivals",
        guard: %{active_watches: 1, next_run_at: at},
        autonomy_pill: ThreadGuard.autonomy_pill(%{}, :run_free)
      )
      |> LazyHTML.from_fragment()

    assert text(doc, "#thread-agent") == "Harbor PM"
    assert text(doc, "#thread-guard .truncate") == "1 watch"
    assert attr(doc, "#thread-project", "href") == "/projects/harbor"
    assert attr(doc, "#thread-guard", "phx-value-tab") == "ledger"
    assert attr(doc, "#thread-guard", "title") =~ Ontic.Stamp.stamp(at)

    assert attr(doc, "#thread-guard .sr-only #thread-guard-countdown", "data-until") ==
             DateTime.to_iso8601(at)

    assert attr(doc, "#thread-autonomy-pill", "phx-value-tab") == "context"
    assert attr(doc, "#thread-cwd", "data-copy") == "arrivals"
  end

  test "a worker shows its full reference once, even when the title is the reference" do
    ref = "worker-" <> Ecto.UUID.generate()

    worker = %Thread{
      kind: :worker,
      name: "Check arrivals",
      ref: ref,
      mark: %{shape: 2, hue: 3, dup: false}
    }

    header = fn thread ->
      render_component(&ThreadComponents.thread_header/1, thread: thread, presence: :working)
      |> LazyHTML.from_fragment()
    end

    named = header.(worker)
    assert text(named, "#thread-title") == worker.name
    assert attr(named, "#thread-ref", "title") == ref

    unnamed = header.(%{worker | name: ref})
    assert text(unnamed, "#thread-title") == ref
    assert attr(unnamed, "#thread-title", "title") == ref
    assert Enum.empty?(LazyHTML.query(unnamed, "#thread-ref"))
  end

  @tag spec: ["ontic.web.threads.req.last_sent_jump", "ontic.web.shell.req.question_line"]
  test "the ask pill, another thread's question and Last turn share the dock in reading order" do
    row = %Row{
      id: "ask",
      group: :waiting,
      kind: :question,
      source: :local,
      title: "Publish now?",
      data: %{path: "/chat/desk", hold: %{id: "ask"}, asked_in: %{name: "Port desk"}}
    }

    assigns = %{attention: %{rows: [row]}}

    doc =
      ~H"""
      <ThreadComponents.composer slug="harbor" placeholder="Message" asks_open={1}>
        <:question>
          <QuickAct.question_line attention={@attention} path="/chat/harbor" />
        </:question>
      </ThreadComponents.composer>
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    assert attr(doc, "#dock-band", "class") =~ "desk:gap-x-5"
    assert attr(doc, "#ask-pill", "class") =~ "basis-full"

    assert attr(
             doc,
             "#dock-band > #ask-pill + #question-line + #last-sent > button",
             "aria-label"
           ) == "Last turn"

    assert attr(doc, "#question-line [data-question] button:first-of-type", "aria-label") ==
             "Answer Port desk"

    assert text(doc, "#question-line [data-later]") == "Later"
  end
end
