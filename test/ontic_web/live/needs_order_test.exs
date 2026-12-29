defmodule OnticWeb.NeedsOrderTest do
  # Needs you, in the sidebar and on /threads, lists the threads that wait in the order in
  # which Home lists what they wait with, those of a linked machine among them.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.attention_flow"

  import Ecto.Query
  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.{Attention, FleetStub, Holds, Ledger, Repo, Threads, ToolsHelpers}
  alias Ontic.Holds.Hold

  setup [:register_and_log_in_owner, :rail_by_attention]

  setup do
    FleetStub.use_stub!()
    seeds = ToolsHelpers.seed!()

    # Made in this order, so by activity they would stand the other way round.
    asks = thread!(seeds, "Asks and stops")
    two = thread!(seeds, "Waits with two")
    old = thread!(seeds, "Decision of long ago")
    pinned = thread!(seeds, "Pinned one")
    stuck = thread!(seeds, "Broke", %{status: :ended, end_reason: :crashed, ended_at: ago(1)})
    {:ok, _} = Threads.pin(pinned.thread)

    decision!(old, 180)
    decision!(two, 60)
    decision!(pinned, 200)
    first = limit!(two, 10)
    limit!(asks, 30)

    agents =
      for slug <- ~w(far far-old), do: %{"slug" => slug, "name" => slug, "presence" => "idle"}

    waiting = [item("far-old", 120), "far" |> item(20) |> Map.put("holds_up", true)]
    snapshot = Map.merge(FleetStub.snapshot(), %{"waiting" => waiting, "agents" => agents})
    FleetStub.online!("annex", snapshot, &Plug.Conn.send_resp(&1, 503, ""))

    %{asks: asks, two: two, old: old, pinned: pinned, stuck: stuck, first: first}
  end

  test "the threads that wait stand as Home lists them, and move with it", %{conn: conn} = c do
    {:ok, home, _html} = live(conn, "/")
    {:ok, list, _html} = live(conn, "/threads")
    render_async(list)

    far = "peer-thread-annex--far"
    [asks, two, old, stuck] = for t <- [c.asks, c.two, c.old, c.stuck], do: "thread-row-" <> t.id
    order = [asks, far, two, old, far <> "-old"]

    assert home_order(home, c) == order
    assert rows(home, "#rail-needs-you") == order ++ [stuck]
    assert rows(list, "#threads-needs-you") == order ++ [stuck]
    assert rows(home, "#rail-pins") == ["thread-row-" <> c.pinned.id]

    # Its first request is answered, so the second one gives the place. A list they use waits.
    render_hook(element(list, "#threads-hold"), "hold_still", %{"on" => true})
    {:ok, _} = Holds.deny(:owner, c.first)
    :ok = Attention.broadcast()

    now = [asks, far, old, far <> "-old", two]
    assert eventually(fn -> rows(home, "#rail-needs-you") == now ++ [stuck] end, 5_000)
    assert home_order(home, c) == now
    assert rows(list, "#threads-needs-you") == order ++ [stuck]

    render_hook(element(list, "#threads-hold"), "hold_still", %{"on" => false})
    assert rows(list, "#threads-needs-you") == now ++ [stuck]
  end

  defp thread!(%{triage: project, pm: pm}, title, attrs \\ %{}) do
    {:ok, thread} = Threads.create(project, %{title: title}, by: :owner)
    session = ToolsHelpers.session!(pm, Map.put(attrs, :thread_id, thread.id))
    %{id: thread.id, thread: thread, session: session}
  end

  defp decision!(%{session: session, thread: thread}, minutes) do
    row = %{agent_id: session.agent_id, session_id: session.id, project_id: thread.project_id}
    ask = %{topic: "A choice", question: thread.title <> "?", options: ["Yes", "No"]}
    {:ok, hold} = Holds.open_decision_ask(Map.put(row, :turn, 1), ask)
    asked_ago(hold.ref, minutes)
  end

  defp limit!(%{session: session}, minutes) do
    limit = %{"setting" => "helper_cap", "label" => "helpers", "running" => 0}
    limit = Map.merge(limit, %{"needed" => 2, "limit" => 1})
    {:ok, %{hold: ref}} = Holds.open_limit(session, "helpers.council", limit, "digest")
    asked_ago(ref, minutes)
  end

  defp asked_ago(ref, minutes) do
    {:ok, _} =
      Ledger.transact({:system, :test}, "An older request", fn _change ->
        {:ok,
         Repo.update_all(from(h in Hold, where: h.ref == ^ref), set: [inserted_at: ago(minutes)])}
      end)

    Holds.get(ref)
  end

  defp item(slug, minutes) do
    hold = %{"ref" => "h-" <> slug, "kind" => "decision_ask", "payload" => %{"topic" => slug}}

    %{
      "id" => "decision-" <> slug,
      "kind" => "decision_ask",
      "group" => "decide",
      "title" => slug,
      "thread" => slug,
      "at" => ago(minutes),
      "detail" => %{"hold" => hold}
    }
  end

  defp ago(minutes), do: DateTime.add(DateTime.utc_now(), -minutes, :minute)

  # The threads behind what Home lists, each where its first request stands.
  defp home_order(view, c) do
    local =
      for %{id: id, session: session} <- [c.asks, c.two, c.old],
          hold <- Repo.all(from h in Hold, where: h.session_id == ^session.id),
          name <- ["ask-", "decision-"],
          into: %{},
          do: {"waiting-row-" <> name <> hold.ref, "thread-row-" <> id}

    far =
      for slug <- ~w(far far-old),
          into: %{},
          do: {"waiting-row-peer-annex--decision-" <> slug, "peer-thread-annex--" <> slug}

    threads = Map.merge(local, far)
    for(id <- ids(view, "#waiting-index > li"), at = threads[id], do: at) |> Enum.uniq()
  end

  defp rows(view, section), do: ids(view, section <> " a[data-thread-row]")

  defp ids(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute("id")
  end
end
