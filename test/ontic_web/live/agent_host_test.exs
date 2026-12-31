defmodule OnticWeb.AgentHostTest do
  # An agent with a Host starts its new chats there. annex is this machine behind its own peer
  # routes, so both ends run, and the agent there is the one here.
  use OnticWeb.ConnCase, async: true, group: :logins

  import Phoenix.LiveViewTest

  alias Ontic.{Agents, Domains, FleetStub, Instances, Projects, Threads, ToolsHelpers}
  alias Ontic.Agents.Agent
  alias Ontic.Fleet.Store
  alias Ontic.Threads.Host

  @moduletag :web_pages
  @moduletag spec: "ontic.agents.host"

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    ToolsHelpers.clean_secrets(%{})
    ToolsHelpers.seed!()
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "work"}, :work)
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "home"}, :personal)
    {:ok, keeper: agent!("tide-keeper", %{})}
  end

  defp agent!(slug, fields) do
    {:ok, %{agent: agent}} =
      Agents.create(
        :owner,
        Map.merge(
          %{
            slug: slug,
            name: slug |> String.replace("-", " ") |> String.capitalize(),
            kind: :chat,
            instructions: "Keep the tide table.",
            harness: :claude,
            model: "opus",
            profile: "work",
            permission: :ask,
            default_instance: "annex"
          },
          fields
        )
      )

    agent
  end

  defp annex!(answer \\ &there/1, leads \\ []) do
    FleetStub.online!("annex", %{"leads" => leads}, answer)
    entry = %{name: "homebox", ssh_target: "me@homebox", allowed_domains: [:work]}
    File.write!(Instances.peers_path(), Jason.encode!([entry]))
    File.chmod!(Instances.peers_path(), 0o600)
    FleetStub.write_key!("homebox", "key-for-annex")
  end

  defp there(conn) do
    conn
    |> Plug.Conn.put_req_header("x-ontic-peer", "homebox")
    |> OnticWeb.AgentEndpoint.call(OnticWeb.AgentEndpoint.init([]))
  end

  defp new_thread(conn, params) do
    {:ok, page, _html} = live(conn, "/agents")
    clicked = render_hook(page, "start_new_thread", params)

    case clicked do
      {:error, {:live_redirect, %{to: path}}} -> {path, %{}}
      _asked -> assert_redirect(page, 6_000)
    end
  end

  # A new project's thread there needs the project in what annex tells of itself.
  defp project!(name) do
    slug = String.downcase(name)
    {:ok, project} = Projects.create(:owner, %{name: name, slug: slug, domain: :work})
    lead = agent!(slug <> "-pm", %{project_id: project.id})
    {:ok, project} = Projects.update(:owner, project, %{lead_agent_id: lead.id})
    {project, lead}
  end

  defp entry(project),
    do: %{
      "slug" => project.slug,
      "name" => project.name,
      "domain" => "work",
      "repo" => nil,
      "no_repo" => true,
      "lead" => nil
    }

  test "New thread starts there, and a pick of this machine wins", c do
    {project, lead} = project!("Oakfield")
    annex!(&there/1, [entry(project)])

    for {params, agent} <- [
          {%{"agent" => "tide-keeper"}, c.keeper},
          {%{"project_id" => project.id}, lead},
          # A PM opens one in its project, as on its page there.
          {%{"agent" => lead.slug}, lead}
        ] do
      assert {"/instances/annex/chat/" <> id, _flash} = new_thread(c.conn, params)
      assert Threads.get(id).agent_id == agent.id
      assert Threads.get(id).project_id == agent.project_id

      assert {"/chat/" <> id, _flash} = new_thread(c.conn, Map.put(params, "local", "true"))
      assert Threads.get(id).agent_id == agent.id
    end
  end

  test "a Host that cannot take it starts the chat here and says why", c do
    ask = fn agent ->
      {"/chat/" <> id, flash} = new_thread(c.conn, %{"agent" => agent.slug})
      assert Threads.get(id).agent_id == agent.id
      assert "Started on this machine. " <> why = flash["info"]
      why
    end

    assert ask.(c.keeper) == "annex is not linked to this machine."
    annex!()
    home = agent!("garden-keeper", %{profile: "home"})
    assert ask.(home) == "This machine shares no personal agents with annex."
    {project, lead} = project!("Oakfield")
    assert ask.(lead) == "annex does not have Oakfield."
    assert Threads.lead_project_id(lead.id) == project.id

    # A PM whose host the owner picked to be this machine stays, and nothing went wrong.
    pin = %{"number" => 1, "machine" => Instances.name(), "at" => "2026-12-20T10:00:00Z"}
    {:ok, _} = Projects.LeadPin.learn(project, pin, Instances.name())
    assert Host.find(lead, nil) == {:here, nil}

    Store.update("annex", &%{&1 | status: :offline})
    assert ask.(c.keeper) =~ "annex"
    Store.update("annex", &%{&1 | enabled: false})
    assert ask.(c.keeper) == "The link to annex is switched off here."
  end

  test "only the same agent there counts: its domain, its project and not archived", c do
    row = %{
      "slug" => "tide-keeper",
      "name" => "Tide keeper",
      "kind" => "chat",
      "archived" => false,
      "project" => nil,
      "runs" => %{"domain" => "work"}
    }

    rows = :ets.new(:rows, [:public])

    annex!(fn conn ->
      [{:row, row}] = :ets.lookup(rows, :row)
      Req.Test.json(conn, %{"agents" => [row]})
    end)

    find = fn row ->
      :ets.insert(rows, {:row, row})
      Host.find(c.keeper, nil)
    end

    assert find.(row) == {:there, "annex", {:agent, "tide-keeper"}}

    for other <- [
          %{"slug" => "tide-watcher"},
          %{"kind" => "worker_template"},
          %{"archived" => true},
          %{"runs" => %{"domain" => "personal"}},
          %{"project" => %{"slug" => "oakfield", "name" => "Oakfield", "domain" => "work"}}
        ] do
      assert find.(Map.merge(row, other)) == {:here, "annex has no agent like Tide keeper."}
    end
  end

  test "New thread waits a short time only", c do
    # annex takes the question and never answers it.
    annex!(fn _conn ->
      receive do
        :never -> :ok
      end
    end)

    assert Host.start(c.keeper, nil, 50) == {:here, "annex did not answer in time."}
  end

  test "the agent's page says what the pick does", c do
    annex!()
    says = "#agent-host-says-words"
    {:ok, page, _html} = live(c.conn, "/agents/tide-keeper")
    for _ <- 1..3, do: render_async(page, 5_000)
    assert has_element?(page, says, "New chats start on annex.")
    assert has_element?(page, says, "the instructions and login it has on annex.")
    assert has_element?(page, says, "Its routines and timers stay on this machine.")

    pick = &(page |> element("#host-affinity-form") |> render_change(%{"default_instance" => &1}))
    pick.("")
    refute has_element?(page, says)
    pick.("attic")
    render_async(page, 5_000)

    assert has_element?(
             page,
             says,
             "New chats start on this machine for now. attic is not linked"
           )

    assert %Agent{version: 3} = Agents.get("tide-keeper")
  end

  @tag spec: "ontic.workers.host"
  test "the Worker template's page says it of workers", c do
    annex!()
    worker = Agents.get("worker")
    {:ok, _} = Agents.update(:owner, worker, %{default_instance: "annex"}, worker.version)

    says = fn ->
      {:ok, page, _html} = live(c.conn, "/agents/worker")
      for _ <- 1..3, do: render_async(page, 5_000)
      page |> element("#agent-host-says-words") |> render()
    end

    assert says.() =~ "New workers start on this machine for now. annex runs an older Ontic."
    known = %{"start_host" => true, "page_places" => true}
    Store.update("annex", &%{&1 | snapshot: Map.put(&1.snapshot, "capabilities", known)})
    assert says.() =~ "New workers start on annex when it has the repository and room."
  end
end
