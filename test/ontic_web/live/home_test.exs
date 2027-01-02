Code.require_file("../../ontic/attention/attention_helper.exs", __DIR__)
Code.require_file("../../ontic/backfill/backfill_helper.exs", __DIR__)

defmodule OnticWeb.HomeTest do
  # Home at / on the fakes: bw from Ontic.AttentionFakes, mcpd and Slack
  # through the goldens' stub, sessions on the fake harness. async: false:
  # the bw implementation, mcpd's poller, home's store and the fake harness
  # are global.
  # async: false -- drives the global Mcpd.Poller, Attention.Store, and Bw.Store singletons
  use OnticWeb.ConnCase, async: false

  @moduletag :web_pages

  import Ecto.Query
  import Phoenix.LiveViewTest
  import Ontic.AttentionFakes
  import Ontic.RuntimeCase, only: [eventually: 2, env_pm!: 0]
  import Ontic.ToolsHelpers, only: [seed!: 0, session!: 2, ctx: 1, use_secrets: 1, put_env: 2]

  alias Ontic.{
    Attention,
    FakeHarness,
    Ledger,
    Ontology,
    Pending,
    Repo,
    Runtime,
    ScratchMcpd,
    Tools
  }

  alias Ontic.Attention.{Ack, Row}
  alias Ontic.Holds.{Draft, Hold, Sender}
  alias Ontic.Ontology.Fact
  alias Ontic.Pending.Item
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Workers.{Commitment, Promise}
  alias OnticWeb.{ObjectComponents, ThreadLive}
  alias OnticWeb.ThreadLive.{Home, Thread}

  @prod hd(
          for c <- ScratchMcpd.golden!("cards_list")["response"]["body"]["cards"],
              c["risk"] == "high",
              do: c
        )

  defmodule UnsyncedBw do
    @behaviour Ontic.Bw

    @impl Ontic.Bw
    defdelegate run(args), to: Ontic.AttentionFakes.Bw

    @impl Ontic.Bw
    def url(_board, _id), do: :bare
  end

  setup :register_and_log_in_owner

  setup do
    use_secrets(impl: Ontic.ToolsHelpers)
    seeded = seed!()
    fake = FakeHarness.setup()
    fresh_store!()

    # The seeds open the triage handover's steps; these tests start from
    # an empty queue.
    for item <- Pending.list_open(DateTime.utc_now()),
        do: {:ok, _} = Pending.settle(:owner, item.id)

    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(Ontic.Runtime.SessionSupervisor),
          do: DynamicSupervisor.terminate_child(Ontic.Runtime.SessionSupervisor, pid)
    end)

    {:ok, s: seeded, log: fake.log}
  end

  @tag spec: "ontic.web.threads.req.approval_object"
  @tag spec: "ontic.helpers.soft_limit"
  test "a helper request offers all four choices in Home and the thread", %{conn: conn, s: s} do
    mcpd!(fn -> [] end)
    assert {:ok, _} = Ontic.Settings.put_limits(:owner, %{"helper_cap" => 1}, 0)
    {:ok, pm} = Runtime.start_session(s.pm, kind: :chat)
    session = Repo.get!(Session, pm)

    assert {:ok, %{hold: ref}} =
             Ontic.Holds.open_limit(
               session,
               "helpers.council",
               %{
                 "setting" => "helper_cap",
                 "label" => "helpers",
                 "running" => 0,
                 "needed" => 2,
                 "limit" => 1
               },
               "council-limit-digest"
             )

    view = home(conn) |> open_row("ask-" <> ref)
    {:ok, thread, _} = live(conn, ~p"/chat/triage-pm")
    open_item(thread, "#ask-#{ref}")

    for {page, prefix} <- [{view, "object-"}, {thread, "wb-"}] do
      object = "##{prefix}ask-#{ref}"
      assert has_element?(page, object <> "-deny", "Deny")
      assert has_element?(page, object <> "-allow-once", "Allow once")
      assert has_element?(page, object <> "-allow-session", "Allow for this session")
      assert has_element?(page, object <> "-raise-limit", "Raise to 2 permanently")
    end

    view |> element("#object-ask-#{ref}-raise-limit") |> render_click()
    assert Ontic.Helpers.cap() == 2
    assert Ontic.Holds.get(ref).status == :approved
  end

  ## Helpers

  defp home(conn) do
    {:ok, view, _html} = live(conn, ~p"/")
    render_async(view)
    view
  end

  @tag spec: "ontic.agents.first_tap"
  test "Restore brings Run free back on the first tap", %{conn: conn} do
    alias Ontic.NativeRestore
    mcpd!(fn -> [] end)
    item = NativeRestore.change!()
    id = Row.dom_id(["item", item.id])
    object = "#object-" <> id
    view = home(conn) |> open_row(id)

    view |> element(object <> "-restore") |> render_click()
    assert %{n: 3, harness: :codex, permission: :run_free} = NativeRestore.current()
    assert Pending.get(item.id).status == :settled
  end

  defp row(kind), do: Enum.find(Attention.state().rows, &(&1.kind == kind))
  defp flag, do: hd(Attention.state().flagged)

  # A folded Waiting on you row opens its object in its own place.
  defp open_row(view, id) do
    if has_element?(view, "#waiting-row-#{id}[data-open=false]"),
      do: view |> element("#waiting-row-#{id}-open") |> render_click()

    view
  end

  # An open row's object folds back into its index row from its title.
  defp fold_row(view, id) do
    view |> element("#waiting-row-#{id}[data-open=true] [data-row-toggle]") |> render_click()
    view
  end

  # The words an element shows, without its ids and attributes.
  defp visible(view, selector),
    do: view |> element(selector) |> render() |> LazyHTML.from_fragment() |> LazyHTML.text()

  defp board, do: Path.join(Ontic.TestTmp.dir!("boards"), "triage")

  defp item!(kind, summary, refs, opts \\ []) do
    {:ok, {_change, item}} =
      Ledger.transact({:system, :test}, "Raised #{kind}", fn _change ->
        {:ok,
         Repo.insert!(%Item{
           kind: kind,
           summary: summary,
           refs: refs,
           project_id: Keyword.get(opts, :project_id),
           inserted_at: Keyword.get(opts, :at, DateTime.utc_now())
         })}
      end)

    item
  end

  defp fact!(s, value, review) do
    {:ok, node} =
      Ontology.create_node(:owner, %{
        kind: :person,
        name: "Zuri #{value}",
        project_id: s.triage.id
      })

    {:ok, %{fact: fact}} =
      Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: "note",
        value: value,
        project_id: s.triage.id
      })

    {:ok, {_, fact}} =
      Ledger.transact(:owner, "Set the review for the test", fn _ ->
        {:ok, fact |> Ecto.Changeset.change(review: review) |> Repo.update!()}
      end)

    fact
  end

  defp review(fact), do: Repo.get!(Fact, fact.id).review

  defp draft!(session, cites) do
    {:ok, %{hold: ref}} =
      Tools.call(ctx(session), "outbox.draft", %{
        "kind" => "slack_reply",
        "to" => "C0CASETRIAGE",
        "thread_ts" => "1764838800.000100",
        "to_label" => "the #support-triage thread",
        "body" => "Zuri, the poller fix ships Thursday.",
        "cites" => cites
      })

    Repo.get_by!(Hold, ref: ref)
  end

  defp set!(hold, fields) do
    {:ok, _} =
      Ledger.transact(:owner, "Set for the test", fn _ ->
        {:ok, Repo.update_all(from(h in Hold, where: h.id == ^hold.id), set: fields)}
      end)

    Repo.get!(Hold, hold.id)
  end

  defp card(id, opts) do
    Map.merge(
      %{
        "id" => id,
        "client" => "claude",
        "hold" => nil,
        "risk" => "normal",
        "title" => "Write to the annex db",
        "mount" => "sql-mcp",
        "tool" => "query",
        "digest" => "sha256:" <> String.duplicate("dd44", 16),
        "submitted_at" => "2026-12-04T09:00:00.000000Z"
      },
      Map.new(opts, fn {k, v} -> {to_string(k), v} end)
    )
  end

  # mcpd lists the cards until a decide names one, which leaves the list.
  defp cards!(cards, handlers \\ %{}) do
    {:ok, list} = Agent.start_link(fn -> cards end)

    decide = fn body ->
      Agent.update(list, fn cards ->
        Enum.reject(
          cards,
          &(&1["id"] == body["card"] or (&1["hold"] != nil and &1["hold"] == body["hold"]))
        )
      end)

      ScratchMcpd.decide_golden(body)
    end

    mcpd!(
      fn -> [] end,
      Map.merge(
        %{
          cards: fn -> %{"cards" => Agent.get(list, & &1), "draining" => false} end,
          decide: decide
        },
        handlers
      )
    )
  end

  defp usage!(rows) do
    file = Path.join(Ontic.TestTmp.dir!("agent-usage"), "out.json")

    File.write!(
      file,
      Jason.encode!(
        for {tool, profile, used} <- rows,
            do: %{
              "tool" => tool,
              "profile" => profile,
              "window" => "7d",
              "used_percent" => used,
              "state" => "ok"
            }
      )
    )

    bin = Path.expand("../../support/bin", __DIR__)

    put_env(Ontic.Usage,
      env: [{"PATH", bin <> ":" <> System.get_env("PATH", "")}, {"FAKE_AGENT_USAGE_OUT", file}]
    )
  end

  defp wait(fun), do: assert(eventually(fun, 5_000))

  # The page's own title; the root layout adds " · Ontic" (shell_test).
  defp title(view), do: view |> page_title() |> String.replace_suffix(" · Ontic", "")

  # The fake's starts and prompts for one agent's sessions.
  defp starts(log, agent),
    do:
      Enum.filter(
        FakeHarness.starts(log),
        &(Repo.get!(Session, &1["session"]).agent_id == agent.id)
      )

  defp prompts(log, agent),
    do:
      Enum.filter(
        FakeHarness.prompts(log),
        &(Repo.get!(Session, &1["session"]).agent_id == agent.id)
      )

  ## The index and one tap

  @tag spec: "ontic.web.shell.req.home_hero"
  @tag spec: "ontic.attention.index_primary_actions"
  @tag spec: "ontic.web.shell.req.one_orange"
  @tag spec: "ontic.web.shell.req.lamps"
  @tag spec: "ontic.web.shell.req.meaning_first"
  @tag spec: "ontic.attention.scn.index_buttons"
  @tag spec: "ontic.attention.scn.one_tap_from_index"
  @tag spec: "ontic.attention.morning_one_tap"
  @tag spec: "ontic.attention.title_count"
  @tag spec: "ontic.attention.scn.title_counts_rows"
  @tag spec: "ontic.web.shell.req.plain_copy"
  test "the hero reads the count in turn ink over the one index, where each item shows once",
       %{conn: conn} do
    item!(:report, "Triage PM: filed bw-5t1 for 429 retries", %{
      "fact_ids" => [Ecto.UUID.generate()]
    })

    item!(:report, "The disk at /data is almost full.", %{"about" => "low_disk"})

    Attention.refresh()
    view = home(conn)
    %{count: n, rows: rows} = Attention.state()

    assert has_element?(view, "#home-lead.text-large.font-bold", "#{n} things need you.")
    assert has_element?(view, "#home-lead #home-count.text-turn-ink", "#{n}")
    assert has_element?(view, "#home-lead + #waiting-on-you")

    # No list of objects follows the index: an open item's object stands
    # in its own row, a folded one has none, and none shows twice.
    doc = view |> render() |> LazyHTML.from_fragment()
    refute has_element?(view, ~s([id^="objects-"]))
    assert Enum.any?(rows, &has_element?(view, "#waiting-row-#{&1.id}[data-open=true]"))
    assert Enum.any?(rows, &has_element?(view, "#waiting-row-#{&1.id}[data-open=false]"))

    for row <- rows do
      objects = doc |> LazyHTML.query(~s([id="object-#{row.id}"])) |> Enum.count()

      in_row =
        doc |> LazyHTML.query(~s(#waiting-row-#{row.id} [id="object-#{row.id}"])) |> Enum.count()

      assert objects == in_row and objects <= 1
    end
  end

  @tag spec: "ontic.attention.scn.all_clear"
  @tag spec: "ontic.web.shell.req.waiting_count"
  @tag spec: "ontic.web.shell.req.document_title"
  @tag spec: "ontic.web.shell.scn.one_count_everywhere"
  @tag spec: "ontic.web.shell.scn.page_titles"
  test "each index row's own button settles it in one tap, and every page counts down to All clear",
       %{conn: conn, s: s} do
    triage = board()
    fake_bw!(%{triage => [ticket("bw-2x8", "breaker thresholds", ["needs-owner"])]})
    cards!([card("ap_dbmcp", [])])
    fact = fact!(s, "ships Thursday", :unreviewed)
    item!(:report, "Triage PM: filed bw-5t1 for 429 retries", %{"fact_ids" => [fact.id]})
    Attention.refresh()

    view = home(conn)
    {:ok, look, _html} = live(conn, ~p"/look")

    # The labeled ticket counts on no page.
    # LiveViewTest reads the disconnected title until the first pushed diff.
    assert :sys.get_state(view.pid).socket.assigns.page_title == "(2) Home"
    assert :sys.get_state(look.pid).socket.assigns.page_title == "(2) Look and themes"
    assert has_element?(view, "#nav-home-count", "2")
    assert has_element?(look, "#tab-threads-count", "2")

    card_row = row(:card).id
    report_row = row(:report).id

    assert has_element?(view, "#waiting-row-#{card_row}-approve", "Approve")
    assert has_element?(view, "#waiting-row-#{report_row}-thumbs")

    view |> element("#waiting-row-#{card_row}-approve") |> render_click()

    assert_receive {:mcpd, :ontic,
                    %{
                      path: "/ontic/cards/decide",
                      body: %{"card" => "ap_dbmcp", "decision" => "approve"}
                    }}

    view |> element("#waiting-row-#{report_row}-thumbs") |> render_click()
    assert review(fact) == :confirmed

    # The ticket stays in sight while nothing else waits.
    assert has_element?(view, "#waiting-flagged-count", "1")
    assert has_element?(view, "#home-lamp", "All clear")
    assert has_element?(view, "#home-line", "Nothing waits on you.")
    assert title(view) == "Home"
    refute has_element?(view, "#nav-home-count")
    wait(fn -> title(look) == "Look and themes" end)
    refute has_element?(look, "#tab-threads-count")
  end

  @tag spec: "ontic.attention.index_primary_actions"
  @tag spec: "ontic.attention.scn.every_row_tap"
  @tag spec: "ontic.handover.item_opens_row"
  test "every index row's title does something: handover rows open the Handover tab, the rest open in place",
       %{conn: conn, s: s} do
    mcpd!(fn -> [conversation("C0CASETRIAGE", "channel", "1765000100.000200")] end)

    step =
      item!(:handover_step, "Write your 10 questions for Support triage.", %{},
        project_id: s.triage.id
      )

    grade = item!(:grade_run, "Grade the acceptance run", %{}, project_id: s.triage.id)

    item!(:report, "Triage PM: filed bw-5t1 for 429 retries", %{
      "fact_ids" => [Ecto.UUID.generate()]
    })

    Attention.refresh()

    # A navigate link ends the page it was tapped on, so each gets its own.
    for item <- [step, grade] do
      id = Row.dom_id(["item", item.id])

      assert {:error, {:live_redirect, %{to: to}}} =
               conn |> home() |> element("#waiting-row-#{id}-open") |> render_click()

      assert to == ObjectComponents.handover_href(item, s.triage.slug)
    end

    view = home(conn)

    # A handover row's title is its way to the tab; it never opens here.
    for item <- [step, grade] do
      id = Row.dom_id(["item", item.id])
      assert has_element?(view, "#waiting-row-#{id}-open[href]")
      refute has_element?(view, "#object-#{id}")
    end

    # The reveal rides the patch that opens the object in its row, so the
    # page scrolls to it open.
    id = row(:report).id
    refute has_element?(view, "#object-#{id}")
    view |> element("#waiting-row-#{id}-open") |> render_click()
    assert has_element?(view, "#waiting-row-#{id}[data-open=true] #object-#{id}")
    assert_push_event(view, "att_reveal", %{id: "object-" <> ^id})

    refute has_element?(view, "#home-lamp[phx-click]")
  end

  @tag spec: "ontic.attention.local_greeting"
  test "the lead line greets by the hour in the reader's zone, and not at all without one" do
    # 16:03 in New York, 21:03 in London and 06:03 the next day in Tokyo.
    utc = ~U[2026-12-15 21:03:00Z]
    refute Home.greeting(utc)

    for {sent, word} <- [
          {%{"browser_zone" => "America/New_York"}, "Afternoon"},
          {%{"browser_zone" => "Europe/London"}, "Evening"},
          {%{"browser_zone" => "Asia/Tokyo"}, "Morning"},
          # The zone they picked goes before the browser's.
          {%{"zone" => "Asia/Tokyo", "browser_zone" => "Europe/London"}, "Morning"}
        ] do
      Ontic.Stamp.configure(sent)
      assert Home.greeting(utc) == word
    end

    # The same instant written at UTC+05:00 greets the same.
    wall = utc |> DateTime.add(5, :hour) |> DateTime.to_naive()

    %DateTime{} = shifted = DateTime.from_naive!(wall, "Etc/UTC")
    plus_five = %{shifted | time_zone: "Etc/GMT-5", zone_abbr: "+05", utc_offset: 5 * 3600}

    assert DateTime.compare(plus_five, utc) == :eq
    assert Home.greeting(plus_five) == "Morning"
  end

  ## bw

  @tag spec: "ontic.tools.bw_configured_boards"
  test "Home offers both board domains and Add as work lets the PM retry", %{conn: conn, s: s} do
    path = Ontic.TestTmp.board!(board())
    fake_bw!(%{path => [ticket("bw-2x8", "Review launch dates", ["needs-owner"])]}, listed: [])
    caller = ctx(session!(s.pm, %{}))

    assert {:error, {:unlisted_board, ^path}} =
             Ontic.Bw.list(caller.actor, path, %{scope: caller.scope})

    view = home(conn)
    object = "#object-" <> row(:proposal).id
    assert has_element?(view, object <> ~s(-add-work [data-domain="work"].text-domain-work))

    assert has_element?(
             view,
             object <> ~s(-add-personal [data-domain="personal"].text-domain-personal)
           )

    assert has_element?(view, object <> ~s(-requested-domain[data-domain="work"]))
    view |> element(object <> "-add-work") |> render_click()
    refute has_element?(view, object <> "-add-work")

    assert Ontic.Bw.Boards.domain(path) == :work

    assert {:ok, [%{"id" => "bw-2x8"}]} =
             Ontic.Bw.list(caller.actor, path, %{scope: caller.scope})
  end

  @tag spec: "ontic.attention.proposal_object"
  @tag spec: "ontic.tools.bw_configured_boards"
  test "Skip puts a proposed board away, and only another agent asks for it again",
       %{conn: conn, s: s} do
    path = Ontic.TestTmp.board!(board())
    fake_bw!(%{path => []}, listed: [])
    mcpd!(fn -> [] end)
    caller = ctx(session!(s.pm, %{}))
    list = &Ontic.Bw.list(&1.actor, path, %{scope: &1.scope})
    asked = fn -> Attention.state().rows |> Enum.filter(&(&1.kind == :proposal)) |> length() end

    assert {:error, {:unlisted_board, ^path}} = list.(caller)
    view = home(conn)
    object = "#object-" <> row(:proposal).id
    view |> element(object <> "-skip") |> render_click()
    refute has_element?(view, object)
    assert has_element?(view, "#att-toast-text", "Skipped.")
    refute Ontic.Bw.listed?(path)

    # The same agent reads it again: refused as before, and no new card.
    assert {:error, {:unlisted_board, ^path}} = list.(caller)
    assert asked.() == 0

    # Undo brings the one card back, and a later Skip still holds.
    view |> element("#att-toast-undo") |> render_click()
    assert asked.() == 1
    view |> element(object <> "-skip") |> render_click()

    %{agent: other} = env_pm!()
    other = ctx(session!(other, %{}))
    assert {:error, _} = Ontic.Bw.list(other.actor, path, %{scope: :all})
    assert asked.() == 1
  end

  ## Failed routines

  defp failed_run!(schedule, at) do
    Repo.insert!(%Ontic.Schedules.Run{
      schedule_id: schedule.id,
      scheduled_for: at,
      trigger: :scheduled,
      status: :failed,
      message_id: "run-#{System.unique_integer([:positive])}",
      started_at: at,
      finished_at: at,
      error: "Profile rate limited"
    })
  end

  defp failed_routine!(agent) do
    {:ok, schedule} =
      Ontic.Schedules.create(%{
        "name" => "Morning sweep",
        "prompt" => "Check the queue",
        "agent_id" => agent.id,
        "cron" => "0 9 * * *"
      })

    failed_run!(schedule, DateTime.utc_now())
    schedule
  end

  @tag spec: "ontic.attention.failed_routine_dismiss"
  test "Dismiss clears a failed routine until its next run fails", %{conn: conn, s: s} do
    mcpd!(fn -> [] end)
    schedule = failed_routine!(s.pm)
    view = home(conn)
    row = row(:failed_routine)
    open_row(view, row.id)
    view |> element("#object-#{row.id}-dismiss") |> render_click()

    refute has_element?(view, "#waiting-row-" <> row.id)
    assert has_element?(view, "#home-lamp", "All clear")
    assert row(:failed_routine) == nil

    failed_run!(schedule, DateTime.add(DateTime.utc_now(), 60))
    assert row(:failed_routine)
  end

  @tag spec: "ontic.attention.every_card_clears"
  test "Stop watching clears a pull request watch that ran into an error or paused", %{conn: conn} do
    mcpd!(fn -> [] end)
    %{agent: agent} = env_pm!()

    for {status, number} <- [errored: 7, paused: 8] do
      watch =
        Repo.insert!(%Ontic.PrWatcher.Watch{
          target_kind: :agent,
          target_ref: agent.slug,
          repo_slug: "acme/pay",
          pr_number: number,
          domain: :work,
          status: status,
          expires_at: DateTime.add(DateTime.utc_now(), 3600),
          error: "GitHub refused this account access to the PR."
        })

      assert [row] = Attention.state().notes
      view = home(conn)
      view |> element("#waiting-notes #object-#{row.id}-stop") |> render_click()
      assert Repo.reload!(watch).status == :stopped
      assert Attention.state().notes == []
    end
  end

  @tag spec: "ontic.web.shell.req.quick_act"
  test "the dialog behind Home's count clears a failed routine, a proposal and a quota turn",
       %{conn: conn, s: s} do
    mcpd!(fn -> [] end)
    failed_routine!(s.pm)

    {:ok, _} =
      Ontology.propose_kind(ctx(session!(s.pm, %{})).actor, %{
        key: "customer_org",
        label: "Customer org",
        family: :people
      })

    %{agent: env} = env_pm!()

    session!(env, %{status: :ended, end_reason: :quota, ended_at: DateTime.utc_now()})

    buttons = %{failed_routine: "dismiss", proposal: "skip", quota: "mark"}
    ids = Map.new(buttons, fn {kind, button} -> {row(kind).id, button} end)
    {:ok, view, _html} = live(conn, ~p"/settings")
    view |> element("#act-nav-home") |> render_click()
    assert has_element?(view, "#shell-quick-act-place", "1 of 3")

    for _ <- 1..3 do
      render_async(view)
      {id, button} = Enum.find(ids, fn {id, _} -> has_element?(view, "#act-object-" <> id) end)
      view |> element("#act-object-#{id}-#{button}") |> render_click()
      refute has_element?(view, "#act-object-" <> id)
    end

    refute has_element?(view, "#shell-quick-act-sheet")
    assert Attention.state().count == 0
  end

  @tag spec: "ontic.attention.flagged_list"
  test "a ticket of a project that another machine leads cannot ask its agent", %{
    conn: conn
  } do
    config = Ontic.TestTmp.dir!("fleet-config")
    put_env(Ontic.Paths, Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :config, config))
    Ontic.FleetStub.write_key!("cedar", "a-key-for-tests")
    triage = board()

    fake_bw!(%{triage => [ticket("bw-2x8", "breaker thresholds", ["needs-owner"])]},
      listed: [{triage, :work}]
    )

    mcpd!(fn -> [] end)
    project = Ontic.Projects.get_by_slug("triage", as: :owner)
    assert project.lead_agent_id
    {:ok, _} = Ontic.Projects.update(:owner, project, %{workdir: triage})
    project = Ontic.Projects.get_by_slug("triage", as: :owner)
    Attention.refresh()
    assert flag().data.ask?
    pin = %{"number" => 1, "machine" => "cedar", "at" => "2026-12-20T10:00:00Z"}
    {:ok, _project} = Ontic.Projects.LeadPin.learn(project, pin, "cedar")

    Attention.refresh()
    view = home(conn)
    row = "#flagged-" <> flag().id
    assert has_element?(view, row <> "-remove_flag", "Take my label off")
    refute has_element?(view, row <> "-ask_question")
    assert {:error, :no_pm} = Attention.ask_question(flag())
  end

  @tag spec: "ontic.attention.flagged_list"
  @tag spec: "ontic.attention.scn.flagged_asks_once"
  @tag spec: "ontic.attention.scn.unread_slack_stays_in_slack"
  test "a labeled ticket stands in the quiet list and counts nowhere, and its question is asked for once",
       %{conn: conn, log: log} do
    triage = board()

    flagged =
      ticket("bw-2x8", "breaker thresholds", ["needs-owner"])
      |> Map.put("comments", [
        %{"text" => "Decision request: Is **5%** right?", "timestamp" => "2026-12-04T09:00:00Z"}
      ])

    fake_bw!(%{triage => [flagged]}, listed: [{triage, :work}])

    mcpd!(fn ->
      [
        conversation("D0ZURI", "im", "1765184500.000100", text: "can you look at the poller"),
        conversation("C0CASE", "channel", "1765184400.000200")
      ]
    end)

    Attention.refresh()
    view = home(conn)
    row = "#flagged-" <> flag().id

    # Two unread conversations and one ticket: nothing they can answer here.
    assert %{rows: [], count: 0} = Attention.state()
    assert has_element?(view, "#home-lamp", "All clear")
    refute has_element?(view, "#nav-home-count")
    refute has_element?(view, "#home-lead")
    refute has_element?(view, "[id^='waiting-row-']")

    assert has_element?(view, "#waiting-flagged summary", ~r/1\s+ticket\s+has a question for you/)
    assert has_element?(view, "#waiting-flagged-count", "1")
    assert has_element?(view, row, "breaker thresholds")
    assert has_element?(view, row, "bw-2x8")
    assert has_element?(view, row, "Is 5% right?")
    assert has_element?(view, row <> "-open[href$='/bw-2x8']", "Open ticket")
    refute has_element?(view, row, "Mark handled")

    view |> element(row <> "-ask_question", "Ask its agent what it needs") |> render_click()
    render_async(view)

    pm = Ontic.Agents.get("triage-pm")
    wait(fn -> prompts(log, pm) != [] end)
    [prompt] = prompts(log, pm)
    assert prompt["text"] =~ "Ticket bw-2x8 on the board #{triage} is flagged"
    assert prompt["text"] =~ "decisions.ask"
    assert prompt["text"] =~ "defer it with bw.update"
    refute prompt["text"] =~ "breaker thresholds"
    refute_received {:mcpd, :tools_call, _call}

    # It stays in the list, says so, and no tap asks again, from an old page either.
    assert has_element?(view, row <> "-asked", "You asked its agent")
    refute has_element?(view, row <> "-ask_question")
    before = put_in(flag().data.asked_at, nil)
    assert {:ok, _pm} = Attention.ask_question(before)
    assert {:error, :asked} = Attention.ask_question(flag())
    assert length(prompts(log, pm)) == 1

    # Flagged again, it can be asked about again.
    put_tickets(triage, [ticket("bw-2x8", "breaker thresholds", ["needs-owner"])])
    history!(triage, "bw-2x8", "label bw-2x8 +needs-owner", "2026-12-05T09:20:00Z")
    Attention.refresh()
    assert flag().data.asked_at == nil

    assert has_element?(
             home(conn),
             "#waiting-flagged summary",
             ~r/ticket\s+has your label but no question/
           )
  end

  @tag spec: "ontic.attention.flagged_list"
  @tag spec: "ontic.attention.scn.flag_removed"
  test "Take my label off takes it off the ticket, with Undo, and a refusal keeps it in the list",
       %{conn: conn} do
    triage = board()
    labels = ["bug", "needs-owner"]

    fake_bw!(%{triage => [ticket("bw-2x8", "breaker thresholds", labels)]},
      listed: [{triage, :work}]
    )

    mcpd!(fn -> [] end)
    Attention.refresh()
    view = home(conn)
    remove = "#flagged-" <> flag().id <> "-remove_flag"
    on_board = fn -> hd(Agent.get(Ontic.AttentionFakes.Bw, & &1.boards)[triage])["labels"] end

    Agent.update(Ontic.AttentionFakes.Bw, &Map.put(&1, :refuse_label, "The board is locked."))
    view |> element(remove) |> render_click()
    assert render_async(view) =~ "The board is locked."
    assert has_element?(view, remove <> ":not([disabled])")
    assert Repo.all(Ack) == []

    Agent.update(Ontic.AttentionFakes.Bw, &Map.delete(&1, :refuse_label))
    view |> element(remove) |> render_click()
    render_async(view)
    assert on_board.() == ["bug"]
    refute has_element?(view, "#waiting-flagged")
    assert Attention.refresh().flagged == []

    render_click(view, "att_undo", %{"change" => "flag:" <> triage <> "#bw-2x8"})
    assert on_board.() == labels
    assert [%Row{kind: :bw}] = Attention.refresh().flagged
  end

  @tag spec: "ontic.attention.flagged_list"
  test "a linked machine asks, takes a flag off, and with an older release still marks it handled" do
    triage = board()
    tickets = for id <- ["bw-1", "bw-2"], do: ticket(id, "breaker thresholds", ["needs-owner"])
    fake_bw!(%{triage => tickets}, listed: [{triage, :work}])
    mcpd!(fn -> [] end)
    Attention.refresh()
    key = Ecto.UUID.generate()
    Ontic.FleetStub.write_key!("homebox", key)
    Ontic.FleetStub.link!("homebox")
    peers = Ontic.Instances.peers_path()
    on_exit(fn -> File.rm!(peers) end)

    decide = fn id, decision ->
      row = Enum.find(Attention.state().flagged, &(&1.data.ticket.id == id))
      detail = OnticWeb.Peer.OperatorController.detail(row)

      build_conn()
      |> put_req_header("x-ontic-peer", "homebox")
      |> put_req_header("authorization", "Bearer #{key}")
      |> put_req_header("content-type", "application/json")
      |> dispatch(
        OnticWeb.AgentEndpoint,
        :post,
        "/peer/v1/operator/approvals/bw/#{row.id}",
        Jason.encode!(%{
          "idempotency_key" => Ecto.UUID.generate(),
          "decision" => decision,
          "digest" => Ontic.Fleet.Remote.digest(detail)
        })
      )
      |> json_response(200)
    end

    left = fn -> Enum.sort(for r <- Attention.refresh().flagged, do: r.data.ticket.id) end

    labels = fn ->
      for t <- Agent.get(Ontic.AttentionFakes.Bw, & &1.boards)[triage], do: t["labels"]
    end

    assert %{"outcome" => "decided"} = decide.("bw-1", "ask_question")
    assert %{"outcome" => "already"} = decide.("bw-1", "ask_question")
    assert left.() == ["bw-1", "bw-2"]
    assert %{"outcome" => "decided"} = decide.("bw-1", "remove_flag")
    assert left.() == ["bw-2"]
    assert %{"outcome" => "decided"} = decide.("bw-2", "mark_handled")
    assert left.() == []
    assert labels.() == [[], ["needs-owner"]]
  end

  @tag spec: "ontic.attention.no_agent"
  @tag spec: "ontic.web.threads.req.home_placeholder"
  test "All clear waits for an agent that can run and for every source", %{conn: conn} do
    mcpd!(fn -> [] end)
    on_exit(&Ontic.HostCatalog.reset!/0)
    login = %{signed_in?: true, name: nil, at: DateTime.utc_now()}

    Ontic.HostCatalog.put_for_test(%{
      profiles: %{claude: ["work"]},
      accounts: %{{:claude, "work"} => %{login | signed_in?: false}}
    })

    view = home(conn)
    assert has_element?(view, "#home-lamp", "No agent can run here yet")

    assert has_element?(
             view,
             "#home-line",
             "Sign in to Claude Code in a terminal on this machine."
           )

    assert has_element?(view, "#home-check-agents", "Check again")

    Ontic.HostCatalog.put_for_test(%{
      profiles: %{claude: ["work"]},
      accounts: %{{:claude, "work"} => login}
    })

    assert has_element?(view, "#home-lamp", "All clear")
    refute has_element?(view, "#home-check-agents")

    failing = %{items: [], checked_at: nil, status: {:failing, "no such table"}}
    state = :sys.get_state(view.pid).socket.assigns
    state = put_in(state.attention.sources[:records], failing)

    html =
      render_component(&Home.home/1,
        attention: state.attention,
        lead: state.home_lead,
        open: MapSet.new(),
        now: state.home_now,
        retries: %{},
        waiting_limit: 25,
        agents_limit: 25
      )

    refute html =~ "All clear"
    assert html =~ "What waits in the database may be missing."
    assert html =~ "Database not answering"
  end

  @tag spec: "ontic.attention.restarted"
  test "after a restart on purpose Home says calmly that Ontic catches up", %{conn: conn, s: s} do
    mcpd!(fn -> [] end)
    on_exit(&Ontic.HostCatalog.reset!/0)
    login = %{signed_in?: true, name: nil, at: DateTime.utc_now()}

    Ontic.HostCatalog.put_for_test(%{
      profiles: %{claude: ["work"]},
      accounts: %{{:claude, "work"} => login}
    })

    Ontic.TestTmp.own_root!(:state)
    :ok = Ontic.Ops.Restarted.stopped()
    {:ok, server} = Ontic.Ops.Restarted.start_link(callers: [self()])
    words = "restarted at #{Ontic.Stamp.clock(Ontic.Ops.Restarted.at())}. Catching up, no action"

    view = home(conn)
    assert has_element?(view, "#home-lamp", "Catching up")
    assert has_element?(view, "#home-line", words)
    refute has_element?(view, "#home-restarted")

    # With something to do it is one line above the list.
    session!(s.pm, %{status: :ended, end_reason: :crashed, ended_at: DateTime.utc_now()})
    assert has_element?(home(conn), "#home-restarted", words)
    GenServer.stop(server)
  end

  @tag spec: "ontic.platform.host_file"
  test "Home says when this machine's host.json is broken", %{conn: conn} do
    refute has_element?(home(conn), "#home-host-file")

    put_env(:host_file_problem, "/c/host.json is not valid JSON.")
    view = home(conn)
    assert has_element?(view, "#home-host-file-message", "/c/host.json is not valid JSON. Fix")
    assert has_element?(view, "#home-host-file-diagnose")
  end

  @tag spec: "ontic.attention.one_board_fails"
  @tag spec: "ontic.attention.scn.one_board_fails"
  test "one failing board costs only its own tickets, and its lamp's sheet names the board",
       %{conn: conn} do
    put_env(:real_downtime, 0)
    triage = board()
    birch = Path.join(Ontic.TestTmp.dir!("boards"), "birch")

    fake_bw!(%{
      triage => [ticket("bw-2x8", "breaker thresholds", ["needs-owner"])],
      birch => [ticket("ar-4c1", "check the release", ["human"])]
    })

    raise_on!(birch)
    Attention.refresh(only: :bw)

    view = home(conn)
    assert [%Row{data: %{ticket: %{id: "bw-2x8"}}} = bw] = Attention.state().flagged
    assert has_element?(view, "#flagged-#{bw.id}-remove_flag:not([disabled])")
    assert has_element?(view, "button#lamp-bw", "bw board not answering")

    assert has_element?(
             view,
             "#home-bw-missing",
             "Ontic cannot read the board birch, so its tickets"
           )

    view |> element("#lamp-bw") |> render_click()
    assert has_element?(view, "#source-sheet[data-source=bw]", "A bw board is not answering")
    assert has_element?(view, "#source-sheet-words", "missing until bw can read it")
    assert has_element?(view, "#source-sheet-error", birch <> ": bw failed")

    # The board still fails: the note and its Retry stay. Then it answers, and both go.
    # The fake bw holds its answer until the page has said that it asks.
    :sys.suspend(Ontic.AttentionFakes.Bw)
    view |> element("#home-bw-retry", "Retry bw") |> render_click()
    assert has_element?(view, "#home-bw-retry[disabled]", "Asking bw")
    :sys.resume(Ontic.AttentionFakes.Bw)
    render_async(view)
    assert has_element?(view, "#home-bw-retry:not([disabled])", "Retry bw")

    # The Operator hears which board it is, from the note as from the sheet.
    {:error, {_redirect, %{to: to}}} =
      conn |> home() |> element("#home-bw-operator", "Ask Operator") |> render_click()

    assert String.starts_with?(to, Ontic.Operator.path() <> "?diagnose=")
    [_path, token] = String.split(to, "diagnose=")
    assert {:ok, %{error: error}} = OnticWeb.Live.Diagnose.verify(URI.decode_www_form(token))
    assert error =~ birch

    Agent.update(Ontic.AttentionFakes.Bw, &Map.put(&1, :raise, []))
    view |> element("#home-bw-retry") |> render_click()
    render_async(view)
    refute has_element?(view, "#home-bw-missing")
    refute has_element?(view, "#home-bw-retry")
    refute has_element?(view, "#home-bw-operator")
    assert length(Attention.state().flagged) == 2
  end

  @tag spec: "ontic.attention.no_agent"
  test "a machine with no mcpd and no boards has nothing that it cannot read" do
    # Where no mcpd is set up its poller does not run (Ontic.Application).
    refute Process.whereis(Ontic.Mcpd.Poller)
    fake_bw!(%{})
    Attention.refresh(only: :bw)

    for link <- [:all, :work, :personal, :none] do
      snapshot = OnticWeb.Peer.ReadController.build_snapshot(DateTime.utc_now(), :all, link)
      assert snapshot["silent"] == []
    end
  end

  @tag spec: "ontic.attention.no_agent"
  test "the snapshot says what this machine cannot read, and a link hears of its own boards only" do
    put_env(:real_downtime, 0)
    mcpd!(fn -> [] end)
    [work, own] = for name <- ~w(birch home), do: Path.join(Ontic.TestTmp.dir!("boards"), name)

    fake_bw!(
      %{work => [ticket("bw-1", "one", ["human"])], own => [ticket("ho-1", "two", ["human"])]},
      listed: [{work, :work}, {own, :personal}]
    )

    silent = fn link ->
      OnticWeb.Peer.ReadController.build_snapshot(DateTime.utc_now(), :all, link)["silent"]
    end

    Attention.refresh(only: :bw)
    assert silent.(:all) == []
    raise_on!(own)
    Attention.refresh(only: :bw)
    assert [%{"source" => :bw, "partial" => true, "since" => %DateTime{}}] = silent.(:all)
    assert [%{"source" => :bw, "partial" => false}] = silent.(:personal)
    assert silent.(:work) == []
    assert silent.(:none) == []

    # A short gap is nobody's business.
    put_env(:real_downtime, 600)
    assert silent.(:all) == []
  end

  @tag spec: "ontic.attention.real_downtime"
  test "one line names the linked machines whose mcpd stopped, and none that never had it",
       %{conn: conn} do
    Ontic.FleetStub.use_stub!()
    now = DateTime.utc_now()
    ago = &(now |> DateTime.add(-&1, :minute) |> DateTime.to_iso8601())

    # What an older Ontic sends: each names mcpd as silent, and only the time tells why.
    for {name, at} <- [{"annex", ago.(30)}, {"pine", nil}, {"ridge", ago.(1)}] do
      Ontic.FleetStub.online!(name, %{
        "waiting" => [],
        "agents" => [],
        "workers" => [],
        "silent" => [%{"source" => "mcpd", "partial" => false}],
        "mcpd" => %{"state" => "unreachable", "checked_at" => at}
      })
    end

    assert Ontic.Fleet.Remote.silent() == [{"annex", [{:mcpd, false}]}]
    view = home(conn)
    assert has_element?(view, "#home-silent-mcpd", "mcpd on annex stopped")
    assert has_element?(view, "#home-silent-mcpd-open[href='/instances']")

    # A newer one says since when, also after a restart in which mcpd never answered.
    Ontic.Fleet.Store.update("pine", fn peer ->
      row = %{"source" => "mcpd", "partial" => false, "since" => ago.(30)}
      %{peer | snapshot: Map.put(peer.snapshot, "silent", [row])}
    end)

    assert has_element?(home(conn), "#home-silent-mcpd", "mcpd on annex and pine stopped")
  end

  @tag spec: "ontic.attention.broken_board"
  test "a board that can never answer names why, and goes by its two buttons", %{conn: conn} do
    boards = Ontic.TestTmp.dir!("broken-boards")
    [plain, gone] = for name <- ~w(harbor quay), do: Path.join(boards, name)
    File.mkdir_p!(plain)

    # A board that was one when it was added.
    {:ok, _} =
      Ontic.Ledger.transact(:owner, "Added two boards", fn _change ->
        {:ok,
         for(
           path <- [plain, gone],
           do: Repo.insert!(%Ontic.Bw.Board{path: path, domain: :personal})
         )}
      end)

    view = home(conn)
    [no_git, missing] = for path <- [plain, gone], do: "#home-board-" <> Row.dom_id([path])
    assert has_element?(view, no_git, "Its folder is not a Git repository.")
    assert has_element?(view, missing, "Its folder is gone.")
    refute has_element?(view, "#home-bw-retry")
    refute has_element?(view, "#home-lamp", "All clear")

    view |> element(no_git <> "-stop", "Stop watching this board") |> render_click()
    refute has_element?(view, no_git)
    refute Repo.get_by!(Ontic.Bw.Board, path: plain).watch_on_home

    view |> element(missing <> "-move", "Choose its new folder") |> render_click()
    view |> element(missing <> "-form") |> render_submit(%{"folder" => plain})
    assert has_element?(view, missing <> "-refusal", "it is not a git repository")

    there = Ontic.TestTmp.board!(Path.join(boards, "pier"))
    view |> element(missing <> "-form") |> render_submit(%{"folder" => there})
    refute has_element?(view, missing)
    assert Repo.get_by!(Ontic.Bw.Board, path: there).watch_on_home
    refute Repo.get_by(Ontic.Bw.Board, path: gone)
  end

  @tag spec: "ontic.attention.no_agent"
  test "a linked machine that cannot read its own bw boards keeps Home from saying All clear",
       %{conn: conn} do
    mcpd!(fn -> [] end)
    put_env(Ontic.Bw, boards: [])
    fresh_store!()
    on_exit(&Ontic.HostCatalog.reset!/0)

    Ontic.HostCatalog.put_for_test(%{
      profiles: %{claude: ["work"]},
      accounts: %{{:claude, "work"} => %{signed_in?: true, name: nil, at: DateTime.utc_now()}}
    })

    Ontic.FleetStub.use_stub!()
    quiet = %{"waiting" => [], "agents" => [], "workers" => []}
    # An older Ontic does not say what it cannot read.
    Ontic.FleetStub.online!("annex", quiet)
    view = home(conn)
    assert has_element?(view, "#home-lamp", "All clear")

    silent = [%{"source" => "bw", "partial" => true}, %{"source" => "a newer one"}]

    Ontic.Fleet.Store.update(
      "annex",
      &%{&1 | snapshot: Map.put(quiet, "silent", silent)}
    )

    view = home(conn)
    assert has_element?(view, "#home-lamp", "Ontic cannot see everything")
    assert has_element?(view, "#home-line", "What waits on annex may be missing.")
    assert has_element?(view, "#home-silent-bw", "Tickets from annex may be missing here.")
  end

  @tag spec: "ontic.attention.failing_source_lamp"
  @tag spec: "ontic.attention.scn.lamp_sheet_retry"
  @tag spec: "ontic.web.shell.req.current_state"
  @tag spec: "ontic.attention.scn.bw_fails"
  @tag spec: "ontic.attention.scn.two_lamps_retry"
  test "each failing lamp opens a sheet that names the error, and Retry reads only that source",
       %{conn: conn} do
    put_env(:real_downtime, 0)
    triage = board()
    fake_bw!(%{triage => [ticket("bw-2x8", "breaker thresholds", ["needs-owner"])]})
    raise_on!(triage)

    {:ok, cards} = Agent.start_link(fn -> {503, %{"error" => "mcpd is restarting"}} end)

    mcpd!(
      fn -> {:error, "503 Service Unavailable"} end,
      %{cards: fn -> Agent.get(cards, & &1) end}
    )

    Attention.refresh()
    view = home(conn)

    assert has_element?(view, "button#lamp-bw", "bw not answering")
    assert has_element?(view, "#home-bw-missing", "from the last good check")
    refute has_element?(view, "#lamp-slack")
    assert has_element?(view, "button#lamp-mcpd", "mcpd not answering")
    refute has_element?(view, "#source-sheet")

    view |> element("#lamp-mcpd") |> render_click()
    assert has_element?(view, "#source-sheet[data-source=mcpd]")
    assert has_element?(view, "#source-sheet-error", "503")
    # The sheet floats over Home in the shared sheet: under the lamp on the
    # desk, a bottom sheet on the phone, never in the page's flow.
    assert has_element?(
             view,
             "section#source-sheet[role=dialog][phx-hook$=Overlay][data-anchor='#lamp-mcpd'][data-align=start]"
           )

    assert has_element?(view, "#lamp-mcpd[aria-haspopup=dialog][aria-controls=source-sheet]")
    # The open toggle goes ink through aria-expanded, its stuck dot canvas
    # with its text (stuck on ink is under 3:1 at night); the others stay quiet.
    assert has_element?(view, "#lamp-mcpd[aria-expanded=true][class*='aria-expanded:bg-ink']")
    assert has_element?(view, "#lamp-mcpd.group > i[class*='group-aria-expanded:bg-canvas']")
    assert has_element?(view, "#lamp-bw[aria-expanded=false]")
    assert has_element?(view, "#source-sheet-answered", "has not answered")

    # mcpd answers again: its Retry polls the cards and the lamp clears.
    Agent.update(cards, fn _ -> %{"cards" => [], "draining" => false} end)
    view |> element("#source-sheet-retry") |> render_click()
    render_async(view)
    refute has_element?(view, "#lamp-mcpd")
    refute has_element?(view, "#source-sheet")

    view |> element("#lamp-bw") |> render_click()
    assert has_element?(view, "#source-sheet[data-source=bw]")
    assert has_element?(view, "#source-sheet-words", "bw failed with an error.")
    assert has_element?(view, "#source-sheet-error", "the fake bw was told to fail")

    # The board answers again: Retry reads bw and the lamp clears.
    Agent.update(Ontic.AttentionFakes.Bw, &Map.put(&1, :raise, []))
    lists = length(list_reads())

    view |> element("#source-sheet-retry") |> render_click()
    render_async(view)

    assert length(list_reads()) > lists
    refute has_element?(view, "#lamp-bw")
    refute has_element?(view, "#source-sheet")
    assert has_element?(view, "#flagged-#{flag().id}-remove_flag")
  end

  ## Sign-off objects

  @tag spec: "ontic.attention.signoff_lists_facts"
  @tag spec: "ontic.attention.scn.draft_lists_facts"
  @tag spec: "ontic.attention.scn.approve_confirms_cited"
  @tag spec: "ontic.attention.scn.all_confirmed_plain_approve"
  test "a draft's sign-off lists its cited facts, and Approve and confirm sends it and confirms them",
       %{conn: conn, s: s} do
    unreviewed = fact!(s, "ships Thursday", :unreviewed)
    confirmed = fact!(s, "poller fixed", :confirmed)
    session = session!(s.pm, %{turn: 2})
    hold = draft!(session, [unreviewed.ref, confirmed.ref])
    plain = draft!(session, [confirmed.ref])
    ref = hold.ref

    closed = fn ref ->
      %{
        "hold" => ref,
        "state" => "closed",
        "card" => "ap_draft",
        "decision" => "approved",
        "outcome" => "ok",
        "via" => "ontic",
        "modified" => false,
        "at" => "2026-12-04T09:13:00.000000Z"
      }
    end

    client = cards!([card("ap_draft", client: "ontic", hold: ref)], %{outcome: closed})

    Sender.run(DateTime.utc_now(),
      client: client,
      ready?: true,
      draining?: false,
      connected?: true
    )

    assert_receive {:mcpd, :waiting, pid, %{meta: %{"hold" => ^ref}}}

    view = home(conn)
    object = "#object-hold-" <> ref

    assert has_element?(view, "#{object}-fact-#{unreviewed.ref}[data-review=unreviewed]")
    assert has_element?(view, "#{object}-fact-#{confirmed.ref}[data-review=confirmed]")
    assert has_element?(view, "#{object}-approve", "Approve and confirm 1 fact")
    assert has_element?(view, "#object-hold-#{plain.ref}-approve", "Approve")
    refute has_element?(view, "#object-hold-#{plain.ref}-approve", "confirm")

    view |> element("#{object}-approve") |> render_click()

    assert_receive {:mcpd, :ontic,
                    %{
                      path: "/ontic/cards/decide",
                      body: %{"hold" => ^ref, "decision" => "approve"}
                    }}

    monitor = Process.monitor(pid)
    send(pid, {:release, ScratchMcpd.result("(Approved)\n\nposted")})
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}

    assert Repo.get!(Hold, hold.id).status == :sent
    assert {review(unreviewed), review(confirmed)} == {:confirmed, :confirmed}
  end

  @tag spec: "ontic.outbox.decide_with_mcpd_digest"
  @tag spec: "ontic.web.shell.req.quick_act"
  test "the sidebar's dialog approves a draft with the digest it drew, never a newer card's",
       %{conn: conn, s: s} do
    hold = s.pm |> session!(%{turn: 2}) |> draft!([]) |> set!(card_state: :live)
    ref = hold.ref

    listed =
      &%{
        "cards" => [card("ap_draft", client: "ontic", hold: ref, digest: &1)],
        "draining" => false
      }

    {:ok, cards} = Agent.start_link(fn -> listed.("sha256:one") end)
    test = self()

    mcpd!(fn -> [] end, %{
      cards: fn -> Agent.get(cards, & &1) end,
      decide: fn body ->
        send(test, {:decide, body})
        ScratchMcpd.decide_golden(body)
      end
    })

    {:ok, view, _html} = live(conn, ~p"/settings")
    view |> element("#act-thread-row-triage-pm") |> render_click()
    approve = "#act-signoff-#{ref}-approve"
    assert has_element?(view, approve <> "[phx-value-digest='sha256:one']")

    # The card changes under the dialog: a tap on the old one sends nothing.
    Agent.update(cards, fn _ -> listed.("sha256:two") end)
    :ok = Ontic.Mcpd.Poller.poll()
    Attention.broadcast()

    assert eventually(
             fn -> has_element?(view, approve <> "[phx-value-digest='sha256:two']") end,
             5000
           )

    view
    |> with_target("#shell-quick-act")
    |> render_click("att_signoff", %{"hold" => ref, "digest" => "sha256:one"})

    refute_received {:decide, _body}
    assert has_element?(view, "#toast-info-text", "This changed before your tap.")

    # A tap on the one drawn now sends that one's digest.
    view |> element(approve) |> render_click()
    assert_receive {:decide, %{"hold" => ^ref, "decision" => "approve", "digest" => "sha256:two"}}
  end

  @tag spec: "ontic.outbox.decide_with_mcpd_digest"
  @tag spec: "ontic.outbox.draft_revised"
  test "Home approves a draft only with the card and the text it drew", %{conn: conn, s: s} do
    hold = s.pm |> session!(%{turn: 2}) |> draft!([]) |> set!(card_state: :live)
    ref = hold.ref
    cards!([card("ap_draft", client: "ontic", hold: ref, digest: "sha256:two")])
    view = home(conn)
    approve = "#object-hold-#{ref}-approve"

    assert has_element?(
             view,
             approve <> "[phx-value-digest='sha256:two'][phx-value-revision='0']"
           )

    # A tap on an older card, then one on another text.
    tap = %{"hold" => ref, "digest" => "sha256:two", "revision" => "0"}
    render_click(view, "att_signoff", %{tap | "digest" => "sha256:one"})
    render_click(view, "att_signoff", %{tap | "revision" => "1"})
    refute_received {:mcpd, :ontic, %{path: "/ontic/cards/decide"}}
    assert Repo.get!(Hold, hold.id).status == :pending

    view |> element(approve) |> render_click()

    assert_receive {:mcpd, :ontic,
                    %{path: "/ontic/cards/decide", body: %{"digest" => "sha256:two"}}}
  end

  describe "a draft's text on its card" do
    @describetag spec: "ontic.attention.draft_edit"

    # An mcpd that knows `withdraw` and lists each card that Ontic opens.
    defp withdrawing!(session, cites \\ []) do
      hold = session |> draft!(cites) |> set!(card_state: :expired)
      ref = hold.ref
      {:ok, cards} = Agent.start_link(fn -> [] end)
      test = self()

      mcpd!(fn -> [] end, %{
        cards: fn ->
          listed = Agent.get(cards, & &1)
          %{"cards" => listed, "draining" => false, "decisions" => ~w(approve reject withdraw)}
        end,
        tools_call: fn call ->
          text = call.arguments["text"]

          card =
            card("ap_new",
              client: "ontic",
              hold: ref,
              mount: call.mount,
              tool: call.name,
              editor: [%{"name" => "text", "value" => text}]
            )

          send(test, {:open, self(), text})
          receive do: (:list -> Agent.update(cards, fn _ -> [card] end))
          receive do: (:run -> ScratchMcpd.result("(Approved)\n\nposted"))
        end
      })

      hold
    end

    # The dialog of the sidebar, since a component in Home's stream does not follow its own
    # patches in LiveViewTest.
    defp dialog(conn, hold) do
      {:ok, view, _html} = live(conn, ~p"/settings")
      view |> element("#act-thread-row-triage-pm") |> render_click()
      {view, "#act-signoff-" <> hold.ref}
    end

    test "they edit it by hand, see what changed and undo it", %{conn: conn, s: s} do
      hold = withdrawing!(session!(s.pm, %{turn: 2}))
      {view, card} = dialog(conn, hold)

      assert has_element?(
               view,
               card <> "-to",
               "Goes to the #support-triage thread (C0CASETRIAGE)"
             )

      assert has_element?(view, card <> "-to", "in thread 1764838800.000100")
      refute has_element?(view, card <> "-text-version")

      view |> element(card <> "-text-edit", "Edit by hand") |> render_click()
      assert has_element?(view, card <> "-text.o-draft-editing")

      friday = "Zuri, the poller fix ships Friday."
      view |> element(card <> "-text-form") |> render_submit(%{"text" => %{"body" => friday}})
      render_async(view)

      refute has_element?(view, card <> "-text-form")
      assert has_element?(view, card <> "-body", friday)
      assert has_element?(view, card <> "-text-version", "Version 2 of 2, changed by you")
      assert has_element?(view, card <> "-text-diff-body del", "Thursday")
      assert has_element?(view, card <> "-text-diff-body ins", "Friday")

      view |> element(card <> "-text-undo") |> render_click()
      render_async(view)
      assert has_element?(view, card <> "-body", "ships Thursday.")
      assert has_element?(view, card <> "-text-version", "Version 3 of 3")
      # Back at the agent's text there is nothing to show or undo.
      refute has_element?(view, card <> "-text-show")
      refute has_element?(view, card <> "-text-undo")
      refute_received {:open, _pid, _text}
    end

    test "text saved over a change they had not read waits for a second Save", %{conn: conn, s: s} do
      hold = withdrawing!(session!(s.pm, %{turn: 2}))
      {view, card} = dialog(conn, hold)
      view |> element(card <> "-text-edit") |> render_click()

      {:ok, _} = Draft.revise(hold.ref, "other-tab", 0, %{"body" => "From another tab."})
      form = element(view, card <> "-text-form")
      render_submit(form, %{"text" => %{"body" => "Mine."}})
      render_async(view)

      assert has_element?(view, card <> "-text-problem", "The draft changed meanwhile.")
      assert has_element?(view, card <> "-body", "From another tab.")
      assert Repo.get!(Hold, hold.id).payload["body"] == "From another tab."

      render_submit(form, %{"text" => %{"body" => "Mine."}})
      render_async(view)
      assert has_element?(view, card <> "-body", "Mine.")
    end

    test "Approve on a changed draft says it works while mcpd opens the card, and the page goes on",
         %{conn: conn, s: s} do
      hold = withdrawing!(session!(s.pm, %{turn: 2}))
      {:ok, _} = Draft.revise(hold.ref, "ontic-user", 0, %{"body" => "Changed."})
      {view, card} = dialog(conn, hold)

      view |> element(card <> "-approve") |> render_click()
      assert_receive {:open, call, "Changed."}, 5_000
      assert has_element?(view, card <> "-approve[disabled][aria-busy]", "Sending…")
      # A second tap meanwhile opens no second card.
      refute_received {:decide, _body}

      send(call, :list)

      assert_receive {:mcpd, :ontic,
                      %{
                        path: "/ontic/cards/decide",
                        body: %{"card" => "ap_new", "decision" => "approve"}
                      }},
                     5_000

      send(call, :run)
      wait(fn -> Repo.get!(Hold, hold.id).status == :sent end)
      refute_received {:open, _pid, _text}
    end

    test "a note never goes out with Approve as if it had changed the draft", %{conn: conn, s: s} do
      hold = withdrawing!(session!(s.pm, %{turn: 2}))
      view = home(conn)
      card = "#object-hold-" <> hold.ref

      assert has_element?(view, card <> "-approve-off[disabled][data-with-words]")

      assert has_element?(
               view,
               card <> "-left-words[data-with-words]",
               "Your words are not in the draft."
             )

      # The shortcut or an older page could still send both.
      view |> element(card <> "-approve") |> render_click(%{"note" => "Make it shorter"})
      refute_received {:open, _pid, _text}
      assert Repo.get!(Hold, hold.id).status == :pending

      view |> element(card <> "-as-is") |> render_click(%{"note" => "Shorter next time"})
      assert_receive {:open, _call, "Zuri, the poller fix ships Thursday."}, 5_000
    end

    defp from_homebox(key, path, body) do
      build_conn()
      |> put_req_header("x-ontic-peer", "homebox")
      |> put_req_header("authorization", "Bearer #{key}")
      |> put_req_header("content-type", "application/json")
      |> dispatch(OnticWeb.AgentEndpoint, :post, path, Jason.encode!(body))
    end

    @tag spec: "ontic.attention.remote_approvals"
    test "a linked machine approves only the version it drew, and none it cannot name", %{s: s} do
      Ontic.FleetStub.use_stub!()
      Ontic.FleetStub.write_key!("homebox", "operator-key")
      Ontic.FleetStub.link!("homebox")
      hold = withdrawing!(session!(s.pm, %{turn: 2}))
      {:ok, _} = Draft.revise(hold.ref, "ontic-user", 0, %{"body" => "Changed."})

      detail =
        Attention.state(fleet: false)
        |> Attention.row("hold-" <> hold.ref)
        |> OnticWeb.Peer.OperatorController.detail()

      assert detail["hold"]["revision"] == 1

      approve = fn more ->
        body =
          Map.merge(
            %{
              "idempotency_key" => Ecto.UUID.generate(),
              "decision" => "approve",
              "digest" => Ontic.Fleet.Remote.digest(detail)
            },
            more
          )

        "operator-key"
        |> from_homebox("/peer/v1/operator/approvals/draft/hold-#{hold.ref}", body)
        |> json_response(409)
      end

      # An older page names no version, and one can be behind.
      assert %{"error" => "It changed since you saw it." <> _} = approve.(%{})
      assert %{"error" => "It changed since you saw it." <> _} = approve.(%{"revision" => 2})

      assert %{"error" => "Your words are not in the draft" <> _} =
               approve.(%{"revision" => 1, "note" => "Make it shorter"})

      refute_received {:open, _pid, _text}

      # Its card takes longer than that page waits, so it stands there for a tap of its own.
      assert approve.(%{"revision" => 1}) == %{
               "error" => "mcpd has the draft now. Approve it once more."
             }

      assert_received {:open, _pid, "Changed."}
      assert Repo.get!(Hold, hold.id).status == :pending
    end
  end

  @tag spec: "ontic.web.threads.req.deep_links"
  test "a link to an item Home draws opens its row and shows it once", %{conn: conn, s: s} do
    hold = s.pm |> session!(%{turn: 2}) |> draft!([]) |> set!(card_state: :expired)
    mcpd!(fn -> [] end)
    path = "/?item=" <> hold.ref
    object = "object-hold-" <> hold.ref

    {:ok, view, _html} = live(conn, path)
    render_async(view)
    assert has_element?(view, "#waiting-index ##{object} button[phx-click=att_deny]")
    refute has_element?(view, "#pinned-item")
    assert_push_event(view, "att_reveal", %{id: ^object})

    # The test client cannot rejoin, so the night checks hold what a lost
    # connection leaves alone. Opened anew, an answered item shows its receipt.
    view |> element("##{object} button[phx-click=att_deny]") |> render_click()
    {:ok, view, _html} = live(conn, path)
    assert has_element?(view, "#pinned-item")
    refute has_element?(view, "#pinned-item button[phx-click=att_deny]")
  end

  @tag spec: "ontic.web.threads.req.deep_links"
  test "a draft past the rows Home draws is pinned and loses its buttons with the tap that denies it",
       %{conn: conn, s: s} do
    session = session!(s.pm, %{turn: 2})
    holds = for _ <- 1..26, do: session |> draft!([]) |> set!(card_state: :expired)
    mcpd!(fn -> [] end)

    {:ok, home, _html} = live(conn, "/")
    render_async(home)
    hold = Enum.find(holds, &(not has_element?(home, "#waiting-row-hold-" <> &1.ref)))

    {:ok, view, _html} = live(conn, "/?item=" <> hold.ref)
    render_async(view)
    refute has_element?(view, "#waiting-row-hold-" <> hold.ref)
    assert has_element?(view, "#pinned-item button[phx-click=att_deny]")
    view |> element("#pinned-item button[phx-click=att_deny]") |> render_click()

    # Read at once, before any notice of the change can have arrived.
    assert %{item: %{hold: %{status: :denied}}} = :sys.get_state(view.pid).socket.assigns
    refute has_element?(view, "#pinned-item button[phx-click=att_deny]")
  end

  @tag spec: "ontic.attention.hold_state_lines"
  @tag spec: "ontic.attention.scn.expired_card"
  @tag spec: "ontic.attention.scn.decided_in_slack"
  test "an expired card's draft says Approve here sends it; one decided in Slack says when", %{
    conn: conn,
    s: s
  } do
    session = session!(s.pm, %{turn: 2})
    expired = session |> draft!([]) |> set!(card_state: :expired)
    mcpd!(fn -> [] end)

    view = home(conn)

    assert has_element?(
             view,
             "#object-hold-#{expired.ref}-line",
             "The mcpd card expired. Approve here sends it."
           )

    at = ~U[2026-12-04 09:13:00.000000Z]
    decided = session |> draft!([]) |> set!(status: :sent, decided_via: :slack, updated_at: at)
    signoff = Attention.signoff(decided, nil, "Triage PM")

    html =
      render_component(&ObjectComponents.signoff_object/1,
        id: "so",
        view: signoff,
        who: "Triage PM"
      )

    assert signoff.line == "Decided in Slack #{Ontic.Stamp.at(at)}"
    assert html =~ signoff.line
    refute html =~ ~s(id="so-approve")
  end

  @tag spec: "ontic.attention.cross_domain_object"
  @tag spec: "ontic.domains.req.cross_domain_notice"
  test "a cross-domain message waits under Allow, and Allow once on Home delivers it",
       %{conn: conn, s: s, log: log} do
    {:ok, pm} = Runtime.start_session(s.pm, kind: :chat)
    chief = s.chief |> session!(%{}) |> Ontic.Tools.Context.for_session()
    question = "Chief of staff wants to message Triage PM"

    %{ref: ref} =
      Ontic.ToolsHelpers.held_message!(chief.session, pm, "Pull the Support triage numbers.",
        name: s.pm.name,
        target: Repo.get!(Ontic.Sessions.Session, pm)
      )

    view = home(conn)
    object = "#object-cross-" <> ref

    assert row(:cross_domain).title == question
    fold_row(view, "cross-" <> ref)
    assert has_element?(view, "#waiting-row-cross-#{ref}-open", question)
    refute visible(view, "#waiting-row-cross-#{ref}-open") =~ ref
    open_row(view, "cross-" <> ref)
    assert has_element?(view, "#waiting-index li[data-group=allow] #{object}-tray", question)
    assert has_element?(view, "#{object}-sent [data-domain=personal]")
    assert has_element?(view, "#{object}-sent [data-domain=work]")
    assert has_element?(view, "#{object}-sent", "Held ")

    assert has_element?(
             view,
             "#{object}-if-allow",
             "Triage PM gets it now. Allow for this session lets Chief of staff message work agents without asking again."
           )

    assert has_element?(view, "#{object}-text", "Pull the Support triage numbers.")
    assert has_element?(view, "#{object}-allow-once[data-intent=irreversible]", "Allow once")
    controls = "#{object}-controls[data-scope=safe]"

    assert has_element?(
             view,
             "#{controls} #{object}-allow-session[data-kind=quiet]",
             "this session"
           )

    assert has_element?(view, "#{controls} #{object}-deny[data-kind=quiet]", "Deny")

    view |> element("#{object}-allow-once") |> render_click()

    assert %Hold{status: :approved, result: "Allowed once."} = Ontic.Holds.get(ref)

    assert eventually(
             fn ->
               Enum.any?(
                 FakeHarness.prompts(log),
                 &(&1["session"] == pm and
                     String.ends_with?(&1["text"], "Pull the Support triage numbers."))
               )
             end,
             5_000
           )

    # The sandbox never commits, so the test sends what the ledger's listener would.
    send(view.pid, {:ledger_changed, %{tables: ["holds"]}})
    assert eventually(fn -> not has_element?(view, object) end, 5_000)
  end

  @tag spec: "ontic.attention.prod_card_short_name"
  @tag spec: "ontic.attention.scn.prod_card_needs_name"
  test "a production card's Approve waits for the typed short name, then sends it", %{conn: conn} do
    cards!([@prod])
    view = home(conn)
    id = Row.dom_id(["card", @prod["id"]])
    object = "#object-" <> id

    refute has_element?(view, "#waiting-row-#{id}-approve")
    assert has_element?(view, "#{object}-approve[disabled]")

    view |> element("#{object}-name") |> render_change(%{"row" => id, "name" => "annex-stg"})
    assert has_element?(view, "#{object}-approve[disabled]")

    view |> element("#{object}-name") |> render_change(%{"row" => id, "name" => "annex-prod"})
    refute has_element?(view, "#{object}-approve[disabled]")

    view |> element("#{object}-approve") |> render_click()

    assert_receive {:mcpd, :ontic,
                    %{path: "/ontic/cards/decide", body: %{"decision" => "approve"} = body}}

    assert {body["card"], body["confirm"]} == {@prod["id"], "annex-prod"}
  end

  @tag spec: "ontic.attention.prod_card_short_name"
  test "a production card whose name nobody can type says so and takes one tap", %{conn: conn} do
    cards!([Map.put(@prod, "short_name", "annex prod (eu)")])
    view = home(conn)
    object = "#object-" <> Row.dom_id(["card", @prod["id"]])

    refute has_element?(view, "#{object}-name")
    assert has_element?(view, "#{object}-production", "This writes to a production target.")
    view |> element("#{object}-approve") |> render_click()
    assert_receive {:mcpd, :ontic, %{body: %{"confirm" => "annex prod (eu)"}}}
  end

  @tag spec: "ontic.attention.prod_card_short_name"
  @tag spec: "ontic.attention.scn.draft_one_tap"
  test "a high-risk draft takes one tap on Home, in the dialog and from a linked machine, live or expired",
       %{conn: conn, s: s} do
    session = session!(s.pm, %{turn: 2})
    name = "1764838800.000100)"

    dialog = fn hold ->
      {:ok, view, _html} = live(conn, ~p"/settings")
      view |> element("#act-thread-row-triage-pm") |> render_click()
      {view, "#act-signoff-" <> hold.ref}
    end

    linked = fn hold ->
      row = Attention.row(Attention.state(fleet: false), "hold-" <> hold.ref)
      detail = OnticWeb.Peer.OperatorController.detail(row)

      build_conn()
      |> assign(:peer_name, "homebox")
      |> OnticWeb.Peer.OperatorController.approve(%{
        "kind" => "draft",
        "id" => "hold-" <> hold.ref,
        "decision" => "approve",
        "digest" => Ontic.Fleet.Remote.digest(detail)
      })
      |> json_response(200)
    end

    tap = fn {view, object} ->
      refute has_element?(view, object <> "-name")
      view |> element(object <> "-approve") |> render_click()
    end

    {:ok, list} = Agent.start_link(fn -> [] end)
    listed = fn -> %{"cards" => Agent.get(list, & &1), "draining" => false} end
    mcpd!(fn -> [] end, %{cards: listed})

    show = fn cards ->
      Agent.update(list, fn _ -> cards end)
      :ok = Ontic.Mcpd.Poller.poll()
    end

    for state <- [:live, :expired],
        approve <- [&tap.({home(conn), "#object-hold-" <> &1.ref}), &tap.(dialog.(&1)), linked] do
      hold = session |> draft!([]) |> set!(card_state: :live)
      ref = hold.ref
      digest = "sha256:" <> ref
      high = [client: "ontic", hold: ref, risk: "high", short_name: name, digest: digest]
      show.([card("ap_" <> ref, high)])

      if state == :expired do
        set!(hold, card_state: :expired)
        show.([])
      end

      approve.(hold)

      assert_receive {:mcpd, :ontic, %{path: "/ontic/cards/decide", body: body}}
      assert %{"hold" => ^ref, "digest" => ^digest, "confirm" => ^name} = body
      set!(hold, status: :sent)
    end
  end

  @tag spec: "ontic.attention.prod_card_short_name"
  @tag spec: "ontic.attention.scn.prod_card_deny"
  @tag spec: "ontic.attention.undo_rule"
  @tag spec: "ontic.attention.scn.no_undo_on_irreversible"
  test "Deny on a production card is one tap with no name and raises no Undo", %{conn: conn} do
    cards!([@prod])
    view = home(conn)

    view |> element("#object-card-#{@prod["id"]}-deny") |> render_click()

    assert_receive {:mcpd, :ontic,
                    %{path: "/ontic/cards/decide", body: %{"decision" => "reject"} = body}}

    assert body["card"] == @prod["id"]
    refute Map.has_key?(body, "confirm")
    refute has_element?(view, "#att-toast-undo")
    assert has_element?(view, "#home-lamp", "All clear")
  end

  ## Thumbs up and Undo

  @tag spec: "ontic.attention.thumbs_up_scope"
  @tag spec: "ontic.attention.scn.report_confirms"
  @tag spec: "ontic.attention.undo_rule"
  @tag spec: "ontic.attention.scn.thumbs_up_undo"
  test "Thumbs up confirms the report's facts with Undo, and Undo puts it back", %{
    conn: conn,
    s: s
  } do
    fact = fact!(s, "ships Thursday", :unreviewed)
    report = item!(:report, "Triage PM: one fact", %{"fact_ids" => [fact.id]})
    mcpd!(fn -> [] end)

    view = home(conn) |> open_row("item-" <> report.id)
    object = "#object-item-" <> report.id

    view |> element("#{object}-thumbs") |> render_click()
    assert review(fact) == :confirmed
    assert has_element?(view, "#att-toast-text", "Thumbs up. 1 fact confirmed.")

    # Undo sits on the safe tokens, readable on any look.
    toast = render_component(&Home.att_toast/1, toast: %{text: "Thumbs up.", change_id: "c-1"})
    assert toast =~ ~s(data-kind="safe")

    view |> element("#att-toast-undo") |> render_click()
    assert Pending.get(report.id).status == :open
    assert review(fact) == :unreviewed
    assert has_element?(view, "#{object}-thumbs")
  end

  @tag spec: "ontic.attention.report_note"
  test "a report with no fact is a note with Got it, a place to go and Undo", %{conn: conn, s: s} do
    mcpd!(fn -> [] end)
    put_env(:home_answered_ms, 60_000)
    made = item!(:report, "Triage PM created the agent Oak.", %{"agent_id" => s.pm.id})
    start = item!(:report, "Ontic started 3 times.", %{"about" => "restart_storm"})
    quota = item!(:report, "Out of quota.", %{"about" => "quota"})
    view = home(conn)
    refute has_element?(view, "#waiting-row-item-#{quota.id}")

    refute has_element?(view, "#waiting-on-you")
    assert has_element?(view, "#waiting-notes-line", "2 notes")

    object = "#object-item-" <> start.id
    assert has_element?(view, object <> "-open[href='/instances']", "Open Instances")
    assert has_element?(view, object <> "-more", "Ontic runs")

    object = "#object-item-" <> made.id
    refute has_element?(view, object <> "-thumbs")
    assert has_element?(view, object <> "-open[href='/agents/#{s.pm.slug}']", "Open agent")
    view |> element(object <> "-settle", "Got it") |> render_click()
    assert Pending.get(made.id).status == :settled
    view |> element("#att-toast-undo") |> render_click()
    assert Pending.get(made.id).status == :open
  end

  @tag spec: "ontic.attention.answered_stays"
  test "an answered card keeps its place with Undo, and a denied call with none", %{
    conn: conn,
    s: s
  } do
    mcpd!(fn -> [] end)
    put_env(:home_answered_ms, 60_000)

    [first, second, third] =
      for n <- 1..3, do: item!(:report, "Report #{n}", %{"fact_ids" => [Ecto.UUID.generate()]}).id

    view = home(conn)
    assert [^first, ^second, ^third] = waiting_items(view)

    view |> element("#waiting-row-item-#{first}-thumbs") |> render_click()
    view |> element("#waiting-row-item-#{second}-thumbs") |> render_click()
    assert [^first, ^second, ^third] = waiting_items(view)
    assert has_element?(view, "#home-count", "1")
    assert has_element?(view, "#waiting-row-item-#{first}[data-answered] [inert]")

    view |> element("#waiting-row-item-#{first}-answered-undo") |> render_click()
    assert Pending.get(first).status == :open
    refute has_element?(view, "#waiting-row-item-#{first}[data-answered]")
    assert has_element?(view, "#waiting-row-item-#{second}[data-answered]")

    # A call cannot be taken back. The last answer lets every kept card go.
    assert {:ok, pm} = Runtime.start_session(s.pm, kind: :chat)

    limit = %{
      "setting" => "helper_cap",
      "label" => "helpers",
      "running" => 0,
      "needed" => 2,
      "limit" => 1
    }

    session = Repo.get!(Session, pm)
    {:ok, %{hold: ref}} = Ontic.Holds.open_limit(session, "helpers.council", limit, "digest")
    deny = "#object-ask-#{ref}-deny"
    :ok = Attention.broadcast()
    assert eventually(fn -> has_element?(view, "#waiting-row-ask-#{ref}") end, 5000)
    unless has_element?(view, deny), do: open_row(view, "ask-" <> ref)

    put_env(:home_answered_ms, 1_000)
    view |> element(deny) |> render_click()
    :ok = Attention.broadcast()
    kept = "#waiting-row-ask-#{ref}-answered"
    assert eventually(fn -> has_element?(view, kept, "Denied.") end, 5000)
    refute has_element?(view, kept <> "-undo")
    assert eventually(fn -> not has_element?(view, "[data-answered]") end, 5000)
    assert [^first, ^third] = waiting_items(view)
  end

  @tag spec: "ontic.attention.held_up_first"
  test "what holds up an agent stands first, and nothing moves while the list is in use", %{
    conn: conn,
    s: s
  } do
    mcpd!(fn -> [] end)

    [first, second] =
      for n <- 1..2, do: item!(:report, "Report #{n}", %{"fact_ids" => [Ecto.UUID.generate()]}).id

    view = home(conn)
    held = &render_hook(element(view, "#waiting-hold"), "hold_still", %{"on" => &1})
    held.(true)

    {:ok, pm} = Runtime.start_session(s.pm, kind: :chat)
    limit = %{"setting" => "helper_cap", "label" => "helpers", "running" => 0}
    limit = Map.merge(limit, %{"needed" => 2, "limit" => 1})
    session = Repo.get!(Session, pm)
    {:ok, %{hold: ref}} = Ontic.Holds.open_limit(session, "helpers.council", limit, "digest")
    :ok = Attention.broadcast()

    # It waits at the end, in sight, until the owner is done with the list.
    last = "#waiting-row-ask-#{ref}[data-group=new]"
    assert eventually(fn -> has_element?(view, last) end, 5000)
    assert ["item-" <> ^first, "item-" <> ^second, "ask-" <> ^ref] = waiting_rows(view)
    assert has_element?(view, "#home-count", "3")

    held.(false)
    assert ["ask-" <> ^ref, "item-" <> ^first, "item-" <> ^second] = waiting_rows(view)
    assert has_element?(view, "#waiting-row-ask-#{ref}[data-group=agents]", "Agent waits")
  end

  defp waiting_rows(view) do
    for "waiting-row-" <> id <-
          view
          |> render()
          |> LazyHTML.from_fragment()
          |> LazyHTML.query("#waiting-index > li")
          |> LazyHTML.attribute("id"),
        do: id
  end

  @tag spec: "ontic.attention.decision_undo"
  test "an answered decision keeps its card with Undo until it goes out, on every open Home", %{
    conn: conn,
    s: s
  } do
    put_env(:home_answered_ms, 50)
    session = Ontic.ToolsHelpers.session!(s.pm)
    row = %{agent_id: s.pm.id, session_id: session.id, project_id: s.triage.id, turn: 1}
    ask = %{topic: "The bridge", question: "Merge it now?", options: ["Yes", "Later"]}
    {:ok, hold} = Ontic.Holds.open_decision_ask(row, ask)
    [one, two] = for _ <- 1..2, do: home(conn)
    card = "#object-decision-#{hold.ref}"
    kept = "#waiting-row-decision-#{hold.ref}-answered"

    # The agent recommends none, so no option stands out.
    for n <- 0..1, do: assert(has_element?(one, "#{card}-opt-#{n}[data-intent=secondary]"))

    one |> element(card <> "-opt-1") |> render_click()

    for page <- [one, two] do
      assert eventually(fn -> has_element?(page, kept, "You chose Later.") end, 5_000)
      refute has_element?(page, "#home-count", "1")
    end

    # It outlasts the time an answered card is kept.
    over? = fn ->
      page = :sys.get_state(one.pid).socket.assigns

      page.home_answered_until == nil and
        Enum.any?(page.home_answered, fn {_, row} -> row.gone? end)
    end

    assert eventually(over?, 5_000)
    assert has_element?(one, kept)

    two |> element(kept <> "-undo") |> render_click()

    for page <- [one, two] do
      assert eventually(fn -> not has_element?(page, kept) end, 5_000)
      assert has_element?(page, card <> "-opt-0")
    end

    one |> element(card <> "-opt-0") |> render_click()
    {:ok, _} = Ontic.Holds.send_answer(hold.id, DateTime.add(DateTime.utc_now(), 7))
    :ok = Attention.broadcast()
    for page <- [one, two], do: assert(eventually(fn -> not has_element?(page, kept) end, 5_000))
    refute has_element?(one, card)
  end

  @tag spec: "ontic.attention.own_words"
  test "a decision's card can be dismissed with a note, and opens its thread", %{conn: conn, s: s} do
    session = Ontic.ToolsHelpers.session!(s.pm)
    row = %{agent_id: s.pm.id, session_id: session.id, project_id: s.triage.id, turn: 1}
    ask = %{topic: "The bridge", question: "Merge it now?", options: ["Yes", "Later"]}
    {:ok, hold} = Ontic.Holds.open_decision_ask(row, ask)
    view = home(conn)
    card = "#object-decision-#{hold.ref}"

    assert has_element?(view, card <> "-open", "Open thread")
    view |> element(card <> "-dismiss", "Dismiss") |> render_click(%{"note" => "Not this week"})

    assert %{status: :denied, result: "Denied (Not this week)."} = Ontic.Holds.get(hold.id)
    refute has_element?(view, card)
  end

  defp waiting_items(view) do
    for "waiting-row-item-" <> id <-
          view
          |> render()
          |> LazyHTML.from_fragment()
          |> LazyHTML.query("#waiting-index > li")
          |> LazyHTML.attribute("id"),
        do: id
  end

  @tag spec: "ontic.attention.routine_confirm"
  @tag spec: "ontic.web.shell.req.keyboard_actions"
  test "the digest offers Confirm N facts beside Thumbs up, with Undo, and a settle moves focus on",
       %{conn: conn, s: s} do
    run = Ontic.BackfillHelper.run!(s.triage)
    now = DateTime.utc_now()
    chunk = Ontic.BackfillHelper.chunk!(run, :archive, 1, [{"u1", now}, {"u2", now}])

    facts =
      for n <- 1..2 do
        fact = fact!(s, "routine #{n}", :unreviewed)
        candidate = Ontic.BackfillHelper.candidate!(chunk, "u#{n}", predicate: "note", value: "v")

        {:ok, _} =
          Ledger.transact({:system, :test}, "Merge the candidate", fn _change ->
            {:ok,
             Repo.update!(Ecto.Changeset.change(candidate, status: :merged, fact_id: fact.id))}
          end)

        fact
      end

    digest =
      item!(:digest, "The backfill wrote 2 facts.", %{"backfill_run_id" => run.id},
        project_id: s.triage.id
      )

    mcpd!(fn -> [] end)
    view = home(conn) |> open_row("item-" <> digest.id)
    object = "#object-item-" <> digest.id

    assert has_element?(view, "#{object}-routine", "2 facts from the backfill look routine.")

    assert has_element?(
             view,
             "#{object}-routine-confirm[data-intent=reversible]",
             "Confirm 2 facts"
           )

    assert has_element?(
             view,
             "#{object}-routine-review[href='/projects/#{s.triage.slug}?review=unreviewed']"
           )

    # a may click the digest's thumbs up, which Undo reverses.
    assert has_element?(view, "#{object}-thumbs[data-key-approve][data-intent=irreversible]")

    view |> element("#{object}-routine-confirm") |> render_click()
    assert Enum.map(facts, &review/1) == [:confirmed, :confirmed]
    assert Pending.get(digest.id).status == :open
    assert has_element?(view, "#att-toast-text", "Confirmed 2 facts.")
    refute has_element?(view, "#{object}-routine")

    view |> element("#att-toast-undo") |> render_click()
    assert Enum.map(facts, &review/1) == [:unreviewed, :unreviewed]
    assert has_element?(view, "#{object}-routine-confirm")

    view |> element("#{object}-thumbs") |> render_click()
    assert_push_event(view, "att_settled", %{id: "item-" <> _})
  end

  ## Conflicts

  # The two pairs on the owner's 2026-12-07 screenshot: the same status in
  # different detail, from different sources.
  @org_live "Live since 10-17 with all 80 UF and CF client pages, 13 days before the 10-30 target"
  @org_shipped "Shipped to prod on Cedar 0.98.0, live in the prod Slack app since 10:27Z on 2026-10-17; epic cedar-srj closed. Only Owner and Zuri can use it."
  @janet_idle "Idle since Wed 2026-09-09 22:26 UTC (18:26 EDT); no suggestions written since. Reason unknown, ask Zuri."
  @janet_stopped "Stopped writing suggestions since Wed Sep 9 (about 1,700 in Aug–Sep before); cause unknown, to ask Zuri"

  defp screenshot_conflicts!(triage) do
    status = fn actor, name, value, at, sources ->
      {:ok, node} =
        Ontology.create_node(:owner, %{kind: "decision", name: name, project_id: triage.id})

      {:ok, %{fact: fact}} =
        Ontology.assert(actor, %{
          subject_id: node.id,
          predicate: "status",
          value: value,
          project_id: triage.id,
          valid_from: at,
          sources: sources
        })

      fact
    end

    slack = [%{kind: :slack_message, locator: %{channel: "C0BJ5MW8Y3Z", ts: "1760780000.000100"}}]
    archive = [%{kind: :archive_turn, locator: %{archive: "triage-chief", chunk: 12}}]
    fixture = {:system, :fixture}

    %{
      org: [
        status.(fixture, "/expense-policy", @org_live, ~U[2026-10-18 15:00:00Z], slack),
        status.(fixture, "/expense-policy", @org_shipped, ~U[2026-10-17 15:00:00Z], archive)
      ],
      janet: [
        status.({:backfill, "run-1"}, "Janet", @janet_idle, nil, []),
        status.(fixture, "Janet", @janet_stopped, ~U[2026-09-10 15:00:00Z], slack)
      ]
    }
  end

  defp conflict_row(title),
    do: Enum.find(Attention.state().rows, &(&1.kind == :conflict and &1.title == title))

  defp standing(fact) do
    Repo.all(
      from f in Fact,
        where:
          f.subject_id == ^fact.subject_id and f.predicate == ^fact.predicate and
            is_nil(f.retired_at) and f.status != :replaced
    )
  end

  @tag spec: "ontic.attention.conflict_object"
  @tag spec: "ontic.attention.scn.combine_on_home"
  test "a conflict's object names its sides by source and date, and Combine saves one value",
       %{conn: conn, s: s} do
    %{org: [live, shipped], janet: [idle, stopped]} = screenshot_conflicts!(s.triage)
    mcpd!(fn -> [] end)
    view = home(conn)
    org = "#object-" <> conflict_row("/expense-policy status").id
    janet = "#object-" <> conflict_row("Janet status").id

    html = view |> element(org) |> render()
    for fact <- [live, shipped, idle, stopped], do: refute(html =~ fact.ref)
    refute html =~ ~r/\bf-[0-9a-z]{7}\b/

    assert has_element?(view, "#{org}-side-a", @org_live)
    assert has_element?(view, "#{org}-from-a", "Slack, Oct 18")
    assert has_element?(view, "#{org}-from-b", "Archived conversation, Oct 17")
    assert has_element?(view, "#{janet}-from-a", "Backfill, ")
    assert has_element?(view, "#{org}-keep-a", "Keep this one")
    assert has_element?(view, "#{org}-combine[data-intent=secondary]", "Combine")
    refute has_element?(view, "#{org} [data-intent=primary]")
    refute has_element?(view, "#{janet} [data-intent=primary]")

    view |> element("#{org}-combine") |> render_click()
    draft = @org_shipped <> " " <> @org_live <> "."
    assert has_element?(view, "textarea#{org}-combine-text", draft)
    assert has_element?(view, "#{org}-combine-save[data-intent=secondary]", "Save status")
    refute has_element?(view, "#{org}-keep-a")

    view |> element("#{org}-combine-cancel") |> render_click()
    refute has_element?(view, "#{org}-combine-form")

    view |> element("#{org}-combine") |> render_click()
    view |> form("#{org}-combine-form", %{"text" => draft}) |> render_submit()

    assert [%Fact{review: :confirmed, value: ^draft}] = standing(live)
    assert has_element?(view, "#att-toast-text", "Combined into one status.")
    refute has_element?(view, org)
    assert has_element?(view, "#{janet}-keep-a")
    assert has_element?(view, "#{janet}-keep-both")

    # Janet's longer side leads its draft.
    view |> element("#{janet}-combine") |> render_click()

    assert has_element?(
             view,
             "#{janet}-combine-text",
             @janet_idle <> " " <> @janet_stopped <> "."
           )
  end

  ## Proposals

  @behaviour Ontic.Secrets
  @impl Ontic.Secrets
  def screen("Decision: Keep the receipt.\n", _) do
    send(Ontic.Env.get(Ontic.Secrets, [])[:owner], {:checking, self(), Repo.in_transaction?()})

    receive do
      :continue -> :clean
    after
      to_timeout(second: 5) -> {:error, "Check timed out"}
    end
  end

  def screen(_, _), do: :clean

  @tag spec: "ontic.web.threads.req.home_placeholder"
  @tag spec: "ontic.attention.proposal_object"
  @tag spec: "ontic.ontology.req.scribe"
  test "Home approves one Scribe note, undoes it and lets the owner skip it", %{conn: conn} do
    dir = Ontic.TestTmp.dir!("home-scribe")
    {_, 0} = System.cmd("git", ["init", "-q", dir])

    {_, 0} =
      System.cmd("git", [
        "-C",
        dir,
        "-c",
        "user.name=Fixture",
        "-c",
        "user.email=test@example.org",
        "-c",
        "core.hooksPath=/dev/null",
        "commit",
        "--no-gpg-sign",
        "--allow-empty",
        "-qm",
        "Decision: Keep the receipt."
      ])

    {:ok, project} =
      Ontic.Projects.create(:owner, %{name: "Home Scribe", domain: :personal, workdir: dir})

    {:ok, proposal} = Ontic.Scribe.index(project.id, :git_commit, %{})
    mcpd!(fn -> [] end)
    view = home(conn)
    object = "#object-" <> row(:proposal).id
    assert has_element?(view, object, proposal.excerpt)
    use_secrets(impl: __MODULE__, owner: self())
    view |> element("#{object}-approve") |> render_click()
    assert_receive {:checking, checker, false}
    refute checker == view.pid
    assert has_element?(view, "#{object}-approve[disabled]")
    assert has_element?(view, "#{object}-skip[disabled]")
    send(checker, :continue)
    render_async(view)
    fact = Repo.get_by!(Fact, subject_id: project.node_id, predicate: "note")
    assert fact.review == :confirmed
    refute has_element?(view, object)

    view |> element("#att-toast-undo") |> render_click()
    assert Repo.reload!(fact).retired_at
    view |> element("#{object}-skip") |> render_click()
    refute has_element?(view, object)
    assert Pending.get(proposal.item_id).status == :settled

    refute Repo.exists?(
             from f in Fact,
               where:
                 f.subject_id == ^project.node_id and f.predicate == "note" and
                   is_nil(f.retired_at)
           )
  end

  @tag spec: "ontic.attention.proposal_object"
  @tag spec: "ontic.attention.undo_rule"
  @tag spec: "ontic.attention.scn.kind_approval_undo"
  @tag spec: "ontic.ontology.req.kind_approval_undo"
  test "a kind proposal shows what the agent proposed, Approve approves it as the owner, and its toast's Undo takes it back",
       %{conn: conn, s: s} do
    session = session!(s.pm, %{})

    {:ok, _} =
      Ontology.propose_kind(ctx(session).actor, %{
        key: "customer_org",
        label: "Customer org",
        family: :people
      })

    mcpd!(fn -> [] end)
    view = home(conn)
    object = "#object-" <> row(:proposal).id

    assert has_element?(view, "#{object}-proposed", "customer_org")
    assert has_element?(view, "#{object}-proposed", "Customer org")

    view |> element("#{object}-approve") |> render_click()
    assert Repo.get_by!(Ontology.Kind, key: "customer_org").status == :approved
    assert has_element?(view, "#home-lamp", "All clear")
    assert has_element?(view, "#att-toast-text", "Approved.")

    view |> element("#att-toast-undo") |> render_click()
    assert Repo.get_by!(Ontology.Kind, key: "customer_org").status == :proposed
    assert has_element?(view, "#{object}-approve")
    refute has_element?(view, "#att-toast")
  end

  ## Retry

  @tag spec: "ontic.attention.stopped_agent"
  test "Start it again runs a stopped thread again from its row, and the row leaves", %{
    conn: conn,
    log: log
  } do
    usage!([{"claude", "personal", 10}])
    %{agent: env} = env_pm!()
    crashed = %{status: :ended, end_reason: :crashed, ended_at: DateTime.utc_now()}
    id = "stuck-" <> session!(env, crashed).id
    mcpd!(fn -> [] end)
    view = home(conn)
    open_row(view, id)
    assert has_element?(view, "#object-#{id}", "Its program ended in the middle of the work.")
    refute has_element?(view, "#object-#{id}", "Thumbs up")
    view |> element("#object-#{id}-start", "Start it again") |> render_click()
    render_async(view)
    wait(fn -> length(FakeHarness.starts(log)) == 1 end)
    refute has_element?(view, "#object-" <> id)
    assert row(:stuck_session) == nil
  end

  @tag spec: "ontic.attention.quota_retry"
  test "Mark handled clears a quota turn, with or without a profile to retry on", %{conn: conn} do
    %{agent: env} = env_pm!()

    ended =
      session!(env, %{status: :ended, end_reason: :quota, ended_at: DateTime.utc_now()})

    mcpd!(fn -> [] end)
    view = home(conn)
    id = "quota-" <> ended.id
    open_row(view, id)
    view |> element("#object-#{id}-mark") |> render_click()
    refute has_element?(view, "#waiting-row-" <> id)
    assert row(:quota) == nil
  end

  @tag spec: "ontic.attention.quota_retry"
  @tag spec: "ontic.attention.scn.retry_with_handoff"
  @tag spec: "ontic.domains.req.retry_list"
  @tag spec: "ontic.domains.req.one_launch_path"
  @tag spec: "ontic.domains.scn.disabled_profile_refused"
  @tag spec: "ontic.attention.quota_per_thread"
  @tag spec: "ontic.attention.scn.login_expired_retry"
  test "Retry lists every profile, starts one session on the tapped one, and one that is off starts none",
       %{conn: conn, log: log} do
    usage!([{"claude", "personal", 10}, {"codex", "team", 30}])
    %{agent: env} = env_pm!()

    ended =
      session!(env, %{
        status: :ended,
        end_reason: :quota,
        ended_at: DateTime.utc_now(),
        reset_at: ~U[2026-12-05 14:00:00.000000Z]
      })

    mcpd!(fn -> [] end)
    view = home(conn)
    render_async(view)
    object = "#object-quota-" <> ended.id

    retry = Thread.retry(Thread.load(env.slug), ended)
    [best | _] = retry.allowed

    assert has_element?(
             view,
             "#waiting-row-quota-#{ended.id}-retry",
             "Retry on #{Thread.pair_label(best.harness, best.profile)}"
           )

    open_row(view, "quota-" <> ended.id)
    assert has_element?(view, "#{object}-open[href='/chat/#{env.slug}']", "Open thread")

    offered =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#{object}-controls button[phx-click=att_retry]")
      |> LazyHTML.attribute("phx-value-pair")

    assert offered == Enum.map(retry.allowed, &"#{&1.harness}:#{&1.profile}")

    {:ok, _} = Ontic.Domains.set_profile_disabled(:owner, {:claude, "k3"}, true)

    render_click(view, "att_retry", %{
      "row" => "quota-" <> ended.id,
      "pair" => "claude:k3"
    })

    assert starts(log, env) == []

    view
    |> element("#{object}-controls button[phx-value-pair='#{best.harness}:#{best.profile}']")
    |> render_click()

    wait(fn -> length(starts(log, env)) == 1 end)
    [%{"session" => new}] = starts(log, env)
    assert %Session{harness: harness, profile: profile} = Repo.get!(Session, new)
    assert {harness, profile} == {best.harness, best.profile}
    wait(fn -> Enum.any?(prompts(log, env), &(&1["text"] =~ ThreadLive.retry_text())) end)
    refute has_element?(view, "#object-quota-" <> ended.id)
  end

  ## The lead line

  @tag spec: "ontic.attention.backlog_tripwire"
  @tag spec: "ontic.attention.uncited_lead_line"
  @tag spec: "ontic.attention.scn.twenty_one_old"
  @tag spec: "ontic.attention.scn.codex_uncited"
  @tag spec: "ontic.attention.scn.twenty_old"
  @tag spec: "ontic.attention.scn.no_uncited"
  @tag spec: "ontic.attention.six_sources"
  test "the lead line names a backlog over 20 by kind, and uncited turns stand with their program on MCP",
       %{
         conn: conn,
         s: s
       } do
    old = DateTime.add(DateTime.utc_now(), -4, :day)

    items =
      for {kind, n} <- [report: 12, conflict: 6, proposal: 3],
          _ <- 1..n,
          do: item!(kind, "#{kind} item", %{"fact_ids" => [Ecto.UUID.generate()]}, at: old)

    mcpd!(fn -> [] end)
    codex = session!(s.pm, %{harness: :codex, profile: "work", turn: 0})

    for seq <- 1..2,
        do:
          Repo.insert!(%Turn{
            session_id: codex.id,
            seq: seq,
            by: :owner,
            started_at: DateTime.utc_now(),
            uncited: true
          })

    Repo.insert!(%Turn{
      session_id: codex.id,
      seq: 3,
      by: :owner,
      started_at: DateTime.add(DateTime.utc_now(), -8, :day),
      inserted_at: DateTime.add(DateTime.utc_now(), -8, :day),
      uncited: true
    })

    view = home(conn)

    assert has_element?(
             view,
             "#home-backlog",
             "21 items have waited more than 3 days: 12 reports, 6 conflicts and 3 proposals."
           )

    refute render(view) =~ "did not say which of Ontic's facts"

    mcp = fn ->
      {:ok, mcp, _html} = live(conn, ~p"/instances?tab=mcp")
      render_async(mcp)
      mcp
    end

    page = mcp.()
    assert has_element?(page, "#uncited-codex", "In 2 turns of the last 7 days it did not say")
    assert has_element?(page, "#uncited-codex", "The old replies stay as they are.")
    assert has_element?(page, "#rerun-codex", "Re-run acceptance")
    refute has_element?(page, "#uncited-claude")

    {:ok, _} = Pending.settle(:owner, hd(items).id)
    Repo.update_all(from(t in Turn, where: t.session_id == ^codex.id), set: [uncited: false])

    view = home(conn)
    refute has_element?(view, "#home-backlog")
    refute has_element?(mcp.(), "[id^=uncited-]")
  end

  @tag spec: "ontic.web.shell.req.agent_marks"
  @tag spec: "ontic.web.shell.req.worker_pick"
  @tag spec: "ontic.web.shell.req.presence_words"
  @tag spec: "ontic.web.threads.req.thread_lists"
  test "a worker's ask, tool hold and draft wear its stored pick and name it by its ref on home, pinned and in its thread",
       %{conn: conn, s: s} do
    # A worker's holds carry the Worker template's agent_id; they name and
    # mark their worker through its session. Their sentences name it by its
    # ref: a ticket's title is an imperative and reads as an order.
    session = session!(s.worker, %{kind: :worker, ticket_ref: "bw-ev4", status: :running})
    pick = Ontic.Agents.Icon.mark_for(Ontic.Agents.get("triage-pm"))
    title = "Stop the worker board sync"

    {:ok, _} =
      Ledger.transact({:system, :test}, "A worker with a pick", fn _change ->
        {:ok,
         Repo.insert!(
           struct!(
             Ontic.Workers.Worker,
             Map.merge(
               %{
                 ticket_ref: "bw-ev4",
                 title: title,
                 board: "triage",
                 repo: "/tmp/triage",
                 status: :started,
                 session_ids: []
               },
               Ontic.Agents.Icon.to_fields(pick)
             )
           )
         )}
      end)

    hold = fn n, kind ->
      {:ok, {_change, hold}} =
        Ledger.transact({:system, :test}, "A worker hold", fn _change ->
          {:ok,
           Repo.insert!(%Hold{
             n: n,
             ref: "h-#{n}",
             kind: kind,
             tool: "Bash",
             target: "rm -rf build",
             payload: %{"command" => "rm -rf build"},
             status: :pending,
             agent_id: s.worker.id,
             session_id: session.id
           })}
        end)

      hold
    end

    ask = hold.(9101, :ask)
    tool = hold.(9102, :tool)

    # The Worker template drafts nothing itself, so a chat agent's draft
    # moves to the worker's session.
    draft =
      s.pm
      |> session!(%{turn: 2})
      |> draft!([])
      |> set!(agent_id: s.worker.id, session_id: session.id)

    ids = [
      Row.dom_id(["ask", ask.ref]),
      Row.dom_id(["hold", tool.ref]),
      Row.dom_id(["hold", draft.ref])
    ]

    whos =
      for %Row{data: %{hold: %Hold{session_id: id}}} = row <- Attention.state(cards: []).rows,
          id == session.id,
          do: row.who

    assert whos == List.duplicate(%{name: "The bw-ev4 worker", pick: pick}, 3)

    shape = Enum.at(Ontic.Agents.Icon.shape_ids(), pick.shape)
    view = home(conn)

    for id <- ids do
      assert has_element?(view, "#waiting-row-#{id} [data-mark=pick] svg[data-shape=#{shape}]")
      assert has_element?(view, "#object-#{id} [data-mark=pick] svg[data-shape=#{shape}]")
      refute has_element?(view, "#object-#{id} [data-mark=template]")

      # The title names its thread in the head, and no sentence.
      assert has_element?(view, "#object-#{id}-thread[href='/chat/bw-ev4']", title)
      for tag <- ~w(p dd b), do: refute(has_element?(view, "#object-#{id} #{tag}", title))
    end

    ask_id = "#object-ask-#{ask.ref}"
    assert has_element?(view, ask_id <> "-asked", ~r/^\s*The bw-ev4 worker asked/)
    refute has_element?(view, ask_id <> "-title")
    assert has_element?(view, ask_id, "Nothing runs. The bw-ev4 worker reads that you said no.")

    assert has_element?(
             view,
             "#object-hold-#{tool.ref}-asked",
             "The bw-ev4 worker tried to run it"
           )

    assert has_element?(
             view,
             "#object-#{Row.dom_id(["hold", draft.ref])}",
             "The bw-ev4 worker wrote this draft."
           )

    assert has_element?(
             view,
             "#object-#{Row.dom_id(["hold", draft.ref])}",
             "Nothing is sent. The bw-ev4 worker reads that you said no."
           )

    {:ok, chat, _html} = live(conn, ~p"/chat/bw-ev4?item=#{ask.ref}")
    render_async(chat)
    refute has_element?(chat, "#pinned-item")
    assert has_element?(chat, "#thread-mark[data-mark=pick] svg[data-shape=#{shape}]")
    assert has_element?(chat, "#wb-ask-#{ask.ref} [data-mark=pick] svg[data-shape=#{shape}]")
    refute has_element?(chat, "#wb-ask-#{ask.ref} [data-mark=template]")
    refute has_element?(chat, "#entry-ask-#{ask.ref}", title)
    refute has_element?(chat, "#wb-ask-#{ask.ref}", title)

    assert has_element?(
             chat,
             "#wb-ask-#{ask.ref}-asked",
             ~r/^\s*The bw-ev4 worker asked/
           )

    assert has_element?(
             chat,
             "#wb-ask-#{ask.ref}",
             "Nothing runs. The bw-ev4 worker reads that you said no."
           )

    # In its own thread too, where the thread's name is the ticket's title.
    thread = OnticWeb.ThreadLive.Thread.load("bw-ev4")
    assert thread.name == title

    in_thread =
      render_component(&OnticWeb.ObjectComponents.object/1,
        entry: OnticWeb.ThreadLive.Entries.hold_entry(ask),
        thread: thread
      )
      |> LazyHTML.from_fragment()

    assert in_thread |> LazyHTML.query("#ask-#{ask.ref}-asked") |> LazyHTML.text() =~
             ~r/^\s*The bw-ev4 worker asked/

    refute LazyHTML.text(in_thread) =~ title
  end

  @tag spec: "ontic.web.threads.req.one_home_tick"
  @tag spec: "ontic.web.threads.scenario.one_tick_after_round_trips"
  @tag spec: "ontic.attention.home_ticks"
  @tag spec: "ontic.attention.scn.home_tick_cost"
  @tag spec: "ontic.attention.scn.live_agent_presence"
  test "three trips away and back leave a single tick with one query", %{
    conn: conn
  } do
    view = home(conn)
    tick = fn -> :sys.get_state(view.pid).socket.assigns.home_tick end

    ticks =
      for _trip <- 1..3, reduce: [tick.()] do
        ticks ->
          render_patch(view, ~p"/chat/triage-pm")
          assert tick.() == nil
          render_patch(view, ~p"/")
          [tick.() | ticks]
      end

    [{token, timer} | stale] = ticks
    assert length(Enum.uniq_by(ticks, &elem(&1, 0))) == 4
    assert Process.read_timer(timer) > 0
    for {_token, old} <- stale, do: refute(Process.read_timer(old))

    # A tick from an earlier visit reloads nothing and schedules nothing.
    for {old, _timer} <- stale, do: send(view.pid, {:att_tick, old})
    assert tick.() == {token, timer}

    query_tag = make_ref()
    handler = {__MODULE__, query_tag}

    :ok =
      :telemetry.attach(
        handler,
        [:ontic, :repo, :query],
        fn _event, _measurements, _metadata, {test, live, tag} ->
          if self() == live, do: send(test, tag)
        end,
        {self(), view.pid, query_tag}
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    Process.cancel_timer(timer)
    send(view.pid, {:att_tick, token})
    assert {^token, next} = tick.()
    assert_received ^query_tag
    refute_received ^query_tag
    assert next != timer and Process.read_timer(next) > 0
  end

  @tag spec: "ontic.web.threads.req.question_card"
  test "an agent's question is answered on Home, and its row opens the thread with it pinned",
       %{conn: conn, s: s} do
    session = session!(s.pm, %{})

    {:ok, _} =
      Ledger.transact({:system, :test}, "A question", fn _change ->
        {:ok,
         Repo.insert!(%Hold{
           n: 291,
           ref: "h-291",
           kind: :question,
           tool: "AskUserQuestion",
           target: "Which color should the button be?",
           payload: %{
             "request_id" => "req-1",
             "questions" => [
               %{
                 "id" => "Which color should the button be?",
                 "header" => "Color",
                 "question" => "Which color should the button be?",
                 "options" => [%{"label" => "Red"}, %{"label" => "Blue"}],
                 "multiple" => false,
                 "other" => true,
                 "secret" => false
               },
               %{
                 "id" => "When should it ship?",
                 "header" => "Ship",
                 "question" => "When should it ship?",
                 "options" => [%{"label" => "Today"}],
                 "multiple" => false,
                 "other" => false,
                 "secret" => false
               }
             ]
           },
           status: :pending,
           agent_id: s.pm.id,
           session_id: session.id
         })}
      end)

    Attention.refresh()
    view = home(conn)

    # The row names the first question and how many follow, never "Answer:"
    # beside its own Answer button.
    assert %{group: :decide, title: "Which color should the button be? (and 1 more)"} =
             row(:question)

    id = row(:question).id

    assert has_element?(
             view,
             "#waiting-row-#{id}-open",
             "Which color should the button be? (and 1 more)"
           )

    assert has_element?(
             view,
             ~s(#waiting-row-#{id}-answer[href="/chat/triage-pm?item=h-291"]),
             "Answer"
           )

    # Its card takes the answer, as the card of a linked machine does.
    card = "#object-question-h-291"
    other = home(conn)

    for page <- [view, other] do
      page |> element("#waiting-row-#{id}-open") |> render_click()
      assert has_element?(page, card <> "-q-0", "Which color should the button be?")
      assert has_element?(page, card <> "-q-1", "When should it ship?")
      assert has_element?(page, card <> "-dismiss", "Dismiss")
      open = ~s(#{card}-open[href="/chat/triage-pm?item=h-291"])
      assert has_element?(page, open, "Open thread")
    end

    # Its session is gone, so Ontic withdraws it, and the card open elsewhere closes too.
    view |> element(card <> "-form") |> render_submit(%{"note" => "Red, today"})
    assert %Hold{status: :withdrawn} = Repo.get_by!(Hold, ref: "h-291")
    Attention.broadcast()

    for page <- [view, other],
        do: assert(eventually(fn -> not has_element?(page, card <> "-form") end, 5_000))
  end

  @tag spec: "ontic.attention.restart_sessions"
  @tag spec: "ontic.agents.restart_outdated"
  test "the change card restarts only outdated chats for its agent", %{conn: conn} do
    mcpd!(fn -> [] end)
    %{agent: agent, project: project} = env_pm!()
    project = %{project | lead_agent_id: agent.id}
    {:ok, thread} = Ontic.Threads.create(project, %{title: "Side"}, by: :owner)
    old = session!(agent, %{status: :idle, turn: 0})
    side = session!(agent, %{status: :idle, thread_id: thread.id, turn: 0})

    {:ok, %{agent: sibling}} =
      Ontic.Agents.create(:owner, %{
        name: "Sibling",
        slug: "sibling",
        kind: :chat,
        harness: :claude,
        model: "opus",
        profile: "personal",
        permission: :ask
      })

    other = session!(sibling, %{status: :idle, turn: 0})

    {:ok, _} =
      Ontic.Agents.update(:owner, sibling, %{instructions: "Also changed"}, sibling.version)

    helper = session!(agent, %{kind: :helper, status: :idle, turn: 0})
    worker = session!(agent, %{kind: :worker, status: :idle, ticket_ref: "test-1", turn: 0})

    {:ok, _} =
      Ontic.Agents.update(:owner, agent, %{instructions: "New instructions"}, agent.version)

    {:ok, second} = Ontic.Threads.create(project, %{title: "Current"}, by: :owner)
    current = session!(agent, %{status: :idle, thread_id: second.id, turn: 0})

    item =
      item!(:agent_changed, "Instructions changed", %{"agent_id" => agent.id, "version" => 2})

    id = Row.dom_id(["item", item.id])
    view = home(conn) |> open_row(id)
    assert Repo.reload!(old).status == :idle
    view |> element("#object-#{id}-restart") |> render_click()
    assert has_element?(view, "#object-#{id}-restore")
    refute has_element?(view, "#object-#{id}-restart")
    for row <- [old, side], do: assert(Repo.reload!(row).end_reason == :restarted)
    for row <- [other, current, worker, helper], do: assert(Repo.reload!(row).status == :idle)
  end

  @tag spec: "ontic.attention.restart_sessions"
  test "Restart its sessions leaves the open card when the last outdated chat ends", %{conn: conn} do
    mcpd!(fn -> [] end)
    %{agent: agent} = env_pm!()
    old = session!(agent, %{status: :idle, turn: 0})
    {:ok, _} = Ontic.Agents.update(:owner, agent, %{instructions: "New"}, agent.version)
    item = item!(:agent_changed, "Instructions changed", %{"agent_id" => agent.id})
    id = Row.dom_id(["item", item.id])
    view = home(conn) |> open_row(id)

    assert has_element?(
             view,
             "#object-#{id}-restart[data-intent=tertiary]",
             "Restart its sessions"
           )

    assert has_element?(view, "#object-#{id}-open[href='/chat/#{agent.slug}']", "Open thread")

    Ontic.Runtime.Records.end_row!(old, :restarted, DateTime.utc_now())
    send(view.pid, {:ledger_changed, %{tables: ["sessions"]}})
    send(view.pid, :flush_home_refresh)
    refute has_element?(view, "#object-#{id}-restart")
    assert has_element?(view, "#object-#{id}-settle")
  end

  @tag spec: "ontic.attention.restart_sessions"
  test "a change to an agent or a project can be kept, and Undo brings it back", %{conn: conn} do
    mcpd!(fn -> [] end)
    %{agent: agent, project: project} = env_pm!()

    for refs <- [%{"agent_id" => agent.id}, %{"project_id" => project.id}] do
      item = item!(:agent_changed, "Changed", refs)
      id = Row.dom_id(["item", item.id])
      object = "#object-" <> id
      view = home(conn) |> open_row(id)

      refute has_element?(view, object <> "-restart")
      assert has_element?(view, object <> "-restore[data-intent=tertiary]", "Restore")

      assert has_element?(
               view,
               object <> "-settle:not([data-intent=tertiary])",
               "Keep the change"
             )

      view |> element(object <> "-settle") |> render_click()
      assert Pending.get(item.id).status == :settled
      assert has_element?(view, "#att-toast-text", "Kept the change.")

      view |> element("#att-toast-undo") |> render_click()
      assert Pending.get(item.id).status == :open
      assert has_element?(view, "#waiting-row-" <> id)
    end
  end

  @tag spec: "ontic.attention.restart_sessions"
  test "the card of a change says what it was and what it is now", %{conn: conn} do
    mcpd!(fn -> [] end)

    refs = %{
      "fields" => ["name"],
      "from" => %{"name" => "Case PM"},
      "to" => %{"name" => "Env PM"}
    }

    item = item!(:agent_changed, "Changed", refs)
    id = Row.dom_id(["item", item.id])
    view = home(conn) |> open_row(id)

    for {word, text} <- [{"Was", "Case PM"}, {"Now", "Env PM"}],
        do: assert(has_element?(view, "#object-#{id}-changes dd", ~r/#{word}\s+#{text}/))
  end

  @tag spec: "ontic.attention.restart_sessions"
  test "a changed fact keeps its own two buttons", %{conn: conn} do
    mcpd!(fn -> [] end)
    item = item!(:agent_changed, "Changed a fact", %{"fact_id" => Ecto.UUID.generate()})
    id = Row.dom_id(["item", item.id])
    view = home(conn) |> open_row(id)

    assert has_element?(view, "#object-#{id}-override[data-intent=tertiary]")
    assert has_element?(view, "#object-#{id}-confirm:not([data-intent=tertiary])")

    for gone <- ~w(settle restore restart),
        do: refute(has_element?(view, "#object-#{id}-#{gone}"))
  end

  ## Cards the owner puts away

  @summary "Check that the breaker thresholds hold after tonight's deploy, then report back to the team."

  defp promise!(attrs) do
    Repo.insert!(struct!(%Promise{summary: @summary, status: :blocked, domain: :personal}, attrs))
  end

  @tag spec: "ontic.attention.dismiss_commitment"
  test "a blocked promise shows its words, and Dismiss cancels it with Undo", %{conn: conn, s: s} do
    mcpd!(fn -> [] end)
    asker = session!(s.pm, %{status: :idle, turn: 0})
    promise = promise!(%{session_id: asker.id, agent_id: s.pm.id})
    id = Row.dom_id(["commitment", promise.id])
    object = "#object-" <> id
    view = home(conn)

    assert visible(view, "#waiting-row-#{id}-open") =~ @summary
    assert has_element?(view, "#waiting-row-#{id}-retry", "Retry")

    open_row(view, id)
    assert visible(view, object) =~ @summary
    assert has_element?(view, object <> "-retry:not([data-intent=tertiary])")

    view |> element(object <> "-dismiss[data-intent=tertiary]", "Dismiss") |> render_click()
    assert %{status: :cancelled, resolved_at: %DateTime{}} = Repo.reload!(promise)
    assert has_element?(view, "#att-toast-text", "Dismissed.")
    assert row(:failed_commitment) == nil

    view |> element("#att-toast-undo") |> render_click()
    assert %{status: :blocked, resolved_at: nil} = Repo.reload!(promise)
    assert has_element?(view, "#waiting-row-" <> id)
    refute Repo.exists?(from r in Ontic.Runtime.Inbox.Row, where: r.session_id == ^asker.id)
  end

  @tag spec: "ontic.attention.dismiss_commitment"
  test "Dismiss on a ticket's commitment cancels the newest instruction alone, with Undo", %{
    conn: conn,
    s: s
  } do
    mcpd!(fn -> [] end)

    commitment = fn revision ->
      Repo.insert!(%Commitment{
        project_id: s.triage.id,
        owner_id: s.pm.id,
        board: "/tmp/board",
        ticket: "tri-88",
        revision: revision,
        instruction: "accept",
        outcome: "Fix the flaky spec",
        source: "/chat/triage-pm",
        request_id: "req-#{System.unique_integer([:positive])}",
        quote: "Start tri-88",
        approved: true,
        failure: "PM delivery failed"
      })
    end

    first = commitment.(1)
    failed = commitment.(2)
    id = Row.dom_id(["commitment", failed.id])
    view = home(conn) |> open_row(id)

    view |> element("#object-#{id}-dismiss") |> render_click()
    assert %{cancelled_at: %DateTime{}} = Repo.reload!(failed)
    assert Repo.reload!(first).cancelled_at == nil
    refute has_element?(view, "#waiting-row-#{id}[data-answered=false]")

    view |> element("#att-toast-undo") |> render_click()
    assert Repo.reload!(failed).cancelled_at == nil
    assert has_element?(view, "#waiting-row-" <> id)

    commitment.(3)
    assert Commitment.dismiss(failed.id) == {:error, :changed_since}
  end

  @tag spec: "ontic.evals.grade_run_item"
  test "Skip puts a run to grade away with Undo", %{
    conn: conn,
    s: s
  } do
    mcpd!(fn -> [] end)
    grade = item!(:grade_run, "Grade the acceptance run", %{}, project_id: s.triage.id)
    id = Row.dom_id(["item", grade.id])
    view = home(conn)

    view |> element("#waiting-row-#{id}-skip", "Skip") |> render_click()
    assert Pending.get(grade.id).status == :settled
    assert has_element?(view, "#att-toast-text", "Skipped.")

    view |> element("#att-toast-undo") |> render_click()
    assert Pending.get(grade.id).status == :open
    assert has_element?(view, "#waiting-row-" <> id)
  end
end
