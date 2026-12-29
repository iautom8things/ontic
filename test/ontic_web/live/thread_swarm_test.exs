defmodule OnticWeb.ThreadSwarmTest do
  # A swarm on the page of the thread that coordinates it (ontic.web.threads) and in the
  # sidebar (ontic.web.shell), on the fake harness.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [await_event: 2, eventually: 1, eventually: 2]

  alias Ontic.{Agents, Attachments, FakeHarness, Repo, Runtime, ToolsHelpers}
  alias Ontic.Swarms.{Member, Mention, Post, Swarm}
  alias Ontic.Workers.Worker

  setup :register_and_log_in_owner

  setup do
    owner = self()
    ToolsHelpers.clean_secrets(%{})
    seeded = ToolsHelpers.seed!()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)

    swarm = Repo.insert!(%Swarm{goal: "prices in francs", domain: :work})

    Repo.insert!(%Member{
      swarm_id: swarm.id,
      handle: "lead",
      role: :coordinator,
      target_type: :agent,
      target_id: seeded.pm.id
    })

    %{s: seeded, swarm: swarm}
  end

  # A worker of the swarm, with a session that stands at `status`.
  defp member!(%{s: s, swarm: swarm}, handle, status, starter \\ nil) do
    ref = "pay-" <> handle

    session =
      ToolsHelpers.session!(Agents.get("worker"), %{
        kind: :worker,
        ticket_ref: ref,
        project_id: s.triage.id,
        status: status
      })

    {:ok, _change} =
      Ontic.Ledger.transact(:owner, "Add a member's worker", fn _change ->
        {:ok,
         Repo.insert!(%Worker{
           ticket_ref: ref,
           board: "/tmp/b",
           repo: "/tmp/b",
           title: "Work of " <> handle,
           project_id: s.triage.id,
           status: :started,
           started_by_agent_id: s.pm.id,
           started_by_session_id: starter,
           session_id: session.id,
           session_ids: [session.id]
         })}
      end)

    Repo.insert!(%Member{
      swarm_id: swarm.id,
      handle: handle,
      role: :author,
      target_type: :worker,
      target_id: ref
    })
  end

  defp start_call(view, pm, swarm) do
    file = Path.join(Ontic.TestTmp.dir!("swarm-replay"), "swarm.jsonl")

    events = [
      %{event: "tool_started", call_id: "c-swarm", name: "mcp__ontic__swarm.start", input: %{}},
      %{
        event: "tool_updated",
        call_id: "c-swarm",
        status: "completed",
        output: Jason.encode!(%{swarm: swarm.id, members: []})
      }
    ]

    File.write!(file, Enum.map_join(events, "\n", &Jason.encode!/1))
    :ok = Runtime.send_message(pm, "m-swarm", "!replay #{file}\n!hang")
    assert eventually(fn -> has_element?(view, "#swarm-" <> swarm.id) end, 5_000)
  end

  @tag spec: ["ontic.web.threads.req.swarm_card", "ontic.web.shell.req.swarm_rows"]
  test "the card stands where the swarm began, follows its board and lists the rest on a click",
       %{conn: conn, s: s, swarm: swarm} = context do
    {:ok, pm} = Runtime.start_session(s.pm, kind: :chat)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(pm))
    await_event(pm, {:session_started, _})
    member!(context, "rates", :running, pm)
    for n <- 1..5, do: member!(context, "idle#{n}", :idle, pm)
    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    render_async(view, 5_000)
    refute has_element?(view, "[data-entry=swarm]")

    start_call(view, pm, swarm)
    card = "#swarm-" <> swarm.id
    assert has_element?(view, card, "Swarm on prices in francs")
    assert has_element?(view, "#{card}-rates a[href='/chat/pay-rates']", "Work of rates")
    assert has_element?(view, "#{card}-rates [data-lamp=live]", "Working")
    refute has_element?(view, "#{card}-idle5")
    refute has_element?(view, "#{card}-newest")

    view |> element("#{card}-more", "1 more") |> render_click()
    assert has_element?(view, "#{card}-idle5")
    refute has_element?(view, "#{card}-more")

    # A post shows at once, and what was unfolded stays so.
    author = Repo.get_by!(Member, swarm_id: swarm.id, handle: "rates")

    Repo.insert!(%Post{
      swarm_id: swarm.id,
      n: 1,
      by: :member,
      member_id: author.id,
      text: "At six."
    })

    Phoenix.PubSub.broadcast(Ontic.PubSub, "swarm:" <> swarm.id, {:swarm_changed, swarm.id})
    assert has_element?(view, "#{card}-newest", "At six.")
    assert has_element?(view, "#{card}-idle5")

    # The sidebar names each member by its handle, and no post asks for the owner.
    row = "#thread-row-pay-rates"
    view |> element("#tree-fold-thread-row-triage-pm") |> render_click()
    assert has_element?(view, "#{row} [data-name]", "@rates Work of rates")
    refute has_element?(view, "#rail-needs-you #{row}")

    render_click(view, "inspect_tab", %{"tab" => "work"})
    render_async(view, 5_000)
    assert has_element?(view, "#insp-swarm-#{swarm.id}", "1 working, 5 idle")

    # A deleted board takes its card and its line in Activity with it.
    swarm |> Ecto.Changeset.change(status: :stopped) |> Repo.update!()
    :ok = Ontic.Swarms.delete(Ontic.Workers.owner(), swarm.id)
    assert eventually(fn -> not has_element?(view, card) end)
    refute has_element?(view, "#insp-swarm-" <> swarm.id)
  end

  @tag spec: "ontic.web.threads.req.swarm_card"
  test "Activity shows the swarm of a thread whose card is out of sight, and none without one",
       %{conn: conn, swarm: swarm} = context do
    member!(context, "rates", :running)
    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    render_async(view, 5_000)
    render_click(view, "inspect_tab", %{"tab" => "work"})
    render_async(view, 5_000)
    assert has_element?(view, "#insp-swarm-" <> swarm.id, "Prices in francs")

    # The board fills the page, and Inspector would lie over its close button.
    view |> element("#insp-swarm-#{swarm.id} a", "Open board") |> render_click()
    assert has_element?(view, "#swarm-close")
    refute has_element?(view, "#thread-inspector")
    render_patch(view, ~p"/chat/triage-pm")
    refute has_element?(view, "#swarm-room")
    assert has_element?(view, "#thread-inspector #insp-swarm-" <> swarm.id)

    {:ok, view, _html} = live(conn, ~p"/chat/chief-of-staff")
    render_async(view, 5_000)
    render_click(view, "inspect_tab", %{"tab" => "work"})
    render_async(view, 5_000)
    refute has_element?(view, "#inspector-swarm")
  end

  @tag spec: "ontic.web.threads.req.swarm_board"
  test "the board shows who wrote to whom, a diff as a file, its members and earlier posts",
       %{conn: conn, swarm: swarm} = context do
    member!(context, "rates", :running)
    member!(context, "review", :idle)

    [rates, review] =
      for h <- ~w(rates review), do: Repo.get_by!(Member, swarm_id: swarm.id, handle: h)

    diff = """
    I added `rate_on/2`.

    ```diff
    --- a/lib/rates.ex
    +++ b/lib/rates.ex
    @@ -11,2 +11,2 @@
     def rate(currency)
    -  latest(currency)
    +  rate_on(currency, today())
    ```
    """

    post = fn n, by, member, text ->
      Repo.insert!(%Post{
        swarm_id: swarm.id,
        n: n,
        by: by,
        member_id: member && member.id,
        text: text
      })
    end

    for n <- 1..50, do: post.(n, :member, rates, "Step #{n}.")
    said = post.(51, :member, rates, diff)
    Repo.insert!(%Mention{post_id: said.id, member_id: review.id, depth: 0, state: :woken})
    post.(52, :ontic, nil, "Round limit reached.")

    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm?swarm=#{swarm.id}")
    render_async(view, 5_000)
    assert has_element?(view, "#swarm-room", "Swarm on prices in francs")
    assert has_element?(view, "#swarm-post-51", "@rates")
    assert has_element?(view, "#swarm-post-51 [data-to]", "@review")
    assert has_element?(view, "#swarm-diff-51-1 [data-kind=add]", "rate_on(currency, today())")
    assert has_element?(view, "#swarm-post-51", "lib/rates.ex")
    assert has_element?(view, "#swarm-post-52", "Round limit reached.")
    refute has_element?(view, "#swarm-post-2")

    view |> element("#swarm-earlier") |> render_click()
    assert has_element?(view, "#swarm-post-1", "Step 1.")
    refute has_element?(view, "#swarm-earlier")

    # A new post joins at the end.
    post.(53, :owner, nil, "Use the bank's rounding.")
    Phoenix.PubSub.broadcast(Ontic.PubSub, "swarm:" <> swarm.id, {:swarm_changed, swarm.id})
    assert has_element?(view, "#swarm-post-53", "You")

    view |> element("#swarm-tabs button", "Members") |> render_click()
    assert_patch(view, "/chat/triage-pm?part=members&swarm=#{swarm.id}")
    assert has_element?(view, "#swarm-member-rates a[href='/chat/pay-rates']", "Working")
    refute has_element?(view, "#swarm-form")

    view |> element("#swarm-tabs button", "Artifacts") |> render_click()
    render_async(view, 5_000)
    assert has_element?(view, "#swarm-artifacts-none")

    # Another thread cannot open it, and one that is over takes no post.
    {:ok, other, _html} = live(conn, ~p"/chat/chief-of-staff?swarm=#{swarm.id}")
    refute has_element?(other, "#swarm-room")
    swarm |> Ecto.Changeset.change(status: :finished) |> Repo.update!()
    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm?swarm=#{swarm.id}")
    assert has_element?(view, "#swarm-room", "Finished")
    refute has_element?(view, "#swarm-form")
  end

  @tag spec: "ontic.web.threads.req.swarm_board"
  test "Artifacts shows the pictures each member made", %{conn: conn, swarm: swarm} = context do
    member!(context, "rates", :running)
    member!(context, "review", :idle)
    session = Repo.get_by!(Ontic.Sessions.Session, ticket_ref: "pay-rates")
    output = Jason.encode!(%{path: "/tmp/francs.png", caption: "In francs"})

    Ontic.Turns.check(
      session,
      1,
      [
        {:tool_started, %{call_id: "c1", name: "mcp__ontic__media_generate_image", kind: :tool}},
        {:tool_updated, %{call_id: "c1", status: :completed, summary: ""}}
      ],
      %{"c1" => %{input: %{"prompt" => "The checkout"}, output: output}}
    )

    [%{key: "n-" <> id, content_type: "image"}] =
      Ontic.Artifacts.list({:thread, {:worker, "pay-rates"}})

    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm?swarm=#{swarm.id}&part=artifacts")
    render_async(view, 5_000)
    assert has_element?(view, "#swarm-images-rates a[href='/files/artifacts/#{id}'] img")
    refute has_element?(view, "#swarm-images-review")
    refute has_element?(view, "#swarm-artifacts-none")

    # A read that stopped says so, and never that nothing changed.
    socket = :sys.get_state(view.pid).socket

    {:noreply, socket} =
      OnticWeb.ThreadLive.handle_async({:swarm_found, swarm.id}, {:exit, :killed}, socket)

    assert %{failure: %{error: error}} = socket.assigns.swarm_board.found
    assert error =~ "killed"
  end

  defmodule CrashingDiff do
    @behaviour Ontic.Worktrees.Diff

    @impl true
    def list(root, scope, base, limit) do
      if Path.basename(root) == "rates", do: raise("no such ref")
      Ontic.Worktrees.Diff.Stub.list(root, scope, base, limit)
    end

    @impl true
    defdelegate patch(root, listing, entry), to: Ontic.Worktrees.Diff.Stub
  end

  @tag spec: "ontic.web.threads.req.swarm_board"
  @tag :capture_log
  test "a member whose read crashes has its own failure, and the page and the others stay",
       %{conn: conn, swarm: swarm} = context do
    home = Ontic.TestTmp.dir!("swarm-crash")

    roots =
      for handle <- ~w(rates docs), into: %{} do
        member!(context, handle, :idle)
        root = Path.join(home, handle)
        File.mkdir_p!(root)

        {:ok, _change} =
          Ontic.Ledger.transact(:owner, "Give the worker a worktree", fn _change ->
            Worker
            |> Repo.get_by!(ticket_ref: "pay-" <> handle)
            |> Ecto.Changeset.change(worktree: root)
            |> Repo.update()
          end)

        {root, %{branch: [%{path: "lib/#{handle}.ex", added: 1, deleted: 0}]}}
      end

    Ontic.TestEnv.put(Ontic.Worktrees.Diff, impl: CrashingDiff, answers: roots)
    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm?swarm=#{swarm.id}&part=artifacts")
    render_async(view, 5_000)
    assert has_element?(view, "#swarm-changes-docs", "docs.ex")
    assert has_element?(view, "#swarm-failed-rates", "could not read what @rates changed")
    assert has_element?(view, "#swarm-failed-rates-diagnose")

    Ontic.TestEnv.put(Ontic.Worktrees.Diff, impl: Ontic.Worktrees.Diff.Stub, answers: roots)
    view |> element("#swarm-retry-rates") |> render_click()
    render_async(view, 5_000)
    assert has_element?(view, "#swarm-changes-rates", "rates.ex")
    refute has_element?(view, "#swarm-failed-rates")
  end

  @tag spec: "ontic.web.threads.req.swarm_board"
  test "a post shows its pictures, and a changed file opens with its lines and closes",
       %{conn: conn, swarm: swarm} = context do
    rates = member!(context, "rates", :running)
    root = Ontic.TestTmp.dir!("swarm-rates")

    {:ok, _change} =
      Ontic.Ledger.transact(:owner, "Give the worker a worktree", fn _change ->
        Worker
        |> Repo.get_by!(ticket_ref: "pay-rates")
        |> Ecto.Changeset.change(worktree: root)
        |> Repo.update()
      end)

    Ontic.TestEnv.put(Ontic.Worktrees.Diff,
      impl: Ontic.Worktrees.Diff.Stub,
      answers: %{
        root => %{
          branch: [%{path: "lib/rates.ex", added: 1, deleted: 1}],
          patches: %{"lib/rates.ex" => "@@ -1,1 +1,1 @@\n-latest(currency)\n+rate_on(currency)"}
        }
      }
    )

    png = <<137, "PNG\r\n", 26, 10, 13::32, "IHDR", 40::32, 30::32, 8, 6, 0, 0, 0>>
    session = Repo.get_by!(Ontic.Sessions.Session, ticket_ref: "pay-rates")
    {:ok, %{id: picture}} = Attachments.put(Attachments.scope(session), png, "screen.png")

    change = &%{kind: :change, path: &1, status: :modified, added: 1, deleted: 1}

    image = %{
      kind: :image,
      id: picture,
      name: "picture.png",
      mime: "image/png",
      width: 40,
      height: 30
    }

    for {n, shows} <- [
          {1, [image, change.("lib/rates.ex"), change.("lib/gone.ex")]},
          {2, [image]}
        ] do
      Repo.insert!(%Post{
        swarm_id: swarm.id,
        n: n,
        by: :member,
        member_id: rates.id,
        text: "Francs are in.",
        shows: Ontic.Swarms.Shows.dump(shows)
      })
    end

    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm?swarm=#{swarm.id}")
    render_async(view, 5_000)
    assert has_element?(view, "#swarm-post-1-images img")
    refute has_element?(view, "#swarm-post-1", "rate_on(currency)")

    file = &element(view, "#swarm-post-1 button[phx-value-path='#{&1}']")
    file.("lib/rates.ex") |> render_click()
    render_async(view, 5_000)
    assert has_element?(view, "#swarm-post-1 button[aria-expanded=true]", "lib/rates.ex")
    assert has_element?(view, "#swarm-post-1", "rate_on(currency)")

    file.("lib/rates.ex") |> render_click()
    refute has_element?(view, "#swarm-post-1", "rate_on(currency)")

    # The branch has no such file any more: one sentence says so.
    file.("lib/gone.ex") |> render_click()
    render_async(view, 5_000)
    assert has_element?(view, "#swarm-post-1 [id^=diff-lines-] p", ~r/\w+\.$/)
    refute has_element?(view, "#swarm-post-1", "Loading")

    # Two posts show the picture, and Artifacts has it once.
    view |> element("#swarm-tabs button", "Artifacts") |> render_click()
    render_async(view, 5_000)
    once = view |> element("#swarm-images-rates") |> render() |> LazyHTML.from_fragment()
    assert Enum.count(LazyHTML.query(once, "button[id^=lightbox-][id$=-open]")) == 1

    view |> element("#swarm-room button[phx-value-path='lib/rates.ex']") |> render_click()
    render_async(view, 5_000)
    assert has_element?(view, "#swarm-room", "rate_on(currency)")
  end

  # A worker of the swarm on the linked machine cedar, as cedar's list has it.
  defp cedar!(swarm, status, presence) do
    unless Repo.get_by(Member, swarm_id: swarm.id, handle: "rates") do
      Repo.insert!(%Member{
        swarm_id: swarm.id,
        handle: "rates",
        role: :author,
        target_type: :worker,
        target_id: "far-1",
        peer: "cedar"
      })
    end

    state = if presence == "working", do: "running", else: "ended"

    snapshot =
      Map.merge(Ontic.FleetStub.snapshot(), %{
        "agents" => [
          %{
            "slug" => "far-1",
            "name" => "far-1",
            "presence" => presence,
            "open" => true,
            "harness" => "codex"
          }
        ],
        "workers" => [
          %{
            "ref" => "far-1",
            "title" => "Fetch the rates",
            "state" => state,
            "harness" => "codex"
          }
        ]
      })

    Ontic.FleetStub.peer!("cedar", %{status: status, snapshot: snapshot})
  end

  @tag spec: [
         "ontic.web.threads.req.swarm_card",
         "ontic.web.threads.req.swarm_board",
         "ontic.web.shell.req.swarm_rows"
       ]
  test "a member on a linked machine shows its machine, its state there and its pictures",
       %{conn: conn, swarm: swarm} = context do
    Ontic.FleetStub.use_stub!()
    member!(context, "review", :idle)
    cedar!(swarm, :online, "working")
    rates = Repo.get_by!(Member, swarm_id: swarm.id, handle: "rates")

    Repo.insert!(%Post{
      swarm_id: swarm.id,
      n: 1,
      by: :member,
      member_id: rates.id,
      text: "In francs.",
      shows: %{
        "items" => [
          %{
            "kind" => "image",
            "id" => "a/b.png",
            "name" => "picture.png",
            "mime" => "image/png",
            "width" => 40,
            "height" => 30,
            "machine" => "cedar"
          }
        ]
      }
    })

    there = "/instances/cedar/chat/far-1"
    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm?swarm=#{swarm.id}&part=members")
    render_async(view, 5_000)
    member = "#swarm-member-rates"
    assert has_element?(view, member <> " a[href='#{there}']", "Fetch the rates")
    assert has_element?(view, member <> " a", "Working")
    assert has_element?(view, member <> " [data-instance=cedar]")
    refute has_element?(view, "#swarm-peek-rates")
    assert has_element?(view, "#swarm-peek-review")
    refute has_element?(view, "#swarm-member-review [data-instance]")

    assert has_element?(view, "#swarm-tabs button", "Board")
    view |> element("#swarm-tabs button", "Board") |> render_click()
    assert view |> element("#swarm-post-1-images") |> render() =~ "/instances/cedar/files/a/"

    # Its row stands under its coordinator too, by its handle, and counts there. No other
    # record here says who started it.
    {:ok, threads, _html} = live(conn, ~p"/threads")
    render_async(threads, 5_000)
    row = "#tree-rows-thread-row-triage-pm #peer-thread-cedar--far-1"
    refute has_element?(threads, "#peer-thread-cedar--far-1")
    threads |> element("#tree-fold-thread-row-triage-pm") |> render_click()
    assert has_element?(threads, row, "@rates Fetch the rates")
    assert has_element?(threads, row <> " [data-instance=cedar]")
    assert has_element?(threads, row <> " [data-mark=template]")
    assert has_element?(threads, "[data-active='1'] #tree-count-thread-row-triage-pm")

    # Out of reach nobody knows what it does, and nothing says that it works.
    cedar!(swarm, :offline, "working")
    send(view.pid, :fleet_refreshed)
    view |> element("#swarm-tabs button", "Artifacts") |> render_click()
    render_async(view, 5_000)
    assert view |> element("#swarm-unread-rates") |> render() =~ "cedar does not answer now"
    refute has_element?(view, "#swarm-artifacts-none")
    view |> element("#swarm-tabs button", "Members") |> render_click()
    assert eventually(fn -> has_element?(view, member <> " a", "Off") end, 5_000)

    # A machine that only connects to this one sends no list.
    Ontic.FleetStub.peer!("cedar", %{status: :offline, snapshot: nil})
    send(view.pid, :fleet_refreshed)
    assert eventually(fn -> has_element?(view, member <> " a", "No state") end, 5_000)
  end

  @tag spec: "ontic.web.threads.req.activity_linked_workers"
  test "Activity lists the workers it started on a linked machine and counts those at work",
       %{conn: conn, s: s} do
    Ontic.FleetStub.use_stub!()
    chat = ToolsHelpers.session!(s.pm, %{})

    for ref <- ~w(runs asks rests over) do
      Repo.insert!(%Ontic.Fleet.RemoteNotify{
        peer: "cedar",
        ticket_ref: ref,
        starter_session_id: chat.id,
        starter_agent_id: s.pm.id,
        status: :notified
      })
    end

    states = [runs: "running", asks: "waiting", rests: "idle", over: "merged", other: "running"]

    list = fn status, states ->
      workers = for {ref, state} <- states, do: %{"ref" => "#{ref}", "state" => state}
      snapshot = Map.put(Ontic.FleetStub.snapshot(), "workers", workers)
      Ontic.FleetStub.peer!("cedar", %{status: status, snapshot: snapshot})
    end

    list.(:online, states)
    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    render_async(view, 5_000)
    active = &"#inspector-toggle[aria-label='Activity, #{&1} active']"
    assert has_element?(view, active.(2))

    render_click(view, "inspect_tab", %{"tab" => "work"})
    render_async(view, 5_000)
    row = &"#insp-worker-cedar--#{&1}"
    there = "[href='/instances/cedar/chat/runs']"
    assert has_element?(view, "#inspector-workers " <> row.("runs") <> there, "Working")
    assert has_element?(view, row.("runs") <> " [data-instance=cedar]")
    assert has_element?(view, "#inspector-workers " <> row.("asks"), "Waiting on you")
    assert has_element?(view, "#inspector-idle-workers " <> row.("rests"), "Idle")
    # One that is over, and one that somebody else started, have no row.
    for ref <- ~w(over other), do: refute(has_element?(view, row.(ref)))

    # The number follows the machine's next list, with the rows.
    list.(:online, Keyword.put(states, :runs, "idle"))
    send(view.pid, :fleet_refreshed)
    assert eventually(fn -> has_element?(view, active.(1)) end, 5_000)
    assert has_element?(view, "#inspector-idle-workers " <> row.("runs"))

    # Out of reach nothing counts as at work, and every row stays.
    list.(:offline, states)
    send(view.pid, :fleet_refreshed)
    assert eventually(fn -> has_element?(view, active.(0)) end, 5_000)
    refute has_element?(view, "#inspector-workers")

    for ref <- ~w(runs asks rests),
        do: assert(has_element?(view, "#inspector-offline-workers " <> row.(ref)))
  end

  @tag spec: "ontic.web.threads.req.swarm_board"
  test "a swarm whose board is on another machine says where, and shows no empty board",
       %{conn: conn, swarm: swarm} = context do
    member!(context, "review", :idle)
    swarm |> Ecto.Changeset.change(home: "cedar") |> Repo.update!()
    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm?swarm=#{swarm.id}")
    render_async(view, 5_000)
    assert has_element?(view, "#swarm-home", "The board is on cedar.")
    refute has_element?(view, "#swarm-home-open")
    assert has_element?(view, "#swarm-member-review")
    for gone <- ~w(#swarm-form #swarm-tabs #swarm-empty), do: refute(has_element?(view, gone))
  end

  @tag spec: "ontic.web.threads.req.swarm_board"
  test "the owner stops a running swarm from its board, which can then be deleted",
       %{conn: conn, swarm: swarm} = context do
    for handle <- ~w(rates tax), do: member!(context, handle, :idle)
    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm?swarm=#{swarm.id}")
    render_async(view, 5_000)

    view |> element("#swarm-stop") |> render_click()
    assert has_element?(view, "#swarm-asks", "Its 2 members end work at once.")
    assert has_element?(view, "#swarm-form")
    view |> element("#swarm-keep") |> render_click()
    assert Ontic.Swarms.get(swarm.id).status == :running

    # A question about the stop never turns into one about the board.
    view |> element("#swarm-stop") |> render_click()
    swarm |> Ecto.Changeset.change(status: :finished) |> Repo.update!()
    Phoenix.PubSub.broadcast(Ontic.PubSub, "swarm:" <> swarm.id, {:swarm_changed, swarm.id})
    assert eventually(fn -> has_element?(view, "#swarm-delete") end)
    refute has_element?(view, "#swarm-asks")
    Repo.get!(Swarm, swarm.id) |> Ecto.Changeset.change(status: :running) |> Repo.update!()
    Phoenix.PubSub.broadcast(Ontic.PubSub, "swarm:" <> swarm.id, {:swarm_changed, swarm.id})
    assert eventually(fn -> has_element?(view, "#swarm-stop-now") end)

    view |> element("#swarm-stop-now") |> render_click()
    assert Ontic.Swarms.get(swarm.id).status == :stopped
    for ref <- ~w(pay-rates pay-tax), do: assert(Repo.get_by!(Worker, ticket_ref: ref).stopped_at)
    refute has_element?(view, "#swarm-form")
    assert has_element?(view, "#swarm-delete")
    refute has_element?(view, "#swarm-asks")
  end

  @tag spec: "ontic.web.threads.req.swarm_board"
  test "the owner deletes a board that is over, after it said what goes",
       %{conn: conn, swarm: swarm} = context do
    member!(context, "rates", :idle)

    for n <- 1..2,
        do: Repo.insert!(%Post{swarm_id: swarm.id, n: n, by: :owner, text: "Post #{n}"})

    open = ~p"/chat/triage-pm?swarm=#{swarm.id}"
    {:ok, view, _html} = live(conn, open)
    render_async(view, 5_000)
    refute has_element?(view, "#swarm-delete")

    swarm |> Ecto.Changeset.change(status: :finished) |> Repo.update!()
    {:ok, view, _html} = live(conn, open)
    {:ok, other, _html} = live(conn, open)
    for page <- [view, other], do: render_async(page, 5_000)

    view |> element("#swarm-delete") |> render_click()
    assert has_element?(view, "#swarm-asks", "Its 2 posts and its list of members go.")
    view |> element("#swarm-keep") |> render_click()
    assert has_element?(view, "#swarm-delete")
    assert Ontic.Swarms.get(swarm.id)

    view |> element("#swarm-delete") |> render_click()
    view |> element("#swarm-delete-now") |> render_click()
    assert_patch(view, ~p"/chat/triage-pm")
    refute Ontic.Swarms.get(swarm.id)
    refute has_element?(view, "#swarm-room")
    # A page that had it open closes it too.
    assert eventually(fn -> not has_element?(other, "#swarm-room") end)
    assert Repo.get_by!(Worker, ticket_ref: "pay-rates")
  end

  @tag spec: "ontic.web.threads.req.swarm_board"
  test "the owner's post wakes whom they picked, never a name in the text, and a refusal keeps it",
       %{conn: conn, swarm: swarm} = context do
    for handle <- ~w(rates tax review cart), do: member!(context, handle, :idle)
    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm?swarm=#{swarm.id}")
    render_async(view, 5_000)
    send_post = &render_submit(view, "swarm_post", %{"post" => &1, "to" => &2})

    send_post.("Round like the bank, not like @tax.", "rates")
    assert_push_event(view, "swarm:posted", %{})
    assert has_element?(view, "#swarm-post-1", "Round like the bank")
    assert has_element?(view, "#swarm-post-1 [data-to]", "@rates")
    refute has_element?(view, "#swarm-post-1 [data-to]", "@tax")

    # A name that is no member's is refused before anything is written.
    send_post.("Hello", "nobody")
    refute_push_event(view, "swarm:posted", %{}, 50)
    assert has_element?(view, "#swarm-say", "nobody")
    refute has_element?(view, "#swarm-post-2")

    # Without a name the thread that started it is woken, and the line above the field goes.
    send_post.("Which day counts?", "")
    assert_push_event(view, "swarm:posted", %{})
    assert has_element?(view, "#swarm-post-2", "Which day counts?")
    refute has_element?(view, "#swarm-post-2 [data-to]")
    refute has_element?(view, "#swarm-say")

    send_post.("   ", "")
    refute has_element?(view, "#swarm-post-3")

    assert Enum.map(Ontic.Swarms.posts(swarm.id), &{&1.from, &1.to}) == [
             {:owner, ["rates"]},
             {:owner, []}
           ]
  end
end
