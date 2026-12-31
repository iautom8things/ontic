defmodule OnticWeb.LinkedAgentsTest do
  # The agents of the machine annex on /agents, and the page of one. annex is this machine behind
  # its own peer routes, so both ends run.
  use OnticWeb.ConnCase, async: true

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Ontic.Fleet.Remote
  alias Ontic.Agents.Version
  alias Ontic.Evals.Layers
  alias Ontic.Mcp.Mounts
  alias Ontic.Projects.Project
  alias Ontic.Schedules.Schedule
  alias Ontic.Watches.Watch
  alias Ontic.{Agents, Domains, FleetStub, HostCatalog, Instances, OwnServers, Projects}
  alias Ontic.{Repo, TestEnv, Threads, ToolsHelpers}
  alias OnticWeb.{AgentLive, LinkedAgents, LinkedScheduleEdits}

  @moduletag :web_pages
  @moduletag spec: "ontic.agents.linked_pages"

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    ToolsHelpers.clean_secrets(%{})
    ToolsHelpers.seed!()
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "home"}, :personal)
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "work"}, :work)

    {:ok,
     work: world!("Oakfield", :work, "work"), personal: world!("Quillfeather", :personal, "home")}
  end

  # A project with an agent at v1 and a thread that runs it.
  defp world!(name, domain, profile) do
    slug = String.downcase(name)
    {:ok, project} = Projects.create(:owner, %{name: name, slug: slug, domain: domain})

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: slug <> "-pm",
        name: name <> " PM",
        kind: :chat,
        project_id: project.id,
        instructions: "Answer in one line.",
        tools: ["ontology.*"],
        skills: ["tides"],
        harness: :claude,
        model: "opus",
        profile: profile,
        permission: :ask
      })

    {:ok, thread} = Threads.create(project, %{title: name <> " plan"}, by: :owner)
    thread = thread |> Ecto.Changeset.change(agent_id: agent.id) |> Repo.update!()
    %{name: name, project: project, agent: agent, thread: thread}
  end

  defp annex!(domains \\ [:work, :personal], answer \\ &there/1) do
    FleetStub.online!("annex", FleetStub.snapshot(), answer)
    entry = %{name: "homebox", ssh_target: "me@homebox", allowed_domains: domains}
    File.write!(Instances.peers_path(), Jason.encode!([entry]))
    File.chmod!(Instances.peers_path(), 0o600)
    # The page asks with the key it has for annex, and annex knows it as homebox's.
    FleetStub.write_key!("homebox", "key-for-annex")
  end

  defp there(conn) do
    conn
    |> Plug.Conn.put_req_header("x-ontic-peer", "homebox")
    |> OnticWeb.AgentEndpoint.call(OnticWeb.AgentEndpoint.init([]))
  end

  defp open(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view, 5_000)
    view
  end

  defp row(slug), do: "a#linked-agent-annex--#{slug}[href='/instances/annex/agents/#{slug}']"

  test "an agent reads the same here and over the link", %{conn: conn, work: work} do
    annex!()
    %{agent: agent} = work
    save = &Agents.update(:owner, Agents.get(agent.id), &1, &2)
    {:ok, _} = save.(%{instructions: "Answer in two lines."}, 1)
    for n <- 2..11, do: {:ok, _} = save.(%{instructions: "Answer in #{n + 1} lines."}, n)

    list = open(conn, "/agents")
    assert has_element?(list, "#agent-row-" <> agent.slug, "Oakfield PM")
    assert has_element?(list, row(agent.slug), "Oakfield PM")
    assert has_element?(list, row(agent.slug), "Oakfield")
    assert has_element?(list, "a#linked-agent-annex--worker", "Worker template")
    refute has_element?(list, "#agents-not-listed")

    here = open(conn, "/agents/" <> agent.slug)
    there = open(conn, "/instances/annex/agents/" <> agent.slug)

    assert has_element?(there, "h1", "Oakfield PM")
    assert has_element?(there, "#crumbs", "Oakfield PM")

    text =
      there |> element("#linked-agent-instructions-text") |> render() |> LazyHTML.from_fragment()

    assert LazyHTML.text(text) == "Answer in 12 lines."
    assert has_element?(there, "#linked-agent-tools", "Ontology")
    assert has_element?(there, "#linked-agent-tools", "tides")
    assert has_element?(there, "#linked-agent-settings", "Ask me")
    assert has_element?(there, "#linked-agent-chat[href='/instances/annex/chat/#{agent.slug}']")
    thread = "#linked-agent-threads a[href='/instances/annex/chat/#{work.thread.id}']"
    assert has_element?(there, thread, "Oakfield plan")

    for view <- [here, there] do
      assert has_element?(view, "#version-12", "Current")
      view |> element("#version-12-toggle") |> render_click()
      render_async(view)
      assert has_element?(view, "#version-12-diff [data-diff=removed]", "Answer in 11 lines.")
      assert has_element?(view, "#version-12-diff [data-diff=added]", "Answer in 12 lines.")
      refute has_element?(view, "#version-1")
      view |> element("#versions-more") |> render_click()
      render_async(view)
      assert has_element?(view, "#version-1", "Created")
      refute has_element?(view, "#version-1-toggle")
      refute has_element?(view, "#versions-more")
    end

    # An earlier version comes back there as the next one.
    there |> element("#restore-1") |> render_click()
    render_async(there, 5_000)
    render_async(there, 5_000)
    assert has_element?(there, "#linked-agent-said", "Restored v1 as v13.")
    assert has_element?(there, "#version-13", "Current")
    assert has_element?(there, "#linked-agent-instructions-text", "Answer in one line.")
    assert %{version: 13} = Agents.get(agent.id)

    # Not over what somebody saved there meanwhile.
    {:ok, _} = save.(%{instructions: "Answer at length."}, 13)
    there |> element("#restore-12") |> render_click()
    render_async(there, 5_000)
    render_async(there, 5_000)
    assert has_element?(there, "#linked-agent-said", "is at v14 now")
    assert has_element?(there, "#linked-agent-instructions-text", "Answer at length.")
    assert %{version: 14} = Agents.get(agent.id)
  end

  test "an agent is edited and archived there from its page, also one without a thread", c do
    annex!()

    for slug <- [c.work.agent.slug, "worker"] do
      before = Agents.get(slug)
      page = open(c.conn, "/instances/annex/agents/" <> slug)
      page |> element("#linked-agent-edit") |> render_click()
      render_async(page, 5_000)
      text = Agents.current_version(before).instructions <> " Be brief."
      page |> element("#edit-agent-form") |> render_change(%{"instructions" => text})
      page |> element("#edit-agent-form") |> render_submit()
      render_async(page, 5_000)
      assert has_element?(page, "#edit-agent-saved", "Saved as v#{before.version + 1}.")
      assert Agents.current_version(Agents.get(slug)).instructions == text

      page |> element("#edit-agent-done") |> render_click()
      render_async(page, 5_000)
      refute has_element?(page, "#edit-agent")
      assert has_element?(page, "#linked-agent-instructions-text", "Be brief.")
    end

    page = open(c.conn, "/instances/annex/agents/" <> c.work.agent.slug)
    page |> element("#linked-agent-edit") |> render_click()
    render_async(page, 5_000)
    page |> element("#edit-agent-archive") |> render_click()
    render_async(page, 5_000)
    page |> element("#edit-agent-done") |> render_click()
    render_async(page, 5_000)
    assert has_element?(page, "#linked-agent-archived")
    refute has_element?(page, "#linked-agent-chat")
  end

  test "what they type while annex saves stays, as an edit to the new version", c do
    test = self()

    annex!([:work, :personal], fn
      %{method: "POST"} = conn ->
        send(test, {:saving, self()})
        assert_receive :go, 5_000
        there(conn)

      conn ->
        there(conn)
    end)

    page = open(c.conn, "/instances/annex/agents/" <> c.work.agent.slug)
    page |> element("#linked-agent-edit") |> render_click()
    render_async(page, 5_000)
    page |> element("#edit-agent-form") |> render_change(%{"instructions" => "First."})
    page |> element("#edit-agent-form") |> render_submit()
    assert_receive {:saving, saving}, 5_000
    page |> element("#edit-agent-form") |> render_change(%{"instructions" => "First. Then more."})
    send(saving, :go)
    render_async(page, 5_000)

    assert has_element?(page, "#edit-agent-version", "v2 on")
    assert has_element?(page, "#edit-agent-instructions", "First. Then more.")
    assert has_element?(page, "#edit-agent-save:not([disabled])", "Save as v3")
    assert Agents.current_version(Agents.get(c.work.agent.slug)).instructions == "First."
  end

  for {status, words} <- [{403, "Not for this machine."}, {404, "annex has no agent"}] do
    test "a #{status} takes all of the agent off its page, an open sheet too", c do
      shut = :counters.new(1, [])

      annex!([:work, :personal], fn conn ->
        if :counters.get(shut, 1) == 0,
          do: there(conn),
          else:
            conn
            |> Plug.Conn.put_status(unquote(status))
            |> Req.Test.json(%{"error" => "Not for this machine."})
      end)

      page = open(c.conn, "/instances/annex/agents/" <> c.work.agent.slug)
      page |> element("#linked-agent-edit") |> render_click()
      render_async(page, 5_000)
      page |> element("#edit-agent-form") |> render_change(%{"instructions" => "Mine."})
      :counters.add(shut, 1, 1)
      page |> element("#edit-agent-form") |> render_submit()
      render_async(page, 5_000)
      render_async(page, 5_000)

      refute has_element?(page, "#edit-agent")
      refute has_element?(page, "#linked-agent-instructions")
      refute has_element?(page, "#linked-agent-edit")
      assert has_element?(page, "#linked-agent-away", unquote(words))
      refute page |> element("#main") |> render() =~ c.work.name
      assert %{version: 1} = Agents.get(c.work.agent.slug)
    end
  end

  describe "standing loops" do
    @describetag spec: "ontic.agents.linked_loops"

    # Two agents alike, one for the page here and one for the page over the link.
    setup c do
      {:ok, _} = Agents.update(:owner, c.work.agent, %{blueprint_role: "project_pm"}, 1)
      watch!(c.work, "Check the tide")
      watch!(c.personal, "Check the garden")
      :ok
    end

    defp watch!(%{agent: agent, project: project}, label) do
      version = Agents.current_version(Agents.get(agent.slug))

      session =
        Repo.insert!(%Ontic.Sessions.Session{
          agent_id: agent.id,
          agent_version_id: version.id,
          kind: :chat,
          harness: version.harness,
          model: version.model,
          profile: version.profile,
          domain: project.domain,
          project_id: project.id,
          status: :running
        })

      asked = %{"kind" => "interval", "label" => label, "interval_seconds" => 600}
      {:ok, watch} = Ontic.Watches.create(session, asked)
      watch
    end

    defp attach(view, fields) do
      view |> form("#standing-loop-form", %{"loop" => fields}) |> render_submit()
      settle(view)
    end

    # A tap is asked there, and then the page reads again.
    defp settle(view) do
      render_async(view, 5_000)
      render_async(view, 5_000)
    end

    defp routine(agent, name), do: Repo.get_by(Schedule, agent_id: agent.id, name: name)

    test "are added, paused and stopped the same here and on annex", c do
      annex!()
      agent = c.work.agent
      [watch] = Repo.all(from w in Watch, where: w.created_by_agent_id == ^agent.id)
      here = open(c.conn, "/agents/" <> agent.slug)
      there = open(c.conn, "/instances/annex/agents/" <> agent.slug)

      made =
        for {view, name} <- [{here, "Morning sweep"}, {there, "Evening sweep"}] do
          assert has_element?(view, "#agent-watch-" <> watch.id, "Check the tide")
          view |> element("#add-standing-loop") |> render_click()
          view |> element("#loop-preset-0", "Weekday morning project brief") |> render_click()

          view
          |> element("#standing-loop-form")
          |> render_change(%{"loop" => %{"cadence" => "weekly"}})

          attach(view, %{"name" => name, "weekday" => "3", "time" => "08:30"})
          refute has_element?(view, "#standing-loop-sheet")

          routine = routine(agent, name)
          assert has_element?(view, "#agent-routine-" <> routine.id, name)
          assert has_element?(view, "#toggle-routine-#{routine.id}[aria-checked=true]")
          view |> element("#toggle-routine-" <> routine.id) |> render_click()
          settle(view)
          assert has_element?(view, "#toggle-routine-#{routine.id}[aria-checked=false]")
          Map.take(Repo.reload!(routine), [:cron, :prompt, :delivery, :domain, :enabled])
        end

      assert [%{cron: "30 8 * * 3", enabled: false} = one, one] = made

      there |> element("#stop-watch-" <> watch.id) |> render_click()
      settle(there)
      refute has_element?(there, "#agent-watch-" <> watch.id)
      assert Repo.reload!(watch).status == :cancelled
    end

    test "keep what they typed when annex refuses, and close when it answers a form left since",
         c do
      test = self()

      annex!([:work, :personal], fn
        %{method: "POST"} = conn ->
          send(test, {:saving, self()})
          assert_receive answer, 5_000

          if answer == :go,
            do: there(conn),
            else: Req.Test.json(conn, %{"refused" => %{"text" => "Not now."}})

        conn ->
          there(conn)
      end)

      page = open(c.conn, "/instances/annex/agents/" <> c.work.agent.slug)
      page |> element("#add-standing-loop") |> render_click()
      fields = %{"name" => "Sweep", "prompt" => "Look at the tide."}
      page |> form("#standing-loop-form", %{"loop" => fields}) |> render_submit()
      assert_receive {:saving, saving}, 5_000
      assert has_element?(page, "#standing-loop-submit[disabled]", "Saving")
      send(saving, :no)
      settle(page)
      assert has_element?(page, "#standing-loop-error", "Not now.")
      assert has_element?(page, "#loop-prompt", "Look at the tide.")

      # The answer to a sheet they closed leaves the next one alone.
      page |> element("#standing-loop-form") |> render_submit()
      assert_receive {:saving, saving}, 5_000
      page |> element("#standing-loop-close") |> render_click()
      page |> element("#add-standing-loop") |> render_click()
      page |> element("#standing-loop-form") |> render_change(%{"loop" => %{"name" => "Next"}})
      send(saving, :go)
      settle(page)
      assert has_element?(page, "#loop-name[value=Next]")
      assert %{prompt: "Look at the tide."} = routine = routine(c.work.agent, "Sweep")
      assert has_element?(page, "#agent-routine-" <> routine.id)
    end

    for {only, other} <- [work: :personal, personal: :work] do
      test "a link for #{only} alone reads and changes only those of its own agents", c do
        annex!([unquote(only)])
        seen = c[unquote(only)]
        shut = c[unquote(other)].agent

        [label, hidden] =
          if unquote(only) == :work,
            do: ["Check the tide", "Check the garden"],
            else: ["Check the garden", "Check the tide"]

        # One it made that wakes a thread of the other domain.
        [mine] = Repo.all(from w in Watch, where: w.created_by_agent_id == ^seen.agent.id)
        strange = c[unquote(other)].thread.id

        mine
        |> Map.take([:kind, :status, :interval_seconds, :next_run_at, :expires_at, :domain])
        |> Map.merge(%{label: "Over the fence", target_type: :thread, target_id: strange})
        |> Map.merge(%{created_by_agent_id: seen.agent.id, id: Ecto.UUID.generate()})
        |> then(&Repo.insert!(struct!(Watch, &1)))

        {:ok, json} = Remote.get_agent("annex", seen.agent.slug)
        assert [%{"label" => ^label}] = json["loops"]["watches"]
        refute Jason.encode!(json) =~ hidden

        attrs = %{"name" => "Sweep", "prompt" => "Look.", "cron" => "0 9 * * *"}

        save =
          &LinkedScheduleEdits.save("annex", "routine", {nil, Map.put(attrs, "agent_id", &1)})

        assert {:ok, _routine} = save.(seen.agent.id)
        assert {:error, "That agent is not there any more."} = save.(shut.id)
        refute routine(shut, "Sweep")
      end
    end

    test "an Ontic that does not send them says to update it", c do
      annex!([:work, :personal], fn conn ->
        conn = there(conn)
        old = conn.resp_body |> Jason.decode!() |> Map.drop(["loops", "sent"])
        %{conn | resp_body: Jason.encode!(old)}
      end)

      page = open(c.conn, "/instances/annex/agents/" <> c.work.agent.slug)
      refute has_element?(page, "#standing-loops")
      words = "To see its standing loops and what it was sent, update Ontic on annex."
      assert has_element?(page, "#linked-agent-rest", words)
    end
  end

  describe "what it was sent" do
    @describetag spec: "ontic.agents.linked_sent"

    setup do
      TestEnv.put(:save_sent_layers, true)
      :ok
    end

    # A session of `agent` that began `ago` minutes ago, with what Ontic sent it.
    defp sent!(agent, ago, text, fields \\ %{}) do
      at = DateTime.add(DateTime.utc_now(), -ago, :minute)
      agent = Agents.get(agent.slug)
      session = ToolsHelpers.session!(agent, Map.merge(%{started_at: at}, fields))
      own = [agent: text, house_lines: "One line.", context: "Said in private."]
      Layers.Sent.save(session.id, 1, for({name, text} <- own, do: Layers.layer(name, text)))

      tools = [
        %{"name" => "recall", "description" => "Ask the memory."},
        %{"name" => "local_shed_find", "description" => "Look in the shed."}
      ]

      Layers.Sent.save(session.id, 1, Layers.Sent.tools(tools))
      session
    end

    defp card(view), do: view |> element("#sent") |> render()

    test "reads the same here and over the link", c do
      annex!()
      agent = c.work.agent
      there = "/instances/annex/agents/" <> agent.slug
      refute has_element?(open(c.conn, there), "#sent")

      sent!(agent, 5, "First text.")
      sent!(agent, 1, "Second text.")
      page = open(c.conn, there)
      assert card(page) == c.conn |> open("/agents/" <> agent.slug) |> card()
      assert has_element?(page, "#sent-agent", "Second text.")
      assert has_element?(page, "#sent-agent-diff [data-diff=removed]", "First text.")
      assert has_element?(page, "#sent-tools", "recall: Ask the memory.")
      assert has_element?(page, "#sent-house_lines", "One line.")
      assert has_element?(page, "#sent-context")
      refute render(page) =~ "Said in private."
      refute has_element?(page, "#linked-agent-rest")
    end

    for {only, other, login} <- [{:work, :personal, "home"}, {:personal, :work, "work"}] do
      test "a link for #{only} alone reads only what a session of #{only} was sent", c do
        annex!([unquote(only)])
        %{agent: agent, project: project} = c[unquote(only)]
        mine = %{project_id: project.id}

        # The newest ran in a project of the other domain.
        sent!(agent, 9, "Of its domain.", mine)
        sent!(agent, 1, "Of the other.", %{project_id: c[unquote(other)].project.id})
        read = fn -> LinkedAgents.read_page("annex", agent.slug) end
        assert {:ok, %{sent: sent}} = read.()
        said = inspect(sent)
        assert said =~ "Of its domain."
        assert said =~ "local_shed_find"
        refute said =~ "Of the other."

        # Ontic's own lines quote a project of that machine's settings.
        assert %{lines: [], diff: nil, tokens: 3} =
                 Enum.find(sent.parts, &(&1.name == :house_lines))

        page = open(c.conn, "/instances/annex/agents/" <> agent.slug)
        assert has_element?(page, "#sent-house_lines", "Their words stay on that machine")

        # What only a login of the other domain reaches is not named.
        sent!(agent, 0, "On another login.", Map.put(mine, :profile, unquote(login)))
        assert {:ok, %{sent: sent}} = read.()
        tools = Enum.find(sent.parts, &(&1.name == :tools))
        assert tools.lines == ["recall: Ask the memory."]
      end

      test "a link for #{only} alone reads nothing from before the agent was #{only}", c do
        annex!([unquote(only)])
        agent = c[unquote(other)].agent
        sent!(agent, 5, "Of its old project.")
        moved = %{project_id: c[unquote(only)].project.id}
        {:ok, _} = Agents.update(:owner, agent, moved, 1)
        assert {:ok, %{sent: nil, sent?: true}} = LinkedAgents.read_page("annex", agent.slug)

        sent!(agent, 1, "Of its new project.", moved)
        assert {:ok, %{sent: sent}} = LinkedAgents.read_page("annex", agent.slug)
        refute inspect(sent) =~ "Of its old project."
      end
    end
  end

  defp new_there(conn) do
    list = open(conn, "/agents")
    list |> element("#linked-agents-annex-new") |> render_click()
    render_async(list, 5_000)
    list
  end

  defp fill(view, fields), do: view |> element("#new-linked-agent-form") |> render_change(fields)
  defp create(view), do: view |> element("#new-linked-agent-form") |> render_submit()

  test "New agent makes the same agent here and on annex", c do
    annex!()
    text = "Keep the tide table."
    {:ok, here, _html} = live(c.conn, "/agents/new")

    here
    |> element("#new-agent-form")
    |> render_change(%{
      "agent" => %{
        "name" => "Tide keeper",
        "project_id" => c.work.project.id,
        "instructions" => text
      }
    })

    here
    |> element("[phx-click=pick_profile][phx-value-harness=claude][phx-value-profile=work]")
    |> render_click()

    here |> element("#new-agent-form") |> render_submit()

    there = new_there(c.conn)
    assert has_element?(there, "#new-linked-agent-create[disabled]")

    fill(there, %{
      "name" => "Tide watcher",
      "project" => c.work.project.id,
      "instructions" => text,
      "login" => "claude:work"
    })

    create(there)
    flash = assert_redirect(there, "/instances/annex/agents/tide-watcher", 5_000)
    assert flash["info"] == "Created Tide watcher on annex."

    [one, other] =
      for slug <- ["tide-keeper", "tide-watcher"] do
        agent = Agents.get(slug)

        {agent.kind, agent.project_id, agent.version,
         agent
         |> Agents.current_version()
         |> Map.take(
           ~w(instructions harness profile model effort permission tools tools_off skills mcpd_mounts builtin_tools autonomy)a
         )}
      end

    assert one == other
    page = open(c.conn, "/instances/annex/agents/tide-watcher")
    assert has_element?(page, "#version-1", "You")
  end

  # The skills, mcpd mounts and local reads of this machine, some of one domain alone.
  defp catalog! do
    HostCatalog.put_for_test(%{
      profiles: %{claude: ["home", "work"], codex: [], antigravity: [], grok: []},
      skills: [
        %{name: "tides", description: "Read the tide table.", link: nil},
        %{name: "diary", description: "Quillfeather's diary.", link: nil}
      ],
      mounts: [
        %{name: "slack", profiles: nil},
        %{name: "linear", profiles: ["claude-work"]},
        %{name: "journal", profiles: ["claude-home"]}
      ]
    })

    read = %{transport: {:http, "http://127.0.0.1:8123/secret-path"}, reads: %{"find" => %{}}}
    TestEnv.put(Mounts, %{{:work, "lantern"} => read, {:personal, "garden"} => read})
  end

  defp tap_tool(view, id), do: view |> element("#tool-" <> id) |> render_click()

  defp add(view, field, item),
    do: view |> element("#add-" <> field) |> render_submit(%{"field" => field, "item" => item})

  @tag spec: "ontic.agents.linked_holds"
  test "a blueprint, tools, skills and MCP servers are picked the same here and on annex", c do
    catalog!()
    annex!()
    {:ok, here, _html} = live(c.conn, "/agents/new")
    there = new_there(c.conn)
    named = %{"name" => "Tide keeper", "project_id" => c.work.project.id}
    here |> element("#new-agent-form") |> render_change(%{"agent" => named})

    here
    |> element("[phx-click=pick_profile][phx-value-harness=claude][phx-value-profile=work]")
    |> render_click()

    fill(there, %{
      "name" => "Tide watcher",
      "project" => c.work.project.id,
      "login" => "claude:work"
    })

    for view <- [here, there] do
      view |> element("#blueprint-slack_jira_monitor") |> render_click()
      tap_tool(view, "bw-all")
      tap_tool(view, "outbox-all")
      tap_tool(view, "builtin")
      view |> element("#mount-local-lantern_find") |> render_click()
      refute has_element?(view, "#mount-local-garden_find")
      add(view, "skills", "tides")
      add(view, "mcpd_mounts", "Linear")
      view |> element("#chip-mcpd_mounts-jira button") |> render_click()
      assert has_element?(view, "#chips-mcpd_mounts", "linear")
      # Nothing is saved before the button.
      assert {Agents.get("tide-keeper"), Agents.get("tide-watcher")} == {nil, nil}
    end

    # The blueprint allows this one, and the sheet shows it as /agents/new does.
    for view <- [here, there] do
      assert has_element?(view, "#agent-autonomy-slack_react_mark-allow[aria-checked=true]")
      view |> element("#agent-autonomy-routines_auto-allow") |> render_click()
      lists = %{"autonomy" => %{"slack_channels" => "C1, C2", "jira_projects" => ""}}
      view |> element("#agent-autonomy-allowlists") |> render_change(lists)
    end

    refute has_element?(there, "#new-linked-agent-allows")
    here |> element("#new-agent-form") |> render_submit()
    create(there)
    assert_redirect(there, "/instances/annex/agents/tide-watcher", 5_000)

    [one, other] =
      for slug <- ["tide-keeper", "tide-watcher"],
          do: slug |> Agents.get() |> Agents.current_version() |> Version.definition()

    assert one == other
    assert one.blueprint_role == "slack_jira_monitor"
    assert %{"slack_react_mark" => true, "routines_auto" => true} = one.autonomy
    assert one.autonomy["slack_channels"] == ["C1", "C2"]
    assert one.mcpd_mounts == ["slack", "linear"]
    assert "local.lantern_find" in one.tools
  end

  describe "the Host" do
    @describetag spec: "ontic.agents.linked_host"

    defp host(agent), do: Agents.current_version(Agents.get(agent.slug)).default_instance

    defp sheet(conn, agent) do
      page = open(conn, "/instances/annex/agents/" <> agent.slug)
      page |> element("#linked-agent-edit") |> render_click()
      render_async(page, 5_000)
      page
    end

    defp pick_host(page, host) do
      page |> element("#edit-agent-form") |> render_change(%{"host" => host})
      page |> element("#edit-agent-form") |> render_submit()
      render_async(page, 5_000)
    end

    test "is picked the same here and over the link", c do
      annex!()
      agent = c.work.agent
      here = open(c.conn, "/agents/" <> agent.slug)
      here |> element("#host-affinity-form") |> render_change(%{"default_instance" => "annex"})
      assert host(agent) == "annex"

      page = sheet(c.conn, agent)
      assert has_element?(page, "#linked-agent-settings", "annex")
      assert has_element?(page, "#edit-agent-host-button [data-current]", "annex")
      assert has_element?(page, "#edit-agent-host-says", "New chats start on annex when it has")
      pick_host(page, "")
      assert has_element?(page, "#edit-agent-saved", "Saved as v3.")
      assert host(agent) == nil
      refute has_element?(page, "#edit-agent-host-says")
    end

    test "is said of workers for the Worker template", c do
      annex!()
      page = sheet(c.conn, %{slug: "worker"})
      page |> element("#edit-agent-form") |> render_change(%{"host" => "annex"})
      assert has_element?(page, "#edit-agent-host-says", "New workers start on annex when it")
    end

    test "is set for a new agent", c do
      annex!()
      page = new_there(c.conn)

      fields = %{"name" => "Tide watcher", "instructions" => "Watch.", "login" => "claude:work"}
      fill(page, Map.put(fields, "host", "annex"))
      assert has_element?(page, "#new-linked-agent-host-says", "New chats start on annex")
      create(page)
      assert_redirect(page, "/instances/annex/agents/tide-watcher", 5_000)
      assert host(%{slug: "tide-watcher"}) == "annex"
    end

    for only <- [:work, :personal] do
      test "is another machine over a link for #{only} alone, unless it is one of the two", c do
        annex!([unquote(only)])
        agent = c[unquote(only)].agent
        {:ok, _} = Agents.update(:owner, agent, %{default_instance: "attic"}, 1)
        page = sheet(c.conn, agent)
        assert has_element?(page, "#linked-agent-settings", "another machine")
        assert has_element?(page, "#edit-agent-host-button [data-current]", "Another machine")
        assert has_element?(page, "#edit-agent-host-says", "New chats start on another machine")
        page |> element("#version-2-toggle") |> render_click()
        assert render_async(page, 5_000) =~ "Preferred host: another machine"
        refute render(page) =~ "attic"

        # A save of something else keeps it.
        page |> element("#edit-agent-form") |> render_change(%{"instructions" => "Mine."})
        page |> element("#edit-agent-form") |> render_submit()
        render_async(page, 5_000)
        assert host(agent) == "attic"

        # The names that this link was not offered read alike, known there or not.
        {:ok, edit} = Remote.get_agent_edit("annex", agent.slug)
        body = Map.take(edit, ~w(instructions login model effort permission version))

        [known, unknown] =
          for name <- ["attic", "nowhere"],
              do: Remote.save_agent("annex", agent.slug, Map.put(body, "host", name))

        assert {:error, {:refused, "Nothing saved." <> _}} = known
        assert known == unknown

        pick_host(page, "homebox")
        assert host(agent) == "homebox"
        assert has_element?(page, "#edit-agent-host-button [data-current]", "homebox")
        refute has_element?(page, "#edit-agent-host", "Another machine")
      end
    end

    test "is not shown from an older Ontic, and stays", c do
      annex!([:work, :personal], fn conn ->
        conn = there(conn)
        json = Jason.decode!(conn.resp_body)
        old = if is_map(json), do: Map.drop(json, ["host", "hosts"]), else: json
        %{conn | resp_body: Jason.encode!(old)}
      end)

      {:ok, _} = Agents.update(:owner, c.work.agent, %{default_instance: "attic"}, 1)
      page = sheet(c.conn, c.work.agent)
      refute has_element?(page, "#edit-agent-host-button")
      page |> element("#edit-agent-form") |> render_change(%{"instructions" => "Mine."})
      page |> element("#edit-agent-form") |> render_submit()
      render_async(page, 5_000)
      assert has_element?(page, "#edit-agent-saved", "Saved as v3.")
      assert host(c.work.agent) == "attic"
    end
  end

  @tag spec: "ontic.agents.new_agent_inline_project"
  test "a new project is made with its agent the same here and on annex", c do
    annex!()

    for {domain, lead?, names} <- [
          {"work", true, {"Tide desk", "Tide keeper", "Tide shelf", "Tide watcher"}},
          {"personal", false, {"Home desk", "Home keeper", "Home shelf", "Home watcher"}}
        ] do
      {project, agent, there_project, there_agent} = names
      {:ok, here, _html} = live(c.conn, "/agents/new")

      for fields <- [
            %{"project_id" => "__new__"},
            %{
              "name" => agent,
              "new_project_name" => project,
              "new_project_domain" => domain,
              "make_lead" => to_string(lead?)
            }
          ],
          do: here |> element("#new-agent-form") |> render_change(%{"agent" => fields})

      here |> element("#new-agent-form") |> render_submit()

      there = new_there(c.conn)
      fill(there, %{"name" => there_agent, "project" => "__new__"})
      assert has_element?(there, "#new-linked-agent-create[disabled]")

      fill(there, %{
        "new_name" => there_project,
        "new_domain" => domain,
        "new_lead" => to_string(lead?)
      })

      create(there)
      slug = AgentLive.slugify(there_agent)
      flash = assert_redirect(there, "/instances/annex/agents/" <> slug, 5_000)
      assert flash["info"] =~ "Created #{there_project}"

      [one, other] =
        for {project, agent} <- [{project, agent}, {there_project, there_agent}] do
          project = Projects.get_by_slug(Project.slugify(project), as: :owner)
          agent = Agents.get(AgentLive.slugify(agent))
          assert agent.project_id == project.id
          version = Agents.current_version(agent)

          {project.domain, project.lead_agent_id == agent.id, project.lead_agent_id != nil,
           Version.definition(version)}
        end

      assert one == other
      assert elem(one, 1) == lead?
    end
  end

  test "a new project that annex refuses writes nothing and keeps what they typed", c do
    annex!()
    there = new_there(c.conn)
    fill(there, %{"name" => "Tide watcher", "project" => "__new__"})
    fill(there, %{"new_name" => "Oakfield"})
    create(there)
    render_async(there, 5_000)

    assert has_element?(
             there,
             "#new-linked-agent-error",
             "Oakfield already uses /projects/oakfield"
           )

    assert has_element?(there, "#new-linked-agent-project-new-name[value=Oakfield]")

    # A taken name of the agent makes no project either.
    fill(there, %{"name" => "Oakfield PM", "new_name" => "Tide desk"})
    create(there)
    render_async(there, 5_000)
    assert has_element?(there, "#new-linked-agent-error", "Pick another name.")
    assert Projects.get_by_slug("tide-desk", as: :owner) == nil
    assert Agents.get("tide-watcher") == nil
  end

  test "a project that annex made without its agent opens, and says what is missing", c do
    said = "Created Tide desk, but not Tide watcher. Create the agent again from New agent."

    annex!([:work, :personal], fn conn ->
      if conn.method == "POST" and String.ends_with?(conn.request_path, "/operator/agents"),
        do: Req.Test.json(conn, %{"project" => "tide-desk", "partly" => said}),
        else: there(conn)
    end)

    there = new_there(c.conn)
    fill(there, %{"name" => "Tide watcher", "project" => "__new__"})
    fill(there, %{"new_name" => "Tide desk"})
    create(there)
    flash = assert_redirect(there, "/instances/annex/projects/tide-desk", 5_000)
    assert flash["error"] == said
  end

  @tag spec: "ontic.agents.linked_holds"
  test "Edit agent saves tools, skills and MCP servers as one version, over the one it read", c do
    catalog!()
    annex!()
    slug = c.work.agent.slug
    page = open(c.conn, "/instances/annex/agents/" <> slug)
    page |> element("#linked-agent-edit") |> render_click()
    render_async(page, 5_000)
    assert has_element?(page, "#edit-agent-tools", "Ontology")
    # No page of another machine hears how that one reaches a server.
    refute render(page) =~ "secret-path"

    # On and off again is no edit.
    for _ <- 1..2, do: tap_tool(page, "ontology-all")
    assert has_element?(page, "#edit-agent-save[disabled]")

    tap_tool(page, "bw-all")
    add(page, "skills", "charts")
    add(page, "mcpd_mounts", "linear")
    assert has_element?(page, "#notes-skills", "annex has no shared skill named charts.")
    page |> element("#edit-agent-form") |> render_change(%{"instructions" => "Mine."})
    page |> element("#edit-agent-form") |> render_submit()
    render_async(page, 5_000)
    assert has_element?(page, "#edit-agent-saved", "Saved as v2.")
    saved = Agents.current_version(Agents.get(slug))
    assert {saved.n, saved.instructions, saved.tools} == {2, "Mine.", ["ontology.*", "bw.*"]}
    assert {saved.skills, saved.mcpd_mounts} == {["tides", "charts"], ["linear"]}

    # Somebody saves there meanwhile, and what they picked here stays.
    {:ok, _} = Agents.update(:owner, Agents.get(slug), %{instructions: "Theirs."}, 2)
    tap_tool(page, "pr-all")
    page |> element("#edit-agent-form") |> render_submit()
    render_async(page, 5_000)
    assert has_element?(page, "#edit-agent-stale", "at v3 on annex")
    assert has_element?(page, "#tool-pr-all[aria-checked=true]")
    refute "pr.*" in Agents.current_version(Agents.get(slug)).tools
  end

  @tag spec: "ontic.agents.linked_autonomy"
  test "Edit agent saves autonomy as one version, and Your MCP servers at once", c do
    {:ok, _} = Projects.update_autonomy(c.work.project, %{"slack_reply" => true})
    annex!()
    slug = c.work.agent.slug
    page = open(c.conn, "/instances/annex/agents/" <> slug)
    page |> element("#linked-agent-edit") |> render_click()
    render_async(page, 5_000)

    # What the project gives stands there, as on the agent's own page.
    assert has_element?(page, "#autonomy-row-slack_reply", "Inherits Allow")
    assert has_element?(page, "#edit-agent-autonomy", "Reply in Slack threads")
    page |> element("#agent-autonomy-slack_reply-ask") |> render_click()
    page |> element("#agent-autonomy-jira_comment-allow") |> render_click()
    assert %{version: 1} = Agents.get(slug)

    # The switch is no part of a version, and saves by itself beside an edit.
    page |> element("#edit-agent-own-servers-switch-pick-on") |> render_click()
    render_async(page, 5_000)
    assert %{pick: true} = OwnServers.state([{:agent, c.work.agent.id}, :all])
    assert has_element?(page, "#agent-autonomy-jira_comment-allow[aria-checked=true]")
    assert %{version: 1} = Agents.get(slug)

    page |> element("#edit-agent-form") |> render_submit()
    render_async(page, 5_000)
    assert has_element?(page, "#edit-agent-saved", "Saved as v2.")
    saved = Agents.current_version(Agents.get(slug))
    assert saved.autonomy == %{"slack_reply" => false, "jira_comment" => true}
    assert has_element?(page, "#edit-agent-own-servers-switch-pick-on[aria-checked=true]")

    # Not over a newer version there.
    {:ok, _} = Agents.update(:owner, Agents.get(slug), %{instructions: "Theirs."}, 2)
    page |> element("#agent-autonomy-jira_comment-inherit") |> render_click()
    page |> element("#edit-agent-form") |> render_submit()
    render_async(page, 5_000)
    assert has_element?(page, "#edit-agent-stale", "at v3 on annex")
    assert has_element?(page, "#agent-autonomy-jira_comment-inherit[aria-checked=true]")
    assert Agents.current_version(Agents.get(slug)).autonomy == saved.autonomy
  end

  @tag spec: "ontic.agents.linked_holds"
  test "an Ontic from before tools could be changed from here keeps them", c do
    annex!([:work, :personal], fn conn ->
      conn = there(conn)

      if conn.method == "GET" and String.ends_with?(conn.request_path, "/edit") do
        old = conn.resp_body |> Jason.decode!() |> Map.drop(~w(tools offers inherits own_servers))
        %{conn | resp_body: Jason.encode!(old)}
      else
        conn
      end
    end)

    page = open(c.conn, "/instances/annex/agents/" <> c.work.agent.slug)
    page |> element("#linked-agent-edit") |> render_click()
    render_async(page, 5_000)

    for id <- ~w(tools autonomy own-servers),
        do: refute(has_element?(page, "#edit-agent-" <> id))

    assert has_element?(page, "#edit-agent-note", "update Ontic on annex")
    page |> element("#edit-agent-form") |> render_change(%{"instructions" => "Mine."})
    page |> element("#edit-agent-form") |> render_submit()
    render_async(page, 5_000)
    saved = Agents.current_version(Agents.get(c.work.agent.slug))
    assert {saved.instructions, saved.tools} == {"Mine.", ["ontology.*"]}
    assert {saved.skills, saved.mcpd_mounts} == {["tides"], []}
  end

  test "a name that is taken on annex keeps what they typed, and so does a close", c do
    annex!()
    view = new_there(c.conn)
    fill(view, %{"name" => "Oakfield PM", "instructions" => "Mine."})
    create(view)
    render_async(view, 5_000)
    assert has_element?(view, "#new-linked-agent-error", "Pick another name.")
    assert has_element?(view, "#new-linked-agent-instructions", "Mine.")
    assert has_element?(view, "#new-linked-agent-name[value='Oakfield PM']")

    view |> element("#new-linked-agent-close") |> render_click()
    assert has_element?(view, "#new-linked-agent-leaving")
    view |> element("#new-linked-agent-stay") |> render_click()
    assert has_element?(view, "#new-linked-agent-instructions", "Mine.")
    view |> element("#new-linked-agent-close") |> render_click()
    view |> element("#new-linked-agent-discard") |> render_click()
    refute has_element?(view, "#new-linked-agent")
  end

  test "New agent closes with the list when annex lets this machine in no more", c do
    shut = :counters.new(1, [])

    annex!([:work, :personal], fn conn ->
      if :counters.get(shut, 1) == 0,
        do: there(conn),
        else: conn |> Plug.Conn.put_status(403) |> Req.Test.json(%{"error" => "Not for you."})
    end)

    view = new_there(c.conn)
    fill(view, %{"name" => "Tide watcher"})
    :counters.add(shut, 1, 1)
    create(view)
    render_async(view, 5_000)
    render_async(view, 5_000)
    refute has_element?(view, "#new-linked-agent")
    refute has_element?(view, row(c.work.agent.slug))
    assert has_element?(view, "#linked-agents-annex-away", "Not for you.")
    refute has_element?(view, "#linked-agents-annex-new")
  end

  test "an Ontic that makes no agents from here says to update it", c do
    annex!([:work, :personal], fn conn ->
      if String.ends_with?(conn.request_path, "/new_agent"),
        do: Plug.Conn.send_resp(conn, 404, ""),
        else: there(conn)
    end)

    view = new_there(c.conn)
    assert has_element?(view, "#new-linked-agent-error", "annex runs an older Ontic")
    refute has_element?(view, "#new-linked-agent-form")
  end

  test "New thread on the page of an agent opens one with it there, as here", c do
    annex!()

    {:ok, %{agent: loose}} =
      Agents.create(:owner, %{
        slug: "tide-keeper",
        name: "Tide keeper",
        kind: :chat,
        instructions: "Keep the tide table.",
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :ask
      })

    {:ok, _} = Projects.update(:owner, c.work.project, %{lead_agent_id: c.work.agent.id})

    for {agent, project_id} <- [{loose, nil}, {c.work.agent, c.work.project.id}] do
      page = open(c.conn, "/instances/annex/agents/" <> agent.slug)
      page |> element("#linked-agent-new-thread") |> render_click()
      {path, _flash} = assert_redirect(page, 5_000)
      "/instances/annex/chat/" <> id = path
      assert %{agent_id: agent_id, project_id: ^project_id} = Threads.get(id)
      assert agent_id == agent.id
    end

    {:ok, _} = Agents.archive(:owner, loose)
    page = open(c.conn, "/instances/annex/agents/tide-keeper")
    refute has_element?(page, "#linked-agent-new-thread")
    assert Remote.start_agent_thread("annex", "tide-keeper") == {:error, :not_found}
    assert Remote.start_agent_thread("annex", "worker") == {:error, :not_found}
  end

  test "archived agents of annex show with those here", %{conn: conn, work: work} do
    annex!()
    {:ok, _} = Agents.archive(:owner, work.agent)
    list = open(conn, "/agents")
    refute has_element?(list, row(work.agent.slug))
    # One here and the same one over the link.
    assert has_element?(list, "#agents-show-archived", "2")
    list |> element("#agents-show-archived") |> render_click()
    assert has_element?(list, row(work.agent.slug), "Archived")

    page = open(conn, "/instances/annex/agents/" <> work.agent.slug)
    assert has_element?(page, "#linked-agent-archived")
    refute has_element?(page, "#linked-agent-chat")
  end

  for {only, other, login} <- [{:work, :personal, "home"}, {:personal, :work, "work"}] do
    test "a link for #{only} alone changes only its own agents, and restores what it sees", c do
      {seen, closed} = {c[unquote(only)], c[unquote(other)]}
      annex!([unquote(only)])
      # A thread of the other domain runs this one.
      {:ok, thread} = Threads.create(closed.project, %{title: "Borrowed"}, by: :owner)

      share = fn agent ->
        thread |> Ecto.Changeset.change(agent_id: agent.id) |> Repo.update!()
      end

      save = &Remote.save_agent("annex", &1, &2)
      read = &Remote.get_agent_edit("annex", &1)

      for slug <- [closed.agent.slug, "worker", "chief-of-staff", "plain", "no-such"] do
        assert read.(slug) == {:error, :not_found}
        assert save.(slug, %{"archive" => true}) == {:error, :not_found}
      end

      assert {:ok, %{"version" => 1}} = read.(seen.agent.slug)
      {:ok, _} = Agents.update(:owner, seen.agent, %{instructions: "Two."}, 1)

      assert {:ok, %{"saved" => 3}} =
               save.(seen.agent.slug, %{"restore" => 1, "version" => 2})

      assert {:error, {:refused, _words}} =
               save.(seen.agent.slug, %{"restore" => 9, "version" => 3})

      share.(seen.agent)
      assert read.(seen.agent.slug) == {:error, :not_found}
      page = open(c.conn, "/instances/annex/agents/" <> seen.agent.slug)
      assert has_element?(page, "#linked-agent-instructions")
      refute has_element?(page, "#linked-agent-edit")
      refute has_element?(page, "#restore-1")
      refute has_element?(page, "#linked-agent-rest", "update Ontic")
    end

    test "a link for #{only} alone makes an agent and a thread of its own domain only", c do
      {only, seen, closed} = {unquote(only), c[unquote(only)], c[unquote(other)]}
      annex!([only])
      assert {:ok, %{"projects" => projects, "logins" => logins}} = Remote.get_new_agent("annex")
      assert seen.project.id in Enum.map(projects, & &1["id"])
      refute closed.project.id in Enum.map(projects, & &1["id"])
      values = Enum.map(logins, & &1["value"])
      mine = "claude:" <> Agents.current_version(seen.agent).profile
      assert mine in values
      refute ("claude:" <> unquote(login)) in values

      body = %{
        "name" => "Tide watcher",
        "kind" => "chat",
        "project" => seen.project.id,
        "instructions" => "",
        "login" => mine,
        "model" => "opus",
        "effort" => "",
        "permission" => "ask"
      }

      make = &Remote.create_agent("annex", Map.merge(body, &1))
      assert {:error, {:refused, _words}} = make.(%{"project" => closed.project.id})
      assert {:error, {:refused, _words}} = make.(%{"login" => "claude:" <> unquote(login)})

      # A name that the other domain has reads as one of Ontic's own.
      assert {:error, {:refused, words}} = make.(%{"name" => closed.name <> " PM"})
      assert {:error, {:refused, ^words}} = make.(%{"name" => "Chief of staff"})
      assert words == "An agent on #{Instances.name()} cannot take that name. Pick another one."

      # A new project is of the link's domain, and a name the other domain has says nothing of it.
      new = &make.(%{"project" => "", "new_project" => %{"name" => &1, "domain" => &2}})
      other = unquote(other)
      assert {:error, {:refused, _words}} = new.("Tide desk", other)
      assert {:error, {:refused, words}} = new.(closed.name, only)
      assert {:error, {:refused, ^words}} = new.(seen.name, only)
      assert words == "A project on #{Instances.name()} cannot take that name. Pick another one."
      assert Projects.get_by_slug("tide-desk", as: :owner) == nil

      assert {:ok, %{"slug" => "tide-watcher"}} = make.(%{})
      assert {:ok, %{"slug" => "loose"}} = make.(%{"name" => "Loose", "project" => ""})
      assert {:ok, _page} = Remote.get_agent("annex", "loose")

      assert {:ok, _path} = Remote.start_agent_thread("annex", "loose")
      assert Remote.start_agent_thread("annex", closed.agent.slug) == {:error, :not_found}
      assert Remote.start_agent_thread("annex", "chief-of-staff") == {:error, :not_found}
    end

    @tag spec: "ontic.agents.linked_autonomy"
    test "a link for #{only} alone changes the autonomy and the switch of its own agents", c do
      seen = c[unquote(only)]
      annex!([unquote(only)])
      slug = seen.agent.slug
      # An older page here sends no Host, and a save leaves it.
      {:ok, _} = Agents.update(:owner, seen.agent, %{default_instance: "attic"}, 1)
      {:ok, edit} = Remote.get_agent_edit("annex", slug)
      refute Jason.encode!(edit) =~ "attic"

      body =
        edit
        |> Map.take(~w(instructions login model permission version))
        |> Map.put("effort", "")

      save = &Remote.save_agent("annex", slug, Map.merge(body, &1))
      assert {:error, {:refused, _words}} = save.(%{"autonomy" => %{"no_such" => true}})
      assert {:ok, %{"saved" => 3}} = save.(%{"autonomy" => %{"jira_comment" => true}})
      saved = Agents.current_version(Agents.get(slug))
      assert {saved.default_instance, saved.autonomy} == {"attic", %{"jira_comment" => true}}

      assert {:ok, %{"own_servers" => %{"pick" => true}}} =
               Remote.save_agent("annex", slug, %{"own_servers" => "on"})

      # The switch of an agent it may not change is not there.
      shut = c[unquote(other)].agent

      assert Remote.save_agent("annex", shut.slug, %{"own_servers" => "on"}) ==
               {:error, :not_found}

      assert %{pick: nil} = OwnServers.state([{:agent, shut.id}, :all])
    end

    @tag spec: "ontic.agents.linked_holds"
    test "a link for #{only} alone hears of no #{other} skill or server, and leaves it be", c do
      {only, seen, closed} = {unquote(only), c[unquote(only)], c[unquote(other)]}
      catalog!()
      annex!([only])

      {mine, hidden} =
        {%{work: "linear", personal: "journal"}, %{work: "lantern", personal: "garden"}}

      {own, away} = {mine[only], mine[unquote(other)]}
      slug = seen.agent.slug

      {:ok, _} =
        Agents.update(:owner, closed.agent, %{skills: ["diary"], mcpd_mounts: [away]}, 1)

      {:ok, _} = Agents.update(:owner, seen.agent, %{mcpd_mounts: [away, "slack"]}, 1)

      {:ok, edit} = Remote.get_agent_edit("annex", slug)
      {:ok, new} = Remote.get_new_agent("annex")

      for json <- [edit, new] do
        assert Enum.map(json["offers"]["skills"], & &1["name"]) == ["tides"]
        assert Enum.map(json["offers"]["mounts"], & &1["name"]) == ["slack", own]
        text = Jason.encode!(json)
        assert text =~ hidden[only]

        for name <- [
              away,
              hidden[unquote(other)],
              "diary",
              "claude-" <> unquote(login),
              "claude:" <> unquote(login),
              "secret-path"
            ],
            do: refute(text =~ name)
      end

      assert edit["mounts"] == ["slack"]

      body =
        edit
        |> Map.take(~w(instructions login model permission version tools tools_off skills mounts))
        |> Map.merge(%{"effort" => "", "builtin_tools" => true})

      save = &Remote.save_agent("annex", slug, Map.merge(body, &1))

      # A name of the other domain, also one the agent has, reads as one that is not there.
      for {key, what, closed, base} <- [
            {"mounts", "MCP server", away, []},
            {"skills", "skill", "diary", []},
            {"tools", "tool", "local.#{hidden[unquote(other)]}_find", ["ontology.*"]}
          ] do
        [one, none] =
          for name <- [closed, "nowhere"] do
            assert {:error, {:refused, words}} = save.(%{key => base ++ [name]})
            assert words == "Nothing saved. #{Instances.name()} offers no #{what} named #{name}."
            String.replace(words, name, "")
          end

        assert one == none
      end

      # The server that the link does not hear of stays, and nobody is told.
      assert {:ok, %{"saved" => 3, "mounts" => ["slack", ^own]} = json} =
               save.(%{"mounts" => ["slack", own]})

      refute Jason.encode!(json) =~ away
      assert Agents.current_version(Agents.get(slug)).mcpd_mounts == [away, "slack", own]
    end

    test "a link for #{only} alone hears of no #{other} agent, login or earlier project", c do
      {only, seen, closed} = {unquote(only), c[unquote(only)], c[unquote(other)]}
      annex!([only])
      login = unquote(login)

      # It was of the other domain first, then moved, and runs on the other one's login now.
      {:ok, %{agent: moved}} =
        Agents.create(:owner, %{
          slug: "harbor-pm",
          name: "Harbor PM",
          kind: :chat,
          project_id: closed.project.id,
          instructions: "Quote the old plan.",
          harness: :claude,
          model: "opus",
          profile: login,
          permission: :ask
        })

      {:ok, %{agent: moved}} =
        Agents.update(:owner, moved, %{project_id: seen.project.id, instructions: "Hello."}, 1)

      by = {:agent, closed.agent.id, ToolsHelpers.session!(closed.agent).id, 1}

      {:ok, %{agent: _moved}} =
        Agents.update(by, moved, %{instructions: "Hello again.", tools: ["local.notes"]}, 2)

      list = open(c.conn, "/agents")
      assert has_element?(list, row(seen.agent.slug))
      assert has_element?(list, row("harbor-pm"))
      there = list |> element("#linked-agents-annex") |> render()
      refute there =~ closed.name
      # Ontic's own agents have no domain.
      refute there =~ "linked-agent-annex--chief-of-staff"
      refute there =~ ~s(data-profile="#{login}")
      refute there =~ ~s(data-domain="#{closed.project.domain}")

      page = open(c.conn, "/instances/annex/agents/harbor-pm")
      assert has_element?(page, "#version-3-who", "An agent")
      assert has_element?(page, "#version-2")
      refute has_element?(page, "#version-1")
      refute has_element?(page, "#version-2-toggle")
      refute has_element?(page, "#versions-more")
      html = page |> element("#linked-agent-page") |> render()
      refute html =~ "Quote the old plan"
      refute html =~ closed.name
      refute html =~ "local.notes"
      refute has_element?(page, "#linked-agent-settings", "Login")

      page |> element("#version-3-toggle") |> render_click()
      render_async(page)
      assert has_element?(page, "#version-3-diff", "Hello again.")
      refute page |> element("#version-3-diff") |> render() =~ "local.notes"

      # What the page does not show is not answered either, and reads as what is not here.
      slug = closed.agent.slug

      for asked <- [
            Remote.get_agent("annex", "no-such"),
            Remote.get_agent("annex", slug),
            Remote.get_agent_versions("annex", slug, 9),
            Remote.get_agent_changes("annex", slug, 1),
            Remote.get_agent_changes("annex", "harbor-pm", 2)
          ],
          do: assert(asked == {:error, :not_found})

      assert {:ok, %{"versions" => []}} = Remote.get_agent_versions("annex", "harbor-pm", 2)

      for body <- [%{"restore" => 1}, %{"undo" => true}],
          do:
            assert(
              {:error, {:refused, _words}} =
                Remote.save_agent("annex", "harbor-pm", Map.put(body, "version", 3))
            )

      assert %{version: 3} = Agents.get("harbor-pm")

      gone = open(c.conn, "/instances/annex/agents/" <> closed.agent.slug)
      assert has_element?(gone, "#linked-agent-away", "annex has no agent #{closed.agent.slug}")
    end
  end

  test "a link for work alone hears of nothing from before a project or an agent became work",
       c do
    annex!([:work])
    %{agent: agent, project: project} = c.personal
    save = &Agents.update(:owner, Agents.get(&1), &2, Agents.get(&1).version)
    {:ok, _} = save.(agent.id, %{instructions: "Water the ferns."})
    assert Remote.get_agent("annex", agent.slug) == {:error, :not_found}

    # The project moves, and its agent stays in it.
    {:ok, _} = Projects.update(:owner, project, %{domain: :work})

    assert {:ok, %{"versions" => [%{"n" => 2, "changes" => false}]}} =
             Remote.get_agent("annex", agent.slug)

    assert Remote.get_agent_changes("annex", agent.slug, 2) == {:error, :not_found}

    {:ok, _} = save.(agent.id, %{instructions: "Count the crates."})
    {:ok, _} = save.(agent.id, %{instructions: "Count them twice."})
    assert {:ok, %{"versions" => versions}} = Remote.get_agent("annex", agent.slug)
    assert [%{"n" => 4, "changes" => true}, %{"n" => 3, "changes" => false}] = versions
    assert Remote.get_agent_changes("annex", agent.slug, 3) == {:error, :not_found}

    # Without a project the login says whose it is.
    {:ok, %{agent: free}} =
      Agents.create(:owner, %{
        slug: "free-agent",
        name: "Free agent",
        kind: :chat,
        instructions: "Plan the garden.",
        harness: :claude,
        model: "opus",
        profile: "home",
        permission: :ask
      })

    {:ok, _} = save.(free.id, %{profile: "work", instructions: "Plan the harbor."})

    assert {:ok, %{"versions" => [%{"n" => 2, "changes" => false}]}} =
             Remote.get_agent("annex", free.slug)
  end

  @triage %{
    "slug" => "triage-pm",
    "name" => "Triage PM",
    "kind" => "chat",
    "version" => 3,
    "instructions" => "Sort the mail."
  }

  test "an older Ontic and one that does not answer say so", %{conn: conn} do
    up = :counters.new(1, [])

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      case :counters.get(up, 1) do
        0 -> Plug.Conn.send_resp(conn, 404, "")
        1 -> Plug.Conn.send_resp(conn, 503, "")
        2 -> Req.Test.json(conn, @triage)
      end
    end)

    older = "annex runs an older Ontic, so its agents are not shown. Update it there."
    list = open(conn, "/agents")
    assert has_element?(list, "#agent-row-triage-pm")
    assert has_element?(list, "#linked-agents-annex-away", older)
    refute has_element?(list, "#linked-agents-annex-retry")
    page = open(conn, "/instances/annex/agents/triage-pm")
    assert has_element?(page, "#linked-agent-away", "annex runs an older Ontic")

    :counters.add(up, 1, 1)
    list = open(conn, "/agents")
    assert has_element?(list, "#linked-agents-annex-away", "annex did not answer")
    assert has_element?(list, "#linked-agents-annex-retry")
    page = open(conn, "/instances/annex/agents/triage-pm")
    assert has_element?(page, "#linked-agent-away", "annex did not answer")

    # What a machine leaves out is left out here.
    :counters.add(up, 1, 1)
    page |> element("#linked-agent-retry") |> render_click()
    render_async(page)
    assert has_element?(page, "#linked-agent-instructions", "Sort the mail.")
    refute has_element?(page, "#linked-agent-away")
    refute has_element?(page, "#linked-agent-tools dt")
    refute has_element?(page, "#linked-agent-edit")

    assert has_element?(
             page,
             "#linked-agent-rest",
             "To change it from here, update Ontic on annex."
           )
  end
end
