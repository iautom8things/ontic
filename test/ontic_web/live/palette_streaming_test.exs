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
    assert has_element?(view, "#palette-searched", "Also on annex.")
    assert has_element?(view, "#palette-searched", "2 conversations on annex were not finished.")
    assert has_element?(view, "#palette-searched", "barn is out of reach")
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

    assert [] = Transcripts.search("po", nil, window: window)

    # More newer sessions than the group once read, none of which said it.
    for _ <- 1..25, do: session!(s.pm, %{pointer: pointer, started_at: DateTime.utc_now()})

    hits = Transcripts.search("poller", session.domain, window: window)
    assert [%{session: %{id: id}, path: path, snippet: snippet}] = hits
    assert id == session.id
    assert snippet =~ "poller"
    assert path =~ "?find=poller"

    other = if session.domain == :work, do: :personal, else: :work
    assert Transcripts.search("poller", other, window: window) == []

    # A transcript slower than the deadline is dropped, never waited on.
    slow = fn _session, _cursor ->
      receive do
        :never -> %{messages: [message], cursor: nil}
      end
    end

    {micros, hits} =
      :timer.tc(fn -> Transcripts.search("poller", nil, window: slow, deadline_ms: 50) end)

    assert hits == []
    assert micros < 190_000

    # One that cannot be read is counted and takes nothing down with it.
    broken = fn
      %{id: id}, _cursor when id == session.id -> raise "torn transcript"
      _session, _cursor -> %{messages: [], cursor: nil}
    end

    ExUnit.CaptureLog.capture_log(fn ->
      assert %{hits: [], left: 1} = Transcripts.scan("poller", session.domain, window: broken)
    end)

    # What it did not finish is counted, so the palette can say so.
    assert %{hits: [], left: 26} =
             Transcripts.scan("poller", session.domain, window: slow, deadline_ms: 50)

    assert Repo.get!(Ontic.Sessions.Session, session.id)
  end
end
