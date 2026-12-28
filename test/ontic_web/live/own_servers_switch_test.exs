defmodule OnticWeb.OwnServersSwitchTest do
  # The switch for a program's own MCP servers on Settings, an agent's page and a
  # thread's Session info, and the act a linked machine sends.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.{Agents, OwnServers, Threads}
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
    assert html =~ "Reading runs without a question"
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

  @tag spec: "ontic.runtime.own_servers.words"
  test "a program that cannot have them says why" do
    for harness <- [:claude, :codex], do: assert(OwnServers.why_not(harness) == nil)
    assert OwnServers.why_not(:antigravity) == "Antigravity's own servers stay off for now."
    assert OwnServers.why_not(:grok) == "Grok's own servers stay off for now."
  end
end
