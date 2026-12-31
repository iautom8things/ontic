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

  defp call(peek, n), do: call(peek, n, "call-#{n}")

  defp call(peek, n, id, at \\ @now) do
    WorkerPeekDrawer.apply_event(peek, %{
      seq: n,
      at: at,
      event:
        {:tool_started,
         %{call_id: id, name: "Bash", summary: "cat crossing-#{n}.log", input: %{}}}
    })
  end

  # A call as a session at rest lists it.
  defp recent(id, n),
    do: %{call_id: id, name: "Bash", status: :completed, args: "cat crossing-#{n}.log"}

  # The row and the fold of each call, by the log it reads.
  defp rows(doc) do
    for row <- LazyHTML.query(doc, "#worker-peek-calls li"), into: %{} do
      [_, log] = Regex.run(~r/crossing-(\d+)\.log/, LazyHTML.text(row))
      [row_id] = LazyHTML.attribute(row, "id")
      [fold_id] = ids(row, "details")
      {String.to_integer(log), {row_id, fold_id}}
    end
  end

  defp assert_ids_apart(doc) do
    ids = ids(doc, "[id]")
    assert ids == Enum.uniq(ids)
    for id <- ids(doc, "#worker-peek-calls [id]"), do: assert(id =~ ~r/\A[A-Za-z][\w-]*\z/)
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

    before = drawer(ten)
    after_push = drawer(twelve)

    assert before |> rows() |> Map.keys() |> Enum.sort() == Enum.to_list(1..10)
    assert after_push |> rows() |> Map.keys() |> Enum.sort() == Enum.to_list(3..12)

    assert Map.take(rows(after_push), Enum.to_list(3..10)) ==
             Map.take(rows(before), Enum.to_list(3..10))

    folds = for n <- 3..12, do: after_push |> rows() |> Map.fetch!(n) |> elem(1)
    assert_folds_stay(after_push, folds ++ ["worker-peek-stderr-harbor-1"])
  end

  @tag spec: "ontic.web.threads.req.cockpit_flows_and_peek"
  test "a call named like another call's fold keeps an id of its own" do
    doc = peek() |> call(1, "x") |> call(2, "x-detail") |> drawer()

    assert map_size(rows(doc)) == 2
    assert_ids_apart(doc)
  end

  @tag spec: "ontic.web.threads.req.cockpit_flows_and_peek"
  test "a call id that starts again gets a row of its own, and each keeps it as the list slides" do
    # The second start came at the same moment as the first, the third later.
    started =
      peek()
      |> call(1, "again")
      |> call(2, "again")
      |> call(3, "again", DateTime.add(@now, 1))

    # They share one summary, so their order tells them apart.
    ids = fn doc ->
      Enum.zip(ids(doc, "#worker-peek-calls li"), ids(doc, "#worker-peek-calls details"))
    end

    before = started |> drawer() |> tap(&assert_ids_apart/1) |> then(ids)
    assert length(before) == 3

    for {last, gone} <- [{11, 1}, {12, 2}] do
      slid = 4..last |> Enum.reduce(started, &call(&2, &1)) |> drawer()
      assert_ids_apart(slid)
      left = Enum.drop(before, gone)
      assert slid |> then(ids) |> Enum.take(length(left)) == left
    end
  end

  @tag spec: "ontic.web.threads.req.cockpit_flows_and_peek"
  test "a call with no id, or one with spaces and punctuation, still draws" do
    odd = [nil, nil, "", "a b", "a_b", "a.b", "a_20b", "a\nb", "#é'\""]
    calls = for {id, n} <- Enum.with_index(odd, 1), do: recent(id, n)
    doc = drawer(%{peek() | calls: calls})

    assert map_size(rows(doc)) == length(odd)
    assert_ids_apart(doc)
  end

  @tag spec: "ontic.web.threads.req.cockpit_flows_and_peek"
  test "the same call on another worker shares no fold with this one" do
    here = peek() |> call(1)
    there = %{here | ref: "harbor-2"}
    folds = fn peek -> peek |> drawer() |> ids("details") end

    assert length(folds.(here)) == 2
    assert folds.(here) -- folds.(there) == folds.(here)
  end

  @tag spec: "ontic.workers.worker_object"
  test "More details and the plan of a worker stay as the reader left them" do
    session = %Session{id: "s-1", status: :running, harness: :claude, started_at: @now}

    plan = %{turn: 3, steps: [%{content: "Read the tides", status: :done}]}
    view = view(%{state: :idle, session: session, plan: plan})

    render_component(&WorkerComponents.worker_object/1, view: view, cap: 4)
    |> doc()
    |> assert_folds_stay(["worker-harbor-1-plan", "worker-harbor-1-more"])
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
