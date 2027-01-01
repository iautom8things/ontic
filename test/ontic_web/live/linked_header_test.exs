defmodule OnticWeb.LinkedHeaderTest do
  # What the header, Session info and the switches of a thread on another machine say. annex
  # sends what this machine tells of a thread of its own, so both ends are read together.
  use OnticWeb.ConnCase, async: true, group: :logins

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.linked_header"

  import Phoenix.LiveViewTest

  alias Ontic.{Agents, Domains, FleetStub, HostCatalog, Repo, ToolsHelpers, Watches}
  alias OnticWeb.ThreadLive.{Act, Remote, RemoteHealth, RemoteTabs, Thread}

  setup :register_and_log_in_owner

  @path "/instances/annex/chat/triage-pm"

  setup do
    FleetStub.use_stub!(thread_backoff: [20])
    HostCatalog.put_for_test(%{profiles: %{claude: ["work", "personal"], codex: ["work"]}})
    s = ToolsHelpers.seed!()
    first = ToolsHelpers.session!(s.pm, %{status: :ended})

    session =
      ToolsHelpers.session!(s.pm, %{
        status: :idle,
        handoff_from_id: first.id,
        plan_tool: false,
        binary_version: "2.1.9",
        usage: %{"input" => 412_000, "output" => 38_000, "cost_usd" => 1.24}
      })

    {:ok, _watch} =
      Watches.create(session, %{"label" => "Look at the pump", "interval_seconds" => 3600})

    %{s: s, first: first, session: session, thread: Thread.load("triage-pm")}
  end

  defp sse(event, data), do: "event: #{event}\ndata: #{Jason.encode!(data)}\n\n"

  # annex with this machine's own Triage PM and `more` on its page.
  defp annex!(thread, more) do
    test = self()

    page =
      Map.merge(
        %{
          "thread" => Remote.thread_json(thread, nil),
          "entries" => [],
          "cursor" => nil,
          "status" => "idle"
        },
        more
      )

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      cond do
        String.ends_with?(conn.request_path, "/stream") ->
          {owner, ref} = conn.private.req_private.ontic_thread
          send(test, {:stream, owner, ref})
          send(owner, {:remote_thread, ref, {:data, sse("page", page)}})
          receive do: (:close_stream -> Plug.Conn.send_resp(conn, 200, ""))

        String.ends_with?(conn.request_path, "/ledger") ->
          Req.Test.json(conn, RemoteTabs.json(thread, "ledger", :all))

        String.ends_with?(conn.request_path, "/act/whole_usage") ->
          {:ok, whole} = Act.run(thread, "whole_usage", %{})
          Req.Test.json(conn, whole)

        true ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          if conn.method == "POST", do: send(test, {:posted, conn.request_path, body})
          Req.Test.json(conn, %{"outcome" => "ok"})
      end
    end)
  end

  # As this machine's own peers file has it.
  defp ssh_name, do: Ontic.Fleet.Store.get("annex").ssh_target

  defp open!(conn) do
    {:ok, view, _html} = live(conn, @path)
    assert_receive {:stream, owner, ref}
    {view, &send(owner, {:remote_thread, ref, &1})}
  end

  test "the header says what guards the thread and how free its agent is", c do
    annex!(c.thread, %{})
    {view, send!} = open!(c.conn)
    refute has_element?(view, "#thread-guard")
    refute has_element?(view, "#thread-autonomy-pill")

    send!.({:data, sse("counts", RemoteTabs.counts(c.thread, :all))})
    assert has_element?(view, "#thread-guard", "1 timer")
    assert has_element?(view, "#thread-autonomy-pill", "Run free · Drafts")
    # The switches in the message field name the model and the login.
    refute has_element?(view, "#thread-runs")

    view |> element("#thread-guard") |> render_click()
    assert render_async(view) =~ "Look at the pump"

    send!.({:closed, {:status, 403}})
    refute has_element?(view, "#thread-guard")
    refute has_element?(view, "#thread-autonomy-pill")
  end

  test "Session info has what it has on that machine", c do
    {:ok, _saved} =
      Agents.update(:owner, c.s.pm, %{skills: ["triage"]}, c.s.pm.version)

    thread = Thread.load("triage-pm")
    id = Ecto.UUID.generate()
    record = %{"id" => id, "title" => "Pump", "description" => "Mind the pump by the pond."}

    annex!(thread, %{
      "thread" =>
        thread
        |> Remote.thread_json(nil)
        |> Map.merge(%{"record" => record, "cwd" => "/srv/pond"}),
      "health" => RemoteHealth.json(thread, c.session, nil)
    })

    {view, send!} = open!(c.conn)
    render_click(view, "info")
    render_async(view)
    assert has_element?(view, "#session-info-description", "Mind the pump")
    assert has_element?(view, "#session-info-folder")

    assert has_element?(
             view,
             "#session-info-folder-vscode[href='vscode://vscode-remote/ssh-remote+#{ssh_name()}/srv/pond']"
           )

    assert has_element?(view, "#thread-project")
    assert has_element?(view, "#session-info-back")
    assert has_element?(view, "#session-info-state", "Started ")

    assert has_element?(
             view,
             "#session-info-handoff-link[href='/instances/annex/sessions/#{c.first.id}']"
           )

    assert has_element?(view, "#session-info-plan", "Claude Code 2.1.9 has no step list")
    assert has_element?(view, "#session-info-usage-line", "412k in, 38k out, $1.24 API price")
    assert has_element?(view, "#session-info-skills", "triage")
    assert has_element?(view, "#session-info-watches", "Look at the pump")
    refute has_element?(view, "#session-info-elsewhere")

    view |> element("#session-info-whole") |> render_click()
    render_async(view)
    assert has_element?(view, "#session-info-whole-line", "Whole thread, 2 sessions: 412k in")

    send!.({:closed, {:status, 403}})
    render_click(view, "info")
    html = render(view)
    refute html =~ "412k"
    refute html =~ "Look at the pump"
    refute has_element?(view, "#session-info-skills")
    refute has_element?(view, "#session-info-description")
    refute has_element?(view, "#session-info-folder")
    refute has_element?(view, "#thread-project")
    refute html =~ "/srv/pond"
  end

  test "the menus name every login there, with its models and what it has left", c do
    {:ok, _row} = Domains.set_profile_domain(:owner, {:claude, "personal"}, :personal)
    annex!(c.thread, %{})
    {view, _send} = open!(c.conn)
    menu = "#composer-model-picker-menu"

    assert has_element?(view, "#composer-model-picker-button [data-profile=work]")
    assert has_element?(view, menu, "Profile")
    assert has_element?(view, menu <> " [aria-checked=true] [data-profile=work]")
    assert has_element?(view, menu <> " [data-profile=personal][data-domain=personal]")
    assert has_element?(view, "#harness-select-phone-menu [data-value^='codex:work:']") == false

    render_click(view, "open_composer_picker", %{"picker" => "model"})
    assert has_element?(view, "#composer-model-sheet #composer-profile-personal")
    view |> element("#composer-model-harness-codex") |> render_click()
    codex = "#composer-current-models [data-value^='codex:work:']"
    assert has_element?(view, codex)

    [value | _] =
      Regex.run(~r/codex:work:[^"&]+/, view |> element(codex <> ":first-child") |> render())

    view |> element(codex <> ":first-child") |> render_click()
    assert_receive {:posted, "/peer/v1/operator/threads/triage-pm/switch", body}
    assert Jason.decode!(body)["pick"] == value
    refute has_element?(view, "#composer-model-sheet")

    render_click(view, "open_composer_picker", %{"picker" => "effort"})
    assert has_element?(view, "#composer-effort-sheet [data-value=high]")

    render_click(view, "info")
    logins = "#harness-select-phone-menu"
    assert has_element?(view, logins <> " [data-value^='codex:work:']")
    view |> element(logins <> " [data-value^='claude:personal:']") |> render_click()
    assert_receive {:posted, "/peer/v1/operator/threads/triage-pm/switch", body}
    assert "claude:personal:" <> _model = Jason.decode!(body)["pick"]
  end

  test "a link for work alone hears of no other login, session or skill", c do
    {:ok, _row} = Domains.set_profile_domain(:owner, {:claude, "personal"}, :personal)

    refute c.thread |> Remote.thread_json(c.session, :work) |> Jason.encode!() =~
             "claude:personal"

    home = ToolsHelpers.env_project!()
    before = DateTime.add(DateTime.utc_now(), -1, :day)

    earlier =
      ToolsHelpers.session!(c.s.pm, %{
        status: :ended,
        project_id: home.id,
        started_at: before,
        inserted_at: before
      })

    session = Repo.update!(Ecto.Changeset.change(c.session, handoff_from_id: earlier.id))

    previous = &RemoteHealth.json(c.thread, session, &1)["session"]["previous"]
    assert previous.(nil) == earlier.id
    assert previous.(:work) == nil

    # Whole thread would add the tokens of the hidden one, so there is no button for it.
    continued = &RemoteHealth.json(c.thread, session, &1)["session"]["continued"]
    assert continued.(nil)
    refute continued.(:work)
    assert {:ok, %{"sessions" => 2}} = Act.run(c.thread, "whole_usage", %{}, [:work, :personal])
    assert {:error, _none} = Act.run(c.thread, "whole_usage", %{}, [:work])
    assert {:error, _none} = Act.run(c.thread, "whole_usage", %{}, [])

    annex!(c.thread, %{"health" => RemoteHealth.json(c.thread, session, :work)})
    {view, _send} = open!(c.conn)
    render_click(view, "info")
    assert has_element?(view, "#session-info-usage-line", "412k in")
    refute has_element?(view, "#session-info-whole")
  end

  test "an Ontic that sends no logins yet has its own rows in the same menu", c do
    thread =
      c.thread |> Remote.thread_json(nil) |> Map.update!("switch", &Map.delete(&1, "logins"))

    annex!(c.thread, %{"thread" => thread})
    {view, _send} = open!(c.conn)
    menu = "#composer-model-picker-menu"
    assert has_element?(view, menu <> " [data-value^='claude:personal:'] [data-profile=personal]")
    view |> element(menu <> " [data-value^='codex:work:']") |> render_click()
    assert_receive {:posted, "/peer/v1/operator/threads/triage-pm/switch", _body}
  end
end
