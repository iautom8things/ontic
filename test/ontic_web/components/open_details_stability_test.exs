defmodule OnticWeb.Components.OpenDetailsStabilityTest do
  # A fold the reader opened stays open when live data redraws the page around it, and a
  # Peek row stays with its call while newer calls push the list on.
  use ExUnit.Case, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.Holds.Hold
  alias Ontic.Sessions.Session
  alias Ontic.Workers.Worker
  alias OnticWeb.Components.{ThreadTrustComponents, WorkerPeekDrawer}
  alias OnticWeb.ThreadLive.Entries
  alias OnticWeb.WorkerComponents

  @now ~U[2026-12-19 12:00:00Z]

  defp view(attrs \\ %{}) do
    Map.merge(
      %{
        state: :running,
        session: nil,
        holds: [],
        starter: "you",
        position: nil,
        now: @now,
        pr: nil,
        ticket: nil,
        worker: %Worker{
          ticket_ref: "harbor-1",
          title: "Check the ferry timetable",
          harness: :claude,
          status: :started,
          stage: :working,
          mode: :prompt,
          worktree: "/tmp/harbor"
        }
      },
      attrs
    )
  end

  defp peek do
    %{
      ref: "harbor-1",
      session_id: "s-1",
      instance: nil,
      view: view(),
      entries_state: Entries.new(),
      calls: [],
      summaries: %{},
      prose: nil,
      stderr: "The tide log is late.",
      live_status: :running,
      turn_at: nil,
      live_process?: true
    }
  end

  defp call(peek, n) do
    WorkerPeekDrawer.apply_event(peek, %{
      seq: n,
      at: @now,
      event:
        {:tool_started,
         %{call_id: "call-#{n}", name: "Bash", summary: "cat crossing-#{n}.log", input: %{}}}
    })
  end

  defp drawer(peek),
    do: render_component(&WorkerPeekDrawer.drawer/1, peek: peek, now: @now) |> doc()

  defp doc(html), do: LazyHTML.from_fragment(html)
  defp ids(doc, selector), do: doc |> LazyHTML.query(selector) |> LazyHTML.attribute("id")

  # Every fold on the page has an id of its own and keeps what the reader did to it.
  defp assert_folds_stay(doc, ids) do
    assert ids(doc, "details") == ids

    for mounted <- doc |> LazyHTML.query("details") |> LazyHTML.attribute("phx-mounted") do
      assert [["ignore_attrs", %{"attrs" => ["open"]}]] = Jason.decode!(mounted)
    end

    assert length(ids(doc, "details[phx-mounted]")) == length(ids)
  end

  @tag spec: "ontic.web.threads.req.cockpit_flows_and_peek"
  test "a Peek row stays with its call when newer calls push the oldest ones out" do
    ten = Enum.reduce(1..10, peek(), &call(&2, &1))
    twelve = Enum.reduce(11..12, ten, &call(&2, &1))

    row = "#worker-peek-call-call-5"
    assert ten |> drawer() |> LazyHTML.query(row) |> LazyHTML.text() =~ "crossing-5.log"

    after_push = drawer(twelve)
    assert after_push |> LazyHTML.query(row) |> LazyHTML.text() =~ "crossing-5.log"

    assert ids(after_push, "#worker-peek-calls li") ==
             for(n <- 3..12, do: "worker-peek-call-call-#{n}")

    assert_folds_stay(
      after_push,
      for(n <- 3..12, do: "worker-peek-call-call-#{n}-detail") ++ ["worker-peek-stderr"]
    )
  end

  @tag spec: "ontic.workers.worker_object"
  test "More details of a worker stays as the reader left it" do
    session = %Session{id: "s-1", status: :running, harness: :claude, started_at: @now}

    render_component(&WorkerComponents.worker_object/1, view: view(%{session: session}), cap: 4)
    |> doc()
    |> assert_folds_stay(["worker-harbor-1-more"])
  end

  @tag spec: "ontic.workers.turns_ended_early"
  test "the profiles that can't run a worker again stay as the reader left them" do
    session = %{end_reason: :quota, ended_at: @now, reset_at: nil, harness: :claude}
    refused = %{harness: :codex, profile: "personal", domain: :personal, reason: "Signed out."}

    render_component(&WorkerComponents.quota_object/1,
      view:
        view(%{
          state: :ended_early,
          session: Map.merge(session, %{id: "s-1", harness_session_id: nil})
        }),
      retry: %{allowed: [], refused: [refused]}
    )
    |> doc()
    |> assert_folds_stay(["worker-harbor-1-refused"])
  end

  test "Full command of each waiting request stays as the reader left it" do
    holds =
      for id <- ["h-1", "h-2"] do
        %Hold{
          id: id,
          kind: :tool,
          class: :remote_delete,
          tool: "Bash",
          status: :pending,
          payload: %{"command" => String.duplicate("sort arrivals.csv | ", 12)}
        }
      end

    render_component(&ThreadTrustComponents.inline_hold_strip/1, id: "strip", holds: holds)
    |> doc()
    |> assert_folds_stay(["strip-full-command-h-1", "strip-full-command-h-2"])
  end
end
