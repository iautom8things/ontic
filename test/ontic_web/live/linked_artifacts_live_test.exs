defmodule OnticWeb.LinkedArtifactsLiveTest do
  # /artifacts with the artifacts of a linked machine. annex is a stub.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.artifacts.linked_library"

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, Instances, Ontology, ToolsHelpers}

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    ToolsHelpers.seed!()
    :ok
  end

  @id "0197a000-0000-7000-8000-000000000001"
  @key "annex--n-" <> @id

  defp own!(name, minutes) do
    at = DateTime.utc_now() |> DateTime.add(-minutes, :minute) |> DateTime.to_iso8601()
    props = %{"path" => "/gone/#{name}.md", "last_published_at" => at}

    {:ok, node} =
      Ontology.create_node(:owner, %{kind: "artifact", name: name, props: props, domain: :work})

    "n-" <> node.id
  end

  defp sent(name, minutes, fields \\ %{}) do
    Map.merge(
      %{
        key: "n-" <> @id,
        name: name,
        at: DateTime.add(DateTime.utc_now(), -minutes, :minute),
        provider: "field_note",
        content_type: "markdown",
        domain: :work,
        thread: %{path: "/chat/garden-pm", name: "Garden PM"}
      },
      fields
    )
  end

  # `pages` answers a list by its cursor.
  defp annex!(pages, capabilities \\ %{"artifacts" => true}, item_json \\ &garden_plan/0) do
    test = self()
    item = "/peer/v1/artifacts/n-" <> @id

    FleetStub.online!("annex", %{"capabilities" => capabilities}, fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)

      case conn.request_path do
        "/peer/v1/artifacts" ->
          send(test, {:asked, conn.query_params})

          case pages.(conn.query_params["cursor"]) do
            :late -> Req.Test.transport_error(conn, :timeout)
            page -> Req.Test.json(conn, page)
          end

        ^item ->
          Req.Test.json(conn, item_json.())

        _other ->
          Plug.Conn.send_resp(conn, 404, "")
      end
    end)
  end

  defp garden_plan do
    row = sent("Garden plan", 5)
    %{row: row, preview: %{kind: "markdown", source: "# Beds for spring"}}
  end

  # As `Ontic.Fleet.Peer` tells it.
  defp changed!(view) do
    topic = Ontic.Fleet.Peer.artifacts_topic()
    Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:linked_artifacts_changed, "annex"})
    # The list, then the open one.
    settle(view)
    settle(view)
  end

  defp open!(conn, path \\ "/artifacts") do
    {:ok, view, _html} = live(conn, path)
    settle(view)
  end

  defp settle(view) do
    render_async(view)
    render_async(view)
    view
  end

  defp order(view) do
    ~r/id="library-open-([^"]+)"/
    |> Regex.scan(render(view), capture: :all_but_first)
    |> List.flatten()
  end

  test "its rows join the ones here by time, with its name and a link to its thread", %{
    conn: conn
  } do
    [new, old] = [own!("Newest", 1), own!("Oldest", 9)]

    annex!(fn nil ->
      %{
        rows: [sent("Garden plan", 5, %{pictured: true}), sent("Diary", 2, %{domain: :personal})],
        next: nil
      }
    end)

    view = open!(conn)

    assert order(view) == [new, @key, old]
    row = "#library-row-" <> @key
    assert has_element?(view, row <> " [data-instance=annex]")
    refute has_element?(view, "#library-row-#{new} [data-instance]")
    thumb = "/instances/annex/files/artifacts/n-#{@id}/thumb?theme=light"
    assert has_element?(view, row <> " img[src^='#{thumb}']")
    assert has_element?(view, "#library-turn-#{@key}[href='/instances/annex/chat/garden-pm']")
    refute render(view) =~ "Diary"
    assert has_element?(view, "#library-count", "2 artifacts on this machine, and those of annex")
    refute has_element?(view, "#library-linked")

    view |> element("#library-open-" <> @key) |> render_click()
    settle(view)
    assert_patched(view, "/artifacts?item=" <> @key)
    assert has_element?(view, "#artifact-prose-" <> @key, "Beds for spring")
    assert has_element?(view, "#artifact-facts [data-instance=annex]")
    assert has_element?(view, "#artifact-go-to-turn", "Open thread")
  end

  @tag spec: "ontic.access.req.shared_project"
  test "a row of a project that the machine opened shows, one it does not mark does not", %{
    conn: conn
  } do
    annex!(fn nil ->
      opened = sent("Herb bed", 2, %{key: "n-2", domain: :personal, shared: true})
      %{rows: [opened, sent("Diary", 3, %{key: "n-3", domain: :personal})], next: nil}
    end)

    assert order(open!(conn)) == ["annex--n-2"]
    assert_received {:asked, %{"domain" => "work", "shared" => "1"}}
  end

  @tag spec: "ontic.access.req.shared_project"
  test "under the other domain a machine is asked only when it opened a whole project of it" do
    lead = %{"slug" => "larkspur", "domain" => "personal", "shared" => true}

    for {name, lead, asked} <- [
          {"annex", Map.put(lead, "whole", true), [{"annex", nil}]},
          {"attic", lead, [{"annex", nil}]}
        ] do
      FleetStub.online!(name, %{"leads" => [lead]}, &Plug.Conn.send_resp(&1, 404, ""))
      assert OnticWeb.LinkedArtifacts.machines({:domain, :personal}) == asked
    end
  end

  test "a row opens the turn that made it, in its thread there", %{conn: conn} do
    session = Ecto.UUID.generate()
    turn = %{session_id: session, turn_seq: 3}
    chat = Map.merge(%{path: "/chat/garden-pm", name: "Garden PM"}, turn)
    ran = Map.merge(%{path: "/sessions/#{session}", name: "Garden PM"}, turn)

    annex!(fn nil ->
      rows = [
        sent("Garden plan", 5, %{thread: chat}),
        sent("Seed list", 6, %{key: "n-2", thread: ran})
      ]

      %{rows: rows, next: nil}
    end)

    view = open!(conn)
    href = "/instances/annex/chat/garden-pm?turn=3&session=#{session}"
    assert has_element?(view, "#library-turn-#{@key}[href='#{href}']", "Garden PM")
    href = "/instances/annex/sessions/#{session}#t-3"
    assert has_element?(view, "#library-turn-annex--n-2[href='#{href}']")
  end

  @tag spec: "ontic.artifacts.versions"
  test "its versions are one tile, and an older one is asked for by its own key", %{conn: conn} do
    [new, old] = [sent("Garden plan (final)", 1, %{key: "n-new"}), sent("Garden plan", 5)]
    annex!(fn nil -> %{rows: [Map.put(new, :versions, [new, old])], next: nil} end)

    view = open!(conn)
    assert has_element?(view, "#library-row-annex--n-new [data-versions]", "2 versions")
    view |> element("#library-open-annex--n-new") |> render_click()

    view |> element("#artifact-version-" <> @key) |> render_click()
    settle(view)
    assert has_element?(view, "#artifact-prose-" <> @key, "Beds for spring")
    assert has_element?(view, "#artifact-facts [data-instance=annex]")
    assert has_element?(view, "#artifact-go-to-turn", "Open thread")
  end

  test "an address opens one of its artifacts, and one that is gone says so", %{conn: conn} do
    annex!(fn nil -> %{rows: [], next: nil} end)
    view = open!(conn, "/artifacts?item=" <> @key)
    assert has_element?(view, "#artifact-name", "Garden plan")
    assert has_element?(view, "#artifact-prose-" <> @key, "Beds for spring")

    view = open!(conn, "/artifacts?item=annex--n-" <> Ecto.UUID.generate())
    refute has_element?(view, "#artifact-name")
    assert has_element?(view, "#library-item-gone")
  end

  test "an open one that is made again there takes its new version, and so does the list", %{
    conn: conn
  } do
    made = start_supervised!({Agent, fn -> {5, "Six long rows"} end})

    annex!(
      fn nil -> %{rows: [sent("Garden plan", made |> Agent.get(& &1) |> elem(0))], next: nil} end,
      %{"artifacts" => true},
      fn ->
        {minutes, text} = Agent.get(made, & &1)
        %{row: sent("Garden plan", minutes), preview: %{kind: "markdown", source: text}}
      end
    )

    own = own!("Between", 3)
    view = open!(conn, "/artifacts?item=" <> @key)
    assert has_element?(view, "#artifact-inside", "Six long rows")
    assert order(view) == [own, @key]

    Agent.update(made, fn _ -> {1, "Two rows"} end)
    changed!(view)
    # The tiles whose picture never came ask once more.
    assert_push_event(view, "linked-pictures", %{name: "annex"})
    assert has_element?(view, "#artifact-inside", "Two rows")
    assert order(view) == [@key, own]
  end

  test "a page in a frame from there waits for its New version button", %{conn: conn} do
    made = start_supervised!({Agent, fn -> 5 end})

    annex!(
      fn nil -> %{rows: [sent("Garden plan", Agent.get(made, & &1))], next: nil} end,
      %{"artifacts" => true},
      fn ->
        minutes = Agent.get(made, & &1)
        row = sent("Garden plan", minutes, %{provider: "file", content_type: "html"})
        %{row: row, preview: %{kind: "html", source: "<input>"}}
      end
    )

    view = open!(conn, "/artifacts?item=" <> @key)
    frame = "#artifact-#{@key}-iframe"
    assert has_element?(view, frame)

    Agent.update(made, fn _ -> 1 end)
    changed!(view)
    assert has_element?(view, "#artifact-newer[hidden] #artifact-new-version")
    assert has_element?(view, frame)

    view |> element("#artifact-new-version") |> render_click()
    settle(view)
    refute has_element?(view, "#artifact-new-version")
    assert has_element?(view, "iframe[id^='artifact-#{@key}-']:not(#{frame})")
  end

  test "a read again keeps the older rows that are loaded, and a failed one changes nothing", %{
    conn: conn
  } do
    made = start_supervised!({Agent, fn -> :first end})

    annex!(fn
      nil ->
        case Agent.get(made, & &1) do
          :first -> %{rows: [sent("Garden plan", 5)], next: "more"}
          :second -> %{rows: [sent("Compost", 1, %{key: "n-3"})], next: "less"}
          :late -> :late
        end

      "more" ->
        %{rows: [sent("Seed list", 7, %{key: "n-2"})], next: nil}
    end)

    view = open!(conn)
    view |> element("#library-more") |> render_click()
    settle(view)
    assert order(view) == [@key, "annex--n-2"]

    Agent.update(made, fn _ -> :second end)
    changed!(view)
    assert order(view) == ["annex--n-3", @key, "annex--n-2"]
    refute has_element?(view, "#library-more")

    Agent.update(made, fn _ -> :late end)
    changed!(view)
    assert order(view) == ["annex--n-3", @key, "annex--n-2"]
    refute has_element?(view, "#library-linked")
  end

  test "Machine shows one machine alone, and the filters go to it", %{conn: conn} do
    own = own!("Newest", 1)
    annex!(fn nil -> %{rows: [sent("Garden plan", 5)], next: nil} end)

    view = open!(conn, "/artifacts?machine=annex&kind=note")
    assert order(view) == [@key]
    refute has_element?(view, "#library-count")
    assert_received {:asked, %{"kind" => "note", "domain" => "work"}}

    view = open!(conn, "/artifacts?machine=" <> Instances.name())
    assert order(view) == [own]
    refute_received {:asked, _params}
  end

  test "older rows wait for a machine that has more, and Show more asks it", %{conn: conn} do
    [new, old] = [own!("Newest", 1), own!("Oldest", 9)]

    annex!(fn
      nil -> %{rows: [sent("Garden plan", 5)], next: "more"}
      "more" -> %{rows: [sent("Seed list", 7, %{key: "n-2"})], next: nil}
    end)

    view = open!(conn)
    assert order(view) == [new, @key]
    view |> element("#library-more") |> render_click()
    settle(view)
    assert order(view) == [new, @key, "annex--n-2", old]
    refute has_element?(view, "#library-more")
  end

  test "a late machine and an older one each say so in one line, beside the rows here", %{
    conn: conn
  } do
    own = own!("Newest", 1)
    annex!(fn nil -> :late end)
    view = open!(conn)
    assert order(view) == [own]
    assert has_element?(view, "#library-linked-annex", "annex did not answer in time")
  end

  test "a tile's later tries go to the machine as the first one does", %{conn: conn} do
    test = self()

    FleetStub.online!("annex", %{"capabilities" => %{"artifacts" => true}}, fn conn ->
      send(test, {:thumb, conn.request_path, conn.query_string})
      Plug.Conn.send_resp(conn, 404, "")
    end)

    path = "/instances/annex/files/artifacts/n-#{@id}/thumb?theme=dark&v=1&r=2"
    assert conn |> get(path) |> response(404)
    asked = "/peer/v1/artifacts/n-#{@id}/thumb"
    assert_received {:thumb, ^asked, "theme=dark"}
  end

  test "an older Ontic is not asked", %{conn: conn} do
    own = own!("Newest", 1)
    annex!(fn nil -> %{rows: [], next: nil} end, %{})
    FleetStub.older!("annex")
    view = open!(conn)
    assert order(view) == [own]
    assert has_element?(view, "#library-linked-annex", "annex runs an older Ontic")
    refute_received {:asked, _params}
  end
end
