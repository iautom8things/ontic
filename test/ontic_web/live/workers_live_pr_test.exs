Code.require_file("../../ontic/workers/helpers.exs", __DIR__)

defmodule OnticWeb.WorkersLivePrTest do
  # A worker card's PR chip and its Watch PR and Stop watching PR in More
  # details (ontic.workers.pr_watch). Each test's workers and watches are
  # its own rows.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest
  import Ontic.WorkersHelpers, only: [insert_worker!: 1, worker_session!: 2]

  alias Ontic.{FleetStub, Repo, ToolsHelpers}
  alias Ontic.PrWatcher.Watch

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    ToolsHelpers.seed!()
    :ok
  end

  defp worker!(ref, attrs \\ %{}) do
    session =
      worker_session!(ref, %{
        domain: :personal,
        status: :ended,
        end_reason: :finished,
        ended_at: DateTime.utc_now()
      })

    insert_worker!(
      Map.merge(
        %{
          ticket_ref: ref,
          title: "Watch the PR",
          repo: Ontic.PrCheckout.checkout!("octocat/ontic"),
          status: :started,
          session_id: session.id,
          stage: :pr_open,
          pr_number: 2141
        },
        attrs
      )
    )
  end

  defp watch!(ref, attrs) do
    Repo.insert!(
      struct!(
        Watch,
        Map.merge(
          %{
            repo_slug: "octocat/ontic",
            pr_number: 2141,
            domain: :personal,
            target_kind: :worker,
            target_ref: ref,
            expires_at: DateTime.add(DateTime.utc_now(), 86_400)
          },
          attrs
        )
      )
    )
  end

  @tag spec: ["ontic.web.threads.req.worker_card", "ontic.workers.pr_watch"]
  test "a worker thread reads finished watches, obeys domain focus, and toggles its own PR watch",
       %{conn: conn} do
    worker!("bw-9k1")
    worker!("bw-1a1")
    watch!("bw-1a1", %{checks_state: :success})

    {:ok, view, _} = live(conn, "/chat/bw-9k1")
    send(view.pid, {:domain_focus_changed, :personal})
    assert has_element?(view, "#worker-bw-9k1-pr-watch")
    send(view.pid, {:domain_focus_changed, :work})
    assert has_element?(view, "#thread-body")
    refute has_element?(view, "#thread-worker")
    render_click(view, "watch_pr", %{"ticket" => "bw-9k1"})
    refute Repo.get_by(Watch, target_ref: "bw-9k1")
    send(view.pid, {:domain_focus_changed, :personal})
    assert has_element?(view, "#worker-bw-9k1-pr-watch")

    watch = watch!("bw-9k1", %{checks_state: :failure})
    card = OnticWeb.WorkerCards.for_thread("bw-9k1", :all)
    assert card.pr.id == watch.id
    assert card.state == :ended
    assert OnticWeb.WorkerCards.clock_targets(card) == []
    refute OnticWeb.WorkerCards.for_thread("bw-2b2", :all)

    Phoenix.PubSub.broadcast(
      Ontic.PubSub,
      Ontic.PrWatcher.topic(),
      {:pr_watch, {:worker, "bw-9k1"}}
    )

    assert Ontic.RuntimeCase.eventually(fn -> has_element?(view, "#worker-bw-9k1-pr-unwatch") end)

    assert has_element?(
             view,
             "#worker-bw-9k1-details a[href='https://github.com/octocat/ontic/pull/2141']"
           )

    view |> element("#worker-bw-9k1-pr-unwatch") |> render_click()
    assert Repo.reload!(watch).status == :stopped
    view |> element("#worker-bw-9k1-pr-watch") |> render_click()
    assert has_element?(view, "#worker-bw-9k1-pr-unwatch")
  end

  @tag spec: "ontic.workers.pr_watch"
  test "each card's PR chip shows GitHub's most urgent state, hides merged PRs, and stops/restarts watches",
       %{conn: conn} do
    watches =
      for {ref, attrs} <- [
            {"bw-1a1", %{checks_state: :success}},
            {"bw-2b2", %{checks_state: :failure, review_state: :changes_requested}},
            {"bw-3c3", %{checks_state: :success, review_state: :changes_requested}},
            {"bw-4d4", %{checks_state: :pending, mergeable: :conflicting}}
          ],
          into: %{} do
        worker!(ref)
        {ref, watch!(ref, attrs)}
      end

    worker!("bw-5e5", %{stage: :merged, merged_at: DateTime.utc_now()})
    watch!("bw-5e5", %{status: :merged, checks_state: :success})

    # Its own PR merged, and it watches another one.
    worker!("bw-6f6", %{stage: :merged, merged_at: DateTime.utc_now()})
    watch!("bw-6f6", %{pr_number: 2142, checks_state: :failure})

    {:ok, view, _html} = live(conn, "/workers")
    render_async(view)

    for {ref, kind, words} <- [
          {"bw-1a1", "live", "Checks passing"},
          {"bw-2b2", "stuck", "Checks failing"},
          {"bw-3c3", "turn", "Changes requested"},
          {"bw-4d4", "stuck", "Merge conflict"}
        ] do
      assert has_element?(view, "#worker-#{ref}-pr-lamp[data-lamp=#{kind}]", words), ref
      assert has_element?(view, ~s(#worker-#{ref}-pr[data-pr="2141"]))
    end

    assert has_element?(view, "#worker-bw-6f6-pr-lamp[data-lamp=stuck]", "Checks failing")
    refute has_element?(view, "#worker-bw-6f6-pr-watch")
    refute has_element?(view, "#worker-bw-5e5-pr")
    refute has_element?(view, "#worker-bw-5e5-pr-watch")
    assert has_element?(view, "#worker-bw-5e5-details", "Ended when the PR merged.")

    view |> element("#worker-bw-2b2-pr-unwatch") |> render_click()
    assert Repo.reload!(watches["bw-2b2"]).status == :stopped
    refute has_element?(view, "#worker-bw-2b2-pr")
    assert has_element?(view, "#worker-bw-2b2-pr-watch", "Watch PR #2141")

    view |> element("#worker-bw-2b2-pr-watch") |> render_click()
    assert has_element?(view, "#worker-bw-2b2-pr-lamp", "Watching PR")
  end
end
