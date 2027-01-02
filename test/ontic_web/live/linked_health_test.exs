defmodule OnticWeb.LinkedHealthTest do
  # How full the context of a thread on another machine is, its servers, its version and its
  # commands. annex sends what this machine tells of a thread of its own, so both ends are read
  # together.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.linked_health"

  import Phoenix.LiveViewTest

  alias Ontic.{Agents, FleetStub, Repo, ToolsHelpers}
  alias Ontic.Runtime.Gate.Rows
  alias OnticWeb.ThreadLive.{Remote, RemoteHealth, Thread}

  setup :register_and_log_in_owner

  @path "/instances/annex/chat/triage-pm"

  setup do
    FleetStub.use_stub!(thread_backoff: [20])
    s = ToolsHelpers.seed!()
    fill = %{"used" => 150_000, "window" => 200_000}
    session = ToolsHelpers.session!(s.pm, %{status: :idle, fill: fill})

    :ok =
      Rows.put_mcp_status(session.id, %{
        servers: [
          %{name: "ontic", status: :connected, tools: 14, error: nil, foreign?: false},
          %{name: "jira", status: :failed, tools: nil, error: "HTTP 502 at 10.0.0.1"},
          %{name: "garden", status: :connected, tools: 3, error: nil, foreign?: true}
        ],
        updated_at: DateTime.utc_now()
      })

    %{s: s, session: session}
  end

  defp sse(event, data), do: "event: #{event}\ndata: #{Jason.encode!(data)}\n\n"

  # annex with this machine's own Triage PM and `more` on its page.
  defp annex!(more) do
    test = self()
    thread = Remote.thread_json(Thread.load("triage-pm"), nil)

    page =
      Map.merge(
        %{"thread" => thread, "entries" => [], "cursor" => nil, "status" => "idle"},
        more
      )

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      if String.ends_with?(conn.request_path, "/stream") do
        {owner, ref} = conn.private.req_private.ontic_thread
        send(test, {:stream, owner, ref})
        send(owner, {:remote_thread, ref, {:data, sse("page", page)}})
        receive do: (:close_stream -> Plug.Conn.send_resp(conn, 200, ""))
      else
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        if conn.method == "POST", do: send(test, {:posted, conn.request_path, body})
        Req.Test.json(conn, %{"outcome" => "ok"})
      end
    end)
  end

  defp open!(conn) do
    {:ok, view, _html} = live(conn, @path)
    assert_receive {:stream, owner, ref}
    {view, &send(owner, {:remote_thread, ref, {:data, sse(&1, &2)}})}
  end

  test "the meter, the servers and the older version show there, and their buttons work", c do
    old = Repo.get!(Agents.Version, c.session.agent_version_id)

    {:ok, _saved} =
      Agents.update(:owner, c.s.pm, %{model: "haiku"}, c.s.pm.version)

    thread = Thread.load("triage-pm")
    annex!(%{"health" => RemoteHealth.json(thread, c.session, nil)})
    {view, emit} = open!(c.conn)

    assert has_element?(view, "#context-headroom-toggle", "75%")
    assert has_element?(view, "#thread-mcp-failure", "jira is not connected")
    refute has_element?(view, "#thread-mcp-failure-diagnose")

    assert has_element?(
             view,
             "#thread-version-banner",
             "Running version #{old.n}. Version #{old.n + 1} is saved."
           )

    view |> element("#thread-version-restart") |> render_click()
    assert_receive {:posted, "/peer/v1/operator/threads/triage-pm/act/fresh", _body}
    view |> element("#thread-mcp-refresh") |> render_click()
    assert_receive {:posted, "/peer/v1/operator/threads/triage-pm/act/refresh_mcp", _body}

    render_click(view, "info")
    assert has_element?(view, "#session-info-mcp-ontic", "14 tools")
    assert has_element?(view, "#session-info-mcp-jira", "HTTP 502")
    assert has_element?(view, "#session-info-mcp-refresh[disabled]")
    refute has_element?(view, "#session-info-elsewhere", "MCP servers")

    view |> element("#context-compact-now") |> render_click()
    assert_receive {:posted, "/peer/v1/operator/threads/triage-pm/send", body}
    assert body =~ "/compact"

    emit.("health", %{"health" => %{"context" => %{"used" => 9_000, "window" => 200_000}}})
    render(view)
    refute has_element?(view, "#context-headroom-toggle")
    refute has_element?(view, "#thread-health")
  end

  @tag spec: "ontic.web.threads.req.context_fill"
  test "the workbench shows how full its context is, also of an older Ontic", c do
    row = %{"trigger" => "auto", "pre_tokens" => 178_204}
    session = %{c.session | compactions: [row]}
    json = Thread.load("triage-pm") |> RemoteHealth.json(session, nil) |> Jason.encode!()
    annex!(%{"health" => Jason.decode!(json)})
    {view, emit} = open!(c.conn)
    render_hook(view, "open_workbench", %{"id" => nil})
    view |> element("#workbench-context-toggle", "150k / 200k") |> render_click()
    assert has_element?(view, "#workbench-context-parts", "178,204")

    emit.("health", %{"health" => %{"context" => %{"used" => 9_000, "window" => 200_000}}})
    render(view)
    assert has_element?(view, "#workbench-context-toggle", "9k / 200k")
    assert has_element?(view, "#workbench-context-meter[aria-valuenow='5']")
    assert has_element?(view, "#workbench-context-parts", "Not reported")

    emit.("health", %{"health" => %{"context" => %{}}})
    render(view)
    assert has_element?(view, "#workbench-context", "After the first reply")

    emit.("health", %{"health" => %{"context" => nil}})
    render(view)
    refute has_element?(view, "#workbench-context")
  end

  test "the menu lists the commands of the session there", c do
    catalog = Ontic.Commands.catalog([%{"name" => "triage", "path" => "/s/SKILL.md"}], pins: [])
    :ok = Rows.put_commands(c.session.id, nil, catalog)
    commands = RemoteHealth.commands_json(Thread.load("triage-pm"), c.session.id)
    refute inspect(commands) =~ "/s/SKILL.md"
    annex!(%{"commands" => commands})
    {view, emit} = open!(c.conn)
    assert_push_event(view, "slash:catalog", %{options: [%{value: "triage", anywhere: true} | _]})

    emit.("commands", %{"commands" => [%{"name" => "deploy"}]})
    assert_push_event(view, "slash:catalog", %{options: [%{value: "deploy"} | _]})
  end

  test "a link for work alone gets no words of an error and no server that is off", c do
    json = Thread.load("triage-pm") |> RemoteHealth.json(c.session, :work) |> Jason.encode!()
    assert json =~ "jira"
    refute json =~ "10.0.0.1"
    refute json =~ "garden"
  end

  test "an older Ontic there shows none of it, and Session info says that it needs a newer one",
       c do
    annex!(%{})
    {view, _emit} = open!(c.conn)
    refute has_element?(view, "#context-headroom-toggle")
    render_click(view, "info")
    refute has_element?(view, "#session-info-mcp")
    assert has_element?(view, "#session-info-elsewhere", "It needs a newer Ontic")
  end

  test "nothing of it stays once that machine does not show the thread any more", c do
    page = %{
      "health" => RemoteHealth.json(Thread.load("triage-pm"), c.session, nil),
      "commands" => [%{"name" => "deploy"}]
    }

    annex!(page)
    {:ok, view, _html} = live(c.conn, @path)
    assert_receive {:stream, owner, ref}
    assert has_element?(view, "#thread-mcp-failure", "jira")
    assert_push_event(view, "slash:catalog", %{options: [%{value: "deploy"} | _]})

    send(owner, {:remote_thread, ref, {:closed, {:status, 403}}})
    assert_push_event(view, "slash:catalog", %{options: [%{tag: "Ontic"} | _]})
    refute has_element?(view, "#thread-health")
    render_click(view, "info")
    refute render(view) =~ "jira"
  end

  test "a chief of staff that rests there has a line in place of the field", c do
    thread = Map.put(Remote.thread_json(Thread.load("triage-pm"), nil), "rests", "buildbox")
    annex!(%{"thread" => thread})
    {view, _emit} = open!(c.conn)
    assert has_element?(view, "#chief-resting-line", "on buildbox")
    refute has_element?(view, "#composer")
  end
end
