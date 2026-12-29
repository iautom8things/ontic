defmodule Ontic.Agents.PresenceTest do
  use Ontic.DataCase, async: true

  @moduletag :agents

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Ontic.{Agents, Repo}
  alias Ontic.Agents.{Icon, Presence}
  alias Ontic.Holds.Hold
  alias Ontic.Sessions.Session
  alias Ontic.ToolsHelpers
  alias Ontic.Workers.Worker
  alias OnticWeb.ShellComponents

  @tag spec: "ontic.web.shell.req.presence_words"
  test "a session's status, its open holds and how it ended give one presence, with one word each, and a pending hold wins" do
    cases = [
      {nil, 0, :off},
      {%{status: :starting, kind: :chat}, 0, :idle},
      {%{status: :starting, kind: :worker}, 0, :working},
      {%{status: :idle, kind: :chat}, 0, :idle},
      {%{status: :running, kind: :chat}, 0, :working},
      {%{status: :waiting, kind: :chat}, 0, :waiting},
      {%{status: :running, kind: :worker}, 2, :waiting},
      {%{status: :ended, end_reason: :crashed}, 0, :stuck},
      {%{status: :ended, end_reason: :quota}, 0, :stuck},
      {%{status: :ended, end_reason: :idle}, 0, :off},
      {%{status: :ended, end_reason: :ended_by_owner}, 0, :off},
      {nil, 1, :waiting},
      {%{status: :starting, kind: :chat}, 1, :waiting},
      {%{status: :ended, end_reason: :idle}, 1, :waiting},
      {%{status: :ended, end_reason: :crashed}, 1, :waiting}
    ]

    for {session, waiting, presence} <- cases,
        do: assert(Presence.of(session, waiting) == presence, inspect({session, waiting}))

    # A program that goes on by itself after its turn works. A restart
    # still counts only its turns.
    idle = %{id: Ecto.UUID.generate(), status: :idle, kind: :chat}
    assert Presence.of(idle) == :idle
    {:ok, _} = Registry.register(Ontic.Runtime.Registry, Presence.own_work_key(idle.id), nil)

    assert Presence.of(idle) == :working
    assert Presence.of(idle, 1) == :waiting
    assert Presence.of(%{idle | status: :ended} |> Map.put(:end_reason, :idle)) == :off
    assert Presence.by_turn(idle) == :idle

    assert Enum.map(Presence.values(), &Presence.word/1) ==
             ["Working", "Waiting on you", "Stuck", "Idle", "Off"]

    assert Presence.stuck_ends() == OnticWeb.ThreadLive.Thread.turn_ends()
  end

  @tag spec: "ontic.web.shell.req.presence_words"
  @tag spec: "ontic.web.shell.req.presence_ring"
  @tag spec: "ontic.web.shell.scn.rings_on_live_rows"
  test "the rail rings a running worker green, a stuck one red with no badge, and drops orange for a count" do
    s = ToolsHelpers.seed!()
    pm = ToolsHelpers.session!(s.pm, %{status: :running})
    ToolsHelpers.session!(s.worker, %{kind: :worker, ticket_ref: "bw-7q2", status: :running})

    ToolsHelpers.session!(s.worker, %{
      kind: :worker,
      ticket_ref: "bw-9k1",
      status: :ended,
      end_reason: :crashed,
      ended_at: DateTime.utc_now()
    })

    # An earlier session that crashed is history once a later one ended well.
    ToolsHelpers.session!(s.worker, %{
      kind: :worker,
      ticket_ref: "bw-3m8",
      status: :ended,
      end_reason: :crashed,
      ended_at: DateTime.add(DateTime.utc_now(), -1, :hour),
      inserted_at: DateTime.add(DateTime.utc_now(), -1, :hour)
    })

    ToolsHelpers.session!(s.worker, %{
      kind: :worker,
      ticket_ref: "bw-3m8",
      status: :ended,
      end_reason: :finished,
      ended_at: DateTime.utc_now()
    })

    for n <- 1..2, do: hold!(s.pm, pm, n)

    threads = OnticWeb.Live.Shell.threads()
    by_slug = for {_group, rows} <- threads, row <- rows, into: %{}, do: {row.slug, row}

    assert by_slug["bw-7q2"].presence == :working
    assert by_slug["bw-9k1"].presence == :stuck
    assert by_slug["triage-pm"].presence == :waiting
    assert by_slug["triage-pm"].count == 2
    refute Map.has_key?(by_slug, "bw-3m8")
    assert [%{slug: "bw-9k1"}, %{slug: "triage-pm"}] = threads["needs-you"]

    rail =
      (&ShellComponents.rail/1)
      |> render_component(nav_active: :home, threads: threads)
      |> LazyHTML.from_fragment()

    ring = fn id ->
      rail |> LazyHTML.query("##{id} [data-ring]") |> LazyHTML.attribute("data-ring")
    end

    badge = fn id -> rail |> LazyHTML.query("##{id}-count") |> Enum.count() end

    assert ring.("thread-row-bw-7q2") == ["working"]
    assert ring.("thread-row-bw-9k1") == ["stuck"]
    assert badge.("thread-row-bw-9k1") == 0
    assert ring.("thread-row-triage-pm") == []
    assert rail |> LazyHTML.query("#thread-row-triage-pm-count") |> LazyHTML.text() =~ "2"

    for id <- ~w(thread-row-bw-7q2 thread-row-bw-9k1 thread-row-triage-pm) do
      assert rail |> LazyHTML.query("##{id} [data-word]") |> LazyHTML.text() |> String.trim() ==
               Presence.word(by_slug[String.replace_prefix(id, "thread-row-", "")].presence)
    end
  end

  @tag spec: "ontic.web.shell.req.agent_marks"
  @tag spec: "ontic.web.shell.req.worker_pick"
  @tag spec: "ontic.web.shell.scn.worker_wears_its_pick"
  test "a worker wears its starter’s mark everywhere, and one stored without a pick the template tile" do
    s = ToolsHelpers.seed!()
    pick = Icon.mark_for(s.chief)

    for ref <- ~w(bw-ev4 bw-old bw-7q2),
        do: ToolsHelpers.session!(s.worker, %{kind: :worker, ticket_ref: ref, status: :running})

    # bw-old's row was stored before picks; bw-7q2 has a session and no row.
    worker_row!("bw-ev4", Icon.to_fields(pick))
    worker_row!("bw-old", %{})

    marks =
      for t <- Presence.threads(Agents.list()), t.kind == :worker, into: %{}, do: {t.slug, t.mark}

    assert marks == %{"bw-ev4" => pick, "bw-old" => :template, "bw-7q2" => :template}

    rail =
      (&ShellComponents.rail/1)
      |> render_component(nav_active: :home, threads: OnticWeb.Live.Shell.threads())
      |> LazyHTML.from_fragment()

    shape = Enum.at(Icon.shape_ids(), pick.shape)
    count = &(rail |> LazyHTML.query(&1) |> Enum.count())
    assert count.("#thread-row-bw-ev4 [data-mark=pick] svg[data-shape=#{shape}]") == 1

    for ref <- ~w(bw-old bw-7q2) do
      assert count.("#thread-row-#{ref} [data-mark=template]") == 1
      assert count.("#thread-row-#{ref} svg[data-shape]") == 0
    end

    agents = Ontic.Attention.state(cards: []).agents
    assert for(a <- agents, a.slug == "bw-ev4", do: a.mark) == [pick]
    assert OnticWeb.ThreadLive.Thread.load("bw-ev4").mark == pick

    records = OnticWeb.SessionsLive.records(%{})

    assert for(r <- records, r.session.ticket_ref == "bw-ev4", do: Icon.mark_for(r.pick)) == [
             pick
           ]

    assert for(
             r <- records,
             r.session.ticket_ref == "bw-old",
             do: Icon.mark_for(r.pick || r.agent)
           ) ==
             [:template]
  end

  @tag spec: "ontic.web.shell.req.live_children"
  @tag spec: "ontic.web.shell.scn.children_counted"
  test "a thread counts the sessions it started that still run, resumed ones too, and a resumed chat is no child" do
    s = ToolsHelpers.seed!()
    ended = %{status: :ended, end_reason: :idle, ended_at: DateTime.utc_now()}

    # The Triage PM's earlier session, which its idle one resumed, started
    # bw-7q2, which runs. The idle one started bw-9k1, whose session a host
    # restart cut and Recovery resumed, and bw-3m8, which finished.
    earlier = ToolsHelpers.session!(s.pm, ended)
    pm = ToolsHelpers.session!(s.pm, %{status: :idle, parent_session_id: earlier.id})

    worker = fn ref, parent, attrs ->
      ToolsHelpers.session!(
        s.worker,
        Map.merge(%{kind: :worker, ticket_ref: ref, parent_session_id: parent.id}, attrs)
      )
    end

    worker.("bw-7q2", earlier, %{status: :running})
    cut = worker.("bw-9k1", pm, %{ended | end_reason: :host_restarted})
    worker.("bw-9k1", cut, %{status: :running})
    worker.("bw-3m8", pm, ended)

    assert Presence.children() == %{{:chat, s.pm.id} => 2}

    by_slug = for t <- Presence.threads(Agents.list()), into: %{}, do: {t.slug, t}
    assert by_slug["triage-pm"].children == 2
    assert by_slug["triage-pm"].presence == :idle
    assert by_slug["bw-9k1"].children == 0
    assert by_slug["chief-of-staff"].children == 0

    Repo.update_all(from(x in Session, where: x.ticket_ref == "bw-7q2"), set: [status: :ended])
    assert Presence.children() == %{{:chat, s.pm.id} => 1}
  end

  @tag spec: "ontic.web.shell.req.live_rail"
  test "a chat, a worker or a child session announces its thread's key, and a lone extractor nothing" do
    Phoenix.PubSub.subscribe(Ontic.PubSub, Presence.topic())

    Presence.announce(%{kind: :chat, agent_id: "a-1", ticket_ref: nil, parent_session_id: nil})
    assert_received {:thread_changed, {:chat, "a-1"}}

    Presence.announce(%{
      kind: :worker,
      agent_id: "w",
      ticket_ref: "bw-7q2",
      parent_session_id: nil
    })

    assert_received {:thread_changed, {:worker, "bw-7q2"}}

    Presence.announce(%{kind: :eval, agent_id: "a-1", ticket_ref: nil, parent_session_id: "p-1"})
    assert_received {:thread_changed, {:chat, "a-1"}}

    Presence.announce(%{kind: :extractor, agent_id: "x", ticket_ref: nil, parent_session_id: nil})
    refute_received {:thread_changed, _key}
  end

  @tag spec: "ontic.web.shell.req.live_fields"
  test "a live row carries Run free, why it is stuck, what it asks and its PR, a quiet row none, and each what it runs" do
    s = ToolsHelpers.seed!()

    asking =
      ToolsHelpers.session!(s.worker, %{
        kind: :worker,
        ticket_ref: "bw-ask",
        model: "gpt-6.3-astra",
        effort: :high,
        mode: :run_free
      })

    # Two holds wait there: the row says what the newer one asks.
    {_change, older} = hold!(s.worker, asking, 1, :tool)

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "An older hold", fn _change ->
        {:ok,
         Repo.update_all(from(h in Hold, where: h.id == ^older.id),
           set: [target: "rm -rf build", inserted_at: ~U[2026-12-01 09:00:00.000000Z]]
         )}
      end)

    hold!(s.worker, asking, 2, :tool)
    worker_row!("bw-ask", %{pr_number: 361})

    ToolsHelpers.session!(s.worker, %{
      kind: :worker,
      ticket_ref: "bw-gone",
      model: "claude-opus-5-5",
      status: :ended,
      end_reason: :quota
    })

    ToolsHelpers.session!(s.worker, %{
      kind: :worker,
      ticket_ref: "bw-idle",
      model: "gemini-4-neon",
      status: :idle
    })

    rows =
      for {_key, rows} <- OnticWeb.Live.Shell.threads(),
          row <- rows,
          into: %{},
          do: {row.slug, row}

    assert %{
             runs: "GPT-6.3 Astra · High",
             run_free?: true,
             pr: 361,
             ask: %{kind: "Tool hold", text: "mix test"}
           } = rows["bw-ask"]

    assert %{runs: "Claude Opus 5.5", why: "quota ran out"} = rows["bw-gone"]
    refute Map.has_key?(rows["bw-gone"], :ask)

    assert rows["bw-idle"].runs == "Gemini 4 Neon"
    for key <- ~w(run_free? why ask pr)a, do: refute(Map.has_key?(rows["bw-idle"], key))
  end

  defp worker_row!(ref, attrs) do
    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "A worker", fn _change ->
        {:ok,
         Repo.insert!(
           struct!(
             Worker,
             Map.merge(
               %{ticket_ref: ref, board: "triage", repo: "/tmp/triage", status: :started},
               attrs
             )
           )
         )}
      end)
  end

  @tag spec: "ontic.web.threads.req.thread_lists"
  @tag spec: "ontic.web.shell.req.rail"
  test "Quiet folds the off project managers of unpinned repo projects past the 5 most recently active" do
    ToolsHelpers.seed!()
    pms = repo_pms!(12)
    [live, pinned | off] = pms

    # The oldest runs, the next leads a pinned project, and one of the older
    # off ones spoke last, so it counts as recent.
    ToolsHelpers.session!(live, %{status: :running})
    pin!(pinned)

    spoke =
      ToolsHelpers.session!(Enum.at(off, 1), %{
        status: :ended,
        end_reason: :idle,
        ended_at: DateTime.utc_now()
      })

    threads = Presence.threads(Agents.list())
    by_slug = Map.new(threads, &{&1.slug, &1})

    assert %{repo_project?: true, rail_pinned?: false, last_active_at: at} =
             by_slug[Enum.at(off, 1).slug]

    # It spoke last in its turn, which ended after the session started.
    turn = Repo.one!(from t in Ontic.Sessions.Turn, where: t.session_id == ^spoke.id)
    assert at == (turn.ended_at || turn.started_at)
    assert %{repo_project?: true, rail_pinned?: true} = by_slug[pinned.slug]
    assert %{repo_project?: false, rail_pinned?: true} = by_slug["triage-pm"]
    assert by_slug["chief-of-staff"].last_active_at == Agents.get("chief-of-staff").inserted_at

    # The five most recent off ones: the one that spoke and the four newest.
    recent = [Enum.at(off, 1) | Enum.take(off, -4)]
    older = (off -- recent) |> Enum.map(& &1.slug) |> Enum.sort()

    {shown, folded} = Presence.fold(threads)
    assert folded |> Enum.map(& &1.slug) |> Enum.sort() == older
    assert length(shown) == length(threads) - 5
    assert Enum.all?([live, pinned | recent], &(&1.slug in Enum.map(shown, fn t -> t.slug end)))
    assert "triage-pm" in Enum.map(shown, & &1.slug)

    # The open thread keeps its row wherever it falls.
    [oldest | _] = older
    {shown, folded} = Presence.fold(threads, oldest)
    assert oldest in Enum.map(shown, & &1.slug)
    assert length(folded) == 4

    groups = OnticWeb.Live.Shell.threads()

    rail = fn active ->
      (&ShellComponents.rail/1)
      |> render_component(nav_active: active, threads: groups)
      |> LazyHTML.from_fragment()
    end

    # All holds the older ones behind Show more.
    sections = for {key, _} <- OnticWeb.Live.Shell.groups(), do: {key, groups[key] || []}
    all = OnticWeb.RailList.list(sections, view: :all, index: Ontic.ThreadGroups.empty())
    listed = for day <- all.days, {:row, row} <- day.entries, do: row.slug
    # The chief of staff's chat, never written in, waits there with them.
    assert all.more == length(older) + 1
    assert Enum.all?(older, &(&1 not in listed))
    assert Enum.all?([pinned | recent], &(&1.slug in listed))

    opened = rail.({:thread, oldest})

    assert opened |> LazyHTML.query("#thread-row-#{oldest}[aria-current=page]") |> Enum.count() ==
             1

    assert opened |> LazyHTML.query("#rail [aria-current=page]") |> Enum.count() == 1
  end

  # Chat agents that lead unpinned repo projects, oldest first.
  describe "a thread's last turn and its unread reply" do
    @tag spec: "ontic.web.shell.req.unread_dot"
    test "last_active_at is the newest session's last turn, and a chat reply after the last visit is unread" do
      s = ToolsHelpers.seed!()
      [pm] = repo_pms!(1)
      session = ToolsHelpers.session!(pm, %{status: :idle})
      ended = DateTime.utc_now()
      end_turns!(session, ended)

      row = row!(pm.slug)
      assert row.last_active_at == ended
      assert row.finished_at == ended
      assert row.created_at == pm.inserted_at
      # The owner never visited, so the reply is new to them.
      assert row.unread?

      # A visit from before the turn ended leaves it unread; one at the
      # moment it ended, a turn they watched end, reads it.
      assert Ontic.Sessions.visit(pm, DateTime.add(ended, -1, :second)) == 1
      assert row!(pm.slug).unread?
      assert Ontic.Sessions.visit(pm, ended) == 1
      refute row!(pm.slug).unread?

      # A last turn with nothing said is no reply.
      refute row!(pm.slug).no_answer?

      for {stop, silent?} <- [{"no_text", true}, {"hung", true}, {"end_turn", false}] do
        Repo.update_all(Ontic.Sessions.Turn, set: [stop_reason: stop])
        assert row!(pm.slug).no_answer? == silent?
      end

      for {stop, failed?} <- [
            {"turn_error", true},
            {"context_exhausted", true},
            {"end_turn", false}
          ] do
        Repo.update_all(Ontic.Sessions.Turn, set: [stop_reason: stop])
        assert row!(pm.slug).failed? == failed?
      end

      # A new turn running moves the time to its start, not the last end.
      running = ToolsHelpers.turn!(session, 2)
      assert %{last_active_at: at, finished_at: ^ended, unread?: false} = row!(pm.slug)
      assert at == running.started_at

      # A worker's thread stamps no visit, so a worker is never unread.
      worker =
        ToolsHelpers.session!(s.worker, %{kind: :worker, ticket_ref: "bw-u1", status: :idle})

      end_turns!(worker, ended)
      assert %{kind: :worker, finished_at: ^ended, unread?: false} = row!("bw-u1")
    end
  end

  describe "whose reply makes a thread unread" do
    setup do
      ToolsHelpers.seed!()
      [pm] = repo_pms!(1)
      session = ToolsHelpers.session!(pm, %{status: :idle, turn: 0})
      now = DateTime.utc_now()
      Ontic.Sessions.visit(pm, DateTime.add(now, -100, :minute))
      %{pm: pm, session: session, now: now}
    end

    @tag spec: "ontic.web.shell.req.unread_dot"
    test "only the owner's own message or their routine's asks for a reply to them", c do
      program = %{by: :owner, starter: "Nightly bot"}

      for {message, unread?} <- [
            {%{by: :owner}, true},
            {%{by: :peer, from: routine()}, true},
            {%{by: :system, from: %{via: "hold decision"}}, true},
            {program, false},
            {%{by: :peer, from: %{via: "pm.handoff"}}, false},
            {%{by: :peer, from: %{via: "thread.send", session_id: Ecto.UUID.generate()}}, false},
            {%{by: :system, from: %{via: "worker report"}}, false}
          ] do
        session = ToolsHelpers.session!(c.pm, %{status: :idle, turn: 0})
        turn!(c, session, 1, -10, message)
        assert %{unread?: ^unread?, finished_at: %DateTime{}} = row!(c.pm.slug)
        Repo.delete_all(from t in Ontic.Sessions.Turn, where: t.session_id == ^session.id)
        Repo.delete_all(from r in Ontic.Runtime.Inbox.Row, where: r.session_id == ^session.id)
      end
    end

    @tag spec: "ontic.web.shell.req.unread_dot"
    test "their unread reply stays unread after an agent's turn, also in a new session", c do
      turn!(c, c.session, 1, -60, %{by: :owner})
      turn!(c, c.session, 2, -40, agent())
      assert row!(c.pm.slug).unread?

      newer = ToolsHelpers.session!(c.pm, %{status: :idle, turn: 0})
      turn!(c, newer, 1, -20, agent())
      assert row!(c.pm.slug).unread?

      # A visit after their reply reads it, though the agent's turn ended later.
      Ontic.Sessions.visit(c.pm, DateTime.add(c.now, -50, :minute))
      refute row!(c.pm.slug).unread?
      Ontic.Sessions.mark_unread(c.pm)
      assert row!(c.pm.slug).unread?
    end

    @tag spec: "ontic.web.shell.req.unread_dot"
    test "a reply in an older session counts when the newest one holds none after the visit", c do
      newer = ToolsHelpers.session!(c.pm, %{status: :idle, turn: 0})
      turn!(c, newer, 1, -60, %{by: :owner})
      turn!(c, newer, 2, -10, agent())
      turn!(c, c.session, 1, -20, %{by: :owner})
      Ontic.Sessions.visit(c.pm, DateTime.add(c.now, -40, :minute))
      assert row!(c.pm.slug).unread?

      Ontic.Sessions.visit(c.pm, DateTime.add(c.now, -12, :minute))
      refute row!(c.pm.slug).unread?
    end

    @tag spec: "ontic.web.shell.req.unread_dot"
    test "an unread reply in the newest session leaves the older ones unread by the query", c do
      turn!(c, c.session, 1, -60, %{by: :owner})
      newer = ToolsHelpers.session!(c.pm, %{status: :idle, turn: 0})
      agents = turn!(c, newer, 1, -20, agent())
      assert {%{unread?: true}, sessions} = replies_read(c.pm.slug)
      assert c.session.id in sessions

      Repo.delete!(agents)
      turn!(c, newer, 1, -10, %{by: :owner})
      assert {%{unread?: true}, sessions} = replies_read(c.pm.slug)
      assert newer.id in sessions
      refute c.session.id in sessions
    end

    @tag spec: "ontic.web.shell.req.unread_dot"
    test "their unread reply stays unread while the next turn they or their routine asked for runs",
         c do
      turn!(c, c.session, 1, -60, %{by: :owner})
      running = turn!(c, c.session, 2, -10, %{by: :peer, from: routine()})
      Repo.update!(Ecto.Changeset.change(running, ended_at: nil))
      Repo.update!(Ecto.Changeset.change(c.session, status: :running))
      assert %{presence: :working, unread?: true} = row!(c.pm.slug)
    end

    @tag spec: "ontic.web.shell.req.unread_dot"
    test "a message or an answer of theirs during an agent's turn asks for a reply", c do
      turn!(c, c.session, 1, -60, agent())
      refute row!(c.pm.slug).unread?

      said!(c, c.session, -58, %{by: :owner})
      assert row!(c.pm.slug).unread?
      Ontic.Sessions.visit(c.pm, DateTime.add(c.now, -50, :minute))
      refute row!(c.pm.slug).unread?

      turn!(c, c.session, 2, -40, agent())
      refute row!(c.pm.slug).unread?

      hold = %Hold{
        n: 9001,
        ref: "h-9001",
        kind: :question,
        status: :approved,
        session_id: c.session.id,
        updated_at: DateTime.add(c.now, -38, :minute)
      }

      {:ok, _} =
        Ontic.Ledger.transact(:owner, "Answer", fn _change -> {:ok, Repo.insert!(hold)} end)

      assert row!(c.pm.slug).unread?
    end

    @tag spec: "ontic.web.shell.req.unread_dot"
    test "a turn nobody sent goes on with the one before it", c do
      turn!(c, c.session, 1, -60, %{by: :owner})
      Ontic.Sessions.visit(c.pm, DateTime.add(c.now, -50, :minute))
      own = &turn_row!(c, c.session, &1, &2, by: :agent)

      own.(2, -40)
      assert row!(c.pm.slug).unread?

      Ontic.Sessions.visit(c.pm, DateTime.add(c.now, -30, :minute))
      turn!(c, c.session, 3, -20, agent())
      own.(4, -10)
      refute row!(c.pm.slug).unread?
    end

    @tag spec: "ontic.web.shell.req.attention_flow"
    test "an agent's turn that waits or broke off still shows it", c do
      turn!(c, c.session, 1, -60, agent())
      Repo.update!(Ecto.Changeset.change(c.session, status: :waiting))
      assert %{presence: :waiting, unread?: false} = row!(c.pm.slug)

      ended = [status: :ended, end_reason: :crashed, ended_at: c.now]
      Repo.get!(Session, c.session.id) |> Ecto.Changeset.change(ended) |> Repo.update!()
      assert %{presence: :stuck, unread?: false} = row!(c.pm.slug)
    end

    # The sidebar asks this on every page, so a chat nobody opened may not cost more with
    # every turn it gets.
    @tag spec: "ontic.web.shell.req.unread_dot"
    test "a chat with many turns shows a new reply, and looks back over its newest 500 alone",
         c do
      many!(c, c.session, 1..700)
      assert %{unread?: false, last_active_at: at, finished_at: at} = row!(c.pm.slug)
      assert DateTime.compare(at, c.now) == :lt

      {:ok, row} =
        Ontic.Runtime.Inbox.put(c.session.id, %{
          message_id: Ecto.UUID.generate(),
          text: "Hello",
          by: :owner
        })

      asked = fn seq ->
        turn = Repo.get_by!(Ontic.Sessions.Turn, session_id: c.session.id, seq: seq)

        row
        |> Ecto.Changeset.change(inserted_at: turn.started_at, delivered_at: turn.started_at)
        |> Repo.update!()

        row!(c.pm.slug).unread?
      end

      assert asked.(690)
      assert asked.(205)
      refute asked.(150)

      # An older session counts while the newest ones leave turns to look at.
      few = ToolsHelpers.session!(c.pm, %{status: :idle, turn: 0})
      many!(c, few, 1..100)
      assert asked.(690)
      refute asked.(290)
    end

    if Application.compile_env(:ontic, :db, :postgres) == :sqlite do
      @tag spec: "ontic.web.shell.req.unread_dot"
      test "every read of turns starts from a session, and a long one's from a turn of it", c do
        many!(c, c.session, 1..700)
        test = self()
        id = {__MODULE__, make_ref()}

        :telemetry.attach(
          id,
          [:ontic, :repo, :query],
          fn _, _, meta, _ ->
            if test in [self() | Process.get(:"$callers", [])],
              do: send(test, {id, meta.query, meta.params})
          end,
          nil
        )

        row!(c.pm.slug)
        :telemetry.detach(id)

        reads =
          for {sql, params} <- queries(id),
              sql =~ ~r/FROM "turns"|JOIN "turns"/,
              names = Regex.scan(~r/"turns" AS (\w+)/, sql, capture: :all_but_first),
              %{rows: rows} = Repo.query!("EXPLAIN QUERY PLAN " <> sql, params),
              row <- rows,
              step = List.last(row),
              Enum.any?(names, fn [name] -> step =~ ~r/^(SEARCH|SCAN) #{name}\b/ end),
              do: step

        assert length(reads) > 5
        for read <- reads, do: assert(read =~ ~r/^SEARCH .*\(session_id=\?/, inspect(reads))
        assert Enum.count(reads, &(&1 =~ ~r/session_id=\? AND seq>\?/)) >= 4, inspect(reads)
      end

      @tag spec: "ontic.web.shell.req.unread_dot"
      test "an install with thousands of unread sessions shows its threads, and reads no turn of a settled one",
           c do
        {:ok, thread} = Ontic.Threads.create_standalone(%{agent: c.pm}, by: :owner)
        settled = %{copy(thread) | settled_at: c.now}
        threads = [settled | for(_ <- 1..130, do: copy(thread))]
        insert_all!(Ontic.Threads.Thread, threads)

        sessions =
          for thread <- threads,
              n <- if(thread == settled, do: [1], else: 1..50),
              do: %{
                copy(c.session)
                | thread_id: thread.id,
                  last_visit_at: nil,
                  inserted_at: DateTime.add(c.now, -n, :minute)
              }

        insert_all!(Session, sessions)

        insert_all!(
          Ontic.Sessions.Turn,
          for session <- sessions do
            %{
              id: Ecto.UUID.generate(),
              session_id: session.id,
              seq: 1,
              by: :owner,
              started_at: session.inserted_at,
              ended_at: session.inserted_at,
              inserted_at: session.inserted_at,
              updated_at: session.inserted_at
            }
          end
        )

        test = self()
        id = {__MODULE__, make_ref()}

        :telemetry.attach(
          id,
          [:ontic, :repo, :query],
          fn _, _, meta, _ ->
            if test in [self() | Process.get(:"$callers", [])],
              do: send(test, {id, meta.query, meta.params})
          end,
          nil
        )

        shown = MapSet.new(Presence.threads(Agents.list()), & &1.slug)
        :telemetry.detach(id)

        assert Enum.all?(tl(threads), &(&1.id in shown))
        refute settled.id in shown

        read = for {sql, params} <- queries(id), sql =~ ~s("turns"), param <- params, do: param
        assert Enum.at(sessions, 1).id in read
        refute hd(sessions).id in read
      end

      defp copy(%schema{} = record),
        do: record |> Map.take(schema.__schema__(:fields)) |> Map.put(:id, Ecto.UUID.generate())

      defp insert_all!(schema, rows),
        do: for(chunk <- Enum.chunk_every(rows, 200), do: Repo.insert_all(schema, chunk))

      defp queries(id) do
        receive do
          {^id, sql, params} -> [{sql, params} | queries(id)]
        after
          0 -> []
        end
      end
    end

    # One turn a minute that an agent asked for, up to now.
    defp many!(c, session, seqs) do
      last = Enum.max(seqs)

      rows =
        for seq <- seqs do
          started = DateTime.add(c.now, seq - last - 2, :minute)

          %{
            id: Ecto.UUID.generate(),
            session_id: session.id,
            seq: seq,
            by: :agent,
            via: "thread.send",
            started_at: started,
            ended_at: DateTime.add(started, 30),
            inserted_at: started,
            updated_at: started
          }
        end

      for chunk <- Enum.chunk_every(rows, 200), do: Repo.insert_all(Ontic.Sessions.Turn, chunk)
    end

    defp routine, do: %{via: "schedules", name: "Morning", trigger: :schedule}
    defp agent, do: %{by: :peer, from: %{via: "thread.send", session_id: Ecto.UUID.generate()}}

    # A turn of five minutes begun `at` minutes from now by `message`.
    defp turn!(c, session, seq, at, message) do
      row = said!(c, session, at, message)
      turn_row!(c, session, seq, at, by: row.by, via: row.via)
    end

    # The row, and the sessions its replies were looked for in.
    defp replies_read(slug) do
      test = self()
      id = {__MODULE__, make_ref()}

      :telemetry.attach(
        id,
        [:ontic, :repo, :query],
        fn _, _, meta, _ ->
          if meta.query =~ "UNION ALL" and test in [self() | Process.get(:"$callers", [])],
            do: send(test, {id, meta.params})
        end,
        nil
      )

      row = row!(slug)
      :telemetry.detach(id)
      {row, id |> params() |> List.flatten() |> Enum.map(&uuid/1)}
    end

    defp params(id) do
      receive do
        {^id, params} -> [params | params(id)]
      after
        0 -> []
      end
    end

    defp uuid(<<raw::binary-size(16)>>), do: Ecto.UUID.load!(raw)
    defp uuid(param), do: param

    defp turn_row!(c, session, seq, at, attrs) do
      started = DateTime.add(c.now, at, :minute)

      %Ontic.Sessions.Turn{session_id: session.id, seq: seq, started_at: started}
      |> struct!(attrs)
      |> struct!(ended_at: DateTime.add(started, 5, :minute))
      |> Repo.insert!()
    end

    defp said!(c, session, at, message) do
      id = Ecto.UUID.generate()
      message = Map.merge(%{message_id: id, text: "Hello"}, message)
      {:ok, row} = Ontic.Runtime.Inbox.put(session.id, message)

      row
      |> Ecto.Changeset.change(delivered_at: DateTime.add(c.now, at, :minute))
      |> Repo.update!()
    end
  end

  defp row!(slug), do: Enum.find(Presence.threads(Agents.list()), &(&1.slug == slug))

  defp end_turns!(session, at) do
    Repo.update_all(
      from(t in Ontic.Sessions.Turn, where: t.session_id == ^session.id and is_nil(t.ended_at)),
      set: [ended_at: at]
    )
  end

  defp repo_pms!(n) do
    for _ <- 1..n do
      u = System.unique_integer([:positive])

      {:ok, project} =
        Ontic.Projects.create(:owner, %{name: "Repo #{u}", slug: "repo-#{u}", domain: :work})

      {:ok, %{agent: agent}} =
        Agents.create(:owner, %{
          slug: "repo-#{u}-pm",
          name: "Repo #{u} PM",
          kind: :chat,
          project_id: project.id,
          harness: :claude,
          model: "opus",
          profile: "work",
          permission: :ask
        })

      set_project!(project.id,
        repo_key: "acme/repo-#{u}",
        rail_pinned: false,
        lead_agent_id: agent.id
      )

      agent
    end
  end

  defp pin!(agent) do
    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Pin", fn _change ->
        {:ok,
         Repo.update_all(from(p in Ontic.Projects.Project, where: p.lead_agent_id == ^agent.id),
           set: [rail_pinned: true]
         )}
      end)
  end

  defp set_project!(id, fields) do
    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Track a repo", fn _change ->
        {:ok, Repo.update_all(from(p in Ontic.Projects.Project, where: p.id == ^id), set: fields)}
      end)
  end

  defp hold!(agent, session, n, kind \\ :ask, status \\ :pending) do
    {:ok, hold} =
      Ontic.Ledger.transact({:system, :test}, "A hold", fn _change ->
        {:ok,
         Repo.insert!(%Hold{
           n: 9000 + n,
           ref: "h-#{9000 + n}",
           kind: kind,
           tool: "Bash",
           target: "mix test",
           payload: %{},
           status: status,
           agent_id: agent.id,
           session_id: session.id
         })}
      end)

    hold
  end
end
