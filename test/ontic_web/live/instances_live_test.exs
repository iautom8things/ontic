defmodule OnticWeb.InstancesLiveTest do
  # /instances against this test's own host catalog rows: the four URL tabs,
  # Check now and the host_catalog topic, the skills groups, filter and
  # drawer, the mounts and their drawer, and the empty, loading, stalled and
  # failed states. mcpd's poller and the canary cache are global, so their
  # states are drawn in instances_components_test.exs.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 1]

  alias Ontic.{Agents, HostCatalog, Projects}
  alias OnticWeb.{InstancesComponents, InstancesLive}
  alias Phoenix.LiveView.AsyncResult

  setup :register_and_log_in_owner

  @profiles %{claude: ["k3", "personal"], codex: ["personal"], antigravity: [], grok: []}

  @skills [
    %{
      name: "implement",
      description: "Build one ticket.",
      path: "/dotfiles/llms/skills/implement",
      manual?: false,
      link: nil
    },
    %{
      name: "ship-it",
      description: "Ship finished work.",
      path: "/tmp/wt/llms/skills/ship-it",
      manual?: false,
      link: :worktree
    },
    %{
      name: "gone",
      description: nil,
      path: "/dotfiles/llms/skills/gone",
      manual?: false,
      link: :broken
    },
    %{
      name: "wizard",
      description: "Walk a person through steps.",
      path: "/dotfiles/llms/skills/wizard",
      manual?: true,
      link: nil
    },
    %{
      name: "relay",
      description: "Drive Relay panes.",
      path: "/dotfiles/llms/skills/relay",
      manual?: false,
      link: nil
    }
  ]

  @mounts [
    %{name: "jira", profiles: ["claude-work", "ontic-work"]},
    %{name: "slack", profiles: nil}
  ]

  defp catalog!(fields \\ %{}) do
    HostCatalog.put_for_test(
      Map.merge(%{profiles: @profiles, skills: @skills, mounts: @mounts}, fields)
    )
  end

  defp pinning_agent! do
    u = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(:owner, %{name: "Inst #{u}", slug: "inst-#{u}", domain: :personal})

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "pinner-#{u}",
        name: "Pinner #{u}",
        kind: :chat,
        project_id: project.id,
        harness: :claude,
        model: "opus",
        profile: "personal",
        permission: :run_free,
        skills: ["implement"],
        mcpd_mounts: ["jira"]
      })

    agent
  end

  @tag spec: "ontic.web.shell.req.instances_page"
  test "Machines is the default tab, with the local card and no line under the title", %{
    conn: conn
  } do
    {:ok, socket} = OnticWeb.InstancesLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})
    host = Ontic.Instances.name()
    assert socket.assigns.instance.name == host
    assert socket.assigns.host.checked_at == nil

    {:ok, view, _html} = live(conn, ~p"/instances")
    render_async(view)

    refute has_element?(view, "nav[aria-label='Instance views']")
    assert has_element?(view, "#settings-nav-profiles[href='/instances?tab=profiles']")
    assert has_element?(view, "#settings-nav-skills[href='/instances?tab=skills']")
    assert has_element?(view, "#settings-nav-mcp[href='/instances?tab=mcp']")
    refute has_element?(view, "#instances-next")
    refute has_element?(view, "#page-head p")

    assert has_element?(view, "#local-instance", host)
    assert has_element?(view, "#local-instance #instance-local-label", "This machine")
    assert has_element?(view, "#local-instance [data-domain=work]", "Work")
    assert has_element?(view, "#local-instance [data-domain=personal]", "Personal")
    assert has_element?(view, "#rail-settings[aria-current=page]")
    assert has_element?(view, "#settings-nav-instances[href='/instances'][aria-current=page]")
    assert has_element?(view, "#instance-menu #instance-menu-instances[href='/instances']")

    assert has_element?(view, "#instance-menu #instance-menu-local", "This machine")
    assert has_element?(view, "#instance-menu-local [data-domain=work]", "Work")
    assert has_element?(view, "#instance-menu-local [data-domain=personal]", "Personal")

    # Before the first scan answers.
    assert has_element?(view, "#instance-topology", "Not checked yet")
    assert has_element?(view, "#host-checked", "Checking this machine.")
    refute render(view) =~ "Ready"
  end

  @tag spec: "ontic.web.shell.req.instances_page"
  test "a skill's drawer has its folder to copy, the agents that pin it and a link's fix", %{
    conn: conn
  } do
    agent = pinning_agent!()
    catalog!()
    {:ok, view, _html} = live(conn, ~p"/instances?tab=skills")
    render_async(view)

    assert has_element?(view, "#skill-implement-pins", "Pinned by")
    assert has_element?(view, "#skill-implement-pins [data-mark]")
    assert has_element?(view, "#skill-implement-pins", agent.name)
    refute has_element?(view, "#skill-implement-pins.max-sm\\:hidden")
    view |> element("#skill-implement") |> render_click()
    assert_patch(view, "/instances?tab=skills&item=implement")

    assert has_element?(view, "#skill-sheet[role=dialog][data-state=open]")
    assert has_element?(view, "#skill-implement[aria-current=true]")
    assert has_element?(view, "#skill-sheet-path", "/dotfiles/llms/skills/implement")

    assert has_element?(
             view,
             "#skill-sheet-path-copy[data-copy='/dotfiles/llms/skills/implement']"
           )

    assert has_element?(view, "#skill-sheet-pins-#{agent.slug}", agent.name)
    refute has_element?(view, "#skill-sheet-link")

    {:ok, view, _html} = live(conn, ~p"/instances?tab=skills&item=gone")
    render_async(view)
    assert has_element?(view, "#skill-sheet-link", "folder that is gone")
    assert has_element?(view, "#skill-sheet-fix", "bootstrap/install --links-only")
    assert has_element?(view, "#skill-sheet-pins", "No agent pins it.")
    assert has_element?(view, "#skill-sheet-diagnose[phx-click=diagnose]")

    view |> element("#skill-sheet-close") |> render_click()
    assert_patch(view, "/instances?tab=skills")
    refute has_element?(view, "#skill-sheet")
  end

  @tag spec: "ontic.web.shell.req.instances_page"
  test "MCP lists mounts with their fences, and a mount's drawer has its pins and fixes", %{
    conn: conn
  } do
    agent = pinning_agent!()
    catalog!(%{mcpd_off?: true})
    {:ok, view, _html} = live(conn, ~p"/instances?tab=mcp")
    render_async(view)

    assert has_element?(view, "#settings-nav-mcp[aria-current=page]")
    assert has_element?(view, "#mcp-daemon-lamp", "Switched off")
    assert has_element?(view, "#mount-jira [data-harness=claude]")
    assert has_element?(view, "#mount-jira [data-harness=ontic] svg")
    assert has_element?(view, "#mount-jira [data-harness=ontic]", "Ontic")
    refute has_element?(view, "#mount-jira [data-profile=work]:not([data-domain=work])")
    assert has_element?(view, "#mount-slack", "Every profile")
    assert has_element?(view, "#mount-jira-wiring", "Not connected")

    view |> element("#mount-jira") |> render_click()
    assert_patch(view, "/instances?tab=mcp&item=jira")
    assert has_element?(view, "#mount-sheet[role=dialog][data-state=open]")
    assert has_element?(view, "#mount-sheet-pins-#{agent.slug}", agent.name)
    assert has_element?(view, "#mount-sheet-fix", "codex-profile sync")
    assert has_element?(view, "#mount-sheet-fix", "bootstrap/doctor")
    assert has_element?(view, "#mount-sheet-fix-0-copy[data-copy='codex-profile sync']")

    catalog!(%{mcpd_off?: false, profileless?: true})
    assert has_element?(view, "#mount-sheet-fix-0-copy[data-copy='mcp-cutover jira']")
  end

  defp peers! do
    u = System.unique_integer([:positive])
    seen = DateTime.add(DateTime.utc_now(), -3600, :second)

    peers = [
      peer("annex-#{u}", %{allowed_domains: [:work], last_seen_at: seen}),
      peer("attic-#{u}", %{allowed_domains: [:personal], enabled: false})
    ]

    :ok = Ontic.Fleet.Store.replace(peers)
    Enum.map(peers, & &1.name)
  end

  defp peer(name, fields) do
    Map.merge(
      %{
        name: name,
        ssh_target: "me@" <> name <> ".tailnet",
        remote_port: 4849,
        ssh_key_path: "~/keys/#{name}.ssh",
        enabled: true,
        status: :offline,
        last_seen_at: nil
      },
      fields
    )
  end

  @tag spec: "ontic.web.shell.req.rail"
  test "the rail's instance menu sits in the rail and lists each peer before Instances", %{
    conn: conn
  } do
    [annex, attic] = peers!()
    {:ok, view, _html} = live(conn, ~p"/instances")
    render_async(view)

    assert has_element?(view, "#rail #instance-menu #instance-menu-button", "Running on")

    assert has_element?(
             view,
             "#rail #instance-menu-peer-#{annex}[href='/instances?tab=machines&item=#{annex}'] [data-instance=#{annex}]"
           )

    assert has_element?(view, "#instance-menu-peer-#{annex}", "Offline")
    assert has_element?(view, "#instance-menu-peer-#{attic}", "Switched off")
    assert has_element?(view, "#rail #instance-menu-instances[href='/instances']")
    assert has_element?(view, "#instance-menu #instance-menu-local", "This machine")

    doc = view |> render() |> LazyHTML.from_document()
    [frame] = doc |> LazyHTML.query("#rail-frame") |> LazyHTML.attribute("class")
    refute frame =~ "invisible"
    assert Enum.count(LazyHTML.query(doc, "#instance-menu")) == 1
  end

  describe "live peers" do
    setup do
      Ontic.FleetStub.use_stub!()
      u = System.unique_integer([:positive])
      %{name: "annex-#{u}"}
    end

    defp live_peer!(name, fields, entry \\ %{}) do
      File.write!(
        Ontic.Instances.peers_path(),
        Jason.encode!([
          Map.merge(
            %{
              name: name,
              ssh_target: "me@" <> name <> ".tailnet",
              ssh_key_path: "/k",
              allowed_domains: ["work"]
            },
            entry
          )
        ])
      )

      File.chmod!(Ontic.Instances.peers_path(), 0o600)
      {:ok, _fleet} = Ontic.Instances.load_peers()
      Ontic.Fleet.Store.update(name, &Map.merge(&1, fields))
    end

    @snapshot %{
      "waiting" => [%{"id" => "w1"}, %{"id" => "w2"}],
      "agents" => [%{"presence" => "working"}, %{"presence" => "idle"}],
      "workers" => [%{"state" => "running"}, %{"state" => "ended"}],
      "follower" => %{"state" => "needs Owner at annex"}
    }

    @tag spec: ["ontic.web.shell.req.instances_page", "ontic.platform.open_line"]
    test "a machine that only connects to this one reads Connected or Not connected", %{
      conn: conn,
      name: name
    } do
      live_peer!(name, %{}, %{enabled: false, they_connect: true})
      {:ok, view, _html} = live(conn, ~p"/instances?item=#{name}")
      render_async(view)
      assert has_element?(view, "#peer-instance-#{name}-lamp[data-lamp=quiet]", "Not connected")
      assert has_element?(view, "#peer-instance-#{name}-activity", "Connects to this machine")
      assert has_element?(view, "#peer-sheet-state", "Messages wait until then.")
      refute has_element?(view, "#peer-instance-#{name}-problem")
      assert has_element?(view, "#rail #instance-menu-peer-#{name}", "Not connected")

      # It opens its event stream on the real endpoint, and the page follows.
      key = "operator-key"
      Ontic.FleetStub.write_key!(name, key)
      test = self()

      stream =
        start_supervised!(
          {Task,
           fn ->
             Process.put(:"$callers", [test])

             build_conn(:get, "/peer/v1/events")
             |> put_req_header("x-ontic-peer", name)
             |> put_req_header("authorization", "Bearer " <> key)
             |> Ontic.FleetStreamAdapter.wrap(test, 1)
             |> OnticWeb.AgentEndpoint.call(OnticWeb.AgentEndpoint.init([]))
           end}
        )

      eventually(fn ->
        has_element?(view, "#peer-instance-#{name}-lamp[data-lamp=live]", "Connected")
      end)

      assert has_element?(view, "#peer-sheet-state", "fetches its messages")
      assert Process.alive?(stream)
    end

    @tag spec: ["ontic.web.shell.req.instances_page", "ontic.platform.fleet_reason"]
    test "an offline peer says why on its row, in its drawer and in its popover", %{
      conn: conn,
      name: name
    } do
      live_peer!(name, %{error: "ssh: connect to host #{name} port 22: Operation timed out"})
      {:ok, view, _html} = live(conn, ~p"/instances?item=#{name}")
      render_async(view)
      said = "#{name} did not answer in time."
      assert has_element?(view, "#peer-instance-#{name}-why", said)
      assert has_element?(view, "#peer-sheet-state", "Not reached yet. #{said}")
      view |> element("#peer-instance-#{name}-problem") |> render_click()
      assert has_element?(view, "#peer-problem-message", "#{said} Ontic keeps trying on its own.")
    end

    @tag spec: "ontic.web.shell.req.instances_page"
    test "an online peer shows what it is doing and follows the fleet topic", %{
      conn: conn,
      name: name
    } do
      live_peer!(name, %{})
      {:ok, view, _html} = live(conn, ~p"/instances")
      render_async(view)
      assert has_element?(view, "#peer-instance-#{name}-lamp", "Offline")
      assert has_element?(view, "#rail #instance-menu-peer-#{name}", "Offline")

      live_peer!(name, %{status: :online, snapshot: @snapshot, last_seen_at: DateTime.utc_now()})

      Phoenix.PubSub.broadcast(
        Ontic.PubSub,
        Ontic.Fleet.Peer.topic(),
        {:fleet_changed, name, :snapshot}
      )

      assert has_element?(view, "#peer-instance-#{name}-lamp[data-lamp=live]", "Online")

      eventually(fn ->
        has_element?(view, "#rail #instance-menu-peer-#{name}", "Online")
      end)

      assert has_element?(view, "#peer-instance-#{name}-activity", "Waiting on you")

      assert has_element?(
               view,
               "#peer-instance-#{name}-activity",
               "1 agent working"
             )

      assert has_element?(
               view,
               "#peer-instance-#{name}-counts",
               "1 worker · 0 flows"
             )

      refute has_element?(view, "#peer-instance-#{name}", "1 worker running")

      assert has_element?(
               view,
               "#peer-instance-#{name}-follower",
               "Update ready"
             )

      refute has_element?(view, "#peer-instance-#{name}-follower", name)

      refute has_element?(view, "#peer-instance-#{name}-problem")
      refute has_element?(view, "#peer-instance-#{name}-one-way")
      refute render(view) =~ ".tailnet"
    end

    @tag spec: ["ontic.web.shell.req.instances_page", "ontic.platform.transcripts_kept"]
    test "a machine set to delete transcripts says what to set, here and on a link", %{
      conn: conn,
      name: name
    } do
      live_peer!(name, %{status: :online, snapshot: @snapshot})
      {:ok, view, _html} = live(conn, ~p"/instances?item=#{name}")
      render_async(view)
      refute has_element?(view, "#instance-transcripts")
      refute has_element?(view, "#peer-instance-#{name}-transcripts")
      refute has_element?(view, "#peer-sheet-transcripts-list")

      row = %{
        program: :claude,
        place: "claude-client",
        profile: "client",
        state: :unset,
        days: nil
      }

      catalog!(%{transcripts: [row]})
      assert has_element?(view, "#instance-transcripts", "deletes transcripts after 30 days")
      assert has_element?(view, "#instance-transcripts", "cleanupPeriodDays to 99999")

      sent = [%{"program" => "gemini", "place" => "gemini", "state" => "on", "days" => 120}]
      snapshot = Map.put(@snapshot, "transcripts", sent)
      live_peer!(name, %{status: :online, snapshot: snapshot})
      {:ok, view, _html} = live(conn, ~p"/instances?item=#{name}")
      render_async(view)
      assert has_element?(view, "#peer-instance-#{name}-transcripts", "Set to delete transcripts")
      assert has_element?(view, "#peer-sheet-transcripts-list", "after 120 days")
    end

    @tag spec: "ontic.platform.kept_on_disk"
    test "a linked machine's sheet shows what it keeps, and an older build nothing", %{
      conn: conn,
      name: name
    } do
      live_peer!(name, %{status: :online, snapshot: @snapshot})
      {:ok, view, _html} = live(conn, ~p"/instances?item=#{name}")
      render_async(view)
      refute has_element?(view, "#peer-sheet-kept")

      snapshot = Map.put(@snapshot, "kept", %{"database" => 7_000_000, "backups" => "many"})
      live_peer!(name, %{status: :online, snapshot: snapshot})
      {:ok, view, _html} = live(conn, ~p"/instances?item=#{name}")
      render_async(view)
      assert has_element?(view, "#peer-sheet-kept-database-toggle", "7.0 MB")
      assert has_element?(view, "#peer-sheet-kept-backups-toggle", "Not known")
    end

    @tag spec: "ontic.web.shell.req.instances_page"
    test "a machine that may not call here says so on its row and in its drawer", %{
      conn: conn,
      name: name
    } do
      live_peer!(name, %{status: :online, snapshot: @snapshot}, %{may_call_here: false})
      {:ok, view, _html} = live(conn, ~p"/instances?item=#{name}")
      render_async(view)

      assert has_element?(view, "#peer-instance-#{name}-one-way", "Can't call this machine")
      assert has_element?(view, "#peer-sheet-one-way", "#{name} can't call this machine")
    end

    @tag spec: "ontic.web.shell.req.instances_page"
    test "a link without an agent key says who can't use it, until the key is there", %{
      conn: conn,
      name: name
    } do
      lamp = "#peer-instance-#{name}-keyless"
      Ontic.FleetStub.write_key!(name, "operator-key")
      live_peer!(name, %{status: :online}, %{allowed_domains: ["work", "personal"]})
      {:ok, view, _html} = live(conn, ~p"/instances?item=#{name}")
      render_async(view)

      assert has_element?(view, lamp, "Agents can't use this link yet")
      assert has_element?(view, "#peer-sheet-keyless", "no agent key for #{name}")
      assert has_element?(view, "#peer-sheet-link", "Change this link")

      Ontic.FleetStub.write_key!(name, "work-key", :agent_work)
      render_click(view, "check-now")
      assert has_element?(view, lamp, "Personal agents can't use this link yet")

      Ontic.FleetStub.write_key!(name, "personal-key", :agent_personal)
      render_click(view, "check-now")
      refute has_element?(view, lamp)
      refute has_element?(view, "#peer-sheet-keyless")
    end

    @tag spec: "ontic.web.shell.req.instances_page"
    test "a machine that connects here is short of its own agents' key, and one switched off of none",
         %{conn: conn, name: name} do
      lamp = "#peer-instance-#{name}-keyless"
      live_peer!(name, %{}, %{enabled: false, they_connect: true})
      {:ok, view, _html} = live(conn, ~p"/instances")
      render_async(view)
      assert has_element?(view, lamp, "Agents there can't use this link yet")

      live_peer!(name, %{}, %{enabled: false})
      {:ok, view, _html} = live(conn, ~p"/instances")
      render_async(view)
      assert has_element?(view, "#peer-instance-#{name}", "Switched off")
      refute has_element?(view, lamp)
    end

    @tag spec: "ontic.web.shell.req.instances_page"
    test "a machine that is switched off here says whether it may still connect", %{
      conn: conn,
      name: name
    } do
      none = Map.new(~w(call write ask start)a, &{:"may_#{&1}_here", false})

      for {may, said} <- [{%{}, "It may still connect here."}, {none, "leaves it alone"}] do
        live_peer!(name, %{}, Map.merge(%{enabled: false}, may))
        {:ok, view, _html} = live(conn, ~p"/instances?tab=machines&item=#{name}")
        render_async(view)
        assert has_element?(view, "#peer-sheet-state", said)
      end
    end
  end

  @tag spec: "ontic.web.shell.req.instances_page"
  test "a cached tab ignores the previous read, including a late exit", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/instances")
    render_async(view)
    socket = :sys.get_state(view.pid).socket
    request = {:load_tab, "profiles", make_ref()}
    reading = Phoenix.Component.assign(socket, tab: "profiles", tab_request: request)
    {:noreply, cached} = InstancesLive.handle_params(%{}, "", reading)

    for result <- [{:ok, %{peers: [:stale]}}, {:exit, :timeout}] do
      assert {:noreply, ^cached} = InstancesLive.handle_async(request, result, cached)
      older = {:load_tab, "profiles", make_ref()}
      assert {:noreply, ^reading} = InstancesLive.handle_async(older, result, reading)
    end
  end

  @tag spec: "ontic.web.shell.req.instances_page"
  test "a failed read hides partial data and retries only that tab", %{conn: conn} do
    catalog!()
    {:ok, view, html} = live(conn, ~p"/instances?tab=profiles")
    assert html =~ "Loading profiles"
    render_async(view)
    request = {:load_tab, "mcp", make_ref()}

    change_read(view, fn socket ->
      socket = Phoenix.Component.assign(socket, tab: "mcp", tab_request: request)
      {:noreply, failed} = InstancesLive.handle_async(request, {:exit, :timeout}, socket)
      failed
    end)

    refute has_element?(view, "#mcp-tab")
    refute has_element?(view, "#instances-loading")
    assert has_element?(view, "#instances-failure", "Could not load harnesses")
    assert has_element?(view, "#instances-failure-diagnose", "Ask Operator")
    view |> element("#instances-retry", "Retry") |> render_click()
    render_async(view)
    assert has_element?(view, "#mcp-tab")
    refute has_element?(view, "#instances-failure")
    assert :sys.get_state(view.pid).socket.assigns.loaded_tabs == MapSet.new(~w(profiles mcp))
  end

  @tag spec: "ontic.web.shell.req.instances_profiles"
  test "a limits failure leaves the login visible and can be retried separately", %{conn: conn} do
    use_usage_fixture()
    account = %{key: "studio", name: "Studio", signed_in?: true, at: DateTime.utc_now()}
    catalog!(%{accounts: %{{:claude, "k3"} => account}})
    {:ok, view, _} = live(conn, ~p"/instances?tab=profiles")
    render_async(view)

    partial = AsyncResult.ok([%{harness: :claude, error: "timed out", profiles: []}])
    change_read(view, &Phoenix.Component.assign(&1, :limits, partial))
    assert has_element?(view, "#profiles-limits-failure", "Could not read profile limits")

    pending = AsyncResult.loading()
    change_read(view, &Phoenix.Component.assign(&1, :limits, pending))
    assert has_element?(view, "#profiles-actions #profiles-limits-loading", "Loading limits")
    assert has_element?(view, "#profiles-actions #add-profile")
    failed = AsyncResult.failed(pending, {:exit, :timeout})
    change_read(view, &Phoenix.Component.assign(&1, :limits, failed))
    refute has_element?(view, "#profiles-limits-loading")
    assert has_element?(view, "#profiles-limits-failure-diagnose", "Ask Operator")
    assert has_element?(view, "#profiles-claude [data-profile=k3]", "Studio")
    assert has_element?(view, "#profiles-claude", "Signed in, profile k3")
    view |> element("#profiles-limits-retry") |> render_click()
    render_async(view)
    refute has_element?(view, "#profiles-limits-failure")
    assert has_element?(view, "#profiles-claude", "Studio")
  end

  # Supply the read result directly so these tests never race a real task.
  defp change_read(view, change) do
    :sys.replace_state(view.pid, fn state -> update_in(state.socket, change) end)
    send(view.pid, :redraw)
    render(view)
  end

  @tag spec: "ontic.web.shell.req.instances_profiles"
  test "notes open on demand, cancel, save and clear", %{conn: conn} do
    name = "login#{System.unique_integer([:positive])}"
    catalog!(%{profiles: %{@profiles | claude: [name]}})
    {:ok, view, _} = live(conn, ~p"/instances?tab=profiles")
    render_async(view)
    row = "#profile-" <> InstancesComponents.profile_key(:claude, name)

    assert has_element?(view, row <> "-note[hidden]")
    view |> element(row <> "-edit-note", "Add note") |> render_click()
    refute has_element?(view, row <> "-note[hidden]")
    view |> form(row <> "-note", note: "  Evening use  ") |> render_submit()
    assert has_element?(view, row <> "-note[hidden]")
    assert has_element?(view, row <> "-summary", "Evening use")
    view |> element(row <> "-edit-note", "Edit note") |> render_click()
    assert has_element?(view, row <> "-text[value='Evening use']")
    view |> element(row <> "-cancel", "Cancel") |> render_click()
    assert has_element?(view, row <> "-note[hidden]")
    view |> element(row <> "-edit-note") |> render_click()
    view |> form(row <> "-note", note: " ") |> render_submit()
    assert has_element?(view, row <> "-edit-note", "Add note")
    refute has_element?(view, row <> "-summary")
  end

  @tag spec: "ontic.web.shell.req.instances_profiles"
  test "profile rows flag the agents pinned to them", %{conn: conn} do
    catalog!()
    pinning_agent!()
    {:ok, view, _} = live(conn, ~p"/instances?tab=profiles")
    render_async(view)
    key = OnticWeb.InstancesComponents.profile_key(:claude, "personal")
    assert has_element?(view, "#profile-#{key}-pins", "agent")
  end

  @tag spec: ["ontic.web.shell.req.instances_page", "ontic.web.shell.req.fleet_queue"]
  test "Machines tab shows Peer outbox and Remote worker watches with Retry, Cancel, and Diagnose",
       %{conn: conn} do
    alias Ontic.Fleet.{Outbox, RemoteNotify}
    alias Ontic.Repo

    now = DateTime.utc_now()
    pm = Agents.get("triage-pm")
    session = Ontic.ToolsHelpers.session!(pm)

    queued =
      Repo.insert!(%Outbox{
        message_id: Ecto.UUID.generate(),
        status: :queued,
        sender_session_id: session.id,
        sender_agent_id: pm.id,
        sender_name: "Triage PM",
        sender_domain: :work,
        target_instance: "annex",
        target_ref: "cedar-pm",
        target_name: "Cedar PM",
        via: "messages.send",
        body: "Queued check-in",
        attempts: 1,
        next_attempt_at: DateTime.add(now, 300, :second),
        expires_at: DateTime.add(now, 3600, :second)
      })

    failed =
      Repo.insert!(%Outbox{
        message_id: Ecto.UUID.generate(),
        status: :failed,
        sender_session_id: session.id,
        sender_agent_id: pm.id,
        sender_name: "Triage PM",
        sender_domain: :work,
        target_instance: "annex",
        target_ref: "billing-pm",
        target_name: "Billing PM",
        via: "messages.send",
        body: nil,
        attempts: 3,
        last_error: "Peer rejected delivery (403).",
        expires_at: DateTime.add(now, 3600, :second)
      })

    {:ok, remote_watch} = RemoteNotify.register("annex", "bw-rem-77", session, "running")

    {:ok, view, _html} = live(conn, ~p"/instances")
    render_async(view)

    assert has_element?(view, "#fleet-queue")
    assert has_element?(view, "#outbox-row-#{queued.id} [data-instance=annex]")
    assert has_element?(view, "#outbox-row-#{queued.id}", "Triage PM to Cedar PM")
    assert has_element?(view, "#outbox-retry-#{queued.id}", "Retry")
    assert has_element?(view, "#outbox-cancel-#{queued.id}", "Cancel")

    assert has_element?(view, "#outbox-row-#{failed.id}[data-outbox-status=failed]")
    assert has_element?(view, "#outbox-failure-#{failed.id}", "Peer rejected delivery (403).")
    assert has_element?(view, "#outbox-failure-#{failed.id}-diagnose", "Ask Operator")

    assert has_element?(view, "#remote-watch-#{remote_watch.id} [data-instance=annex]")
    assert has_element?(view, "#remote-watch-#{remote_watch.id}", "bw-rem-77")

    # Retry wakes queued message immediately.
    view |> element("#outbox-retry-#{queued.id}") |> render_click()
    assert render(view) =~ "Retrying delivery to annex."

    # Cancel transitions queued message to failed with owner cancellation reason.
    view |> element("#outbox-cancel-#{queued.id}") |> render_click()
    assert Repo.get!(Outbox, queued.id).status == :failed
    assert Repo.get!(Outbox, queued.id).last_error == "Cancelled by owner."

    # Cancel remote worker watch cancels it in DB and removes it from active list.
    view |> element("#remote-watch-cancel-#{remote_watch.id}") |> render_click()
    assert Repo.get!(RemoteNotify, remote_watch.id).status == :cancelled
    refute has_element?(view, "#remote-watch-#{remote_watch.id}")
  end
end
