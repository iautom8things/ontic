defmodule OnticWeb.PaletteStreamingTest do
  # Cmd K's groups land one task at a time (ontic.web.shell.req.palette_streaming),
  # and transcript hits open their thread at the match
  # (ontic.web.shell.req.palette_transcripts).
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest
  import Ontic.ToolsHelpers, only: [seed!: 0, session!: 2]

  alias Ontic.{Ontology, Repo}
  alias Ontic.Search.Transcripts
  alias OnticWeb.PaletteComponents

  setup :register_and_log_in_owner

  defp search_palette(view, query) do
    view |> element("#palette-form") |> render_change(%{"q" => query})
    render_async(view)
  end

  # An Ontic that finds agents, tickets, facts and sessions for others.
  defp searches(snapshot) do
    can = Map.get(snapshot, "capabilities", %{})
    Map.put(snapshot, "capabilities", Map.put(can, "search", true))
  end

  @tag spec: "ontic.web.shell.req.palette_streaming"
  test "palette streams facts with marked snippets, keeps group order, and shows pending search status",
       %{conn: conn} do
    s = seed!()

    {:ok, node} =
      Ontology.create_node(:owner, %{
        kind: :person,
        name: "Wombat Keeper",
        project_id: s.triage.id
      })

    {:ok, _} =
      Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: "note",
        value: "feeds at noon",
        project_id: s.triage.id
      })

    {:ok, view, _html} = live(conn, ~p"/instances")
    assert has_element?(view, "#palette-places[phx-update=ignore] #palette-places-0[data-label]")

    search_palette(view, "wombat")
    assert has_element?(view, "#palette-facts-0", "Wombat Keeper")
    assert has_element?(view, "#palette-facts-0 mark", "Wombat")
    refute has_element?(view, "#palette-facts-0 span.text-meta", "Wombat Keeper")
    assert has_element?(view, "#palette-facts-0 svg[data-kind]")
    refute has_element?(view, "#palette-searching")
    assert has_element?(view, "#palette-places-0")

    found = [{"Messages", [%{label: "Triage PM", path: "/chat/triage-pm?find=poller"}]}]

    html =
      render_component(&PaletteComponents.render/1,
        id: "palette-content",
        query: "poller",
        ctx: nil,
        myself: nil,
        expanded: MapSet.new(),
        pending: [:transcripts],
        results: %{
          transcripts: {found, []},
          names: {[{"Threads", [%{label: "Poller fix", path: "/chat/x"}]}], []}
        }
      )

    doc = LazyHTML.from_fragment(html)

    assert doc
           |> LazyHTML.query("#palette-options h3")
           |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim())) ==
             ["On this page", "Places", "Threads", "Messages", "Actions"]

    assert doc |> LazyHTML.query("#palette-searching[role=status]") |> LazyHTML.text() =~
             "Searching messages"
  end

  @tag spec: "ontic.web.shell.req.palette_linked_names"
  test "agents, tickets, facts and sessions of linked machines stand below all else, asked once",
       %{conn: conn} do
    s = seed!()
    Ontic.FleetStub.use_stub!()
    test = self()

    {:ok, node} =
      Ontology.create_node(:owner, %{
        kind: :person,
        name: "Wombat Keeper",
        project_id: s.triage.id
      })

    {:ok, _} =
      Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: "note",
        value: "feeds at noon",
        project_id: s.triage.id
      })

    here = Repo.get_by!(Ontology.Fact, subject_id: node.id)
    fact = %{"ref" => "f-annex1", "project" => "Burrow", "domain" => "work"}

    found = %{
      "agents" => [%{"slug" => "wombat-pm", "name" => "Wombat PM", "project" => "Burrow"}],
      "tickets" => [
        %{
          "id" => "bur-7",
          "title" => "Wombat door",
          "board" => "burrow",
          "name" => "Burrow",
          "domain" => "work"
        },
        %{
          "id" => "bur-8",
          "title" => "Wombat sleeps at one",
          "board" => "burrow",
          "name" => "Burrow",
          "domain" => "work"
        },
        # What the link does not serve is dropped here too, unless that machine shares its project.
        %{"id" => "p-1", "title" => "Wombat bath", "board" => "home", "domain" => "personal"},
        %{
          "id" => "p-2",
          "title" => "Wombat swing",
          "board" => "yard",
          "domain" => "personal",
          "shared" => true
        }
      ],
      "facts" => [
        Map.merge(fact, %{"id" => Ecto.UUID.generate(), "statement" => "Wombat sleeps at one"}),
        # One that this machine has too stands under Facts.
        Map.merge(fact, %{"id" => here.id, "statement" => "Wombat Keeper feeds at noon"})
      ],
      "sessions" => [
        %{"id" => Ecto.UUID.generate(), "name" => "Wombat PM", "harness" => "codex", "x" => 1}
      ]
    }

    Ontic.FleetStub.online!("annex", searches(Ontic.FleetStub.snapshot()), fn
      %{request_path: "/peer/v1/operator/search"} = conn ->
        send(test, {:asked, URI.decode_query(conn.query_string)})
        Req.Test.json(conn, found)

      conn ->
        Plug.Conn.send_resp(conn, 404, "")
    end)

    Ontic.FleetStub.peer!(
      "annex",
      Map.put(Ontic.Fleet.Store.get("annex"), :allowed_domains, [:work])
    )

    Ontic.FleetStub.peer!("barn", %{status: :online, snapshot: %{"capabilities" => %{}}})
    Ontic.FleetStub.older!("barn")

    {:ok, view, _html} = live(conn, ~p"/instances")
    view |> element("#palette-form") |> render_change(%{"q" => "wombat"})
    render_async(view, 5_000)

    group = "#palette-group-on-other-machines"
    row = &"#{group} [data-label='#{&1}'] a[href='#{&2}']"

    assert has_element?(
             view,
             row.("Wombat PM", "/instances/annex/agents/wombat-pm"),
             "Agent in Burrow"
           )

    assert has_element?(
             view,
             "#{group} a[href^='/tickets'][href*='annex--burrow']",
             "Wombat door"
           )

    assert has_element?(
             view,
             row.("Wombat sleeps at one", "/memory?instance=annex&tab=facts&q=f-annex1"),
             "Fact in Burrow"
           )

    assert has_element?(view, "#{group} a[href^='/instances/annex/sessions/']", "Session")

    # Two rows with the same words each say what they are.
    for what <- ~w(Ticket Fact),
        do: assert(has_element?(view, "#{group} [data-palette-context]", what))

    refute has_element?(view, group, "Wombat Keeper")
    refute has_element?(view, group, "Wombat bath")
    assert has_element?(view, "#{group} a[href*='annex--yard']", "Wombat swing")
    assert has_element?(view, "#palette-group-facts", "Wombat Keeper")

    heads = view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("#palette-options h3")
    heads = Enum.map(heads, &(&1 |> LazyHTML.text() |> String.trim()))
    assert List.last(heads -- ["Actions", "On this page"]) == "On other machines"

    assert has_element?(
             view,
             "#palette-searched",
             "barn runs an older Ontic, so its agents, tickets, facts and sessions are not shown."
           )

    assert_receive {:asked, %{"q" => "wombat"}}
    refute_receive {:asked, _again}, 20
  end

  @tag spec: "ontic.web.shell.req.palette_linked_names"
  test "a kind with many rows on linked machines hides none of the others", %{conn: conn} do
    Ontic.FleetStub.use_stub!()
    fact = %{"id" => Ecto.UUID.generate(), "ref" => "f-barn1", "statement" => "Wombat sleeps"}

    tickets =
      for n <- 1..5,
          do: %{
            "id" => "bur-#{n}",
            "title" => "Wombat #{n}",
            "board" => "burrow",
            "domain" => "work"
          }

    # Both machines have the same fact, and it stands there once.
    for machine <- ~w(annex barn) do
      Ontic.FleetStub.online!(machine, searches(Ontic.FleetStub.snapshot()), fn
        %{request_path: "/peer/v1/operator/search"} = conn ->
          Req.Test.json(conn, %{"tickets" => tickets, "facts" => [fact]})

        conn ->
          Plug.Conn.send_resp(conn, 404, "")
      end)
    end

    {:ok, view, _html} = live(conn, ~p"/instances")
    view |> element("#palette-form") |> render_change(%{"q" => "wombat"})
    render_async(view, 5_000)

    group = "#palette-group-on-other-machines"

    labels = fn ->
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#{group} [data-label^='Wombat']")
      |> LazyHTML.attribute("data-label")
    end

    # The best ticket of each machine, then the fact, then the other tickets in turn.
    first = ["Wombat 1", "Wombat 1", "Wombat sleeps", "Wombat 2", "Wombat 2", "Wombat 3"]
    assert Enum.take(labels.(), 6) == first
    assert length(labels.()) == 8

    view |> element("#{group} [data-expand] [phx-click]") |> render_click()
    assert length(labels.()) == 11
  end

  @tag spec: "ontic.web.shell.req.palette_linked_messages"
  test "messages of linked machines come last, by thread and machine, and the rest is named",
       %{conn: conn} do
    seed!()
    Ontic.FleetStub.use_stub!()

    Ontic.FleetStub.online!("annex", Ontic.FleetStub.snapshot(), fn
      %{request_path: "/peer/v1/messages"} = conn ->
        assert %{"q" => "wombat"} = URI.decode_query(conn.query_string)

        Req.Test.json(conn, %{
          "left" => 2,
          "hits" => [
            %{
              "place" => "chat",
              "id" => "triage-pm",
              "name" => "Keeper rota",
              "agent" => "Triage PM",
              "snippet" => "The wombat keeper is on duty.",
              "at" => "2026-12-09T09:00:00Z"
            },
            # An older release finds parts of words too.
            %{
              "place" => "chat",
              "id" => "other",
              "name" => "Pouch rota",
              "snippet" => "The unwombatlike keeper.",
              "at" => "2026-12-10T09:00:00Z"
            }
          ]
        })

      conn ->
        Plug.Conn.send_resp(conn, 404, "")
    end)

    Ontic.FleetStub.peer!("barn")

    {:ok, view, _html} = live(conn, ~p"/instances")
    view |> element("#palette-form") |> render_change(%{"q" => "wombat"})
    render_async(view, 5_000)

    row = "#palette-messages-on-other-machines-0"
    assert has_element?(view, row <> " a[href='/instances/annex/chat/triage-pm?find=wombat']")
    assert has_element?(view, row, "Keeper rota")
    assert has_element?(view, row, "Triage PM: ")
    assert has_element?(view, row, "annex")
    refute has_element?(view, "#palette-options", "Pouch rota")
    assert has_element?(view, "#palette-searched", "2 conversations on annex are not read yet.")
    assert has_element?(view, "#palette-searched", "barn is out of reach")
  end

  @tag spec: "ontic.web.shell.req.palette_linked_messages"
  test "a linked machine is asked only for what its link serves, and one that is slow is named",
       %{conn: conn} do
    seed!()
    Ontic.FleetStub.use_stub!()
    test = self()

    peer =
      Ontic.FleetStub.online!("annex", searches(Ontic.FleetStub.snapshot()), fn
        %{request_path: "/peer/v1/operator/search"} = conn ->
          Req.Test.json(conn, %{})

        %{request_path: "/peer/v1/messages"} = conn ->
          asked = URI.decode_query(conn.query_string)
          send(test, {:asked, asked["domains"]})

          if asked["q"] == "slow wombat",
            do: Req.Test.transport_error(conn, :timeout),
            else: Req.Test.json(conn, %{"hits" => [], "left" => 0})

        conn ->
          Plug.Conn.send_resp(conn, 404, "")
      end)

    search = fn served, focus, text ->
      Ontic.Fleet.Store.put(%{peer | allowed_domains: served})
      OnticWeb.DomainFocus.set(focus)
      {:ok, view, _html} = live(conn, ~p"/instances")
      view |> element("#palette-form") |> render_change(%{"q" => text})
      render_async(view, 5_000)
      view
    end

    view = search.([:work], :personal, "wombat")
    refute_received {:asked, _domains}
    refute has_element?(view, "#palette-searched", "annex")

    view = search.([:work], :all, "wombat")
    assert_received {:asked, "work"}
    refute has_element?(view, "#palette-searched", "annex")

    search.([:work, :personal], :all, "wombat")
    assert_received {:asked, nil}

    view = search.([:work, :personal], :personal, "slow wombat")
    assert_received {:asked, "personal"}
    assert has_element?(view, "#palette-searched", "annex did not answer in time")
  end

  @tag spec: "ontic.web.shell.req.palette_preview"
  test "a found message shows more of itself, and one of an older build its short text",
       %{conn: conn} do
    seed!()
    Ontic.FleetStub.use_stub!()

    hit = %{
      "place" => "chat",
      "id" => "triage-pm",
      "name" => "Keeper rota",
      "agent" => "Triage PM",
      "snippet" => "The wombat keeper is on duty.",
      "at" => "2026-12-09T09:00:00Z"
    }

    more = %{
      "id" => "rota",
      "text" => "The **wombat** keeper is on duty.\nThe next one comes at noon.",
      "by" => "agent",
      "asked" => "Who is on duty?",
      "turn" => 12,
      "turn_session" => "0197a000-0000-7000-8000-0000000000aa",
      "project" => "Zoo"
    }

    Ontic.FleetStub.online!("annex", Ontic.FleetStub.snapshot(), fn
      %{request_path: "/peer/v1/messages"} = conn ->
        Req.Test.json(conn, %{"left" => 0, "hits" => [Map.merge(hit, more), hit]})

      conn ->
        Plug.Conn.send_resp(conn, 404, "")
    end)

    {:ok, view, _html} = live(conn, ~p"/instances")
    view |> element("#palette-form") |> render_change(%{"q" => "wombat"})
    render_async(view, 5_000)

    preview = "#palette-messages-on-other-machines-0 [data-preview]"

    for text <- ["annex", "Zoo", "Turn 12", "Keeper rota", "Who is on duty?", "Triage PM"],
        do: assert(has_element?(view, preview, text))

    assert has_element?(view, preview, "The next one comes at noon.")
    assert has_element?(view, preview <> " mark", "wombat")
    assert has_element?(view, preview, "Linked, annex")

    assert has_element?(
             view,
             preview <>
               " a[href='/instances/annex/chat/rota?find=wombat&turn=12&session=0197a000-0000-7000-8000-0000000000aa']",
             "Jump to turn 12"
           )

    older = "#palette-messages-on-other-machines-1 [data-preview]"
    assert has_element?(view, older, "The wombat keeper is on duty.")

    assert has_element?(
             view,
             older <> " a[href='/instances/annex/chat/triage-pm?find=wombat']",
             "Open"
           )

    refute has_element?(view, older, "Turn")
  end

  @tag spec: "ontic.web.shell.req.palette_linked_messages"
  test "a linked machine whose search breaks is named, and the page stays", %{conn: conn} do
    seed!()
    Ontic.FleetStub.use_stub!()

    Ontic.FleetStub.online!("annex", Ontic.FleetStub.snapshot(), fn
      %{request_path: "/peer/v1/messages"} -> raise "torn answer"
      conn -> Plug.Conn.send_resp(conn, 404, "")
    end)

    {:ok, view, _html} = live(conn, ~p"/instances")

    ExUnit.CaptureLog.capture_log(fn ->
      view |> element("#palette-form") |> render_change(%{"q" => "triage"})
      render_async(view, 5_000)
    end)

    assert has_element?(view, "[data-palette-row]", "Triage PM")
    assert has_element?(view, "#palette-searched", "Messages on annex could not be searched.")
  end

  @tag spec: "ontic.web.shell.req.palette_transcripts"
  test "transcript search reads recent sessions of the domain within its deadline" do
    s = seed!()
    pointer = %{"path" => "/tmp/none.jsonl"}
    session = session!(s.pm, %{pointer: pointer})

    message = %{
      role: :assistant,
      message_id: "m-1",
      text: "The poller backs off after three tries.",
      at: DateTime.to_iso8601(DateTime.utc_now())
    }

    window = fn
      %{id: id}, nil when id == session.id -> %{messages: [message], cursor: nil}
      _session, _cursor -> %{messages: [], cursor: nil}
    end

    assert [] = Transcripts.scan("po", nil, window: window).hits

    # More newer sessions than the group once read, none of which said it.
    for _ <- 1..25, do: session!(s.pm, %{pointer: pointer, started_at: DateTime.utc_now()})

    hits = Transcripts.scan("poller", session.domain, window: window).hits
    assert [%{session: %{id: id}, path: path, snippet: snippet}] = hits
    assert id == session.id
    assert snippet =~ "poller"
    assert path =~ "?find=poller"

    other = if session.domain == :work, do: :personal, else: :work
    assert Transcripts.scan("poller", other, window: window).hits == []

    # A transcript slower than the deadline is dropped, never waited on.
    slow = fn _session, _cursor ->
      receive do
        :never -> %{messages: [message], cursor: nil}
      end
    end

    {micros, hits} =
      :timer.tc(fn -> Transcripts.scan("poller", nil, window: slow, deadline_ms: 50).hits end)

    assert hits == []
    assert micros < 190_000

    # One that cannot be read is counted and takes nothing down with it.
    broken = fn
      %{id: id}, _cursor when id == session.id -> raise "torn transcript"
      _session, _cursor -> %{messages: [], cursor: nil}
    end

    ExUnit.CaptureLog.capture_log(fn ->
      assert %{hits: [], left: 0, failed: 1, next: nil} =
               Transcripts.scan("poller", session.domain, window: broken)
    end)

    # What it did not finish is counted, so the palette can say so.
    assert %{hits: [], left: 26, next: 0} =
             Transcripts.scan("poller", session.domain, window: slow, deadline_ms: 50)

    # The next search goes on where this one stopped, past what was read.
    assert %{hits: [%{session: %{id: ^id}}], left: 0, next: nil} =
             Transcripts.scan("poller", session.domain, window: window, from: 20)

    assert %{hits: [], left: 0} =
             Transcripts.scan("poller", session.domain, window: window, from: 26)

    assert Repo.get!(Ontic.Sessions.Session, session.id)
  end

  @tag spec: "ontic.web.shell.req.palette_transcripts"
  test "a hit is told while a long conversation is still read, and the reading ends with its caller" do
    s = seed!()
    test = self()
    now = DateTime.utc_now()
    long = session!(s.pm, %{pointer: %{}, started_at: now})
    short = session!(s.pm, %{pointer: %{}, started_at: DateTime.add(now, -11, :day)})

    message = %{role: :assistant, message_id: "m-1", text: "The gannet flies at noon.", at: nil}

    window = fn
      %{id: id}, nil when id == long.id ->
        send(test, {:reading, self()})

        receive do
          :never -> %{messages: [], cursor: nil}
        end

      %{id: id}, nil when id == short.id ->
        %{messages: [message], cursor: nil}

      _session, _cursor ->
        %{messages: [], cursor: nil}
    end

    # As the page runs it: a task that the next letter cancels.
    task =
      Task.async(fn ->
        Transcripts.scan("gannet", nil, window: window, progress: &send(test, {:so_far, &1}))
      end)

    assert_receive {:so_far, %{hits: [%{snippet: "The gannet" <> _}], left: left}}, 2_000
    assert left >= 1

    assert_receive {:reading, reader}
    ref = Process.monitor(reader)
    Task.shutdown(task, :brutal_kill)
    assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 1_000
  end

  @tag spec: "ontic.web.shell.req.palette_linked_messages"
  test "the next search of a page ends the one a linked machine still reads for it" do
    s = seed!()
    test = self()
    session!(s.pm, %{pointer: %{}})

    stuck = fn _session, _cursor ->
      send(test, {:reading, self()})

      receive do
        :never -> %{messages: [], cursor: nil}
      end
    end

    quick = fn _session, _cursor -> %{messages: [], cursor: nil} end
    page = {"annex", "phx-#{System.unique_integer()}"}
    other = {"annex", "phx-#{System.unique_integer()}"}

    old = Task.async(fn -> Transcripts.scan("gannet", nil, window: stuck, reader: page) end)
    assert_receive {:reading, reader}, 1_000
    ref = Process.monitor(reader)

    # Another page's search leaves it alone.
    assert %{left: 0} = Transcripts.scan("gannet", nil, window: quick, reader: other)
    refute_received {:DOWN, ^ref, :process, _pid, _reason}

    assert %{left: 0} = Transcripts.scan("gannets", nil, window: quick, reader: page)
    assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 1_000
    assert %{hits: [], left: 1, next: nil} = Task.await(old)
  end

  @tag spec: "ontic.web.shell.req.palette_linked_messages"
  test "a linked machine is asked until it read everything", %{conn: conn} do
    seed!()
    Ontic.FleetStub.use_stub!()
    test = self()

    Ontic.FleetStub.online!("annex", Ontic.FleetStub.snapshot(), fn
      %{request_path: "/peer/v1/messages"} = conn ->
        assert %{"reader" => "phx-" <> _} = params = URI.decode_query(conn.query_string)
        from = params["from"]
        send(test, {:asked, from})

        hit = %{
          "place" => "chat",
          "id" => "triage-pm",
          "name" => "Keeper rota",
          "snippet" => "The wombat keeper is on duty.",
          "whole" => true,
          "at" => "2026-12-09T09:00:00Z"
        }

        Req.Test.json(
          conn,
          if(from == "40",
            do: %{"hits" => [hit], "left" => 0, "failed" => 1, "next" => nil},
            else: %{"hits" => [], "left" => 12, "failed" => 0, "next" => 40}
          )
        )

      conn ->
        Plug.Conn.send_resp(conn, 404, "")
    end)

    {:ok, view, _html} = live(conn, ~p"/instances")
    view |> element("#palette-form") |> render_change(%{"q" => "wombat"})
    render_async(view, 5_000)

    assert_received {:asked, nil}
    assert_received {:asked, "40"}
    refute_received {:asked, _}
    assert has_element?(view, "#palette-messages-on-other-machines-0", "Keeper rota")
    refute has_element?(view, "#palette-searched", "not read yet")

    assert has_element?(
             view,
             "#palette-searched",
             "One conversation on annex could not be read."
           )
  end

  @tag spec: "ontic.web.shell.req.palette_linked_messages"
  test "a machine that only connects here is asked too, and named when it is not", %{conn: conn} do
    seed!()
    Ontic.FleetStub.use_stub!()
    Ontic.FleetStub.peer!("annex", %{enabled: false, they_connect: true})

    search = fn ->
      {:ok, view, _html} = live(conn, ~p"/instances")
      view |> element("#palette-form") |> render_change(%{"q" => "wombat"})
      render_async(view, 5_000)
      view
    end

    away = "annex is out of reach, so its messages were not searched."
    assert has_element?(search.(), "#palette-searched", away)
    test = self()

    hit = %{
      "place" => "chat",
      "id" => "triage-pm",
      "name" => "Keeper rota",
      "snippet" => "The wombat keeper is on duty.",
      "whole" => true
    }

    start_supervised!(
      {Task,
       fn ->
         Process.put(:"$callers", [test])
         Ontic.Fleet.Line.open("annex", ["messages"])
         send(test, :open)

         receive do
           {:line_question, text} ->
             body = %{"hits" => [hit], "left" => 0, "failed" => 0, "next" => nil}
             Ontic.Fleet.Line.take("annex", Jason.decode!(text)["id"], 200, body)
         end

         receive do: (:close -> :ok)
       end}
    )

    assert_receive :open
    view = search.()
    row = "#palette-messages-on-other-machines-0"
    assert has_element?(view, row, "Keeper rota")
    refute has_element?(view, "#palette-searched", "messages")

    away =
      "This machine cannot connect to annex, so its agents, tickets, facts and sessions are not"

    assert has_element?(view, "#palette-searched", away)

    # Its thread cannot be read from here, so neither the preview nor the row opens it.
    preview = row <> " [data-preview-foot]"
    assert has_element?(view, preview, "Opens only on annex")
    refute has_element?(view, row <> " a")
    refute has_element?(view, row <> " [data-palette-key]")
  end

  @tag spec: "ontic.web.shell.req.palette_linked_messages"
  test "a search that ran out of time never says that nothing matches", %{conn: conn} do
    seed!()
    Ontic.FleetStub.use_stub!()

    # An older release stops after its time and offers no way to read on.
    Ontic.FleetStub.online!("annex", Ontic.FleetStub.snapshot(), fn
      %{request_path: "/peer/v1/messages"} = conn ->
        Req.Test.json(conn, %{"hits" => [], "left" => 328})

      conn ->
        Plug.Conn.send_resp(conn, 404, "")
    end)

    {:ok, view, _html} = live(conn, ~p"/instances")
    view |> element("#palette-form") |> render_change(%{"q" => "zzqxv"})
    render_async(view, 5_000)

    refute has_element?(view, "#palette-options", "No matches")
    assert has_element?(view, "#palette-no-results", "Nothing found so far.")
    refute has_element?(view, "#palette-no-results", "No matches")

    assert has_element?(
             view,
             "#palette-searched",
             "328 conversations on annex are not read yet."
           )
  end
end
