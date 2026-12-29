Code.require_file("../../ontic/workers/helpers.exs", __DIR__)

defmodule OnticWeb.TicketsLiveTest do
  # async: false -- drives global Bw.Store poll/write tasks
  use OnticWeb.ConnCase, async: false

  @moduletag :web_pages

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]
  import Ontic.ToolsHelpers, only: [put_env: 2]
  import Ontic.WorkersHelpers, only: [insert_worker!: 1, worker_session!: 2]

  alias Ontic.Bw.Store
  alias Ontic.Stamp

  defmodule ReadBw do
    @behaviour Ontic.Bw

    @impl Ontic.Bw
    def run(["-C", path, "show", "tk-closed", "--json"]) do
      send(owner(), {:closed_read, path, self()})

      receive do
        :send_body ->
          {:ok,
           Jason.encode!(%{
             "id" => "tk-closed",
             "title" => "Closed work",
             "description" => "Recovered **closed body**",
             "status" => "closed"
           })}
      end
    end

    def run(["-C", _path, "history", "tk-closed", "--json", "--limit", "30"]) do
      send(owner(), {:history_read, self()})

      receive do
        :send_history ->
          {:ok,
           Jason.encode!([%{"timestamp" => "2026-12-08 14:15", "intent" => "Closed ticket"}])}
      end
    end

    def run(["-C", _path, "export", "--status", _status]) do
      send(owner(), {:export_requested, self()})

      receive do
        :send_export -> {:ok, ""}
        {:fail_export, message} -> {:error, message}
      end
    end

    @impl Ontic.Bw
    def url(_path, id) do
      send(owner(), {:ticket_url, id})
      {:ok, "https://github.com/example/tickets/" <> id}
    end

    defp owner, do: Ontic.Env.fetch!(Ontic.Bw)[:test_owner]
  end

  defmodule BareBw do
    @behaviour Ontic.Bw
    @impl Ontic.Bw
    def run(_args), do: {:ok, "[]"}
    @impl Ontic.Bw
    def url(_path, _id), do: :bare
  end

  setup :register_and_log_in_owner

  setup do
    put_env(Ontic.Bw, impl: BareBw)
    Store.reset!()
    on_exit(&Store.reset!/0)
    :ok
  end

  @tag spec: "ontic.web.shell.req.ask_about"
  test "a ticket asks its worker, else the PM of its project, else the Operator", %{conn: conn} do
    board =
      Ontic.TestTmp.physical_dir!("ticket-ask") |> Path.join("work") |> Ontic.TestTmp.board!()

    loose =
      Ontic.TestTmp.physical_dir!("ticket-loose") |> Path.join("odd") |> Ontic.TestTmp.board!()

    put_env(Ontic.Bw, boards: [board, loose], impl: BareBw)
    Store.put_for_test(%{path: board, domain: :work}, [ticket("tk-ask"), ticket("tk-wait")])
    Store.put_for_test(%{path: loose, domain: :work}, [ticket("odd-1")])

    {:ok, project} =
      Ontic.Projects.create(:owner, %{name: "Harbor", domain: :work, workdir: board})

    {:ok, pm} = Ontic.Projects.Lead.ensure(:owner, project)
    session = worker_session!("tk-ask", %{status: :ended, end_reason: :finished})

    insert_worker!(%{
      ticket_ref: "tk-ask",
      title: "Sharpen the saw",
      board: board,
      repo: board,
      status: :started,
      domain: :work,
      session_id: session.id
    })

    {:ok, view, _html} = live(conn, "/tickets")
    render_async(view)

    for {key, name} <- [
          {"work-tk-ask", "Sharpen the saw"},
          {"work-tk-wait", pm.name},
          {"odd-odd-1", Ontic.Operator.agent().name}
        ] do
      view |> element("#ticket-#{key}-ask") |> render_click()
      assert has_element?(view, "#shell-ask-title", "Ask #{name}")
    end
  end

  @tag spec: ["ontic.workers.worker_object", "ontic.web.shell.req.ticket_browser"]
  test "the panel and full page switch from start to the queued worker's card", %{conn: conn} do
    board =
      Ontic.TestTmp.physical_dir!("ticket-worker") |> Path.join("work") |> Ontic.TestTmp.board!()

    put_env(Ontic.Bw, boards: [board], impl: BareBw)

    Store.put_for_test(%{path: board, domain: :personal}, [
      ticket("tk-worker", %{"description" => "Worker ticket"})
    ])

    urls = ["/tickets?ticket=work:tk-worker", "/tickets/work/tk-worker"]

    for url <- urls do
      {:ok, view, _html} = live(conn, url)

      assert has_element?(
               view,
               "#ticket-start-worker[href='/workers?board=work&start=worker&ticket=tk-worker']"
             )

      refute has_element?(view, "#ticket-worker")
    end

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Queue worker", fn _ ->
        Ontic.Repo.insert(%Ontic.Workers.Worker{
          ticket_ref: "tk-worker",
          board: board,
          repo: board,
          harness: :codex,
          model: "gpt-5.5",
          profile: "work",
          status: :queued,
          queued_at: DateTime.utc_now()
        })
      end)

    for url <- urls do
      {:ok, view, _html} = live(conn, url)
      assert has_element?(view, "#ticket-worker[href='/workers#worker-tk-worker']", "Open worker")
      assert has_element?(view, "#ticket-worker-state", "Worker queued, all 8 slots busy")
      refute has_element?(view, "#ticket-start-worker")
    end
  end

  @tag spec: "ontic.web.threads.req.ticket_chips"
  test "ticket ids in a description and a comment link to their tickets", %{conn: conn} do
    previous = OnticWeb.DomainFocus.get()
    on_exit(fn -> OnticWeb.DomainFocus.set(previous) end)
    OnticWeb.DomainFocus.set(:work)

    Ontic.Repos.Catalog.put_for_test(%{
      repo_key: "o/r",
      path: "/bw3/work",
      alternate_paths: ["/bw3/home"]
    })

    on_exit(fn -> Ontic.Repos.Catalog.reset!() end)
    seed("home", [ticket("app-cd34")], domain: :personal)

    seed(
      "work",
      [
        ticket("app-ab12", %{
          "description" =>
            "Waits on app-cd34 and `app-zz99`. [Work only](https://github.com/o/r/blob/beadwork/issues/app-w12.json)",
          "comments" => [
            %{
              "author" => "Triage PM",
              "text" =>
                "Split from [the parent](https://github.com/o/r/blob/beadwork/issues/app-cd34.json)."
            }
          ]
        }),
        ticket("app-cd34"),
        ticket("app-w12")
      ],
      domain: :work
    )

    {:ok, view, _html} = live(conn, "/tickets/work/app-ab12")

    assert has_element?(
             view,
             "#ticket-description a.o-chip[data-ticket='app-cd34'][href='/tickets/work/app-cd34']"
           )

    assert has_element?(view, "#ticket-description code", "app-zz99")
    refute has_element?(view, "#ticket-description [data-ticket='app-zz99']")

    assert has_element?(
             view,
             "#ticket-comments a.o-chip[href='/tickets/work/app-cd34']",
             "the parent"
           )

    assert has_element?(
             view,
             "#ticket-description a.o-chip[href='/tickets/work/app-w12']",
             "Work only"
           )

    seed("home", [ticket("app-cd34")], domain: :work)

    assert eventually(
             fn ->
               has_element?(view, "#ticket-comments a.o-chip[href='/tickets/home/app-cd34']")
             end,
             2_000
           )

    seed("home", [ticket("app-cd34")], domain: :personal)

    assert eventually(
             fn ->
               has_element?(view, "#ticket-comments a.o-chip[href='/tickets/work/app-cd34']")
             end,
             2_000
           )

    OnticWeb.DomainFocus.set(:personal)

    assert eventually(
             fn ->
               has_element?(
                 view,
                 "#ticket-comments a.o-chip[href='/tickets/home/app-cd34']",
                 "the parent"
               )
             end,
             2_000
           )

    assert has_element?(
             view,
             "#ticket-description a[href='https://github.com/o/r/blob/beadwork/issues/app-w12.json']",
             "Work only"
           )
  end

  @tag spec: ["ontic.web.shell.req.ticket_browser", "ontic.web.shell.req.filter_bar"]
  test "filters persist in the URL and paging adds 50 rows", %{conn: conn} do
    rows =
      for index <- 1..56 do
        ticket("tk-#{index}", %{"priority" => rem(index, 5), "type" => "task"})
      end

    closed = ticket("tk-closed", %{"status" => "closed"})
    special = ticket("tk-urgent", %{"priority" => 0, "type" => "bug", "labels" => ["payment"]})
    seed("work", rows ++ [special, closed], domain: :work)
    seed("personal", [ticket("tk-cook", %{"title" => "Make dinner"})])

    {:ok, view, _html} = live(conn, "/tickets?board=work")
    assert has_element?(view, "#tickets-board-work [data-domain=work]", "Work")
    assert count(view, "#ticket-rows > li") == 50
    assert has_element?(view, "#show-closed-tickets", "Show closed")
    refute has_element?(view, "#ticket-row-personal-tk-cook")

    view |> element("#show-more-tickets") |> render_click()
    assert count(view, "#ticket-rows > li") == 57
    refute has_element?(view, "#show-more-tickets")

    params = %{
      "q" => "urgent",
      "priority" => "0",
      "type" => "bug",
      "label" => "payment",
      "sort" => "title"
    }

    view |> form("#ticket-filters", %{"filters" => params}) |> render_change()
    assert_patch(view, "/tickets?" <> URI.encode_query(Map.put(params, "board", "work")))
    assert count(view, "#ticket-rows > li") == 1
    assert has_element?(view, "#ticket-row-work-tk-urgent")

    assert has_element?(view, "#ticket-filters-priority-chip[data-set]", "P0")
    assert has_element?(view, "#ticket-filters-open #ticket-filters-count", "3")
    view |> element("#ticket-filters-clear") |> render_click()
    assert_patch(view, "/tickets?board=work")
    view |> element("#show-closed-tickets") |> render_click()
    assert has_element?(view, "#ticket-row-work-tk-closed [data-lamp=done]", "Closed")
  end

  @tag spec: ["ontic.web.shell.req.ticket_browser", "ontic.attention.bw_local_dates"]
  test "a compact closed ticket loads its body and URL asynchronously and delays history until opened",
       %{
         conn: conn
       } do
    path = "/bw3/closed"
    put_env(Ontic.Bw, boards: [path], impl: ReadBw, test_owner: self())

    Store.put_for_test(%{path: path, domain: :personal}, [
      ticket("tk-closed", %{"title" => "Closed work", "status" => "closed"})
    ])

    {:ok, view, _html} = live(conn, "/tickets/closed/tk-closed")
    assert has_element?(view, "#page-head h1", "Closed work")
    assert_receive {:closed_read, ^path, reader}, 2_000
    assert_receive {:ticket_url, "tk-closed"}
    refute has_element?(view, "#ticket-description")
    refute_received {:history_read, _}

    send(reader, :send_body)
    render_async(view)
    assert has_element?(view, "#ticket-description strong", "closed body")
    assert has_element?(view, "#ticket-open-github[href^='https://github.com/']")

    view |> element("#toggle-ticket-history") |> render_click()
    assert_receive {:history_read, history_reader}
    send(history_reader, :send_history)
    render_async(view)
    assert has_element?(view, "#ticket-history li", Stamp.stamp(~U[2026-12-08 14:15:00Z]))
  end

  @tag spec: "ontic.attention.bw_index_snapshot"
  test "Retry reads a failed board immediately during backoff", %{conn: conn} do
    path = Ontic.TestTmp.board!(Path.join(Ontic.TestTmp.dir!("failure"), "retry"))
    put_env(Ontic.Bw, boards: [path], impl: ReadBw, test_owner: self())

    Store.warm()

    for _ <- 1..3 do
      assert_receive {:export_requested, exporter}, 2_000
      send(exporter, :send_export)
    end

    assert_receive {:export_requested, closed_exporter}, 2_000
    send(closed_exporter, {:fail_export, "Export failed"})

    assert eventually(
             fn ->
               match?(%{state: :error, active_error: nil, retry: %{step: 0}}, Store.board(path))
             end,
             2_000
           )

    {:ok, view, _html} = live(conn, "/tickets")
    view |> element("#tickets-failure-retry button", "Retry") |> render_click()

    for _ <- 1..4 do
      assert_receive {:export_requested, exporter}, 2_000
      send(exporter, :send_export)
    end

    assert eventually(fn -> match?(%{state: :ready, retry: nil}, Store.board(path)) end, 2_000)
    assert eventually(fn -> not has_element?(view, "#tickets-failure-retry") end, 2_000)
  end

  defmodule WriteBw do
    @behaviour Ontic.Bw

    @impl Ontic.Bw
    def run(["-C", path, "sync"]) do
      send(owner(), {:sync_started, path, self()})

      receive do
        :finish_sync -> {:error, "Could not reach remote"}
      end
    end

    def run(args), do: Ontic.Bw.CLI.run(args)

    @impl Ontic.Bw
    def url(_path, _id), do: :bare

    defp owner, do: Ontic.Env.fetch!(Ontic.Bw)[:test_owner]
  end

  @tag spec: ["ontic.web.shell.req.ticket_writes", "ontic.web.shell.req.button_kinds"]
  test "creation pre-fills a board and parent and opens the child with an info toast", %{
    conn: conn
  } do
    {path, slug, [parent]} = write_board(["Parent"])
    {:ok, index, _html} = live(conn, "/tickets?board=#{slug}")
    assert count(index, "#main [data-kind=ink]") == 1
    assert has_element?(index, "#new-ticket[href='/tickets/new?board=#{slug}']")

    {:ok, view, _html} = live(conn, "/tickets/new?board=#{slug}&parent=#{parent}")
    assert has_element?(view, "#ticket-board-picker-button [data-domain]")

    assert has_element?(
             view,
             "#ticket-board-picker-menu [data-value='#{slug}'][aria-checked=true] [data-domain]"
           )

    assert has_element?(view, "#ticket_parent[value='#{parent}']")
    assert count(view, "#main [data-kind=ink]") == 1

    view
    |> form("#ticket-create", ticket: %{title: "Child", labels: "review, work"})
    |> render_submit()

    render_async(view)
    assert has_element?(view, "#ticket-panel h2", "Child")
    assert has_element?(view, "#ticket-info-toast", "Ticket created.")
    refute has_element?(view, "#ticket-undo-toast")

    assert {:ok, rows} = Ontic.Bw.list(:owner, path)
    assert %{"parent" => ^parent, "labels" => labels} = Enum.find(rows, &(&1["title"] == "Child"))
    assert Enum.sort(labels) == ["review", "work"]
  end

  @tag spec: ["ontic.web.shell.req.ticket_writes", "ontic.web.shell.req.button_kinds"]
  test "the shared editor saves fields and clears assignee, due date and parent", %{conn: conn} do
    {path, slug, [id, parent]} = write_board(["Edit me", "Parent"])

    assert {:ok, _} =
             Ontic.Bw.update(
               :owner,
               path,
               id,
               %{assignee: "Alex", due: "2028-01-10", parent: parent},
               links: false
             )

    await_ticket(path, id, "assignee", "Alex")
    {:ok, view, _html} = live(conn, "/tickets/#{slug}/#{id}")
    render_async(view)
    refute has_element?(view, "#main [data-kind=ink]")
    render_click(element(view, "#edit-ticket"))

    params = %{
      title: "Edited title",
      description: "A new description",
      priority: "0",
      type: "bug",
      status: "in_progress",
      assignee: "",
      due: "",
      parent: ""
    }

    form = form(view, "#ticket-edit", ticket: params)
    render_change(form)
    assert has_element?(view, "#ticket-edit-unsaved", "Not saved")
    assert has_element?(view, "#ticket_title[data-dirty][data-saved='Edit me']")
    render_submit(form)
    render_async(view)

    assert has_element?(view, "#ticket-info-toast", "Changes saved.")
    refute has_element?(view, "#ticket-undo-toast")
    refute has_element?(view, "#ticket-edit-unsaved")

    assert {:ok, raw} = Ontic.Bw.show(:owner, path, id, links: false)

    assert Map.take(raw, ~w(title description priority type status assignee)) == %{
             "title" => "Edited title",
             "description" => "A new description",
             "priority" => 0,
             "type" => "bug",
             "status" => "in_progress",
             "assignee" => ""
           }

    assert raw["due"] in [nil, ""]
    assert raw["parent"] in [nil, ""]
  end

  @tag spec: ["ontic.web.shell.req.ticket_writes", "ontic.web.shell.req.toast_undo"]
  test "close Undo restores the assignee and reopen Undo restores the close reason",
       %{conn: conn} do
    {path, slug, [id, blocked]} = write_board(["Close me", "Blocked ticket"])
    assert {:ok, _} = Ontic.Bw.update(:owner, path, id, %{assignee: "Alex"}, links: false)
    assert {:ok, _} = Ontic.Bw.dep_add(:owner, path, id, blocked, links: false)
    await_ticket(path, id, "assignee", "Alex")

    {:ok, view, _html} = live(conn, "/tickets?ticket=#{slug}%3A#{id}")
    close_ticket(view, "Finished")
    assert has_element?(view, "#ticket-undo-toast", "1 ticket unblocked.")
    render_click(element(view, "#ticket-undo-toast-undo"))
    render_async(view)
    assert has_element?(view, "#ticket-info-toast", "Undone.")

    assert {:ok, %{"status" => "open", "assignee" => "Alex"}} =
             Ontic.Bw.show(:owner, path, id, links: false)

    close_ticket(view, "Finished again")
    view |> element("#reopen-ticket") |> render_click()
    render_async(view)
    render_click(element(view, "#ticket-undo-toast-undo"))
    render_async(view)

    assert {:ok, %{"status" => "closed", "close_reason" => "Finished again"}} =
             Ontic.Bw.show(:owner, path, id, links: false)
  end

  @tag spec: "ontic.web.shell.req.ticket_writes"
  test "label and dependency pickers write through the board and comment accepts a leading dash",
       %{conn: conn} do
    {path, slug, [id, blocker]} = write_board(["Track follow-up", "Finish review"])
    assert {:ok, _} = Ontic.Bw.label(:owner, path, blocker, ["review"], [], links: false)
    assert eventually(fn -> "review" in Store.board(path).labels end, 2_000)
    {:ok, view, _html} = live(conn, "/tickets?ticket=#{slug}%3A#{id}")
    render_click(element(view, "#edit-ticket-links"))
    assert has_element?(view, "#edit-ticket-links[aria-pressed=true]")
    assert has_element?(view, "#ticket-links-sheet #ticket-link-editor")

    pick(view, "#ticket-label-add-menu [data-value=review]")
    assert has_element?(view, "#ticket-info-toast", "Labels updated.")
    refute has_element?(view, "#ticket-undo-toast")
    assert {:ok, %{"labels" => ["review"]}} = Ontic.Bw.show(:owner, path, id, links: false)
    pick(view, "#ticket-label-remove-menu [data-value=review]")
    assert {:ok, %{"labels" => []}} = Ontic.Bw.show(:owner, path, id, links: false)

    view |> form("#ticket-find-dependency", dependency: %{q: "Finish review"}) |> render_change()
    pick(view, "#ticket-dep-add-blocker-menu [data-value='#{blocker}']")
    assert {:ok, %{"blocked_by" => [^blocker]}} = Ontic.Bw.show(:owner, path, id, links: false)
    pick(view, "#ticket-dep-remove-blocker-menu [data-value='#{blocker}']")
    assert {:ok, %{"blocked_by" => []}} = Ontic.Bw.show(:owner, path, id, links: false)
    render_click(element(view, "#close-ticket-links"))
    assert has_element?(view, "#edit-ticket-links[aria-pressed=false]")
    refute has_element?(view, "#ticket-links-sheet")

    form = form(view, "#ticket-comment", comment: %{text: "-Follow up"})
    render_change(form)
    assert has_element?(view, "#ticket-comment-unsaved", "Not saved")
    render_submit(form)
    render_async(view)

    assert has_element?(view, "#ticket-info-toast", "Comment posted.")
    assert has_element?(view, "#ticket-comments li", "-Follow up")
    assert has_element?(view, "#ticket-comments [data-who=person]", "You")
    refute has_element?(view, "#ticket-comment-unsaved")

    assert {:ok, %{"comments" => [%{"text" => "\n-Follow up"}]}} =
             Ontic.Bw.show(:owner, path, id, links: false)
  end

  @tag spec: "ontic.web.shell.req.ticket_writes"
  test "two pages share a board sync and each offers Diagnose on failure", %{conn: conn} do
    {path, slug, []} = write_board([], WriteBw)
    {:ok, first, _html} = live(conn, "/tickets?board=#{slug}")
    {:ok, second, _html} = live(conn, "/tickets?board=#{slug}")

    render_click(element(first, "#sync-ticket-board"))
    assert_receive {:sync_started, ^path, sync}
    render_click(element(second, "#sync-ticket-board"))
    assert has_element?(first, "#sync-ticket-board[disabled]", "Syncing")
    assert has_element?(second, "#sync-ticket-board[disabled]", "Syncing")

    [{server, _}] = Registry.lookup(Ontic.Bw.BoardRegistry, path)

    assert eventually(
             fn ->
               match?(%{running: {:sync, _, [_, _]}}, :sys.get_state(server))
             end,
             2_000
           )

    send(sync, :finish_sync)

    for view <- [first, second] do
      render_async(view)
      assert has_element?(view, "#ticket-write-failure", "Could not sync the board.")

      assert %{error: "Could not reach remote", at: %DateTime{}, records: [{"board", ^path}]} =
               diagnose_failure(view, "#ticket-write-failure-diagnose")
    end

    refute_received {:sync_started, ^path, _}
  end

  defp diagnose_failure(view, selector) do
    [token] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(selector)
      |> LazyHTML.attribute("phx-value-failure")

    {:ok, failure} = OnticWeb.Live.Diagnose.verify(token)
    failure
  end

  defp write_board(titles, impl \\ Ontic.Bw.CLI) do
    path = Ontic.TestTmp.board!(Ontic.TestTmp.dir!("ticket-writes"), beadwork: false)
    assert {:ok, _} = Ontic.Bw.CLI.run(["-C", path, "init", "--prefix", "ticket"])
    put_env(Ontic.Bw, boards: [path], impl: impl, test_owner: self())

    ids =
      for title <- titles do
        assert {:ok, %{"id" => id}} =
                 Ontic.Bw.create(:owner, path, %{title: title}, links: false)

        id
      end

    assert :ok = Store.refresh_active()
    assert eventually(fn -> match?(%{state: :ready}, Store.board(path)) end, 2_000)
    {path, Store.board(path).slug, ids}
  end

  defp close_ticket(view, reason) do
    render_click(element(view, "#show-close-ticket"))
    view |> form("#ticket-lifecycle-close", lifecycle: %{reason: reason}) |> render_submit()
    render_async(view)
  end

  defp pick(view, selector) do
    render_click(element(view, selector))
    render_async(view)
  end

  defp await_ticket(path, id, key, value),
    do: assert(eventually(fn -> Store.get_summary(path, id)[key] == value end, 2_000))

  defp seed(slug, rows, opts \\ []),
    do: Store.put_for_test(%{path: "/bw3/" <> slug, domain: opts[:domain] || :personal}, rows)

  defp ticket(id, attrs \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "title" => "Review " <> id,
        "status" => "open",
        "updated_at" => "2026-12-07T10:00:00Z"
      },
      attrs
    )
  end

  defp count(view, selector),
    do: view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query(selector) |> Enum.count()
end
