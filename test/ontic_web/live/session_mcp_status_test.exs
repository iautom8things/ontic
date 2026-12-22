defmodule OnticWeb.SessionMcpStatusTest do
  # A live session's MCP servers and pinned skills in Session info and on
  # /sessions/:id: read from Gate.Rows on mount, updated over the
  # session's topic, and refreshed through the session at most once in
  # 10 seconds.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [await_event: 2, eventually: 2]

  alias Ontic.{Agents, Commands, FakeHarness, Projects, Runtime}
  alias Ontic.Runtime.Gate.Rows

  setup :register_and_log_in_owner

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    Ontic.ToolsHelpers.seed!()
    FakeHarness.setup()
    Ontic.TestEnv.put(FakeHarness, test_pid: self())
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)

    agent = agent!()
    {:ok, id} = Runtime.start_session(agent, kind: :chat)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    await_event(id, {:session_started, _})

    :ok = Rows.put_mcp_status(id, report())

    catalog =
      Commands.catalog([%{"name" => "review", "path" => "/s/review/SKILL.md"}],
        pins: ["review", "ship"]
      )

    :ok = Rows.put_commands(id, agent.id, catalog)
    %{agent: agent, id: id}
  end

  defp agent! do
    u = System.unique_integer([:positive])
    pm = Agents.current_version(Agents.get("triage-pm"))

    {:ok, project} =
      Projects.create(:owner, %{name: "Mcp #{u}", slug: "mcp-#{u}", domain: :work})

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "mcp-#{u}",
        name: "Mcp #{u}",
        kind: :chat,
        project_id: project.id,
        harness: pm.harness,
        model: pm.model,
        profile: pm.profile,
        permission: pm.permission,
        tools: pm.tools,
        skills: ["review", "ship"]
      })

    agent
  end

  defp report do
    %{
      servers: [
        %{name: "ontic", status: :connected, tools: 14, error: nil, foreign?: false},
        %{name: "slack", status: :needs_auth, tools: nil, error: nil, foreign?: false},
        %{
          name: "jira",
          status: :failed,
          tools: nil,
          error: "HTTP 502 from mcpd",
          foreign?: false
        },
        %{name: "drive", status: :configured, tools: nil, error: nil},
        %{name: "claude.ai Gmail", status: :connected, tools: 3, error: nil, foreign?: true}
      ],
      updated_at: DateTime.utc_now()
    }
  end

  defp lamp(view, root, server, kind, word),
    do: has_element?(view, "##{root}-#{server} [data-lamp=#{kind}][data-variant=text]", word)

  @tag spec: ["ontic.web.threads.req.session_mcp", "ontic.web.threads.req.session_skills"]
  test "Session info lists servers with lamps, refreshes once in 10s, updates live, and hides on session end",
       %{conn: conn, agent: agent, id: id} do
    {:ok, view, _html} = live(conn, "/chat/" <> agent.slug)
    assert eventually(fn -> :sys.get_state(view.pid).socket.assigns.session_id == id end, 5_000)

    view |> element("#thread-info") |> render_click()
    assert_receive {:fake_harness, :mcp_status}, 2_000

    assert lamp(view, "session-info-mcp", "ontic", "live", "Connected")
    assert has_element?(view, "#session-info-mcp-ontic", "14 tools")
    assert lamp(view, "session-info-mcp", "slack", "turn", "Needs sign-in")
    assert lamp(view, "session-info-mcp", "jira", "stuck", "Failed")
    assert has_element?(view, "#session-info-mcp-jira .text-stuck-ink", "HTTP 502 from mcpd")
    assert has_element?(view, "#session-info-mcp-jira-diagnose[phx-click=diagnose]")
    assert lamp(view, "session-info-mcp", "drive", "quiet", "Configured")

    assert lamp(
             view,
             "session-info-mcp",
             "claude-ai-Gmail",
             "quiet",
             "Off for this agent"
           )

    refute has_element?(view, "#session-info-mcp-claude-ai-Gmail", "3 tools")
    refute has_element?(view, "#session-info-mcp [data-lamp=stuck]", "Off for this agent")

    assert has_element?(view, "#session-info-skills .font-mono", "review, ship")

    assert has_element?(
             view,
             "#session-info-skills-missing-ship",
             "did not load in this session"
           )

    assert has_element?(view, "#session-info-mcp-refresh[disabled]", "Refreshing")
    render_click(view, "refresh_mcp", %{})
    refute_receive {:fake_harness, :mcp_status}, 200

    fixed = %{
      report()
      | servers: [%{name: "jira", status: :connected, tools: 7, error: nil, foreign?: false}]
    }

    Phoenix.PubSub.broadcast(
      Ontic.PubSub,
      Runtime.topic(id),
      {:session, id, {:mcp_status, fixed}}
    )

    assert eventually(
             fn -> lamp(view, "session-info-mcp", "jira", "live", "Connected") end,
             2_000
           )

    refute has_element?(view, "#session-info-mcp-slack")
    refute has_element?(view, "#session-info-mcp-refresh[disabled]")
    assert has_element?(view, "#session-info-mcp-refresh", "Refresh servers")

    :ok = Runtime.end_session(id)
    assert eventually(fn -> not has_element?(view, "#session-info-mcp") end, 5_000)
  end

  @tag spec: "ontic.web.threads.req.session_mcp"
  test "/sessions/:id reads the live report on mount, refreshes it and follows it live",
       %{conn: conn, id: id} do
    {:ok, view, _html} = live(conn, "/sessions/" <> id)

    assert lamp(view, "record-mcp-list", "ontic", "live", "Connected")
    assert lamp(view, "record-mcp-list", "slack", "turn", "Needs sign-in")
    assert lamp(view, "record-mcp-list", "jira", "stuck", "Failed")
    assert has_element?(view, "#record-skills-list-missing-ship")

    view |> element("#record-mcp-list-refresh") |> render_click()
    assert_receive {:fake_harness, :mcp_status}, 2_000
    assert has_element?(view, "#record-mcp-list-refresh[disabled]", "Refreshing")

    render_click(view, "refresh_mcp", %{})
    refute_receive {:fake_harness, :mcp_status}, 200

    late = Map.put(report(), :refresh, :timed_out)
    Phoenix.PubSub.broadcast(Ontic.PubSub, Runtime.topic(id), {:session, id, {:mcp_status, late}})

    assert eventually(
             fn -> has_element?(view, "#record-mcp-list-late", "got no answer") end,
             2_000
           )

    refute has_element?(view, "#record-mcp-list-refresh[disabled]")
  end
end
