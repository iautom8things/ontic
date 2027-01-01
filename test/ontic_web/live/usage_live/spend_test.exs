defmodule OnticWeb.UsageLive.SpendTest do
  # Spend on /usage: what was used in a time, by what it was for, and its report.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.usage_spend"

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, Ledger, Repo, ToolsHelpers}
  alias Ontic.PrWatcher.Watch
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Lineage
  alias Ontic.Usage.{Entries, Entry, LinkedMachine, LinkedSession, LinkedWork, WorkLinks}
  alias Ontic.Workers.Worker
  alias OnticWeb.DomainFocus
  alias OnticWeb.ThreadLive.Thread
  alias OnticWeb.UsageLive.{Export, Spend}

  doctest OnticWeb.UsageLive.Export

  @month "/usage?tab=spend&period=2026-11"
  @day ~U[2026-11-10 00:00:00.000000Z]
  @repo "harbor/quay"
  @annex "0199a000-0000-7000-8000-00000000000b"

  setup :register_and_log_in_owner
  setup do: ToolsHelpers.seed!()

  defp session!(pm, fields \\ %{}),
    do: ToolsHelpers.session!(pm, Map.merge(%{turn: 0, domain: :work}, fields))

  defp worker!(pm, ref, title, fields \\ %{}) do
    row = %Worker{ticket_ref: ref, title: title, repo: "/r", status: :started, domain: :work}

    {:ok, _} =
      Ledger.transact({:system, :test}, "A worker", fn _change -> {:ok, Repo.insert!(row)} end)

    session!(pm, Map.merge(%{kind: :worker, ticket_ref: ref}, fields))
  end

  defp at(hour), do: DateTime.add(@day, hour, :hour)

  defp used!(session, usd, hour \\ 1, more \\ %{}) do
    usage = Map.merge(%{"cost_usd" => usd, "input" => 100, "cache_read" => 300}, more)
    Entries.add!(session, usage, at(hour))
  end

  defp there!(name, fields \\ %{}) do
    Repo.insert!(%LinkedMachine{id: @annex, name: name, domains: [:work]})
    id = Ecto.UUID.generate(version: 7)
    session = %LinkedSession{id: id, machine: @annex, domain: "work", kind: "worker"}
    Repo.insert!(struct!(session, fields))

    Repo.insert!(%Entry{
      id: id,
      machine: @annex,
      linked_session_id: id,
      bucket_at: at(1),
      harness: "claude",
      profile: "side",
      domain: "work",
      reported_usd: 6.0,
      input: 400
    })

    id
  end

  defp open!(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    view
  end

  defp pick(view, selector) do
    view |> element(selector) |> render_click()
    render_async(view)
    view
  end

  defp texts(view, selector) do
    for item <- view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query(selector),
        do: item |> LazyHTML.text() |> String.split() |> Enum.join(" ")
  end

  defp attribute(view, selector, name) do
    [value] =
      view
      |> element(selector)
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute(name)

    value
  end

  defp csv(view) do
    "data:text/csv;charset=utf-8," <> csv = attribute(view, "#spend-csv", "href")
    csv |> URI.decode() |> String.split("\r\n", trim: true)
  end

  test "a month says what was used and each row's share, and each table adds up to it",
       %{conn: conn, pm: pm} do
    used!(worker!(pm, "quay-1", "Read the moon"), 3.0, 1, %{"output" => 50, "thinking" => 20})
    used!(session!(pm, %{kind: :extractor, project_id: nil}), 1.0)
    used!(session!(pm), 90.0, 24 * 21)

    view = open!(conn, @month)
    assert has_element?(view, "#spend-price", "$4.00")
    assert has_element?(view, "#spend-tokens", "850")
    assert has_element?(view, "#spend-tokens-toggle[aria-expanded=false]", "71% read from cache")
    assert has_element?(view, "#spend-tokens-parts.hidden", "of which 20 thinking")
    assert has_element?(view, "#spend-counts", "2 turns in 2 sessions.")
    # Ontic's own work stands last, also when it is not the cheapest.
    assert [project, "Ontic itself background work" <> ontic] = texts(view, "#spend-table li")
    assert project =~ "Share 75%"
    assert ontic =~ "API price $1.00 Share 25%"

    pick(view, "#spend-by-tickets")
    assert_patch(view, @month <> "&by=tickets")

    assert ["Read the moon quay-1" <> _, "No ticket" <> _] = texts(view, "#spend-table li")
    refute has_element?(view, "#spend-logins")

    # A month of UTC ends with its last day, and a longer time has both.
    pick(view, "#spend-period-all")
    assert_patch(view, "/usage?tab=spend&period=all&by=tickets")
    assert has_element?(view, "#spend-price", "$94")
    assert has_element?(view, "#spend-export-title", ~r/^\s*Summary\s*$/)
    assert has_element?(view, "#spend-copy", "Copy summary")

    assert Spend.range("2026-11") ==
             {~U[2026-11-01 00:00:00.000000Z], ~U[2026-12-01 00:00:00.000000Z]}

    assert %{period: "2026-11", by: "projects"} =
             Spend.picks(%{"period" => "2026-11", "by" => "x"})

    this = Calendar.strftime(Date.utc_today(), "%Y-%m")
    assert %{period: ^this} = Spend.picks(%{"period" => "2026-13"})
  end

  test "a login narrows the other tables to it, until it is put away", %{conn: conn, pm: pm} do
    used!(worker!(pm, "quay-1", "Read the moon", %{harness: :claude, profile: "work"}), 3.0)
    used!(worker!(pm, "quay-2", "Name the piers", %{harness: :codex, profile: "team"}), 1.0)

    view = open!(conn, @month)
    assert [_claude, "team" <> _] = texts(view, "#spend-logins li")
    view |> element("#spend-logins li:last-child button") |> render_click()
    assert has_element?(view, "#spend-login", "Subscription: team")
    assert has_element?(view, "#spend-price", "$1.00")
    pick(view, "#spend-by-tickets")
    assert ["Name the piers quay-2" <> row] = texts(view, "#spend-table li")
    assert row =~ "100%"

    # Its own table keeps the others, so that one tap goes to another.
    pick(view, "#spend-by-logins")
    assert [_, _] = texts(view, "#spend-table li")
    assert has_element?(view, "#spend-table li:last-child button[aria-pressed=true]")
    view |> element("#spend-login-off") |> render_click()
    assert_patch(view, @month <> "&by=logins")
    assert has_element?(view, "#spend-price", "$4.00")
  end

  test "a thread shows what it used with its workers alone", %{conn: conn, pm: pm} do
    chat = session!(pm)
    used!(chat, 2.0)

    used!(
      session!(pm, %{kind: :helper, parent_session_id: chat.id, root_session_id: chat.id}),
      1.0
    )

    used!(worker!(pm, "quay-1", "Read the moon"), 5.0)

    thread = URI.encode_www_form(Lineage.key_of(chat))
    view = open!(conn, @month <> "&thread=" <> thread)
    assert has_element?(view, "#spend-thread", "Thread: #{pm.name}, with workers")
    assert has_element?(view, "#spend-price", "$3.00")
    pick(view, "#spend-thread-off")
    assert_patch(view, @month)
    assert has_element?(view, "#spend-price", "$8.00")
  end

  test "tokens with no known price are in no share, and the page and the report say so",
       %{conn: conn, pm: pm} do
    used!(session!(pm), 2.0)
    Entries.add!(session!(pm), %{"model" => "nobody-1", "input" => 1_200}, at(1))

    view = open!(conn, @month <> "&by=models")
    left_out = "1.2k tokens have no known price and are in no share."
    assert has_element?(view, "#spend-counts", left_out)
    assert ["Nobody 1" <> row, _known] = texts(view, "#spend-table li")
    assert row =~ "No price Share 0%"
    assert has_element?(view, "#spend-export-text", left_out)
  end

  test "the report has the numbers of the page, as text and as CSV", %{conn: conn, pm: pm} do
    worker = worker!(pm, "quay-1", "=SUM(A1), \"Read\"", %{profile: "work"})
    WorkLinks.opened!(worker.id, @repo, 7, at(0))
    used!(worker, 3.0)
    used!(session!(pm, %{project_id: nil, profile: "work"}), 1.0)

    view = open!(conn, @month)
    text = attribute(view, "#spend-copy", "data-copy")
    assert String.starts_with?(text, "November 2026\nAPI price $4.00, 800 tokens\n\nProjects\n")

    assert text =~
             "Pull requests\n   $3.00       75%  harbor/quay #7\n   $1.00       25%  No pull request\n"

    assert String.ends_with?(text, "Subscriptions\n   $4.00      100%  Claude, work\n")
    assert has_element?(view, "#spend-copy [data-copy-label]", "Copy monthly summary")
    assert attribute(view, "#spend-csv", "download") == "spend-2026-11.csv"

    assert ["table,name,tokens,tokens_without_price,api_price_usd,share_percent,date" | rows] =
             csv(view)

    # A spreadsheet reads no name as a formula.
    assert ~s|Tickets,"'=SUM(A1), ""Read"" (quay-1)",400,0,3.00,75.00,| in rows
    assert "Pull requests,No pull request,400,0,1.00,25.00," in rows
    assert "Projects by day,No project,400,0,1.00,,2026-11-10" in rows
    assert Enum.any?(rows, &String.starts_with?(&1, "Machines,"))
    assert Export.csv([]) =~ "table,name"
  end

  test "a pull request opens its details, or GitHub when no watch has it", %{conn: conn, pm: pm} do
    worker = worker!(pm, "quay-1", "Read the moon")
    WorkLinks.opened!(worker.id, @repo, 7, at(0))
    used!(worker, 3.0)

    WorkLinks.ended!(%Watch{
      repo_slug: @repo,
      pr_number: 7,
      status: :merged,
      state_changed_at: at(2)
    })

    WorkLinks.opened!(worker.id, @repo, 8, at(3))
    used!(worker, 1.0, 4)

    Repo.insert!(%Watch{
      repo_slug: @repo,
      pr_number: 7,
      domain: :work,
      target_kind: :worker,
      target_ref: "quay-1",
      status: :merged,
      details: %{"title" => "Read the moon from the table"},
      next_check_at: at(0),
      expires_at: at(0)
    })

    view = open!(conn, @month <> "&by=prs")
    assert ["Read the moon from the table #7" <> _, _] = texts(view, "#spend-table li")
    assert has_element?(view, "#spend-table a[href='https://github.com/harbor/quay/pull/8']")
    view |> element("#spend-table li:first-child button") |> render_click()
    assert has_element?(view, "[id^=pr-details-]", "Read the moon from the table")
  end

  test "a project that keeps specs has a table by them", %{conn: conn, pm: pm} do
    worker = worker!(pm, "quay-1", "Read the moon")
    WorkLinks.opened!(worker.id, @repo, 7, at(0))
    used!(worker, 3.0)
    refute has_element?(open!(conn, @month), "#spend-by-specs")
    view = open!(conn, @month <> "&by=specs")
    assert has_element?(view, "#spend-specs-note", "No project in this time keeps specs")
    refute has_element?(view, "#spend-table")

    dir = Ontic.TestTmp.dir!("spend-specs")
    File.mkdir_p!(Path.join(dir, ".spec/specs"))
    meta = "# The tide\n\nid: quay.tide\nsurface:\n  - tide.ex\n"
    File.write!(Path.join(dir, ".spec/specs/tide.spec.md"), meta)
    File.write!(Path.join(dir, "tide.ex"), "")
    who = ~w(-c user.name=Test -c user.email=test@example.com -c commit.gpgsign=false)

    for args <- [
          ~w(init -q),
          ~w(add -A),
          ["commit", "-qm", "feat: follow the moon (#7)"],
          ~w(update-ref refs/remotes/origin/main HEAD)
        ],
        do: {_, 0} = System.cmd("git", who ++ args, cd: dir, stderr_to_stdout: true)

    Ontic.Repos.Catalog.put_for_test(%{repo_key: @repo, path: dir, display_name: "quay"})
    view = open!(conn, @month)
    pick(view, "#spend-by-specs")
    assert_patch(view, @month <> "&by=specs")
    assert ["The tide" <> row] = texts(view, "#spend-table li")
    assert row =~ "$3.00 Share 100%"

    assert has_element?(
             view,
             "#spend-specs-note",
             "Only projects that keep specs are in this list."
           )

    assert "Specs,The tide (quay.tide),400,0,3.00,100.00," in csv(view)
  end

  test "a linked machine's use is in it, also when the machine is retired", %{conn: conn, pm: pm} do
    used!(session!(pm), 2.0)
    id = there!("annex", %{project_slug: "buoys", project_name: "Buoys", ticket_ref: "buoy-1"})
    link = %LinkedWork{id: Ecto.UUID.generate(version: 7), machine: @annex, session_id: id}

    Repo.insert!(%{
      link
      | repo_slug: @repo,
        pr_number: 9,
        event: :opened,
        title: "Paint",
        at: at(0)
    })

    view = open!(conn, @month <> "&by=machines")
    assert ["annex Retired" <> row, here] = texts(view, "#spend-table li")
    assert row =~ "$6.00 Share 75%"
    assert here =~ Ontic.Instances.name()
    pick(view, "#spend-by-prs")
    assert ["Paint #9" <> _, _] = texts(view, "#spend-table li")
    pick(view, "#spend-by-projects")
    assert ["Buoys" <> _, _] = texts(view, "#spend-table li")

    FleetStub.peer!("annex")
    assert has_element?(open!(conn, @month <> "&by=machines"), "#spend-table li", "annex")
    refute has_element?(open!(conn, @month <> "&by=machines"), "#spend-table", "Retired")

    # Retired the normal way it keeps its entry, with the link off. Off alone is not retired.
    FleetStub.peer!("annex", %{enabled: false})
    refute has_element?(open!(conn, @month <> "&by=machines"), "#spend-table", "Retired")
    Repo.insert!(%Ontic.Projects.Instance{name: "annex", domains: [:work], retired_at: at(0)})
    assert has_element?(open!(conn, @month <> "&by=machines"), "#spend-table li", "annex Retired")
  end

  test "a program that only a linked machine knows has its name alone", %{conn: conn} do
    there!("annex")
    Repo.update_all(Entry, set: [harness: "abacus"])
    view = open!(conn, @month <> "&by=harnesses")
    assert ["abacus" <> _] = texts(view, "#spend-table li")
    assert has_element?(view, "#spend-export-text", "side")
  end

  test "a new period keeps the old numbers dimmed until its own land, a new focus clears them",
       %{conn: conn, pm: pm} do
    used!(session!(pm), 2.0)
    used!(session!(pm, %{domain: :personal, project_id: nil}), 5.0)
    view = open!(conn, @month)
    assert has_element?(view, "#usage-spend > [aria-busy=false]:not([inert])", "$7.00")

    page = view |> element("#spend-period-all") |> render_click() |> LazyHTML.from_fragment()

    assert page |> LazyHTML.query("#usage-spend > [aria-busy=true][inert]") |> LazyHTML.text() =~
             "$7.00"

    render_async(view)
    assert has_element?(view, "#usage-spend > [aria-busy=false]:not([inert])", "$7.00")

    DomainFocus.set(:personal)
    render_async(view)
    assert has_element?(view, "#spend-price", "$5.00")

    pick(view, "#spend-period-1h")
    assert has_element?(view, "#spend-empty", "Nothing was used in this time.")
    refute has_element?(view, "#spend-export")
  end

  defp days(view), do: view |> attribute("#spend-days", "data-days") |> Jason.decode!()

  defp colors(view, selector) do
    for item <- view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query(selector),
        [class] = LazyHTML.attribute(item, "class"),
        do: Enum.find(String.split(class), &(&1 =~ ~r/^bg-(chart-series|edge)/))
  end

  test "the chart has each day by the chosen table, the five dearest in the color of their row",
       %{conn: conn, pm: pm} do
    for n <- 1..7, do: used!(worker!(pm, "quay-#{n}", "Pier #{n}"), 8.0 - n)
    used!(worker!(pm, "quay-8", "Pier 8"), 20.0, 25)

    view = open!(conn, @month <> "&by=tickets")
    days = days(view)
    assert length(days) == 30
    # Pier 8 was used a day later. Piers 1 to 4 have a name, and 5 to 7 are Other.
    assert ["Tue, Nov 10", "$28", "–", "$7.00", "$6.00", "$5.00", "$4.00", "$6.00"] =
             Enum.at(days, 9)

    assert ["Wed, Nov 11", "$20", "$20", "–", "–", "–", "–", "–"] = Enum.at(days, 10)
    assert ["Mon, Nov 30", "$0.00" | _] = List.last(days)
    assert has_element?(view, "#spend-days", "In all")

    key = colors(view, "#spend-days ul i")
    assert [_, _, _, _, _, "bg-edge"] = Enum.uniq(key)
    rows = view |> colors("#spend-table li i") |> Enum.reject(&is_nil/1)
    assert rows == Enum.take(key, 5) ++ List.duplicate("bg-edge", 3)

    # A longer time has a column for each month, and hours have no chart.
    pick(view, "#spend-period-all")
    assert ["November 2026", "$48" | _] = hd(days(view))
    assert has_element?(view, "#spend-days", "API price per month")
    pick(view, "#spend-period-24h")
    refute has_element?(view, "#spend-days")
  end

  describe "Make a report" do
    @describetag spec: "ontic.web.shell.req.usage_report"

    defp report(view) do
      view |> element("#spend-report") |> render_click()
      {path, _flash} = assert_redirect(view)
      %URI{path: "/chat/" <> id, query: query} = URI.parse(path)
      {:ok, snap} = query |> URI.decode_query() |> Map.fetch!("snap") |> OnticWeb.PageSnap.take()
      {domain, ^id} = id |> Thread.load() |> Thread.image_scope(nil)
      {domain, snap}
    end

    defp text_of(%{chip: %{meta: %{id: id}}}) do
      {:ok, path, _mime} = Ontic.Attachments.locate(id, false)
      File.read!(path)
    end

    test "opens a new thread with the CSV and the message, not sent", %{conn: conn, pm: pm} do
      used!(session!(pm), 3.0)
      view = open!(conn, @month)
      view |> element("#spend-report", "Make a report") |> render_click()
      {path, _flash} = assert_redirect(view)

      {:ok, thread, _html} = live(conn, path)
      assert has_element?(thread, "#composer", "spend-2026-11.csv")
      assert_push_event(thread, "composer:prefill", %{text: text})

      assert text =~
               "report with charts of what the agents used in November 2026, as an artifact."

      assert text =~ "The numbers are in the attached spend-2026-11.csv."
      # No agent runs before the owner sends it.
      %URI{path: "/chat/" <> id} = URI.parse(path)
      refute Repo.exists?(from s in Session, where: s.thread_id == ^id)
    end

    test "work numbers open a work thread, personal ones a personal one", %{conn: conn, pm: pm} do
      used!(session!(pm), 3.0)
      used!(session!(pm, %{domain: :personal, project_id: nil}), 5.0)

      assert {:personal, snap} = conn |> open!(@month) |> report()
      assert text_of(snap) =~ "Projects,No project,400,0,5.00,62.50,"

      DomainFocus.set(:work)
      assert {:work, snap} = conn |> open!(@month) |> report()
      assert snap.comment =~ "November 2026 for work, as an artifact."
      assert text_of(snap) =~ "3.00,100.00"
      refute text_of(snap) =~ "5.00"
    end

    test "personal numbers open nothing without a personal login", %{conn: conn, pm: pm} do
      used!(session!(pm, %{domain: :personal, project_id: nil}), 5.0)
      {:ok, _} = Ontic.Domains.set_profile_domain(:owner, {:claude, "personal"}, :work)
      config = Ontic.Env.get(Ontic.Instances.Config, [])
      Ontic.TestEnv.put(Ontic.Instances.Config, Keyword.put(config, :enabled_harnesses, []))
      threads = Repo.aggregate(Ontic.Threads.Thread, :count)
      view = open!(conn, @month)
      view |> element("#spend-report") |> render_click()
      assert has_element?(view, "#spend-report-refused", "this machine has no personal login")
      assert Repo.aggregate(Ontic.Threads.Thread, :count) == threads
    end
  end

  test "a long table shows the first and opens the rest", %{conn: conn, pm: pm} do
    for n <- 1..22, do: used!(worker!(pm, "quay-#{n}", "Pier #{n}"), 1.0)
    view = open!(conn, @month <> "&by=tickets")
    assert length(texts(view, "#spend-table li")) == 20
    view |> element("#spend-all", "Show all 22") |> render_click()
    assert length(texts(view, "#spend-table li")) == 22
  end
end
