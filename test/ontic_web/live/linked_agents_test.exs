defmodule OnticWeb.LinkedAgentsTest do
  # The agents of the machine annex on /agents, and the page of one. annex is this machine behind
  # its own peer routes, so both ends run.
  use OnticWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Ontic.Fleet.Remote
  alias Ontic.{Agents, Domains, FleetStub, Instances, Projects, Repo, Threads, ToolsHelpers}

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
