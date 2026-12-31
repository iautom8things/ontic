defmodule OnticWeb.LinkedSessionsTest do
  # /sessions with the sessions of linked machines: what a machine answers for a link, and the
  # one list made of all of them.
  use OnticWeb.ConnCase, async: true, group: :logins

  @moduletag :web_threads
  @moduletag spec: "ontic.web.shell.req.linked_sessions"

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, Projects, Repo, ToolsHelpers}
  alias OnticWeb.AgentEndpoint

  @key "operator-key-for-tests"

  setup :register_and_log_in_owner

  setup do
    seeds = ToolsHelpers.seed!()
    FleetStub.use_stub!()
    FleetStub.write_key!("annex", @key)
    allow!(["work"])
    %{pm: seeds.pm}
  end

  defp allow!(domains) do
    path = Ontic.Instances.peers_path()
    peer = %{name: "annex", ssh_target: "me@annex", ssh_key_path: "/k", allowed_domains: domains}
    File.write!(path, Jason.encode!([peer]))
    File.chmod!(path, 0o600)
  end

  # What this machine answers to annex.
  defp ask(query) do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer " <> @key)
    |> dispatch(AgentEndpoint, :get, "/peer/v1/operator/sessions?" <> query, nil)
    |> json_response(200)
  end

  defp at(minutes), do: DateTime.add(~U[2026-12-03 08:00:00.000000Z], minutes, :minute)

  defp session!(pm, minutes, more \\ %{}) do
    ended = %{status: :ended, end_reason: :idle, domain: :work, turn: 0, started_at: at(minutes)}
    ToolsHelpers.session!(pm, Map.merge(ended, more))
  end

  # The sessions of box, one at each of `minutes`.
  defp box_rows(minutes) do
    for n <- minutes do
      %{
        "id" => "0193a0a0-0000-7000-8000-" <> String.pad_leading("#{n}", 12, "0"),
        "session" => %{
          "kind" => "chat",
          "harness" => "codex",
          "model" => "gpt-6",
          "status" => "ended",
          "end_reason" => "crashed",
          "domain" => "work",
          "started_at" => at(n),
          "inserted_at" => at(n)
        },
        "agent" => %{"slug" => "far-pm", "name" => "Far PM #{n}", "kind" => "chat"},
        "version" => 3,
        "after" => "Resumed"
      }
    end
  end

  defp box!(answer) do
    test = self()

    snapshot =
      put_in(FleetStub.snapshot(), [Access.key("capabilities", %{}), "sessions"], true)

    FleetStub.online!("box", snapshot, fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)
      send(test, {:asked, conn.request_path, conn.query_params})
      answer.(conn)
    end)
  end

  defp open(conn, path \\ "/sessions") do
    {:ok, view, _html} = live(conn, path)
    render_async(view, 2_000)
    view
  end

  defp names(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#sessions > a")
    |> LazyHTML.attribute("id")
  end

  test "a link reads the sessions of its own domain, by project before login", %{pm: pm} do
    {:ok, garden} = Projects.create(:owner, %{name: "Garden", domain: :personal})
    shown = session!(pm, 1)
    hidden = session!(pm, 2, %{project_id: garden.id})
    session!(pm, 3, %{status: :ended, end_reason: :crashed})

    answer = ask("why=idle")
    assert [%{"id" => id, "agent" => %{"slug" => "triage-pm"}}] = answer["sessions"]
    assert id == shown.id
    refute Jason.encode!(answer) =~ hidden.id

    # A link with one domain gets no other by asking for it.
    assert ask("focus=personal") == %{"sessions" => [], "cursor" => nil}
    allow!(["personal"])
    assert [%{"id" => id}] = ask("")["sessions"]
    assert id == hidden.id
  end

  test "an agent of a project the link may not see and a login of the other domain have no name",
       %{pm: pm} do
    {:ok, garden} = Projects.create(:owner, %{name: "Garden", domain: :personal})
    {:ok, _} = Ontic.Domains.set_profile_domain(:owner, {:claude, "my-garden"}, :personal)

    {:ok, %{agent: agent}} =
      Ontic.Agents.create(:owner, %{
        slug: "quillfeather",
        name: "Quillfeather",
        kind: :chat,
        project_id: garden.id,
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :ask
      })

    here = %{project_id: pm.project_id, harness: :claude}
    asked = session!(agent, 1, Map.put(here, :profile, "my-garden"))
    helper = %{kind: :helper, title: "Count", parent_session_id: asked.id}
    session!(pm, 2, Map.merge(here, helper))

    answer = ask("")

    assert [%{"parent" => "Another agent"}, %{"agent" => shown, "session" => session}] =
             answer["sessions"]

    assert %{"name" => "Another agent", "slug" => nil} = shown
    refute session["profile"] || session["domain"]
    refute Jason.encode!(answer) =~ ~r/quillfeather|my-garden/i

    allow!(["work", "personal"])
    assert Jason.encode!(ask("")) =~ "my-garden"
    assert [_] = ask("agent=quillfeather")["sessions"]

    # Asking for the agent by its short name would say whose the rows are.
    allow!(["work"])
    assert ask("agent=quillfeather") == %{"sessions" => [], "cursor" => nil}
  end

  test "a page is full although the link may not see most sessions", %{pm: pm} do
    {:ok, garden} = Projects.create(:owner, %{name: "Garden", domain: :personal})

    for n <- 1..120 do
      session!(pm, n, if(rem(n, 3) == 0, do: %{}, else: %{project_id: garden.id}))
    end

    assert %{"sessions" => first, "cursor" => cursor} = ask("")
    assert length(first) >= 30
    assert %{"sessions" => rest, "cursor" => nil} = ask("cursor=" <> cursor)
    assert length(Enum.uniq_by(first ++ rest, & &1["id"])) == 40

    # The place it goes on from can be a session the link may not see.
    assert {:error, _not_base64} = cursor |> Base.url_decode64(padding: false) |> opened()
  end

  defp opened({:ok, text}), do: Jason.decode(text)
  defp opened(:error), do: {:error, :sealed}

  test "what came after a session is said only when the link may see it", %{pm: pm} do
    {:ok, garden} = Projects.create(:owner, %{name: "Garden", domain: :personal})
    first = session!(pm, 1)
    next = session!(pm, 2, %{handoff_from_id: first.id, project_id: garden.id})
    assert [%{"after" => nil}] = ask("")["sessions"]
    next |> Ecto.Changeset.change(project_id: pm.project_id) |> Repo.update!()
    assert %{"after" => "Handed off"} = List.last(ask("")["sessions"])
  end

  test "it comes a page at a time, each session once", %{pm: pm} do
    for n <- 1..35, do: session!(pm, n)
    assert %{"sessions" => first, "cursor" => cursor} = ask("")
    assert length(first) == 30
    assert %{"sessions" => second, "cursor" => nil} = ask("cursor=" <> cursor)
    ids = for row <- first ++ second, uniq: true, do: row["id"]
    assert length(ids) == 35
    # A cursor nobody made reads from the start.
    assert length(ask("cursor=nonsense")["sessions"]) == 30
  end

  test "the list has the rows of both machines by time, and each opens where it is", c do
    mine = for n <- [10, 30], do: session!(c.pm, n)
    box!(&Req.Test.json(&1, %{"sessions" => box_rows([40, 20]), "cursor" => nil}))
    view = open(c.conn)
    [ten, thirty] = Enum.map(mine, &("session-row-" <> &1.id))

    assert ["session-row-box--" <> _ = forty, ^thirty, "session-row-box--" <> _, ^ten] =
             names(view)

    assert has_element?(view, "##{forty}", "Far PM 40")
    assert has_element?(view, "##{forty}", "box")
    assert has_element?(view, "##{forty}", "Resumed")
    assert has_element?(view, "##{forty}[href^='/instances/box/sessions/0193a0a0']")
    refute has_element?(view, "#sessions-not-listed")
  end

  test "Show 30 more goes on in both, and no row is passed over", c do
    for n <- 1..40, do: session!(c.pm, 2 * n)

    box!(fn conn ->
      page =
        case conn.query_params["cursor"] do
          nil ->
            %{"sessions" => box_rows(for(n <- 40..11//-1, do: 2 * n + 1)), "cursor" => "next"}

          "next" ->
            %{"sessions" => box_rows(for(n <- 10..1//-1, do: 2 * n + 1)), "cursor" => nil}
        end

      Req.Test.json(conn, page)
    end)

    view = open(c.conn)
    assert length(names(view)) == 30

    for shown <- [60, 80] do
      view |> element("#sessions-more") |> render_click()
      render_async(view, 2_000)
      assert length(names(view)) == shown
    end

    # Odd minutes are of box and even ones of this machine, so the two take turns.
    assert view |> names() |> Enum.map(&(&1 =~ "box--")) |> Enum.chunk_every(2) |> Enum.uniq() ==
             [[true, false]]

    refute has_element?(view, "#sessions-more")
  end

  test "a short page is filled before older rows stand below it", c do
    for n <- 1..40, do: session!(c.pm, n)

    # It sends three rows at a time, all of them newer than those here.
    box!(fn conn ->
      at = String.to_integer(conn.query_params["cursor"] || "300")
      rows = box_rows(Enum.map(0..2, &(at - &1)))
      Req.Test.json(conn, %{"sessions" => rows, "cursor" => to_string(at - 3)})
    end)

    view = open(c.conn)
    for _again <- 1..4, do: render_async(view, 2_000)
    for _asked <- 1..4, do: assert_received({:asked, _path, _params})
    refute_received {:asked, _path, _params}

    # Below its last row some of its own could be missing, so the list ends there.
    assert length(names(view)) == 12
    assert Enum.all?(names(view), &(&1 =~ "box--"))
    assert has_element?(view, "#sessions-more")
  end

  test "what a machine refuses leaves the page, and what it sent stays while it is late", c do
    mine = for n <- 1..40, do: session!(c.pm, n)
    says = start_supervised!({Agent, fn -> :late end})

    box!(fn conn ->
      case conn.query_params["cursor"] && Agent.get(says, & &1) do
        nil ->
          rows = box_rows(Enum.to_list(130..101//-1))
          Req.Test.json(conn, %{"sessions" => rows, "cursor" => "next"})

        :late ->
          Req.Test.transport_error(conn, :timeout)

        :good ->
          Req.Test.json(conn, %{"sessions" => box_rows([100]), "cursor" => "more"})

        :refused ->
          conn |> Plug.Conn.put_status(403) |> Req.Test.json(%{"error" => "Ask there first."})
      end
    end)

    view = open(c.conn)

    more = fn answer ->
      Agent.update(says, fn _before -> answer end)
      view |> element("#sessions-more") |> render_click()
      for _again <- 1..4, do: render_async(view, 2_000)
    end

    theirs = fn -> Enum.count(names(view), &(&1 =~ "box--")) end

    more.(:late)
    assert has_element?(view, "#sessions-linked-box", "box did not answer in time.")
    assert theirs.() == 30

    more.(:good)
    refute has_element?(view, "#sessions-linked-box")
    assert theirs.() == 31

    more.(:refused)
    assert has_element?(view, "#sessions-linked-box", "Ask there first.")
    assert theirs.() == 0
    assert length(names(view)) == length(mine)
  end

  test "Machine picks one, and the other filters and the focus go along", c do
    mine = session!(c.pm, 10)
    box!(&Req.Test.json(&1, %{"sessions" => box_rows([40]), "cursor" => nil}))
    view = open(c.conn, "/sessions?machine=box&why=crashed")
    assert_received {:asked, "/peer/v1/operator/sessions", %{"why" => "crashed"} = asked}
    refute is_map_key(asked, "machine")
    assert ["session-row-box--" <> _] = names(view)

    view = open(c.conn, "/sessions?machine=" <> URI.encode(Ontic.Instances.name()))
    refute_received {:asked, _path, _params}
    assert names(view) == ["session-row-" <> mine.id]
  end

  test "a machine that is older, away or late has a line that says so", c do
    session!(c.pm, 10)
    FleetStub.peer!("cedar", %{status: :online, snapshot: FleetStub.snapshot()})
    FleetStub.older!("cedar")
    FleetStub.peer!("birch", %{status: :offline, snapshot: FleetStub.snapshot()})
    box!(&(&1 |> Plug.Conn.put_status(500) |> Req.Test.json(%{})))
    view = open(c.conn)
    assert has_element?(view, "#sessions-linked-cedar", "Update it there.")
    assert has_element?(view, "#sessions-linked-birch", "birch is out of reach")
    assert has_element?(view, "#sessions-linked-box")
    assert length(names(view)) == 1
  end
end
