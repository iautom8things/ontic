defmodule OnticWeb.RailFlowTest do
  # The rail's attention flow: Needs you, unread replies among them, then
  # Running, then Recent; the open thread's row holding its place while the
  # owner reads it; and Keep threads in place,
  # one list in the order the threads were made. The tests play the
  # Shell's 200 ms clock: they announce a session and send its tick.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ontic.{Agents, Repo, Sessions, ToolsHelpers}
  alias Ontic.Agents.Presence
  alias Ontic.Sessions.{Session, Turn}
  alias OnticWeb.Plugs.RailModeCookie

  setup [:register_and_log_in_owner, :rail_by_attention]

  setup do
    ToolsHelpers.seed!()
    now = DateTime.utc_now()

    # Three idle chats the owner has read, made in this order, whose replies
    # landed 30, 20 and 10 seconds ago.
    [a, b, c] =
      for {name, ago} <- [{"Alpha", 30}, {"Beta", 20}, {"Gamma", 10}] do
        agent = agent!(name)
        session = ToolsHelpers.session!(agent, %{status: :idle})
        ended = DateTime.add(now, -ago, :second)
        finish!(session, ended)
        Sessions.visit(agent, ended)
        # They wrote in each, so its replies are for them.
        {:ok, _} =
          Ontic.Runtime.Inbox.put(session.id, %{message_id: "m", text: "Hello", by: :owner})

        %{agent: agent, session: session, slug: agent.slug}
      end

    %{a: a, b: b, c: c}
  end

  describe "attention flow" do
    @tag spec: "ontic.web.shell.req.attention_flow"
    test "work in the background moves no row, and its reply brings it to Needs you",
         %{conn: conn, a: a, b: b, c: c} do
      {:ok, view, _html} = live(conn, "/chat/" <> b.slug)
      assert order(view, "quiet", [a, b, c]) == ids([c, b, a])

      # The owner sends on Beta: its session runs a turn, then replies.
      start!(b.session, 2)
      tick(view, b.session)
      assert order(view, "quiet", [a, b, c]) == ids([c, b, a])
      assert has_element?(view, "#thread-row-#{b.slug}[data-presence=working]")

      finish!(b.session, DateTime.utc_now())
      tick(view, b.session)
      assert order(view, "quiet", [a, b, c]) == ids([c, b, a])
      refute has_element?(view, "#thread-row-#{b.slug}-unread")

      # Alpha works in the background where it stands, and its reply brings it
      # to Needs you with its dot.
      start!(a.session, 2)
      tick(view, a.session)
      assert order(view, "quiet", [a, b, c]) == ids([c, b, a])
      assert Enum.all?(sections(view), &(&1 not in ~w(rail-working)))
      assert has_element?(view, "#thread-row-#{a.slug} [data-word]:not(.sr-only)", "Working")

      finish!(a.session, DateTime.utc_now())
      tick(view, a.session)
      assert order(view, "quiet", [a, b, c]) == ids([c, b])
      assert has_element?(view, "#rail-needs-you #thread-row-#{a.slug}-unread[data-unread]")

      # Opening Alpha clears its dot where it stands.
      render_patch(view, "/chat/" <> a.slug)
      assert order(view, "needs-you", [a, b, c]) == ids([a])
      assert order(view, "quiet", [a, b, c]) == ids([c, b])
      refute has_element?(view, "#thread-row-#{a.slug}-unread")
      refute has_element?(view, "#thread-row-#{b.slug}-unread")

      # Once they answer it works, so it leaves Needs you, and the reply they watch
      # arrive does not bring it back.
      start!(a.session, 3)
      tick(view, a.session)
      assert has_element?(view, "#thread-row-#{a.slug}[data-presence=working]")
      assert order(view, "needs-you", [a]) == []
      assert has_element?(view, "#rail-recent #thread-row-#{a.slug}")
      finish!(a.session, DateTime.utc_now())
      tick(view, a.session)
      assert order(view, "needs-you", [a]) == []
    end

    @tag spec: "ontic.web.shell.req.unread_dot"
    test "visits stamp only when visible and live, clearing dots on leave, and workers never show dots",
         %{conn: conn, b: b, c: c} do
      s = ToolsHelpers.seed!()

      worker =
        ToolsHelpers.session!(s.worker, %{kind: :worker, ticket_ref: "bw-dot", status: :idle})

      finish!(worker, DateTime.utc_now())

      start!(b.session, 2)
      ended = DateTime.utc_now()
      finish!(b.session, ended)
      visited = Repo.reload!(b.session).last_visit_at

      # Not yet visible: no visit stamped.
      {:ok, view, _html} = live(conn, "/chat/" <> b.slug)
      tick(view, b.session)
      assert Repo.reload!(b.session).last_visit_at == visited

      # Visible but Off: still no visit stamped.
      render_hook(view, "visibility", %{"hidden" => false})
      set_status!(b.session, :ended)
      tick(view, b.session)
      assert Repo.reload!(b.session).last_visit_at == visited

      # Visible and live: stamps visit so leaving leaves no unread dot.
      set_status!(b.session, :idle)
      tick(view, b.session)
      assert DateTime.compare(Repo.reload!(b.session).last_visit_at, ended) != :lt

      render_patch(view, "/chat/" <> c.slug)
      refute has_element?(view, "#thread-row-#{b.slug}-unread")

      assert has_element?(view, "#rail-recent #thread-row-bw-dot")
      refute has_element?(view, "#thread-row-bw-dot [data-unread]")
    end
  end

  describe "While the owner uses the list" do
    @tag spec: "ontic.web.shell.req.hold_still"
    test "no row changes its place, what is new stands last, and it settles when they are done",
         %{conn: conn, a: a, b: b} do
      s = ToolsHelpers.seed!()

      for {path, box, one} <- [{"/projects", "rail", a}, {"/threads", "threads", b}] do
        {:ok, view, _html} = live(conn, path)
        render_async(view)
        still = &render_hook(element(view, "##{box}-hold"), "hold_still", %{"on" => &1})
        before = drawn(view, box)
        assert [_, _, _ | _] = before
        still.(true)

        start!(one.session, 2)
        finish!(one.session, DateTime.utc_now())
        {:ok, made} = Ontic.Threads.create(s.triage, %{title: "Made just now"}, by: :owner)
        session = ToolsHelpers.session!(s.pm, %{thread_id: made.id, status: :waiting})
        tick(view, one.session)
        tick(view, session)

        # The reply shows where its row stands, and the new thread waits below.
        assert has_element?(view, "#thread-row-#{one.slug}-unread")
        refute has_element?(view, "##{box}-needs-you #thread-row-#{one.slug}")
        assert drawn(view, box) == before ++ [made.id]
        assert has_element?(view, "##{box}-new #thread-row-#{made.id}")

        still.(false)
        refute has_element?(view, "##{box}-new")
        assert has_element?(view, "##{box}-needs-you #thread-row-#{one.slug}")
        assert hd(drawn(view, box)) == made.id
      end
    end

    @tag spec: "ontic.web.shell.req.hold_still"
    test "what they pick there takes its place at once", %{conn: conn, a: a, b: b, c: c} do
      {:ok, view, _html} = live(conn, "/projects")
      render_hook(element(view, "#rail-hold"), "hold_still", %{"on" => true})
      start!(a.session, 2)
      finish!(a.session, DateTime.utc_now())
      tick(view, a.session)
      assert order(view, "quiet", [a, b, c]) == ids([c, b, a])
      view |> element("#rail-filter-all") |> render_click()
      assert order(view, "needs-you", [a]) == ids([a])
      start!(b.session, 2)
      finish!(b.session, DateTime.utc_now())
      tick(view, b.session)
      assert order(view, "needs-you", [a, b]) == ids([a])
    end
  end

  describe "Keep threads in place" do
    @tag spec: ["ontic.web.shell.req.keep_in_place", "ontic.web.shell.req.rail_days"]
    test "fixed mode holds across renders and day buckets, and Settings switches it live",
         %{conn: conn, a: a, b: b, c: c} do
      {:ok, _} =
        Ontic.Ledger.transact({:system, :test}, "Made earlier", fn _change ->
          {:ok,
           Repo.update_all(from(x in Agents.Agent, where: x.id == ^a.agent.id),
             set: [inserted_at: DateTime.add(DateTime.utc_now(), -5, :day)]
           )}
        end)

      Repo.update_all(
        from(r in Ontic.Runtime.Inbox.Row, where: r.session_id == ^a.session.id),
        set: [inserted_at: DateTime.add(DateTime.utc_now(), -5, :day)]
      )

      fixed_conn = put_req_cookie(conn, RailModeCookie.cookie(), "fixed")
      html = fixed_conn |> get("/chat/" <> c.slug) |> html_response(200)

      assert html
             |> LazyHTML.from_document()
             |> LazyHTML.query("#rail[data-mode=fixed]")
             |> Enum.any?()

      {:ok, view, _html} = live(fixed_conn, "/chat/" <> c.slug)
      assert has_element?(view, "#rail[data-mode=fixed] #rail-threads")
      refute has_element?(view, "#rail-quiet")
      view |> element("#rail-filter-all") |> render_click()
      assert order(view, "threads", [a, b, c]) == ids([c, b, a])
      assert order(view, "earlier", [a]) == ids([a])

      # A turn never moves a row or its day.
      start!(b.session, 2)
      tick(view, b.session)
      assert has_element?(view, "#thread-row-#{b.slug}[data-presence=working]")
      assert has_element?(view, "#thread-row-#{b.slug} [data-word]:not(.sr-only)", "Working")

      start!(a.session, 2)
      finish!(a.session, DateTime.utc_now())
      tick(view, a.session)
      assert order(view, "threads", [b, c]) == ids([c, b])
      # A reply lifts it to Needs you here too, where it stays while they read it.
      assert order(view, "needs-you", [a]) == ids([a])

      render_patch(view, "/chat/" <> a.slug)
      assert order(view, "needs-you", [a]) == ids([a])

      # Settings toggles fixed <-> flow immediately.
      view |> element("#rail-settings") |> render_click()

      assert has_element?(
               view,
               "#rail-settings-sheet #rail-mode-toggle[role=switch][aria-checked=true][data-mode=flow]"
             )

      view |> element("#rail-mode-toggle") |> render_click()
      assert has_element?(view, "#rail[data-mode=flow] #rail-quiet")
      assert has_element?(view, "#rail-mode-toggle[aria-checked=false][data-mode=fixed]")

      view |> element("#rail-mode-toggle") |> render_click()
      assert has_element?(view, "#rail[data-mode=fixed] #rail-threads")
    end
  end

  defp drawn(view, box) do
    rows =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("##{box}-needs-you [data-thread-row], ##{box}-quiet [data-thread-row]")

    for "thread-row-" <> slug <- LazyHTML.attribute(rows, "id"), do: slug
  end

  defp agent!(name) do
    u = System.unique_integer([:positive])

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "flow-#{u}",
        name: "#{name} #{u}",
        kind: :chat,
        harness: :claude,
        model: "opus",
        profile: "personal",
        permission: :ask
      })

    agent
  end

  defp start!(session, seq) do
    set_status!(session, :running)
    ToolsHelpers.turn!(session, seq)
  end

  defp finish!(session, at) do
    Repo.update_all(from(t in Turn, where: t.session_id == ^session.id and is_nil(t.ended_at)),
      set: [ended_at: at]
    )

    set_status!(session, :idle)
  end

  defp set_status!(session, status),
    do: Repo.update_all(from(s in Session, where: s.id == ^session.id), set: [status: status])

  # The session announces its change and the test plays the armed tick.
  defp tick(view, session) do
    Presence.announce(Repo.reload!(session))
    {token, _timer} = :sys.get_state(view.pid).socket.private[:ontic_threads]
    send(view.pid, {:shell_threads, token})
    _ = :sys.get_state(view.pid)
    render(view)
  end

  defp ids(threads), do: Enum.map(threads, &("thread-row-" <> &1.slug))

  # The rows of `threads` in a rail section, top to bottom.
  defp order(view, section, threads) do
    mine = MapSet.new(ids(threads))

    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#rail-#{section} [id^='thread-row-']")
    |> LazyHTML.attribute("id")
    |> Enum.filter(&MapSet.member?(mine, &1))
  end

  defp sections(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#rail-scroll > [id^=rail-]")
    |> LazyHTML.attribute("id")
  end
end
