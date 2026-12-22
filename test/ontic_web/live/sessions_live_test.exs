defmodule OnticWeb.SessionsLiveTest do
  # /sessions on seeded agents and session records written straight to the
  # sessions table: no harness, no process.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest

  alias Ontic.{Agents, Ontology, Repo}
  alias Ontic.Sessions.Session
  alias OnticWeb.{Nav, SessionLive, SessionsLive}

  setup :register_and_log_in_owner

  defp seeded(_ctx) do
    Ontology.Seeds.run!()

    %{
      pm: Agents.get("triage-pm"),
      worker: Agents.get("worker"),
      extractor: Agents.get("backfill-extractor")
    }
  end

  defp record!(agent, attrs) do
    version = Agents.current_version(agent)

    Repo.insert!(
      struct!(
        Session,
        Map.merge(
          %{
            agent_id: agent.id,
            agent_version_id: version.id,
            kind: :chat,
            harness: :claude,
            model: version.model,
            profile: version.profile,
            domain: :work,
            status: :ended,
            usage: %{"input" => 1_200, "cache_read" => 40_000, "output" => 6_000}
          },
          Map.new(attrs)
        )
      )
    )
  end

  defp at(time), do: DateTime.new!(~D[2026-12-04], %{time | microsecond: {0, 6}}, "Etc/UTC")

  defp row_ids(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#sessions a[id^='session-row-']")
    |> LazyHTML.attribute("id")
  end

  describe "the list" do
    setup :seeded

    setup %{pm: pm, worker: worker, extractor: extractor} do
      pm_1731 =
        record!(pm,
          started_at: at(~T[17:31:00]) |> DateTime.add(-1, :day),
          ended_at: at(~T[18:52:00]) |> DateTime.add(-1, :day),
          end_reason: :idle
        )

      w_0744 =
        record!(worker,
          kind: :worker,
          ticket_ref: "bw-9k1",
          harness: :codex,
          model: "gpt-5.5-codex",
          started_at: at(~T[07:44:00]),
          ended_at: at(~T[08:19:00]),
          end_reason: :crashed
        )

      w_0900 =
        record!(worker,
          kind: :worker,
          ticket_ref: "bw-7q2",
          harness: :codex,
          model: "gpt-5.5-codex",
          status: :running,
          started_at: at(~T[09:00:00])
        )

      x1 =
        record!(extractor, kind: :extractor, started_at: at(~T[08:00:00]), end_reason: :finished)

      x2 =
        record!(extractor, kind: :extractor, started_at: at(~T[08:30:00]), end_reason: :finished)

      e1 = record!(pm, kind: :eval, started_at: at(~T[08:45:00]), end_reason: :finished)

      %{pm_1731: pm_1731, w_0744: w_0744, w_0900: w_0900, extractors: [x1, x2], eval: e1}
    end

    @tag spec: [
           "ontic.web.threads.req.sessions_list",
           "ontic.web.threads.scenario.sessions_kind_filter"
         ]
    test "lists chat and worker sessions newest first, filters by kind/why/owner spellings, and surfaces hidden counts",
         %{conn: conn, pm: pm} = ctx do
      owner_stopped =
        record!(pm,
          end_reason: :ended_by_owner,
          started_at: at(~T[16:00:00]) |> DateTime.add(-1, :day)
        )

      {:ok, view, _html} = live(conn, ~p"/sessions")
      render_async(view)

      assert row_ids(view) ==
               for(
                 s <- [ctx.w_0900, ctx.w_0744, ctx.pm_1731, owner_stopped],
                 do: "session-row-" <> s.id
               )

      for {s, why} <- [{ctx.w_0900, "Live"}, {ctx.w_0744, "Crashed"}, {ctx.pm_1731, "Idle"}] do
        assert has_element?(view, "#session-row-#{s.id}[href='/sessions/#{s.id}']", why)
      end

      assert has_element?(view, "#session-row-#{ctx.pm_1731.id}", "41k in, 6k out")

      for s <- [ctx.eval | ctx.extractors], do: refute(has_element?(view, "#session-row-#{s.id}"))

      assert [%{id: id}] = SessionsLive.records(%{"why" => "ended_by_owner"})
      assert id == owner_stopped.id

      # A bookmark from an older release holds the old word.
      {:ok, bookmark, _html} =
        live(ctx.conn, "/sessions?why=" <> Ontic.Compat.LegacyOwner.old("ended_by_owner"))

      render_async(bookmark)
      assert row_ids(bookmark) == ["session-row-" <> owner_stopped.id]

      view |> form("#sessions-filters", %{kind: "extractor"}) |> render_change()
      assert_patch(view, "/sessions?kind=extractor")
      render_async(view)

      assert Enum.sort(row_ids(view)) ==
               Enum.sort(for s <- ctx.extractors, do: "session-row-" <> s.id)

      view
      |> form("#sessions-filters", %{kind: "", harness: "codex", why: "crashed"})
      |> render_change()

      assert_patch(view, "/sessions?harness=codex&why=crashed")
      render_async(view)
      assert row_ids(view) == ["session-row-" <> ctx.w_0744.id]

      {:ok, hidden, _html} = live(conn, ~p"/sessions?agent=backfill-extractor")
      render_async(hidden)
      assert has_element?(hidden, "#sessions-none", "No sessions match these filters.")

      assert has_element?(
               hidden,
               "#sessions-hidden",
               "2 extractor sessions match, but the Kind filter hides them."
             )

      hidden |> element("#sessions-show-hidden", "Show them") |> render_click()
      assert_patch(hidden, "/sessions?agent=backfill-extractor&kind=extractor")
    end
  end

  @tag spec: [
         "ontic.web.threads.req.sessions_list",
         "ontic.web.threads.scenario.sessions_empty",
         "ontic.web.threads.req.discoverable",
         "ontic.web.threads.scenario.nav_finds_threads_and_sessions"
       ]
  test "empty state shows No sessions yet., and Settings navigation reaches the reader with breadcrumbs",
       %{conn: conn} do
    {:ok, empty, _html} = live(conn, ~p"/sessions")
    render_async(empty)
    assert has_element?(empty, "#sessions-empty", "No sessions yet.")
    refute has_element?(empty, "[id^='session-row-']")

    %{pm: pm} = seeded(%{})

    session =
      record!(pm, started_at: at(~T[06:41:00]), ended_at: at(~T[07:58:00]), end_reason: :finished)

    {:ok, view, _html} = live(conn, ~p"/sessions")
    render_async(view)
    assert has_element?(view, "#rail-settings[aria-current=page]")
    assert has_element?(view, "#settings-nav-sessions[href='/sessions'][aria-current=page]")
    assert has_element?(view, "#page-head h1", "Sessions")

    {:ok, reader, _html} =
      view |> element("#session-row-#{session.id}") |> render_click() |> follow_redirect(conn)

    assert has_element?(reader, "#rail-settings[aria-current=page]")
    assert has_element?(reader, "#crumbs a[href='/sessions']", "Sessions")

    assert Nav.active(SessionsLive, :index, %{}) == :sessions
    assert Nav.active(SessionLive, :show, %{"id" => session.id}) == :sessions
    assert Nav.parent("/sessions/:id") == %{place: :sessions, via: "session-row-:id"}
  end

  describe "worker sessions" do
    setup :seeded

    @tag spec: [
           "ontic.web.threads.req.sessions_list",
           "ontic.web.threads.req.session_reader",
           "ontic.web.shell.req.agent_marks"
         ]
    test "a worker session reads its ticket's title with the ref muted after, and one with no agent and no pick draws the template tile",
         %{conn: conn, worker: worker} do
      pick = Ontic.Agents.Icon.mark_for(Ontic.Agents.get("triage-pm"))
      title = "Stop the worker board sync"

      {:ok, _} =
        Ontic.Ledger.transact({:system, :test}, "A worker with a pick", fn _change ->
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
                 Agents.Icon.to_fields(pick)
               )
             )
           )}
        end)

      named =
        record!(worker,
          kind: :worker,
          ticket_ref: "bw-ev4",
          started_at: at(~T[09:00:00]),
          end_reason: :finished
        )

      old =
        record!(worker,
          kind: :worker,
          ticket_ref: "bw-old",
          started_at: at(~T[08:00:00]),
          end_reason: :finished
        )

      shape = Enum.at(Agents.Icon.shape_ids(), pick.shape)
      {:ok, view, _html} = live(conn, ~p"/sessions")
      render_async(view)
      row = "#session-row-#{named.id}"

      assert has_element?(view, "#{row} b", title)
      assert has_element?(view, "#{row} .font-mono", "bw-ev4")
      assert has_element?(view, "#{row} [data-mark=pick] svg[data-shape=#{shape}]")

      text = view |> element(row) |> render() |> LazyHTML.from_fragment() |> LazyHTML.text()
      assert text =~ ~r/#{title}\s*bw-ev4/

      # No workers row: the ref is its name, and the tile its mark, with its
      # agent gone too.
      assert has_element?(view, "#session-row-#{old.id} b", "bw-old")
      refute has_element?(view, "#session-row-#{old.id} .font-mono")
      assert has_element?(view, "#session-row-#{old.id} [data-mark=template]")

      gone =
        render_component(&OnticWeb.SessionComponents.session_row/1,
          id: "gone",
          row: %{session: old, agent: nil, version: nil, pick: nil, title: nil, next: nil},
          now: DateTime.utc_now()
        )

      assert gone
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("#gone [data-mark=template]")
             |> Enum.count() == 2

      {:ok, reader, _html} = live(conn, ~p"/sessions/#{named.id}")
      assert has_element?(reader, "#page-head h1", title)
      assert has_element?(reader, "#page-head #page-ref", "bw-ev4")
      assert has_element?(reader, "#record-agent [data-mark=pick] svg[data-shape=#{shape}]")
      assert has_element?(reader, "#record-agent a[href='/chat/bw-ev4']", title)
      assert has_element?(reader, "#record-agent .font-mono", "bw-ev4")

      # Long worker slugs truncate cleanly inside col-span-3 without bleeding into Runs on.
      long_ref = "adhoc-quarry-print-tower-783d"

      long_html =
        render_component(&OnticWeb.SessionComponents.session_row/1,
          id: "long-worker",
          row: %{
            session: %{named | ticket_ref: long_ref},
            agent: worker,
            version: nil,
            pick: pick,
            title: "Print tower layout",
            next: nil
          },
          now: DateTime.utc_now()
        )

      long_doc = LazyHTML.from_fragment(long_html)

      [agent_cell] =
        LazyHTML.query(long_doc, "#long-worker > span.desk\\:col-span-3:first-child")
        |> Enum.to_list()

      [cell_class] = LazyHTML.attribute(agent_cell, "class")
      assert cell_class =~ "min-w-0"
      assert cell_class =~ "overflow-hidden"

      [ref_span | _] = LazyHTML.query(agent_cell, ".font-mono") |> Enum.to_list()
      [ref_class] = LazyHTML.attribute(ref_span, "class")
      assert ref_class =~ "truncate"
      assert ref_class =~ "min-w-0"
      refute ref_class =~ "shrink-0"
    end
  end

  describe "Import CLI session sheet" do
    test "opens on button click or ?import=1, inspects a pasted transcript path, and attaches as a native thread",
         %{conn: conn} do
      root = Ontic.TestTmp.dir!("sessions-import-cli")
      home = Path.join(root, "claude-home")
      profile = "personal-#{System.unique_integer([:positive])}"
      File.mkdir_p!(Path.join([root, "profiles", "claude-profiles"]))

      File.write!(
        Path.join([root, "profiles", "claude-profiles", "config.json"]),
        Jason.encode!(%{"profiles" => %{profile => %{"config_dir" => home}}})
      )

      Ontic.TestEnv.put(Ontic.Runtime.Profiles, root: Path.join(root, "profiles"))
      Ontic.TestEnv.put(Ontic.Harness.Antigravity, home: Path.join(root, "gemini"))
      {:ok, _} = Ontic.Domains.set_profile_domain(:owner, {:claude, profile}, :personal)

      session_id = Ecto.UUID.generate()
      proj_dir = Path.join([home, "projects", Ontic.Harness.History.Claude.project_dir(root)])
      File.mkdir_p!(proj_dir)
      transcript = Path.join(proj_dir, "#{session_id}.jsonl")
      at = DateTime.to_iso8601(DateTime.utc_now())

      lines = [
        %{
          "type" => "user",
          "uuid" => Ecto.UUID.generate(),
          "timestamp" => at,
          "sessionId" => session_id,
          "cwd" => root,
          "message" => %{"role" => "user", "content" => "Investigate the pool saturation"}
        },
        %{
          "type" => "assistant",
          "uuid" => Ecto.UUID.generate(),
          "timestamp" => at,
          "sessionId" => session_id,
          "message" => %{
            "role" => "assistant",
            "content" => [%{"type" => "text", "text" => "Checking connection pools now."}]
          }
        }
      ]

      File.write!(transcript, Enum.map_join(lines, "\n", &Jason.encode!/1) <> "\n")

      # ?import=1 opens the sheet automatically and discovers the local session
      {:ok, view, _html} = live(conn, ~p"/sessions?import=1")
      render_async(view)
      assert has_element?(view, "#sessions-import-cli", "Import CLI session")
      assert has_element?(view, "#import-cli-sheet")
      assert has_element?(view, "#import-cli-row-0", "Investigate the pool saturation")

      # Close and re-open via button
      view |> element("#import-cli-close") |> render_click()
      refute has_element?(view, "#import-cli-sheet")

      view |> element("#sessions-import-cli") |> render_click()
      render_async(view)
      assert has_element?(view, "#import-cli-sheet")

      # Paste transcript path -> inspect -> preview -> Open as thread
      view
      |> form("#import-cli-inspect-form", %{
        "import_cli" => %{"source" => transcript, "harness" => "claude"}
      })
      |> render_submit()

      assert has_element?(view, "#import-cli-inspected", "Investigate the pool saturation")

      assert {:error, {:live_redirect, %{to: "/chat/" <> thread_id}}} =
               view |> element("#import-cli-open-inspected") |> render_click()

      thread = Ontic.Threads.get(thread_id)
      assert thread != nil
      assert thread.harness == :claude
    end
  end
end
