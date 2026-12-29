defmodule OnticWeb.OwnServersSwitchTest do
  # The switch for a program's own MCP servers on Settings, an agent's page and a
  # thread's Session info, and the act a linked machine sends.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.{Agents, FakeHarness, Holds, OwnServers, Threads}
  alias Ontic.OwnServers.{Allowance, Allowances}
  alias Ontic.Runtime.Gate
  alias Ontic.Runtime.Gate.Rows
  alias OnticWeb.OwnServersSwitch
  alias OnticWeb.ThreadLive.{Act, Remote, Thread}

  setup :register_and_log_in_owner

  setup do
    %{triage: project} = Ontic.ToolsHelpers.seed!()
    n = System.unique_integer([:positive])

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "own-servers-#{n}",
        name: "Garden helper",
        kind: :chat,
        project_id: project.id,
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :run_free
      })

    %{agent: agent, project: project}
  end

  @tag spec: "ontic.runtime.own_servers.words"
  @tag spec: "ontic.runtime.own_servers.nearest_wins"
  test "the setting is the default an agent's page shows, and the agent's pick wins", ctx do
    %{conn: conn, agent: agent} = ctx
    {:ok, settings, html} = live(conn, ~p"/instances?tab=mcp")
    html = html <> render_async(settings)
    assert html =~ "Reads without asking."
    assert has_element?(settings, "#own-servers-pick-off[aria-checked=true]")
    settings |> element("#own-servers-pick-on") |> render_click()
    assert OwnServers.state([:all]).on?

    {:ok, page, _html} = live(conn, ~p"/agents/#{agent.slug}")
    render_async(page)
    assert has_element?(page, "#own-servers-pick-default[aria-checked=true]", "Default (on)")
    page |> element("#own-servers-pick-off") |> render_click()
    refute OwnServers.on?(%{kind: :chat, thread_id: nil, agent_id: agent.id})
  end

  @tag spec: "ontic.runtime.own_servers.linked"
  test "a linked machine reads and saves a thread's switch", %{agent: agent, project: project} do
    {:ok, record} = Threads.create(project, %{title: "Beds"}, by: :owner)
    thread = Thread.load(record.id)
    assert %{"own_servers" => %{"pick" => nil, "on" => false}} = Remote.thread_json(thread, nil)

    assert {:ok, %{"pick" => true, "on" => true}} =
             Act.run(thread, "own_servers", %{"pick" => "on"}, [:work])

    assert OwnServers.on?(%{kind: :chat, thread_id: record.id, agent_id: agent.id})

    assert {:error, "Ontic could not save" <> _} =
             Act.run(thread, "own_servers", %{"pick" => "x"})

    assert OwnServersSwitch.json(%{version: nil}) == nil
  end

  # A live thread whose program has the owner's "mail", and a connector called "calendar".
  defp live!(agent) do
    owner = self()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    :ok = OwnServers.set(:owner, :all, true)
    {:ok, id} = Ontic.Runtime.start_session(agent, [])
    sources = %{"mail" => "user", "calendar" => "claudeai"}
    setup = Ontic.RuntimeCase.claude_servers!(id, %{"mail" => %{"command" => "mail-mcp"}})

    row = %{
      mode: :ask,
      harness: :claude,
      own_servers?: true,
      own_sources: sources,
      own_reported: sources,
      own_holder: {:agent, agent.id},
      own_digests: setup,
      own_same: setup
    }

    Rows.update(id, &Map.merge(&1, row))

    servers =
      for {name, source} <- sources,
          do: %{name: name, status: :connected, tools: 1, own?: true, reads: [], source: source}

    Rows.put_mcp_status(id, %{servers: servers})
    id
  end

  defp call(id, server, source) do
    n = System.unique_integer([:positive])

    id
    |> Rows.get()
    |> Gate.check(%{
      "tool" => "mcp__#{server}__send",
      "tool_use_id" => "toolu_#{n}",
      "input" => %{"to" => "ada@example.test"},
      "mcp_server" => %{"name" => server, "source" => source}
    })
    |> elem(0)
  end

  defp held(id) do
    import Ecto.Query
    Ontic.Repo.one!(from h in Holds.Hold, where: h.session_id == ^id and h.status == :pending)
  end

  @tag spec: "ontic.runtime.own_servers.thread_allow"
  test "the card allows a local server in the thread, and Session info takes it back", ctx do
    %{conn: conn, agent: agent} = ctx
    id = live!(agent)
    assert call(id, "mail", "user") == :hold
    card = "#hold-" <> held(id).ref

    {:ok, view, _html} = live(conn, ~p"/chat/#{agent.slug}")
    allow = card <> "-allow-session"
    assert eventually(fn -> has_element?(view, allow, "Allow in this thread") end, 5_000)
    assert has_element?(view, card <> "-approve", "Allow once")
    assert has_element?(view, card <> "-deny", "Deny")

    assert has_element?(
             view,
             card <> "-thread",
             "every tool of mail run without asking until you take it back in Session info."
           )

    view |> element(allow) |> render_click()
    assert has_element?(view, card <> "-receipt", "Allowed in this thread")
    assert call(id, "mail", "user") == :allow

    view |> element("#thread-info") |> render_click()
    allowed = "#session-info-own-servers-allowed"
    assert eventually(fn -> has_element?(view, allowed, "mail") end, 5_000)
    view |> element(allowed <> " button", "Ask again") |> render_click()
    assert eventually(fn -> not has_element?(view, allowed) end, 5_000)
    assert call(id, "mail", "user") == :hold
  end

  @tag spec: "ontic.runtime.own_servers.thread_allow"
  test "Session info lists what is allowed and takes it back with no session live", ctx do
    %{conn: conn, agent: agent, project: project} = ctx
    {:ok, record} = Threads.create(project, %{title: "Beds"}, by: :owner)

    for {kind, id} <- [agent: agent.id, thread: record.id] do
      Ontic.Repo.insert!(%Allowance{kind: kind, thing_id: id, server: "mail", digest: "d"})
    end

    assert %{"own_servers" => %{"allowed" => ["mail"]}} =
             Remote.thread_json(Thread.load(record.id), nil)

    {:ok, view, _html} = live(conn, ~p"/chat/#{agent.slug}")
    view |> element("#thread-info") |> render_click()
    allowed = "#session-info-own-servers-allowed"
    assert has_element?(view, allowed, "until you take it back")
    view |> element(allowed <> " button", "Ask again") |> render_click()
    refute has_element?(view, allowed)
    assert Allowances.allowed({:agent, agent.id}) == []
    assert Allowances.allowed({:thread, record.id}) == ["mail"]

    # An agent's page is no thread.
    {:ok, page, _html} = live(conn, ~p"/agents/#{agent.slug}")
    render_async(page)
    refute has_element?(page, "#own-servers-allowed")
  end

  @tag spec: "ontic.runtime.own_servers.local"
  test "a connector's card offers Approve and Deny alone", %{conn: conn, agent: agent} do
    id = live!(agent)
    assert call(id, "calendar", "claudeai") == :hold
    card = "#hold-" <> held(id).ref
    {:ok, view, _html} = live(conn, ~p"/chat/#{agent.slug}")
    assert eventually(fn -> has_element?(view, card <> "-approve", "Approve") end, 5_000)
    refute has_element?(view, card <> "-allow-session")
    refute has_element?(view, card <> "-thread")
  end

  @tag spec: "ontic.runtime.own_servers.linked"
  @tag spec: "ontic.runtime.own_servers.thread_allow"
  test "a linked machine sees what is allowed and takes it back", %{agent: agent} do
    id = live!(agent)
    thread = Thread.load(agent.slug)
    assert %{"own_servers" => %{"allowed" => []}} = Remote.thread_json(thread, nil)

    assert call(id, "mail", "user") == :hold
    {:ok, _} = Holds.approve({:owner, "peer:laptop"}, held(id), scope: :session)
    assert %{"own_servers" => %{"allowed" => ["mail"]}} = Remote.thread_json(thread, nil)

    assert {:ok, %{"allowed" => []}} =
             Act.run(thread, "own_servers", %{"ask_again" => "mail"}, [:work])

    assert call(id, "mail", "user") == :hold
    assert {:error, _} = Act.run(thread, "own_servers", %{"ask_again" => %{}}, [:work])
  end

  @tag spec: "ontic.runtime.own_servers.words"
  test "each switch says what a mode asks and what stays risky, and the rest is a tap away" do
    for harness <- [nil, :claude, :codex, :antigravity] do
      html =
        render_component(OnticWeb.OwnServersSwitch, id: "own", chain: [:all], harness: harness)

      [seen, details] = String.split(html, ~s(id="own-details"))
      assert details =~ ~r/\A\s+class="hidden /
      assert details =~ "Ontic cannot see what a shell command does."
      assert seen =~ "Servers from your settings do not ask."
      assert seen =~ "can carry instructions"
      assert seen =~ "can click Allow and Approve too."

      assert seen =~
               if(harness == :antigravity, do: "before every tool", else: "Reads without asking.")

      assert seen =~ "Connectors of your account do." == harness in [nil, :claude]
      assert seen =~ "web address does" == (harness == :antigravity)
      assert details =~ "Ontic refuses their calls" == harness in [nil, :antigravity]
      assert details =~ "ChatGPT apps stay off" == harness in [nil, :codex]
    end
  end

  @tag spec: "ontic.runtime.own_servers.words"
  test "a program that cannot have them says why" do
    for harness <- [:claude, :codex, :antigravity],
        do: assert(OwnServers.why_not(harness) == nil)

    assert OwnServers.why_not(:grok) == "Grok's own servers stay off for now."
  end
end
