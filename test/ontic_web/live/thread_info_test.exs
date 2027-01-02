defmodule OnticWeb.ThreadInfoTest do
  # The workbench's Tickets, Pull requests, Changes and About.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.thread_info"

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.{FleetStub, HostCatalog, Projects, Repo, TestEnv, TestTmp, Threads, ToolsHelpers}
  alias Ontic.Bw.{Opened, Store}
  alias Ontic.PrWatcher.Watch
  alias Ontic.Worktrees.Diff
  alias OnticWeb.ThreadLive.{Info, RemoteDiff, Thread}

  setup :register_and_log_in_owner

  setup do
    ToolsHelpers.clean_secrets(%{})
    ToolsHelpers.seed!()
    {:ok, work} = Projects.create(:owner, %{name: own("Harbor"), domain: :work})
    {:ok, _} = Projects.Lead.ensure(:owner, work)
    folder = TestTmp.dir!("info")
    bind = %{worktree: folder, worktree_state: :ready, worktree_branch: "slots"}

    {:ok, thread} =
      Threads.create(Projects.get(work.id, as: :owner), %{title: "Quay plan"},
        by: :owner,
        bind: bind
      )

    %{thread: thread, folder: folder}
  end

  # An older Ontic has the thread and its stream, and answers 404 to what it does not know.
  defp older(call),
    do: Plug.Conn.send_resp(call, if(call.request_path =~ ~r{/stream\z}, do: 503, else: 404), "")

  defp open!(conn, path) do
    {:ok, view, _html} = live(conn, path)
    view |> element("#workbench-toggle") |> render_click()
    view
  end

  defp wait_for(view, selector, text \\ nil),
    do: assert(eventually(fn -> has_element?(view, selector, text) end, 5_000), selector)

  defp busy!(c) do
    session =
      ToolsHelpers.session!(Thread.load(c.thread.id).agent, %{
        thread_id: c.thread.id,
        domain: :work,
        fill: %{"used" => 50_000, "window" => 200_000}
      })

    for {slug, domain, tickets} <- [
          {"quay", :work, [{"quay-1a", "closed"}, {"quay-2b", "open"}]},
          {"rose", :personal, [{"rose-3c", "open"}]}
        ] do
      board = %{path: Path.join(c.folder, slug), slug: slug, name: slug, domain: domain}

      rows =
        for {id, status} <- tickets do
          Repo.insert!(%Opened{session_id: session.id, ticket_id: id})
          at = "2026-12-08T10:00:00Z"
          %{"id" => id, "title" => "About " <> id, "status" => status, "updated_at" => at}
        end

      Store.put_for_test(board, rows)
    end

    session
  end

  defp watch!(thread, number, checks, title) do
    now = DateTime.utc_now()

    Repo.insert!(%Watch{
      repo_slug: "harbor/quay",
      pr_number: number,
      domain: :work,
      target_kind: :thread,
      target_ref: thread.id,
      checks_state: checks,
      details: %{"title" => title},
      last_succeeded_at: now,
      state_changed_at: now,
      next_check_at: DateTime.add(now, 1, :hour),
      expires_at: DateTime.add(now, 1, :day)
    })
  end

  test "a busy thread lists its tickets, pull requests, changes and facts", %{conn: conn} = c do
    busy!(c)

    watch!(c.thread, 38, :success, "Read the moon")
    watch!(c.thread, 41, :failure, "Slots follow the tide")

    files = [%{path: "lib/slots.ex", added: 70, deleted: 9}, %{path: "lib/moon.ex", added: 4}]
    TestEnv.put(Diff, impl: Diff.Stub, answers: %{c.folder => %{uncommitted: files}})

    view = open!(conn, "/chat/" <> c.thread.id)
    open = "#workbench-tickets a[href='/tickets/quay/quay-2b']"
    wait_for(view, open, "Open")
    assert has_element?(view, open <> " + a[href='/tickets/quay/quay-1a']", "Closed")
    wait_for(view, "#workbench-pulls button:first-of-type", "Checks failing")
    wait_for(view, "#workbench-changes button", "+74")
    assert has_element?(view, "#workbench-changes button", "−9")
    assert has_element?(view, "#workbench-context-toggle", "50k / 200k")
    refute has_element?(view, "#workbench-about", "Context")

    view |> element("#workbench-pulls button", "#41") |> render_click()
    assert render(view) =~ "Slots follow the tide"
    view |> element("#workbench-changes button") |> render_click()
    wait_for(view, "#diff-drawer")
  end

  @tag spec: "ontic.web.shell.req.pr_state_age"
  test "open pull requests come first, then the ended ones by their time, each with its age", c do
    ended = fn number, status, minutes ->
      at = DateTime.add(DateTime.utc_now(), -minutes, :minute)

      c.thread
      |> watch!(number, :success, "Work #{number}")
      |> Ecto.Changeset.change(status: status, state_changed_at: at)
      |> Repo.update!()
    end

    # The one that ended first was read last, as after a check of its own.
    ended.(25, :merged, 200)
    ended.(29, :merged, 6)
    ended.(30, :closed, 60)
    failed = watch!(c.thread, 41, :failure, "Slots follow the tide")

    view = open!(c.conn, "/chat/" <> c.thread.id)
    wait_for(view, "#workbench-pulls button:first-of-type", "Checks failing")
    refute has_element?(view, "#workbench-pulls button:first-of-type time")

    at = DateTime.utc_now() |> DateTime.add(-20, :minute) |> DateTime.to_iso8601()
    details = Map.put(failed.details, "times", %{"checks_failed" => at})
    failed |> Ecto.Changeset.change(details: details) |> Repo.update!()
    view = open!(c.conn, "/chat/" <> c.thread.id)
    wait_for(view, "#workbench-pulls button:first-of-type time", "20m")
    view |> element("#workbench-pulls-all") |> render_click()

    said =
      for button <-
            view
            |> render()
            |> LazyHTML.from_fragment()
            |> LazyHTML.query("#workbench-pulls button time") do
        [title] = LazyHTML.attribute(button, "title")
        button |> LazyHTML.query("[aria-hidden]") |> LazyHTML.text() |> then(&{&1, title})
      end

    assert [
             {"20m", "Checks failing for 20 minutes, since" <> _},
             {"6m", "Merged 6 minutes ago" <> _},
             {"1h", "Closed 1 hour" <> _},
             {"3h", _}
           ] = said
  end

  test "at rest a thread still opens the diff of its last session, and a watch names it", c do
    {:ok, thread} = Threads.create_standalone(%{title: "Tide table"}, by: :owner)
    folder = TestTmp.dir!("rest")
    File.mkdir_p!(Path.join(folder, ".git"))
    ended = %{thread_id: thread.id, cwd: folder, status: :ended, ended_at: DateTime.utc_now()}
    ToolsHelpers.session!(Thread.load(thread.id).agent, ended)
    watch!(thread, 38, :success, "Read the moon")
    files = [%{path: "tides.txt", added: 3}]
    TestEnv.put(Diff, impl: Diff.Stub, answers: %{folder => %{uncommitted: files}})

    view = open!(c.conn, "/chat/" <> thread.id)
    wait_for(view, "#workbench-changes button", "+3")
    view |> element("#workbench-changes button") |> render_click()
    wait_for(view, "#diff-drawer", "tides.txt")

    view |> element("#workbench-pulls button", "#38") |> render_click()
    wait_for(view, "[id*='-watchers-']", "Tide table")
    refute render(view) =~ "This thread is gone"
  end

  @tag spec: "ontic.usage.spend"
  @tag spec: "ontic.web.shell.req.pull_cost"
  test "a pull request has its price, and its details say it at the opening and now", c do
    watch!(c.thread, 41, :failure, "Slots follow the tide")
    worker = %{kind: :worker, ticket_ref: "quay-2b", domain: :work}
    worker = ToolsHelpers.session!(Thread.load(c.thread.id).agent, worker)
    now = DateTime.utc_now()
    ago = &DateTime.add(now, -&1, :hour)
    Ontic.Usage.Entries.add!(worker, %{"cost_usd" => 9.1}, ago.(3))
    :ok = Ontic.Usage.WorkLinks.opened!(worker.id, "harbor/quay", 41, ago.(2))
    Ontic.Usage.Entries.add!(worker, %{"cost_usd" => 5.2}, ago.(1))

    view = open!(c.conn, "/chat/" <> c.thread.id)
    wait_for(view, "#workbench-pulls button", ~r/#41\s+·\s+~\$14\s+API price/)
    refute has_element?(view, "#workbench-pulls button", "harbor/quay")
    view |> element("#workbench-pulls button", "#41") |> render_click()
    wait_for(view, "#inspector-ledger section", ~r/At open \$9.10 ·\s+Now \$14 API price/)
    line = "[data-copy='API price: $9.10 at open, $14 now']"
    assert has_element?(view, "#inspector-ledger button" <> line, "Copy cost line")
  end

  test "About ends with what the thread used, and a tap opens its Usage", c do
    session = busy!(c)
    view = open!(c.conn, "/chat/" <> c.thread.id)
    wait_for(view, "#workbench-about", "Began")
    refute has_element?(view, "#about-usage")

    Ontic.Usage.Entries.add!(session, %{"cost_usd" => 1284.4}, DateTime.utc_now())
    helper = %{kind: :helper, parent_session_id: session.id, domain: :work}
    ToolsHelpers.session!(Thread.load(c.thread.id).agent, helper)
    thread = Thread.load(c.thread.id)
    assert %{usd: 1284.4, with: :helpers} = told(c, thread, session, :work)["about"].usage
    assert told(c, thread, session, :personal)["about"].usage == nil

    view = open!(c.conn, "/chat/" <> c.thread.id)
    wait_for(view, "#about-usage", ~r/\$1,284\s+API price, with helpers/)
    view |> element("#about-usage") |> render_click()
    wait_for(view, "#inspector-tabs [data-value=usage][aria-checked=true]")

    long_ago = DateTime.add(DateTime.utc_now(), -40, :day)
    Repo.update!(Ecto.Changeset.change(Repo.reload!(c.thread), inserted_at: long_ago))
    Ontic.Usage.Entries.add!(session, %{"cost_usd" => 500.0}, long_ago)
    view = open!(c.conn, "/chat/" <> c.thread.id)
    wait_for(view, "#about-usage", ~r/\$1,284\s+API price this month, with helpers/)
  end

  test "a quiet thread has no empty section, and a shut workbench reads nothing",
       %{conn: conn} = c do
    TestEnv.put(Diff, impl: Diff.Stub, notify: self(), answers: %{c.folder => %{}})
    {:ok, view, _html} = live(conn, "/chat/" <> c.thread.id)
    refute_receive {:diff_stub, _call, _root}, 200
    view |> element("#workbench-toggle") |> render_click()
    assert_receive {:diff_stub, :list, _root}, 5_000
    wait_for(view, "#workbench-about", "Began")
    render_async(view)
    refute has_element?(view, "#workbench-tickets, #workbench-pulls, #workbench-changes")
  end

  test "a link that serves one domain hears of no ticket of the other one", c do
    session = busy!(c)
    thread = Thread.load(c.thread.id)
    ids = fn only -> for t <- told(c, thread, session, only)["tickets"], do: t.id end
    assert Enum.sort(ids.(nil)) == ~w(quay-1a quay-2b rose-3c)
    assert ids.(:work) == ~w(quay-2b quay-1a)

    watch!(c.thread, 41, :failure, "Slots follow the tide")
    assert [%{"title" => "Slots follow the tide"}] = told(c, thread, session, :work)["pulls"]
    assert told(c, thread, session, :personal)["pulls"] == []
  end

  test "nor of a folder that only a project of the other one has", c do
    {_out, 0} = System.cmd("git", ["init", "--quiet", "--initial-branch", "slots", c.folder])
    thread = Thread.load(c.thread.id)
    about = fn only -> told(c, thread, nil, only)["about"] end
    assert %{folder: "" <> _, branch: "slots"} = about.(:work)

    {:ok, garden} =
      Projects.create(:owner, %{name: own("Garden"), domain: :personal, workdir: c.folder})

    assert %{folder: nil, branch: nil, began: %DateTime{}} = about.(:work)
    assert {:error, _} = RemoteDiff.files_json(thread, %{}, :work)
    assert %{folder: "" <> _, branch: "slots"} = about.(nil)

    # The owner opened that project for such links.
    {:ok, _} = Projects.update_autonomy(:owner, garden, %{"linked_messages" => true})
    assert %{folder: "" <> _, branch: "slots"} = about.(:work)
  end

  test "About names the login under the model, and a link of the other domain never hears it",
       c do
    session = busy!(c)
    record = Repo.reload!(c.thread)
    login = {record.harness, record.profile}
    thread = Thread.load(c.thread.id)
    key = "thread:" <> c.thread.id
    assert thread.runs.domain == :work

    HostCatalog.put_for_test(%{
      accounts: %{login => %{signed_in?: true, name: "Harbor Office", at: DateTime.utc_now()}}
    })

    account = Ontic.Logins.name(login)
    assert account =~ "Harbor Office"

    said = %{profile: record.profile, account: account, domain: :work}
    hidden = %{profile: nil, account: nil, domain: nil}
    about = &Map.take(&1, Map.keys(said))

    assert about.(Info.read(key, thread, session, :all).about) == said
    assert about.(told(c, thread, session, nil)["about"]) == said
    assert about.(told(c, thread, session, :work)["about"]) == said
    assert about.(told(c, thread, session, :personal)["about"]) == hidden
    assert about.(told(c, thread, session, {:opened, :work})["about"]) == said
    assert about.(told(c, thread, session, {:opened, :personal})["about"]) == hidden

    view = open!(c.conn, "/chat/" <> c.thread.id)
    row = "#workbench-about dl > div:nth-child(2)"
    wait_for(view, row, "Login")
    tag = "[data-profile='#{record.profile}'][data-domain=work]"
    assert has_element?(view, row <> " " <> tag, "Harbor Office")
  end

  @tag spec: "ontic.web.threads.req.harness_select"
  test "a worker's header and a helper's model picker name the login, and About does for both",
       c do
    parent = busy!(c)
    agent = Thread.load(c.thread.id).agent
    runs = %{harness: :claude, model: "claude-opus-5-5", profile: "work", domain: :work}
    helper = %{kind: :helper, parent_session_id: parent.id, title: "Compare the rope offers"}
    helper = ToolsHelpers.session!(agent, Map.merge(runs, helper))
    ToolsHelpers.session!(agent, Map.merge(runs, %{kind: :worker, ticket_ref: "quay-5e"}))

    shown = [
      {helper.id, "#composer-model-picker-button"},
      {"quay-5e", "#thread-runs.o-keep-login"}
    ]

    for {slug, where} <- shown do
      view = open!(c.conn, "/chat/" <> slug)
      tag = "[data-profile=work][data-domain=work]"
      assert has_element?(view, where <> " " <> tag)
      wait_for(view, "#workbench-about " <> tag)
      assert has_element?(view, "#thread-runs") == (slug == "quay-5e")
    end
  end

  defp told(c, thread, session, only),
    do: Info.to_json("thread:" <> c.thread.id, thread, session, only)

  describe "a linked thread" do
    setup do
      # The stream of these threads never opens, and none of them waits for the next try.
      FleetStub.use_stub!(thread_backoff: [60_000])
      id = "0193a0a0-0000-7000-8000-000000000001"
      on = %{"presence" => "working", "open" => true, "harness" => "claude", "domain" => "work"}
      row = %{"key" => "thread:" <> id, "slug" => id, "name" => "Restore test"}
      %{snapshot: Map.put(FleetStub.snapshot(), "agents", [Map.merge(on, row)]), id: id}
    end

    test "has what its machine says", %{conn: conn, id: id} = c do
      ticket = %{"id" => "app-1", "title" => "Copy it", "status" => "open", "board" => "app"}
      bare = %{ticket | "id" => "app-2", "title" => "No state"} |> Map.delete("status")
      odd = %{"id" => 4}
      usage = %{"usd" => 4.5, "unpriced" => 0, "with" => "workers", "month?" => true}
      usage = Map.put(usage, "away", %{"workers" => 2, "helpers" => 0})
      about = %{"harness" => "claude", "model" => "Claude Opus", "branch" => "copy", "began" => 7}
      login = %{"profile" => "studio", "account" => "Annex Studio", "domain" => "work"}
      about = about |> Map.put("usage", usage) |> Map.merge(login)

      FleetStub.online!("annex", c.snapshot, fn call ->
        if call.request_path =~ ~r{/info\z},
          do: Req.Test.json(call, %{"tickets" => [ticket, bare, odd], "about" => about}),
          else: Plug.Conn.send_resp(call, 503, "")
      end)

      view = open!(conn, "/instances/annex/chat/" <> id)
      wait_for(view, "#workbench-tickets a", "Copy it")
      assert has_element?(view, "#workbench-tickets a > span + span", "Open")
      assert has_element?(view, "#workbench-tickets a", "No state")
      refute has_element?(view, "#workbench-tickets a[href$=app-2] > span + span")
      assert has_element?(view, "#workbench-about", "copy")
      refute has_element?(view, "#workbench-about", "Began")
      login = "#workbench-about [data-profile=studio][data-domain=work]"
      assert has_element?(view, login, "Annex Studio")
      wait_for(view, "#about-usage", ~r/\$4.50\s+API price this month, with workers/)
      assert has_element?(view, "#about-usage[title='Without 2 workers on other machines.']")
      refute has_element?(view, "#workbench-changes")
      refute has_element?(view, "#workbench-away")
    end

    test "says it before the first page of the thread came", %{conn: conn, id: id} = c do
      pull = %{
        "id" => "pw-1",
        "repo_slug" => "harbor/quay",
        "pr_number" => 7,
        "domain" => "work",
        "status" => "active",
        "target_kind" => "thread",
        "target_ref" => id
      }

      FleetStub.online!("annex", Map.put(c.snapshot, "pr_watches", [pull]), fn call ->
        if call.request_path =~ ~r{/info\z},
          do: Req.Test.json(call, %{"about" => %{"branch" => "copy"}}),
          else: Plug.Conn.send_resp(call, 503, "")
      end)

      # Whom that pull request wakes comes with the page, so none is this thread's yet.
      view = open!(conn, "/instances/annex/chat/" <> id)
      wait_for(view, "#workbench-about", "copy")
      # Its Ontic is older and names no login.
      refute has_element?(view, "#workbench-about", "Login")
      refute has_element?(view, "#workbench-pulls")
    end

    @tag spec: "ontic.usage.pulls"
    test "has the price that its machine says, also in the details", %{conn: conn, id: id} = c do
      pull = %{
        "id" => "pw-1",
        "repo_slug" => "harbor/quay",
        "pr_number" => 7,
        "domain" => "work",
        "status" => "active",
        "target_kind" => "thread",
        "target_ref" => id
      }

      price = %{"repo" => "harbor/quay", "number" => 7, "usd" => 31.2, "away" => 1}

      FleetStub.online!("annex", Map.put(c.snapshot, "pr_watches", [pull]), fn call ->
        if call.request_path =~ ~r{/pull_usage\z} do
          assert Plug.Conn.fetch_query_params(call).params == %{"pulls" => "harbor/quay#7"}
          Req.Test.json(call, %{"usage" => [price, %{"repo" => 4}]})
        else
          Plug.Conn.send_resp(call, 503, "")
        end
      end)

      assert [group] = OnticWeb.PrWatchView.linked("annex", :all)
      assert %{usd: 31.2, opened: nil, away: 1} = OnticWeb.PullPrices.read([group])[group.id]
      {:ok, view, _html} = live(conn, "/prs")
      wait_for(view, "[data-check-strip]")
      view |> element("[data-check-strip]") |> render_click()
      wait_for(view, "[id^=pr-details-] section", ~r/Now\s+\$31\s+API price/)
      refute has_element?(view, "[id^=pr-details-] section", "At open")

      assert has_element?(
               view,
               "[id^=pr-details-] section",
               "Without 1 helper on another machine."
             )
    end

    test "that goes out of reach keeps what stood there, and alarms nobody",
         %{conn: conn, id: id} = c do
      figures = Map.put(Ontic.Ops.HostTelemetry.unknown(), :cpu, 0.99)
      load = Ontic.Ops.HostLoad.to_json(Ontic.Ops.HostLoad.snapshot({34.0, 14.2, 9.6}, 10))

      told = %{
        "telemetry" => Ontic.Ops.HostTelemetry.to_json(figures),
        "host_load" => load
      }

      ticket = %{"id" => "app-1", "title" => "Copy it", "status" => "open", "board" => "app"}

      FleetStub.online!("annex", Map.merge(c.snapshot, told), fn call ->
        if call.request_path =~ ~r{/info\z},
          do: Req.Test.json(call, %{"tickets" => [ticket]}),
          else: Plug.Conn.send_resp(call, 503, "")
      end)

      view = open!(conn, "/instances/annex/chat/" <> id)
      wait_for(view, "#workbench-tickets a", "Copy it")
      wait_for(view, "#thread-meters [data-pressure=stuck]", "Waits for the CPU")

      Ontic.Fleet.Store.update("annex", &%{&1 | status: :offline})
      message = {:fleet_changed, "annex", :status}
      Phoenix.PubSub.broadcast(Ontic.PubSub, Ontic.Fleet.Peer.topic(), message)

      wait_for(view, "#workbench-away", "Last heard")
      assert has_element?(view, "#workbench-tickets a", "Copy it")
      assert has_element?(view, "#thread-meters", "99%")
      assert has_element?(view, "#thread-meters [data-pressure=quiet]", "Offline")
      refute has_element?(view, "#thread-meters", "Waits for")
    end

    test "on an older Ontic has fewer sections and no zero", %{conn: conn, id: id} = c do
      FleetStub.online!("annex", c.snapshot, &older/1)
      view = open!(conn, "/instances/annex/chat/" <> id)
      wait_for(view, "#thread-workbench[data-state=open]")
      render_async(view)
      refute has_element?(view, "#workbench-tickets, #workbench-changes, #workbench-about")
    end
  end
end
