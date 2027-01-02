defmodule OnticWeb.ProjectLiveTest do
  # The project pages through OnticWeb.ProjectLive.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{Agents, Archive, Domains, Handover, Ontology, Paths, Pending, Projects, Repo}
  alias Ontic.Ledger.Change
  alias Ontic.Ontology.{Fact, Node, Source}
  alias Ontic.Sessions.Session
  alias OnticWeb.{FactComponents, Nav, ProjectComponents, ProjectLive}
  alias OnticWeb.ProjectLive.{Facts, Form}

  setup :register_and_log_in_owner

  setup do
    root = Ontic.TestTmp.dir!("project-live-paths")

    Ontic.TestEnv.put(Ontic.Paths,
      lib: Path.join(root, "lib"),
      state: Path.join(root, "state"),
      config: Path.join(root, "config"),
      logs: Path.join(root, "logs"),
      downloads: Path.join(root, "downloads"),
      vault: Path.join(root, "vault")
    )

    :ok
  end

  @tag spec: "ontic.web.project.req.lead_place"
  test "the page offers the chat of the lead a linked machine has for the project", %{conn: conn} do
    u = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(:owner, %{name: "Led #{u}", domain: :work, repo_key: "owner/led-#{u}"})

    {:ok, _lead} = Projects.Lead.ensure(:owner, project)
    {:ok, view, _} = live(conn, ~p"/projects/#{project.slug}")
    render_async(view)
    refute has_element?(view, "#lead-place")

    # That machine's lead opens here, whatever the project is called there. An older Ontic
    # still sends which machine leads.
    Ontic.FleetStub.use_stub!()
    agent = &Map.merge(%{"presence" => "idle", "open" => true, "repo" => project.repo_key}, &1)

    snapshot =
      Map.merge(Ontic.FleetStub.snapshot(), %{
        "waiting" => [%{"id" => "h1", "kind" => "ask", "group" => "allow", "thread" => "t1"}],
        "agents" => [
          agent.(%{"key" => "chat:1", "slug" => "tree-pm", "name" => "Tree PM", "leads" => true}),
          agent.(%{"key" => "thread:t1", "slug" => "t1", "name" => "Water the tree"}),
          agent.(%{"key" => "thread:t2", "slug" => "t2", "name" => "Not ours", "repo" => "o/x"})
        ]
      })

    Ontic.FleetStub.peer!("cedar", %{status: :online, snapshot: snapshot})
    send(view.pid, :fleet_refreshed)

    assert has_element?(view, "#lead-place", "cedar")
    assert has_element?(view, "#lead-place a[href='/instances/cedar/chat/tree-pm']", "Open chat")
    assert has_element?(view, "#lead-row-cedar--tree-pm", "Tree PM")
    assert has_element?(view, "#lead-row-cedar--tree-pm", "Idle")
    # It does not say what the project is called there, so no thread starts there from here.
    refute has_element?(view, "#lead-new-thread-cedar--tree-pm")
    assert has_element?(view, "#chat-lead", "Led #{u} PM")
    assert has_element?(view, "#project-thread-cedar--t1", "Waiting on you")
    assert has_element?(view, "#project-thread-cedar--t1", "cedar")
    refute has_element?(view, "#project-threads", "Not ours")
    refute has_element?(view, "#project-threads", "Tree PM")
    assert has_element?(view, "#new-thread")
  end

  @tag spec: "ontic.web.project.req.linked_work"
  test "the Work tab has the workers and pull requests a linked machine runs for the project",
       %{conn: conn} do
    u = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(:owner, %{name: "Orchard #{u}", domain: :work, repo_key: "owner/tree-#{u}"})

    path = ~p"/projects/#{project.slug}?tab=work"
    {:ok, view, _} = live(conn, path)
    render_async(view)
    assert has_element?(view, "#project-workers-empty")
    refute has_element?(view, "#project-work-not-listed")

    worker = &%{"ref" => &1, "title" => &2, "state" => &3, "project" => &4, "domain" => "work"}

    pr =
      &%{
        "id" => &1,
        "repo_slug" => &2,
        "pr_number" => 7,
        "domain" => "work",
        "project" => &3,
        "status" => &4,
        "target_kind" => "agent",
        "target_ref" => "tree-pm"
      }

    # The project has another slug there.
    entry = %{
      "slug" => "trees",
      "name" => "Trees",
      "domain" => "work",
      "repo" => project.repo_key,
      "lead" => nil
    }

    snapshot = %{
      "leads" => [entry],
      "workers" => [
        worker.("tr-1", "Prune the oak", "running", "trees"),
        worker.("tr-2", "Done already", "merged", "trees"),
        worker.("tr-3", "Not ours", "running", project.slug)
      ],
      "pr_watches" => [
        pr.("pw-1", "owner/other", "trees", "active"),
        pr.("pw-2", project.repo_key, nil, "active"),
        pr.("pw-3", "owner/ended", "trees", "merged"),
        pr.("pw-4", "owner/far", "else", "active")
      ]
    }

    test = self()
    Ontic.FleetStub.use_stub!()

    Ontic.FleetStub.online!("cedar", snapshot, fn conn ->
      send(test, {:posted, conn.request_path})
      Req.Test.json(conn, %{"status" => "stopping"})
    end)

    {:ok, view, _} = live(conn, path)
    render_async(view)
    work = view |> element("#project-work") |> render()
    assert work =~ "1 active worker ·" and work =~ "2 pull requests"
    refute has_element?(view, "#project-workers-empty")
    assert has_element?(view, "#worker-cedar--tr-1[data-instance=cedar]", "Prune the oak")
    refute work =~ "Done already" or work =~ "Not ours"
    assert has_element?(view, "#proj-pr-cedar--pw-1 [data-instance=cedar]", "cedar")
    assert has_element?(view, "#proj-pr-cedar--pw-2")
    refute work =~ "owner/ended" or work =~ "owner/far"

    assert has_element?(
             view,
             "#project-work-not-listed",
             "Timers, routines and commitments on cedar are not listed here."
           )

    view
    |> element("#worker-cedar--tr-1 [phx-click=remote_stop]")
    |> render_click()

    assert_receive {:posted, "/peer/v1/operator/workers/stop"}

    # /prs has the buttons for a watch there.
    render_click(view, "open_pr_details", %{"id" => "cedar--pw-1"})
    assert_redirect(view, "/prs?item=cedar--pw-1")
  end

  @tag spec: ["ontic.agents.lead_chat", "ontic.web.project.req.lead_place"]
  test "the page offers the thread that leads, or says which to pick", %{conn: conn} do
    plain = Agents.get("plain")
    {:ok, project} = Projects.create(:owner, %{name: "By hand", domain: :work})
    {:ok, _} = Projects.update(:owner, project, %{lead_agent_id: plain.id})
    project = Projects.get(project.id, as: :owner)
    {:ok, thread} = Ontic.Threads.create(project, %{title: "Hand lead"})

    {:ok, view, _} = live(conn, ~p"/projects/#{project.slug}")
    render_async(view)
    refute has_element?(view, "#chat-lead")
    assert has_element?(view, "#lead-pick", "Make this thread the PM")
    assert has_element?(view, "#project-thread-#{thread.id}")

    {:ok, chat, _} = live(conn, ~p"/chat/#{thread.id}")
    chat |> element("#thread-lead") |> render_click()
    render_async(chat)
    refute has_element?(chat, "#thread-lead")

    {:ok, view, _} = live(conn, ~p"/projects/#{project.slug}")
    render_async(view)
    assert has_element?(view, "#chat-lead[href='/chat/#{thread.id}']", "Chat with Hand lead")
    refute has_element?(view, "#lead-pick")
    refute has_element?(view, "#project-thread-#{thread.id}")
  end

  @tag spec: "ontic.web.project.req.lead_pick"
  test "Make host moves the PM to a linked machine, and brings it back",
       %{conn: conn} do
    project = place_project!()
    {:ok, _pm} = Projects.Lead.ensure(:owner, project)
    linked!("cedar", leading(project, %{"lead_pin" => nil}))
    Ontic.FleetStub.write_key!("cedar", "a-key-for-tests")
    {:ok, view, _} = live(conn, ~p"/projects/#{project.slug}")
    assert has_element?(view, "#lead-pin", "Each machine keeps its own PM until you pick one.")
    assert has_element?(view, "#take-lead:not([disabled])", "Make host")

    view |> element("#make-lead-cedar--tree-pm", "Make host") |> render_click()
    assert_receive {:asked, peer, "POST", %{"take" => true, "slug" => slug}}
    assert slug == project.slug
    assert has_element?(view, "#make-lead-cedar--tree-pm[disabled]")
    assert has_element?(view, "#take-lead[disabled]")
    render_click(view, "make-lead", %{"instance" => "cedar"})
    render_click(view, "make-lead", %{"instance" => "elsewhere"})
    render_click(view, "take-lead", %{})
    refute_receive {:asked, _, _, _}, 50
    send(peer, :time_out)
    assert render_async(view) =~ "cedar did not answer in time. It may have worked."

    view |> element("#make-lead-cedar--tree-pm:not([disabled])") |> render_click()
    assert_receive {:asked, peer, "POST", %{"take" => true}}
    send(peer, {:answer, %{pin: pin(1, "cedar")}})
    render_async(view)
    assert has_element?(view, "#lead-pin", "on cedar since")
    refute has_element?(view, "#make-lead-cedar--tree-pm")

    # Its number goes over the one of cedar, and cedar hears of it at once.
    view |> element("#take-lead") |> render_click()
    assert has_element?(view, "#lead-pin", "n this machine since")
    refute has_element?(view, "#take-lead")
    assert has_element?(view, "#chat-lead")
    assert_receive {:asked, peer, "POST", %{"pin" => %{"number" => 2, "machine" => here}} = told}
    refute told["take"]
    assert here == Ontic.Instances.name()
    send(peer, {:answer, %{pin: pin(2, here)}})
    render_async(view)
    assert has_element?(view, "#make-lead-cedar--tree-pm:not([disabled])")
  end

  @tag spec: "ontic.web.project.req.lead_pick"
  test "a project without a lead here opens the chat on the machine that leads, or takes the lead",
       %{conn: conn} do
    u = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(:owner, %{name: "There #{u}", domain: :work, repo_key: "owner/there-#{u}"})

    Ontic.FleetStub.use_stub!()
    Ontic.FleetStub.write_key!("cedar", "a-key-for-tests")
    {:ok, project} = Projects.LeadPin.learn(project, pin(1, "cedar"), "cedar")

    # cedar holds the link open from its side, and this machine never opens it.
    :ok = Ontic.Fleet.Line.open("cedar", [])
    cedar = %{status: :offline, last_seen_at: ~U[2025-02-03 10:00:00Z]}
    Ontic.FleetStub.peer!("cedar", Map.merge(cedar, %{enabled: false, they_connect: true}))
    {:ok, view, _} = live(conn, ~p"/projects/#{project.slug}")
    render_async(view)
    assert has_element?(view, "#lead-pin", "On cedar since")
    refute has_element?(view, "#lead-notice")
    refute has_element?(view, "#start-pm-form")
    refute has_element?(view, "#chat-lead-there")
    assert render_click(view, "start-pm", %{}) =~ "runs on cedar."
    assert Projects.get(project.id, as: :owner).lead_agent_id == nil

    :ok = Ontic.Fleet.Line.close("cedar")
    send(view.pid, :fleet_refreshed)
    assert has_element?(view, "#lead-notice", "cedar has been out of reach since Feb 3 2025")

    fields = %{"lead_pin" => pin(1, "cedar"), "no_repo" => false, "repo" => project.repo_key}
    snapshot = leading(project, fields)
    Ontic.FleetStub.peer!("cedar", %{status: :online, snapshot: snapshot})
    send(view.pid, :fleet_refreshed)
    path = "/instances/cedar/chat/tree-pm"
    assert has_element?(view, "#chat-lead-there[href='#{path}']", "Chat with Tree PM on cedar")
    refute has_element?(view, "#lead-place a[href='#{path}']")

    view |> element("#take-lead") |> render_click()
    assert has_element?(view, "#chat-lead", "There #{u} PM")
    refute has_element?(view, "#chat-lead-there")
  end

  @tag spec: "ontic.agents.lead_chat"
  test "a PM goes by the title of its leading thread on every page", %{conn: conn} do
    project = place_project!()
    {:ok, _pm} = Projects.Lead.ensure(:owner, project)
    project = Projects.get(project.id, as: :owner)
    {:ok, lead} = Ontic.Threads.create(project, %{title: "Orchard lead"})
    {:ok, other} = Ontic.Threads.create(project, %{title: "Water the tree"})

    {:ok, index, _} = live(conn, ~p"/projects")
    assert has_element?(index, "#project-row-#{project.slug}", "PM: #{project.name} PM.")
    :ok = Projects.Lead.lead_with(lead)

    {:ok, index, _} = live(conn, ~p"/projects")
    assert has_element?(index, "#project-row-#{project.slug}", "PM: Orchard lead.")
    {:ok, page, _} = live(conn, ~p"/projects/#{project.slug}")
    render_async(page)
    assert has_element?(page, "#chat-lead", "Chat with Orchard lead")
    assert has_element?(page, "#overview-empty", "ask Orchard lead to add")
    {:ok, form, _} = live(conn, ~p"/projects/#{project.slug}/edit")
    assert has_element?(form, "#project-lead-button", "Orchard lead")

    {:ok, chat, _} = live(conn, ~p"/chat/#{lead.id}")
    assert has_element?(chat, "[placeholder='Message Orchard lead']")
    refute has_element?(chat, "#thread-agent")
    settings = "Open #{project.name} PM's settings"
    assert has_element?(chat, "#thread-definition[aria-label=\"#{settings}\"][title]")
    assert OnticWeb.ThreadLive.Thread.load(lead.id).name == "Orchard lead"
    # Another thread of the PM is no lead, so the PM speaks in it by its own name.
    assert OnticWeb.ThreadLive.Thread.load(other.id).name == project.name <> " PM"
  end

  @tag spec: "ontic.web.project.req.lead_pick"
  test "while another machine leads, nothing opens or asks the lead that stands down here",
       %{conn: conn} do
    u = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(:owner, %{name: "Old #{u}", domain: :work, repo_key: "owner/old-#{u}"})

    {:ok, _pm} = Projects.Lead.ensure(:owner, project)
    project = Projects.get(project.id, as: :owner)
    {:ok, old} = Ontic.Threads.create(project, %{title: "Old lead"})
    :ok = Projects.Lead.lead_with(old)
    project = Projects.get(project.id, as: :owner)
    page = ~p"/projects/#{project.slug}"
    {:ok, view, _} = live(conn, page)
    render_async(view)
    assert has_element?(view, "#chat-lead[href='/chat/#{old.id}']", "Chat with Old lead")
    refute has_element?(view, "#project-thread-#{old.id}")

    Ontic.FleetStub.use_stub!()
    Ontic.FleetStub.write_key!("cedar", "a-key-for-tests")
    fields = %{"lead_pin" => pin(1, "cedar"), "no_repo" => false, "repo" => project.repo_key}
    snapshot = leading(project, fields)
    Ontic.FleetStub.peer!("cedar", %{status: :online, snapshot: snapshot})
    {:ok, project} = Projects.LeadPin.learn(project, pin(1, "cedar"), "cedar")
    there = "/instances/cedar/chat/tree-pm"

    {:ok, view, _} = live(conn, page)
    render_async(view)
    assert has_element?(view, "#chat-lead-there[href='#{there}']", "Chat with Tree PM on cedar")
    refute has_element?(view, "#chat-lead")
    refute has_element?(view, "#lead-pick")
    assert has_element?(view, "#project-thread-#{old.id}", "Old lead")
    render_click(view, "start-pm", %{})
    assert_redirect(view, there)

    {:ok, index, _} = live(conn, ~p"/projects")
    assert has_element?(index, "#project-row-#{project.slug}", "PM on cedar.")
    render_click(index, "chat-repo", %{"key" => project.repo_key})
    assert_redirect(index, there)

    {:ok, view, _} = live(conn, page <> "?tab=backfill")
    render_async(view)
    # What is asked goes to the PM there (OnticWeb.ProjectAskThereTest).
    assert has_element?(view, "#bf-ask-pm[aria-label='Ask PM for sources, Tree PM']")

    # Out of reach there is no main button, and the row still opens what cedar last said.
    Ontic.FleetStub.peer!("cedar", %{status: :offline, snapshot: snapshot})
    {:ok, view, _} = live(conn, page)
    render_async(view)
    refute has_element?(view, "#chat-lead")
    refute has_element?(view, "#chat-lead-there")
    assert has_element?(view, "#lead-chat-cedar--tree-pm[href='#{there}']")

    # Both were made the lead while apart: the lead here stays the one to open.
    {:ok, project} = Projects.LeadPin.take(project)
    {:ok, _project} = Projects.LeadPin.learn(project, pin(2, "cedar"), "cedar")
    {:ok, view, _} = live(conn, page)
    render_async(view)
    assert has_element?(view, "#chat-lead[href='/chat/#{old.id}']")
    refute has_element?(view, "#chat-lead-there")
  end

  @tag spec: "ontic.web.project.req.lead_pick"
  test "a host this machine cannot open, though it still reaches this one, can be taken over",
       %{conn: conn} do
    project = place_project!()
    Ontic.FleetStub.use_stub!()
    Ontic.FleetStub.write_key!("cedar", "a-key-for-tests")
    snapshot = leading(project, %{"lead_pin" => pin(3, "cedar")})
    {:ok, _project} = Projects.LeadPin.learn(project, pin(3, "cedar"), "cedar")
    :ok = Ontic.Fleet.Line.open("cedar", [])
    Ontic.FleetStub.peer!("cedar", %{status: :offline, snapshot: snapshot})

    {:ok, view, _} = live(conn, ~p"/projects/#{project.slug}")
    assert has_element?(view, "#lead-pin", "Offline · on cedar since")

    assert has_element?(
             view,
             "#lead-notice",
             "This machine cannot open cedar, but cedar still reaches it. This machine can take over."
           )

    view |> element("#notice-host-here", "Make this machine host") |> render_click()
    assert has_element?(view, "#lead-pin", "n this machine since")
    refute has_element?(view, "#lead-notice")
  end

  @tag spec: "ontic.web.project.req.lead_pick"
  test "the lead out of reach, a tie and an older Ontic each say so", %{conn: conn} do
    project = place_project!()
    Ontic.FleetStub.use_stub!()
    Ontic.FleetStub.write_key!("cedar", "a-key-for-tests")
    snapshot = leading(project, %{"lead_pin" => pin(3, "cedar")})
    {:ok, project} = Projects.LeadPin.learn(project, pin(3, "cedar"), "cedar")

    Ontic.FleetStub.peer!("cedar", %{
      status: :offline,
      snapshot: snapshot,
      last_seen_at: ~U[2025-02-03 10:00:00Z]
    })

    {:ok, view, _} = live(conn, ~p"/projects/#{project.slug}")
    assert has_element?(view, "#lead-pin", "Offline · on cedar since")
    assert has_element?(view, "#lead-notice", "cedar has been out of reach since Feb 3 2025")
    assert has_element?(view, "#notice-host-here", "Make this machine host")
    assert has_element?(view, "#take-lead:not([disabled])")

    # Both were made the lead while apart.
    {:ok, project} = Projects.LeadPin.take(project)
    {:ok, project} = Projects.LeadPin.learn(project, pin(4, "cedar"), "cedar")
    {:ok, view, _} = live(conn, ~p"/projects/#{project.slug}")

    assert has_element?(
             view,
             "#lead-notice",
             "This machine and cedar were both picked to run the PM"
           )

    assert has_element?(view, "#notice-host-here", "Use this machine")
    refute has_element?(view, "#notice-host-cedar--tree-pm")
    assert has_element?(view, "#take-lead:not([disabled])")
    assert has_element?(view, "#lead-chat-cedar--tree-pm")
    refute has_element?(view, "#lead-new-thread-cedar--tree-pm")
    refute has_element?(view, "#make-lead-cedar--tree-pm")
    render_click(view, "make-lead", %{"instance" => "cedar"})
    assert has_element?(view, "#take-lead:not([disabled])")

    Ontic.FleetStub.peer!("cedar", %{status: :online, snapshot: snapshot})
    send(view.pid, :fleet_refreshed)
    assert has_element?(view, "#make-lead-cedar--tree-pm:not([disabled])")

    other = place_project!()
    Ontic.FleetStub.peer!("cedar", %{status: :online, snapshot: leading(other, %{})})
    {:ok, view, _} = live(conn, ~p"/projects/#{other.slug}")
    assert has_element?(view, "#lead-older-cedar--tree-pm", "cedar has an older Ontic.")
    assert has_element?(view, "#lead-pin", "n cedar")
    refute has_element?(view, "#make-lead-cedar--tree-pm")
  end

  @tag spec: "ontic.web.project.req.machine_strip"
  test "New thread starts on the machine with the PM, and its arrow lists the others",
       %{conn: conn} do
    project = place_project!()
    {:ok, pm} = Projects.Lead.ensure(:owner, project)
    page = ~p"/projects/#{project.slug}"
    here = Ontic.Instances.name()

    {:ok, view, _} = live(conn, page)
    assert has_element?(view, "#new-thread", "New thread")
    refute has_element?(view, "#new-thread", here)

    snapshot = leading(project, %{"lead_pin" => nil})
    linked!("cedar", snapshot)
    Ontic.FleetStub.write_key!("cedar", "a-key-for-tests")
    {:ok, view, _} = live(conn, page)
    assert has_element?(view, "#new-thread", here)
    assert has_element?(view, "#new-thread-on-menu #new-thread-on-cedar--tree-pm", "cedar")

    # The Host saved for the PM comes first while nobody picked another one, and only there.
    host = fn name ->
      pm = Agents.get(pm.slug)
      {:ok, _} = Agents.update(:owner, pm, %{default_instance: name}, pm.version)
      {:ok, view, _} = live(conn, page)
      view
    end

    view = host.("cedar")
    assert has_element?(view, "#new-thread", "cedar")
    assert has_element?(view, "#new-thread-on-menu #new-thread-on-here", here)
    assert has_element?(host.("attic"), "#new-thread", here)
    host.("cedar")

    {:ok, project} = Projects.LeadPin.learn(project, pin(1, here), here)
    {:ok, view, _} = live(conn, page)
    assert has_element?(view, "#new-thread", here)
    host.(nil)

    {:ok, _project} = Projects.LeadPin.learn(project, pin(2, "cedar"), "cedar")
    {:ok, view, _} = live(conn, page)
    assert has_element?(view, "#new-thread-on-menu #new-thread-on-here", here)
    view |> element("#new-thread", "cedar") |> render_click()
    assert_receive {:asked, peer, "POST", %{"project" => slug}}
    assert slug == project.slug
    assert has_element?(view, "#new-thread[disabled]")
    send(peer, :time_out)
    assert render_async(view) =~ "cedar did not answer in time."

    # Out of reach, the first half starts nothing. The list opens and says why.
    Ontic.FleetStub.peer!("cedar", %{status: :offline, snapshot: snapshot})
    send(view.pid, :fleet_refreshed)
    refute has_element?(view, "#new-thread")
    assert has_element?(view, "#new-thread-on-button", "New thread")
    assert has_element?(view, "#new-thread-on-menu", "cedar is out of reach. Start it on another")
    view |> element("#new-thread-on-here") |> render_click()
    assert {"/chat/" <> id, _flash} = assert_redirect(view)
    assert Ontic.Threads.get(id).project_id == project.id
  end

  @tag spec: "ontic.web.project.req.machine_strip"
  test "New thread takes the PM's login at once, and lists the logins when there are more",
       %{conn: conn} do
    project = place_project!()
    {:ok, pm} = Projects.Lead.ensure(:owner, project)
    %{harness: harness, profile: profile} = Agents.current_version(pm)
    page = ~p"/projects/#{project.slug}"

    {:ok, view, _} = live(conn, page)
    assert has_element?(view, "#new-thread-on-menu #new-thread-codex-work")
    # The phone's bar has no plus of its own beside a button with a choice.
    refute has_element?(view, "#new-thread-bar")
    view |> element("#new-thread") |> render_click()
    assert {"/chat/" <> id, _flash} = assert_redirect(view)
    assert %{harness: ^harness, profile: ^profile} = Ontic.Threads.get(id)

    # One login of the project's domain leaves nothing to choose.
    Ontic.TestEnv.put(Ontic.Instances.Config, enabled_harnesses: [:claude])
    {:ok, _} = Domains.set_profile_disabled(:owner, {:claude, "k3"}, true)
    {:ok, view, _} = live(conn, page)
    refute has_element?(view, "#new-thread-on")
    view |> element("#new-thread-bar") |> render_click()
    assert {"/chat/" <> _id, _flash} = assert_redirect(view)
  end

  @tag spec: "ontic.web.project.req.machine_strip"
  test "a double click on New thread makes one thread", %{conn: conn} do
    project = place_project!()
    {:ok, _pm} = Projects.Lead.ensure(:owner, project)
    {:ok, view, _} = live(conn, ~p"/projects/#{project.slug}")
    socket = :sys.get_state(view.pid).socket

    # Both clicks reach the page before the browser leaves it.
    assert {:noreply, socket} = ProjectLive.handle_event("new_thread", %{}, socket)
    assert {:live, :redirect, %{to: "/chat/" <> _id}} = socket.redirected
    assert {:noreply, ^socket} = ProjectLive.handle_event("new_thread", %{}, socket)
    assert [_one] = Ontic.Threads.list_for_project(project)
  end

  @tag spec: "ontic.web.project.req.machine_strip"
  test "the strip holds every machine by name, with this one last", %{conn: conn} do
    project = place_project!()
    {:ok, _pm} = Projects.Lead.ensure(:owner, project)
    Ontic.FleetStub.use_stub!()
    page = ~p"/projects/#{project.slug}"
    {:ok, view, _} = live(conn, page)
    refute has_element?(view, "#lead-place")
    assert has_element?(view, "#lead-pin", "n this machine")

    for name <- ~w(maple cedar willow birch) do
      snapshot = leading(project, %{"lead_pin" => nil})
      Ontic.FleetStub.peer!(name, %{status: :online, snapshot: snapshot})
    end

    {:ok, view, _} = live(conn, page)

    ids =
      view
      |> element("#lead-place")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#lead-place > [id^=lead-row-]")
      |> LazyHTML.attribute("id")

    others = for name <- ~w(birch cedar maple willow), do: "lead-row-#{name}--tree-pm"
    assert ids == others ++ ["lead-row-here"]
    assert has_element?(view, "#lead-row-here-button", "Here")
    {:ok, _project} = Projects.archive(:owner, project)
    {:ok, view, _} = live(conn, page)
    refute has_element?(view, "#project-pm")
    assert has_element?(view, "#head-restore-project", "Restore")
  end

  @tag spec: "ontic.web.project.req.machine_strip"
  test "two picked machines still say so when the other one is not linked any more",
       %{conn: conn} do
    project = place_project!()
    {:ok, _pm} = Projects.Lead.ensure(:owner, project)
    {:ok, project} = Projects.LeadPin.take(project)
    {:ok, project} = Projects.LeadPin.learn(project, pin(1, "cedar"), "cedar")
    assert Projects.LeadPin.parse(project.lead_pin).tied
    Ontic.FleetStub.use_stub!()

    {:ok, view, _} = live(conn, ~p"/projects/#{project.slug}")
    assert has_element?(view, "#lead-notice", "cedar were both picked to run the PM")
    assert has_element?(view, "#lead-row-cedar", "cedar")
    refute has_element?(view, "#notice-host-cedar")
    view |> element("#notice-host-here", "Use this machine") |> render_click()
    refute has_element?(view, "#lead-notice")
  end

  @tag spec: "ontic.web.project.req.set_up_there"
  test "one click sets the project up on a linked machine, and a second one is safe",
       %{conn: conn} do
    project = place_project!()
    linked!("cedar")
    {:ok, view, _} = live(conn, ~p"/projects/#{project.slug}")

    assert_receive {:asked, peer, "GET", %{"slug" => slug, "domain" => "work"}}
    assert slug == project.slug
    refute has_element?(view, "#project-places button")
    send(peer, {:answer, %{state: :can}})
    render_async(view)
    assert has_element?(view, "#project-place-cedar", "cedar does not have this project yet.")

    view |> element("#set-up-cedar", "Set up on cedar") |> render_click()
    assert_receive {:asked, peer, "POST", %{"slug" => ^slug}}
    assert has_element?(view, "#set-up-cedar[disabled]")
    render_click(view, "set-up-project", %{"instance" => "cedar"})
    render_click(view, "set-up-project", %{"instance" => "elsewhere"})
    refute_receive {:asked, _, _, _}, 50
    send(peer, :time_out)
    render_async(view)
    assert has_element?(view, "#project-place-cedar", "A second click is safe.")

    view |> element("#set-up-cedar:not([disabled])") |> render_click()
    assert_receive {:asked, peer, "POST", _}
    there = %{slug: slug, name: project.name, lead: %{slug: "cedar-pm", name: "Cedar PM"}}
    send(peer, {:answer, %{project: there, note: "Its repository has no ticket board on cedar."}})
    render_async(view)

    assert has_element?(view, "#lead-place a[href='/instances/cedar/chat/cedar-pm']", "Open chat")
    assert has_element?(view, "#project-place-cedar", "no ticket board on cedar.")
    refute has_element?(view, "#set-up-cedar")

    # A fleet change redraws from what is known, and a machine out of reach has no row.
    send(view.pid, :fleet_refreshed)
    render(view)
    refute_receive {:asked, _, _, _}, 50
    Ontic.FleetStub.peer!("cedar", %{status: :offline, snapshot: Ontic.FleetStub.snapshot()})
    send(view.pid, :fleet_refreshed)
    refute has_element?(view, "#project-places")
    refute has_element?(view, "#lead-place")
  end

  @tag spec: "ontic.web.project.req.set_up_there"
  test "nothing is left to set up on a machine that has the project while this one leads it",
       %{conn: conn} do
    project = place_project!()
    linked!("cedar")
    there = %{slug: project.slug, name: project.name, lead: nil}

    {:ok, view, _} = live(conn, ~p"/projects/#{project.slug}")
    assert_receive {:asked, peer, "GET", _}
    send(peer, {:answer, %{state: :there, project: there}})
    render_async(view)
    assert has_element?(view, "#project-place-cedar", "cedar has this project without a PM.")

    view |> element("#set-up-cedar") |> render_click()
    assert_receive {:asked, peer, "POST", _}
    send(peer, {:answer, %{project: there}})
    render_async(view)
    assert has_element?(view, "#project-place-cedar", "cedar has this project now.")
    refute has_element?(view, "#set-up-cedar")

    {:ok, _project} = Projects.LeadPin.take(project)
    {:ok, view, _} = live(conn, ~p"/projects/#{project.slug}")
    assert_receive {:asked, peer, "GET", _}
    send(peer, {:answer, %{state: :there, project: there}})
    render_async(view)
    refute has_element?(view, "#project-place-cedar")
  end

  @tag spec: "ontic.web.project.req.set_up_there"
  test "a linked machine that cannot take the project says why in one line", %{conn: conn} do
    project = place_project!()
    linked!("cedar")
    why = "cedar has no checkout of owner/tree for work projects."

    for {answer, line} <- [
          {{:answer, %{state: :cannot, why: why}}, why},
          {:unknown, "Update Ontic on cedar to set up projects there."}
        ] do
      {:ok, view, _} = live(conn, ~p"/projects/#{project.slug}")
      assert_receive {:asked, peer, "GET", _}
      send(peer, answer)
      render_async(view)
      assert has_element?(view, "#project-place-cedar", line)
      refute has_element?(view, "#set-up-cedar")
    end
  end

  @tag spec: "ontic.web.project.req.lead_place"
  test "a linked lead's row starts one thread in its project on that machine", %{conn: conn} do
    project = place_project!()
    id = Ecto.UUID.generate()

    lead = %{
      "slug" => "tree-pm",
      "name" => "Tree PM",
      "presence" => "working",
      "open" => true,
      "no_repo" => true,
      "project_slug" => project.slug,
      "domain" => "work",
      "lead" => true
    }

    snapshot = Map.put(Ontic.FleetStub.snapshot(), "agents", [lead])
    linked!("cedar", snapshot)
    OnticWeb.DomainFocus.set(:personal)
    {:ok, view, _} = live(conn, ~p"/projects/#{project.slug}")
    assert has_element?(view, "#lead-row-cedar--tree-pm", "Working")

    view |> element("#lead-new-thread-cedar--tree-pm", "New thread") |> render_click()
    assert_receive {:asked, peer, "POST", %{"project" => slug, "domains" => "work"}}
    assert slug == project.slug
    assert has_element?(view, "#lead-new-thread-cedar--tree-pm[disabled]")
    render_click(view, "new-thread-there", %{"instance" => "cedar"})
    render_click(view, "new-thread-there", %{"instance" => "elsewhere"})
    refute_receive {:asked, _, _, _}, 50
    send(peer, :time_out)
    assert render_async(view) =~ "cedar did not answer in time."

    Ontic.FleetStub.peer!("cedar", %{status: :offline, snapshot: snapshot})
    send(view.pid, :fleet_refreshed)
    assert has_element?(view, "#lead-row-cedar--tree-pm", "Offline")
    refute has_element?(view, "#lead-new-thread-cedar--tree-pm")
    render_click(view, "new-thread-there", %{"instance" => "cedar"})
    refute_receive {:asked, _, _, _}, 50

    Ontic.FleetStub.peer!("cedar", %{status: :online, snapshot: snapshot})
    send(view.pid, :fleet_refreshed)
    view |> element("#lead-new-thread-cedar--tree-pm") |> render_click()
    assert_receive {:asked, peer, "POST", _}
    send(peer, {:answer, %{slug: id, path: "/wrong"}})
    assert_redirect(view, "/instances/cedar/chat/#{id}")
  end

  @tag spec: ["ontic.web.project.req.lead_place", "ontic.web.project.req.threads"]
  test "a linked thread that leads stands in its lead row, and under Threads again after",
       %{conn: conn} do
    project = place_project!()

    thread = %{
      "key" => "thread:t1",
      "slug" => "t1",
      "name" => "Water the tree",
      "presence" => "idle",
      "harness" => "codex",
      "unread_reply" => true,
      "open" => true,
      "no_repo" => true,
      "project_slug" => project.slug,
      "domain" => "work",
      "lead" => true
    }

    snapshot = fn thread ->
      Map.merge(Ontic.FleetStub.snapshot(), %{
        "agents" => [thread],
        "capabilities" => %{"thread_tree" => true}
      })
    end

    Ontic.FleetStub.use_stub!()
    Ontic.FleetStub.peer!("cedar", %{status: :online, snapshot: snapshot.(thread)})
    {:ok, view, _} = live(conn, ~p"/projects/#{project.slug}")
    render_async(view)
    assert has_element?(view, "#lead-row-cedar--t1", "Water the tree")
    assert has_element?(view, "#lead-row-cedar--t1 [data-unread]")
    assert has_element?(view, "#lead-row-cedar--t1 [data-harness=codex]")
    refute has_element?(view, "#project-thread-cedar--t1")

    snapshot = snapshot.(%{thread | "lead" => false})
    Ontic.FleetStub.peer!("cedar", %{status: :online, snapshot: snapshot})
    send(view.pid, :fleet_refreshed)
    refute has_element?(view, "#lead-row-cedar--t1")
    assert has_element?(view, "#project-thread-cedar--t1", "Water the tree")
  end

  @tag spec: "ontic.web.project.req.set_up_from_form"
  test "New project sets the project up on a ticked machine, and stays when that fails",
       %{conn: conn} do
    linked!("cedar")
    {:ok, view, _} = live(conn, ~p"/projects/new")
    refute has_element?(view, "#new-project-places")
    slug = "plum-#{System.unique_integer([:positive])}"

    fill = fn name, extra ->
      view
      |> form("#project-form", Map.merge(%{project: %{name: name, domain: "work"}}, extra))
      |> render_change(%{"_target" => ["project", "name"]})
    end

    # Only the last of what was typed is asked about.
    fill.("Pl", %{})
    fill.(slug, %{})
    assert_receive {:asked, peer, "GET", %{"slug" => ^slug}}, 2000
    refute_receive {:asked, _, _, _}, 500
    send(peer, {:answer, %{state: :can}})
    render_async(view)
    assert has_element?(view, "#new-project-place-cedar", "cedar does not have this project yet.")
    assert has_element?(view, "#new-project-set-up-cedar:not([checked])")
    fill.(slug, %{set_up: %{"cedar" => "true"}})
    assert has_element?(view, "#new-project-set-up-cedar[checked]")

    view
    |> form("#project-form", %{project: %{name: slug}, set_up: %{"cedar" => "true"}})
    |> render_submit()

    assert_receive {:asked, peer, "POST", %{"slug" => ^slug}}
    assert Projects.get_by_slug(slug, as: :owner)
    assert has_element?(view, "#project-submit[disabled]", "Setting up on cedar")
    send(peer, :time_out)
    {path, flash} = assert_redirect(view)
    assert path == "/projects/" <> slug
    assert flash["error"] =~ "cedar did not answer in time."
  end

  @tag spec: "ontic.web.project.req.set_up_from_form"
  test "New project asks where the PM runs, and that machine makes the only one", %{conn: conn} do
    linked!("cedar")
    {:ok, view, _} = live(conn, ~p"/projects/new")
    slug = "plum-#{System.unique_integer([:positive])}"
    here = Ontic.Instances.name()
    assert has_element?(view, "#project-pm-machine-button", here)
    fields = %{project: %{name: slug, domain: "work"}, pm_machine: "cedar"}

    view
    |> form("#project-form", fields)
    |> render_change(%{"_target" => ["project", "name"]})

    assert_receive {:asked, peer, "GET", %{"slug" => ^slug}}, 2000
    send(peer, {:answer, %{state: :can}})
    render_async(view)
    assert has_element?(view, "#project-new-pm-note", "Creates #{slug} PM on cedar")
    refute has_element?(view, "#new-project-set-up-cedar")

    view |> form("#project-form", fields) |> render_submit()
    assert_receive {:asked, peer, "POST", %{"slug" => ^slug, "pin" => nil}}
    project = Projects.get_by_slug(slug, as: :owner)
    refute project.lead_agent_id
    assert has_element?(view, "#project-submit[disabled]", "Setting up on cedar")

    there = %{slug: slug, name: slug, lead: %{slug: "plum-pm", name: "Plum PM"}}
    send(peer, {:answer, %{project: there}})
    assert_receive {:asked, peer, "POST", %{"slug" => ^slug, "take" => true}}
    send(peer, {:answer, %{pin: pin(1, "cedar")}})
    {path, flash} = assert_redirect(view)
    assert path == "/projects/" <> slug
    assert flash["info"] =~ "Its PM runs on cedar."
    project = Projects.get_by_slug(slug, as: :owner)
    refute project.lead_agent_id
    assert project.lead_pin["machine"] == "cedar"
  end

  @tag spec: "ontic.web.project.req.set_up_from_form"
  test "New project says why the PM did not start on the picked machine", %{conn: conn} do
    linked!("cedar")
    {:ok, view, _} = live(conn, ~p"/projects/new")
    slug = "plum-#{System.unique_integer([:positive])}"
    fields = %{project: %{name: slug, domain: "work"}, pm_machine: "cedar"}
    view |> form("#project-form", fields) |> render_change()
    view |> form("#project-form", fields) |> render_submit()
    assert_receive {:asked, peer, "POST", %{"slug" => ^slug}}
    send(peer, :time_out)
    {path, flash} = assert_redirect(view)
    assert path == "/projects/" <> slug
    assert flash["error"] =~ "its PM did not start on cedar. cedar did not answer in time."
    refute Projects.get_by_slug(slug, as: :owner).lead_agent_id
  end

  @tag spec: "ontic.web.project.req.set_up_from_form"
  test "New project does not ask where the PM runs with one machine", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/projects/new")
    refute has_element?(view, "#project-pm-machine")
  end

  ## Fixtures

  defp place_project! do
    u = System.unique_integer([:positive])
    {:ok, project} = Projects.create(:owner, %{name: "Tree #{u}", domain: :work})
    project
  end

  # A snapshot of a machine whose lead of `project` is Tree PM.
  defp leading(project, fields) do
    entry = %{
      "slug" => project.slug,
      "name" => project.name,
      "domain" => "work",
      "no_repo" => true,
      "lead" => %{"slug" => "tree-pm", "name" => "Tree PM"}
    }

    Map.put(Ontic.FleetStub.snapshot(), "leads", [Map.merge(entry, fields)])
  end

  defp pin(number, machine),
    do: %{"number" => number, "machine" => machine, "at" => "2026-12-20T10:00:00Z"}

  # A linked machine that asks the test for each answer about projects.
  defp linked!(name, snapshot \\ Ontic.FleetStub.snapshot()) do
    test = self()
    Ontic.FleetStub.use_stub!()

    Ontic.FleetStub.online!(name, snapshot, fn conn ->
      true =
        conn.request_path in ~w(/peer/v1/operator/projects /peer/v1/operator/threads /peer/v1/operator/projects/lead)

      {:ok, body, conn} = Plug.Conn.read_body(conn)
      asked = if body == "", do: URI.decode_query(conn.query_string), else: Jason.decode!(body)
      send(test, {:asked, self(), conn.method, asked})

      receive do
        {:answer, answer} -> Req.Test.json(conn, answer)
        :time_out -> Req.Test.transport_error(conn, :timeout)
        :unknown -> Plug.Conn.send_resp(conn, 404, "")
      end
    end)
  end

  defp seeded(_ctx) do
    Ontology.Seeds.run!()
    triage = Projects.get_by_slug("triage", as: :owner)

    {:ok, _} =
      Ontology.propose_link_kind(:owner, %{
        key: "poll_interval_plive",
        label: "poll interval",
        from_kinds: ["decision", "project"],
        object: :value,
        cardinality: :one
      })

    {:ok, poller} = node(triage, :decision, "Salesforce poller")

    %{
      triage: triage,
      case_triage: Repo.get!(Node, triage.node_id),
      pm: session!("triage-pm", 3),
      poller: poller
    }
  end

  defp node(project, kind, name),
    do: Ontology.create_node(:owner, %{kind: kind, name: name, project_id: project.id})

  defp session!(slug, turn) do
    agent = Agents.get(slug)
    version = Agents.current_version(agent)

    session =
      Repo.insert!(%Session{
        agent_id: agent.id,
        agent_version_id: version.id,
        kind: :chat,
        harness: version.harness,
        model: version.model,
        profile: version.profile,
        domain: Domains.domain_of({version.harness, version.profile}),
        project_id: agent.project_id,
        status: :running
      })

    {:agent, agent.id, session.id, turn}
  end

  defp slack(ts, excerpt \\ nil),
    do: %{
      kind: :slack_message,
      locator: %{channel: "C07TRIAGE", ts: ts},
      title: "#triage-ops",
      url: "https://slack.example/archives/C07TRIAGE/p#{ts}",
      excerpt: excerpt
    }

  defp bw(id), do: %{kind: :bw_ticket, locator: %{board: "triage", ticket: id}}

  # A source Ontic counted gone: two definite not-founds a day apart.
  defp gone!(source_id) do
    day_ago = DateTime.add(DateTime.utc_now(), -25, :hour)
    {:ok, _} = Ontology.source_gone(source_id, :not_found, {:system, :sources}, at: day_ago)
    {:ok, _} = Ontology.source_gone(source_id, :not_found)
  end

  # Evidence an agent may change a confirmed fact with: a source Ontic
  # fetched and stored, named by its id.
  defp fetched(spec) do
    {:ok, {_change, source}} =
      Ontic.Ledger.transact({:system, :sources}, "Fetched a source", fn _change ->
        {:ok,
         Ontic.Ontology.Source.insert_or_get!(%Ontic.Ontology.Source{
           kind: spec.kind,
           locator: spec.locator,
           locator_key: Ontic.Ontology.Source.locator_key(spec.locator),
           title: spec[:title],
           observed_at: DateTime.utc_now()
         })}
      end)

    %{source_id: source.id}
  end

  defp note!(ctx, subject, text, opts \\ []) do
    {:ok, %{fact: fact}} =
      Ontology.assert(Keyword.get(opts, :actor, {:system, :fixture}), %{
        subject_id: subject.id,
        predicate: "note",
        value: text,
        project_id: ctx.triage.id,
        sources: Keyword.get(opts, :sources, [])
      })

    fact
  end

  defp poll!(ctx, subject, value, opts \\ []) do
    {:ok, %{fact: fact}} =
      Ontology.assert(Keyword.get(opts, :actor, {:system, :fixture}), %{
        subject_id: subject.id,
        predicate: "poll_interval_plive",
        value: value,
        project_id: ctx.triage.id,
        valid_from: Keyword.get(opts, :at, DateTime.utc_now()),
        sources: Keyword.get(opts, :sources, [])
      })

    fact
  end

  defp count(table), do: Repo.query!("SELECT count(*) FROM #{table}").rows |> hd() |> hd()

  defp changes_since(count_before), do: count("changes") - count_before

  defp owner_changes, do: Repo.all(from c in Change, where: c.actor_kind == :owner)

  defp ids_in_order(html, prefix) do
    Regex.scan(~r/id="(#{prefix}[a-z0-9-]+)"/, html) |> Enum.map(&List.last/1) |> Enum.uniq()
  end

  defp upload!(project, name, content) do
    {:ok, %{upload: upload}} =
      Ontic.Uploads.store(:owner, project, tmp_file!(name, content), name)

    upload
  end

  defp tmp_file!(name, content) do
    path = Path.join(Ontic.TestTmp.dir!("project-live"), name)
    File.write!(path, content)
    path
  end

  defp jsonl!(dir, name, records) do
    lines =
      for i <- 1..records do
        Jason.encode!(%{
          uuid: Ecto.UUID.generate(),
          timestamp: "2026-11-#{10 + i}T09:00:00Z",
          text: "#{name} #{i}"
        })
      end

    path = Path.join(dir, name)
    File.write!(path, Enum.join(lines, "\n") <> "\n")
    path
  end

  defp flush_refresh(view) do
    %{socket: %{private: %{project_refresh: {token, _timer, _tables}}}} =
      :sys.get_state(view.pid)

    send(view.pid, {:project_refresh, token})
    render(view)
  end

  ## Routes and tabs

  describe "routes" do
    setup :seeded

    @tag spec: "ontic.web.project.req.routes"
    @tag spec: "ontic.platform.versioned_settings"
    @tag spec: "ontic.web.project.req.handover_tab_rule"
    test "the list, the empty form, the edit form and the project with Overview selected", %{
      conn: conn
    } do
      {:ok, list, _} = live(conn, ~p"/projects")
      assert has_element?(list, "#project-row-triage", "Support triage")

      {:ok, new, _} = live(conn, ~p"/projects/new")
      assert has_element?(new, "#project-form #project-name")
      refute has_element?(new, "#project-name[value]")
      assert has_element?(new, "#project-submit[disabled]")

      {:ok, edit, _} = live(conn, ~p"/projects/triage/edit")
      assert has_element?(edit, "#project-name[value='Support triage']")
      assert has_element?(edit, "#project-slug[value='triage']")

      {:ok, page, _} = live(conn, ~p"/projects/triage")
      render_async(page)
      assert has_element?(page, "#tab-overview[aria-selected=true]")
      refute has_element?(page, "#tab-handover[aria-selected=true]")
      assert has_element?(page, "#overview-empty")

      assert page
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("[role=tab][aria-selected=true]")
             |> Enum.count() == 1
    end
  end

  ## The list

  describe "the project list" do
    @tag spec: "ontic.web.project.req.index"
    test "rows link to their project, and a project with no lead says so", %{conn: conn} do
      Ontology.Seeds.run!()

      {:ok, _} =
        Projects.create(:owner, %{name: "Vendor audit", slug: "vendor-audit", domain: :work})

      {:ok, view, _} = live(conn, ~p"/projects")

      assert has_element?(
               view,
               "#project-row-triage[href='/projects/triage']",
               "PM: Triage PM."
             )

      assert has_element?(view, "#project-row-vendor-audit", "no PM yet.")
      assert has_element?(view, "#new-project[href='/projects/new']")
    end
  end

  ## Local repos on the list, and a repo project's page

  defp catalog!(domain, opts \\ []) do
    u = System.unique_integer([:positive])
    name = Keyword.get(opts, :name, "plive-repo-#{u}")

    path =
      if Keyword.get(opts, :board?, false),
        do: Ontic.TestTmp.board!(Path.join(Ontic.TestTmp.dir!("plive-repos"), name)),
        else: Path.join(Ontic.TestTmp.dir!("plive-repos"), name)

    if domain == :work, do: Ontic.TestEnv.put(Ontic.Repos, domain_rules: [{path, :work}])

    entry = %{
      repo_key: Keyword.get(opts, :key, "octocat/#{name}"),
      remote_owner: "octocat",
      basename: name,
      display_name: name,
      path: path,
      alternate_paths: [],
      domain: domain,
      domain_source: :domain_rule,
      bw_listed?: false,
      has_bw_board?: Keyword.get(opts, :board?, false),
      last_activity_at: Keyword.get(opts, :at, DateTime.utc_now())
    }

    :ok = Ontic.Repos.Catalog.put_for_test(entry)
    entry
  end

  defp rows_written, do: {count("projects"), count("agents"), count("changes")}

  describe "local repos on the list" do
    setup do
      on_exit(&Ontic.Repos.Catalog.reset!/0)
      Ontic.Repos.Catalog.reset!()
      Ontology.Seeds.run!()
      :ok
    end

    @tag spec: "ontic.web.project.req.index"
    @tag spec: "ontic.web.project.req.add_local_board"
    test "an untracked repo lists under Repos and its sheet reads it without writing a row", %{
      conn: conn
    } do
      entry = catalog!(:personal)
      dom = ProjectComponents.repo_dom(entry.repo_key)
      triage = Projects.get_by_slug("triage", as: :owner)

      {:ok, node} =
        Ontology.create_node(:owner, %{
          kind: "repo",
          name: entry.basename,
          props: %{"repo_key" => entry.repo_key}
        })

      {:ok, %{fact: fact}} =
        Ontology.assert({:system, :fixture}, %{
          subject_id: node.id,
          predicate: "note",
          value: "Deploys from main",
          project_id: triage.id
        })

      {:ok, view, _} = live(conn, ~p"/projects")
      assert has_element?(view, "#projects #project-row-triage")
      assert has_element?(view, "#repos #repo-row-#{dom}", "Personal repo, no PM yet.")
      assert has_element?(view, "#repo-chat-#{dom}", "Chat")
      refute has_element?(view, "#repo-sheet")

      before = rows_written()
      view |> element("#repo-row-#{dom}") |> render_click()
      assert_patch(view, "/projects?" <> URI.encode_query(%{repo: entry.repo_key}))

      assert has_element?(view, "#repo-sheet #repo-sheet-path", entry.path)
      assert has_element?(view, "#repo-sheet-key", entry.repo_key)
      assert has_element?(view, "#repo-sheet-domain[data-domain=personal]")
      assert has_element?(view, "#repo-sheet-board", "No bw board.")
      assert has_element?(view, "#repo-sheet #add-local-board", "Add repo and local board")
      refute has_element?(view, "#decision-keep")
      assert has_element?(view, "#repo-fact-#{fact.ref}", "Deploys from main")

      assert has_element?(
               view,
               "#repo-chat[data-intent=secondary]",
               "Chat with #{entry.basename} PM"
             )

      assert has_element?(view, "#repo-track[data-intent=secondary]", "Track as project")

      {:ok, direct, _} = live(conn, "/projects?" <> URI.encode_query(%{repo: entry.repo_key}))
      assert has_element?(direct, "#repo-sheet")
      assert rows_written() == before
    end

    @tag spec: "ontic.web.project.req.index"
    test "filters narrow both groups, Clear filters resets them, and Repos caps at 15", %{
      conn: conn
    } do
      at = DateTime.utc_now()

      for i <- 1..17,
          do: catalog!(:personal, name: "plive-many-#{i}", at: DateTime.add(at, -i, :minute))

      work = catalog!(:work, name: "plive-workrepo")

      {:ok, view, _} = live(conn, ~p"/projects")
      assert view |> render() |> ids_in_order("repo-row-") |> length() == 15
      assert has_element?(view, "#repos-show-all", "Show all 18 repos")
      refute has_element?(view, "#clear-filters")

      view |> element("#repos-show-all") |> render_click()
      assert view |> render() |> ids_in_order("repo-row-") |> length() == 18

      view |> element("#projects-domain-work") |> render_click()
      assert has_element?(view, "#projects-domain-work[aria-checked=true]")
      assert has_element?(view, "#repo-row-#{ProjectComponents.repo_dom(work.repo_key)}")
      refute has_element?(view, "[id^=repo-row-octocat-plive-many]")
      assert has_element?(view, "#clear-filters")

      view |> element("#projects-filter") |> render_change(%{"q" => "no such repo"})
      assert has_element?(view, "#projects-no-match", "projects and repos are hidden.")

      view |> element("#clear-filters") |> render_click()
      assert has_element?(view, "#projects-domain-all[aria-checked=true]")
      assert has_element?(view, "#project-row-triage")
      assert view |> render() |> ids_in_order("repo-row-") |> length() == 18

      view |> element("#projects-filter") |> render_change(%{"q" => "MANY-1"})
      ids = view |> render() |> ids_in_order("repo-row-")
      assert "repo-row-octocat-plive-many-1" in ids
      refute has_element?(view, "#project-row-triage")
    end
  end

  describe "a repo project's page" do
    setup do
      on_exit(&Ontic.Repos.Catalog.reset!/0)
      Ontic.Repos.Catalog.reset!()
      Ontology.Seeds.run!()
      :ok
    end

    @tag spec: "ontic.web.project.req.overview_sections"
    @tag spec: "ontic.web.shell.req.button_kinds"
    test "with no lead its one ink button makes the PM, once, on a project with a repo or without",
         %{conn: conn} do
      entry = catalog!(:personal)
      {:ok, project} = Ontic.Repos.ensure_project(:owner, entry.repo_key)

      {:ok, view, _} = live(conn, ~p"/projects/#{project.slug}")
      render_async(view)
      assert has_element?(view, "#project-pm", "No PM yet")

      assert has_element?(
               view,
               "#overview-empty",
               "No facts yet. Upload a transcript, or chat with its PM."
             )

      assert has_element?(
               view,
               "#start-pm-form #chat-lead[type=submit][data-intent=primary]",
               "Chat with #{project.name} PM"
             )

      view |> form("#start-pm-form") |> render_submit()
      pm = Agents.get(Projects.get(project.id, as: :owner).lead_agent_id)
      assert_redirect(view, "/chat/#{pm.slug}")
      assert Repo.aggregate(from(s in Session, where: s.agent_id == ^pm.id), :count) == 0

      {:ok, plain} =
        Projects.create(:owner, %{name: "Plain plive", slug: "plain-plive", domain: :work})

      {:ok, view, _} = live(conn, ~p"/projects/#{plain.slug}")
      {:ok, second, _} = live(conn, ~p"/projects/#{plain.slug}")
      render_async(view)
      assert has_element?(view, "#project-pm", "No PM yet")
      assert has_element?(view, "#overview-empty", "or chat with its PM.")
      # Opening the page makes nothing.
      assert Projects.get(plain.id, as: :owner).lead_agent_id == nil

      # The same tap twice, from two open pages, makes one PM.
      for page <- [view, second], do: page |> form("#start-pm-form") |> render_submit()
      assert_redirect(view, "/chat/plain-plive-pm")
      assert_redirect(second, "/chat/plain-plive-pm")
      agents = from(a in Agents.Agent, where: a.project_id == ^plain.id)
      assert Repo.aggregate(agents, :count) == 1
    end

    @tag spec: "ontic.web.project.req.lead_pick"
    test "a PM on a machine that is offline: the tap says so and makes nothing", %{conn: conn} do
      {:ok, project} = Projects.create(:owner, %{name: "Far away", domain: :work})
      {:ok, view, _} = live(conn, ~p"/projects/#{project.slug}")
      Ontic.FleetStub.use_stub!()
      snapshot = leading(project, %{"lead_pin" => nil})
      Ontic.FleetStub.peer!("cedar", %{status: :offline, snapshot: snapshot})
      agents = count("agents")

      assert render_click(view, "start-pm", %{}) =~
               "The PM of this project runs on cedar, which is offline. Nothing was made here."

      assert count("agents") == agents
      assert Projects.get(project.id, as: :owner).lead_agent_id == nil

      # The list says it too.
      {:ok, index, _} = live(conn, ~p"/projects")
      assert has_element?(index, "#project-row-#{project.slug}", "PM on cedar.")

      # Opened after that, the page says it before a tap, and offers this machine.
      {:ok, view, _} = live(conn, ~p"/projects/#{project.slug}")
      assert has_element?(view, "#lead-pin", "Offline · on cedar")
      refute has_element?(view, "#start-pm-form")
      view |> element("#take-lead") |> render_click()
      assert has_element?(view, "#chat-lead", "Far away PM")
      refute has_element?(view, "#lead-pin", "Each machine keeps its own PM")
    end

    @tag spec: "ontic.web.project.req.index"
    test "Track as project makes the project with its PM", %{conn: conn} do
      entry = catalog!(:personal)
      {:ok, view, _} = live(conn, "/projects?" <> URI.encode_query(%{repo: entry.repo_key}))
      view |> element("#repo-track") |> render_click()
      {path, flash} = assert_redirect(view)
      project = path |> Path.basename() |> Projects.get_by_slug(as: :owner)
      assert Agents.get(project.lead_agent_id).project_id == project.id
      assert flash["info"] == "Created #{project.name} with #{project.name} PM as its PM."

      # One that a linked machine runs the PM of gets none here, and the message says where.
      entry = catalog!(:work)
      Ontic.FleetStub.use_stub!()
      there = %{"no_repo" => false, "repo" => entry.repo_key, "lead_pin" => nil}
      snapshot = leading(%{slug: "elsewhere", name: "Elsewhere"}, there)
      Ontic.FleetStub.peer!("cedar", %{status: :offline, snapshot: snapshot})
      {:ok, view, _} = live(conn, "/projects?" <> URI.encode_query(%{repo: entry.repo_key}))
      view |> element("#repo-track") |> render_click()
      {path, flash} = assert_redirect(view)
      project = path |> Path.basename() |> Projects.get_by_slug(as: :owner)
      assert project.lead_agent_id == nil
      assert flash["info"] == "Created #{project.name}. Its PM runs on cedar."
    end

    @tag spec: "ontic.web.project.req.add_local_board"
    test "Chat finds a tracked repo the catalog no longer lists", %{conn: conn} do
      entry = catalog!(:personal)
      {:ok, project} = Ontic.Repos.ensure_project(:owner, entry.repo_key)
      Ontic.Repos.Catalog.reset!()

      assert {:error, :unknown_repo} = Ontic.Repos.ensure_project(:owner, "nobody/nothing")
      {:ok, view, _} = live(conn, ~p"/projects")
      render_click(view, "chat-repo", %{"key" => entry.repo_key})
      pm = Agents.get(Projects.get(project.id, as: :owner).lead_agent_id)
      assert_redirect(view, "/chat/#{pm.slug}")
    end

    @tag spec: "ontic.web.project.req.overview_sections"
    test "Add board takes the catalog's folder and domain, off Home, and Watch on Home flips it",
         %{conn: conn} do
      entry = catalog!(:personal, board?: true)
      {:ok, project} = Ontic.Repos.ensure_project(:owner, entry.repo_key)
      decoy = Ontic.TestTmp.board!(Path.join(Ontic.TestTmp.dir!("plive-decoy"), "decoy"))
      # The index already holds a board, as it always does once warm.
      :ok = Ontic.Bw.Store.put_for_test(%{path: entry.path <> "-other", domain: :personal}, [])

      {:ok, view, _} = live(conn, ~p"/projects/#{project.slug}")
      render_async(view)
      refute has_element?(view, "#watch-on-home")

      view
      |> element("#add-board")
      |> render_click(%{"path" => decoy, "domain" => "work", "watch_on_home" => "true"})

      assert %Ontic.Bw.Board{domain: :personal, watch_on_home: false} =
               Repo.get_by(Ontic.Bw.Board, path: entry.path)

      refute Repo.get_by(Ontic.Bw.Board, path: decoy)
      refute has_element?(view, "#add-board")
      assert has_element?(view, "#watch-on-home[aria-checked=false]")

      view |> element("#watch-on-home") |> render_click()
      assert Repo.get_by(Ontic.Bw.Board, path: entry.path).watch_on_home
      assert has_element?(view, "#watch-on-home[aria-checked=true]")

      # A folder the catalog finds no board in is refused, with nothing added.
      bare = catalog!(:personal)
      {:ok, bare_project} = Ontic.Repos.ensure_project(:owner, bare.repo_key)
      {:ok, view, _} = live(conn, ~p"/projects/#{bare_project.slug}")
      render_async(view)
      refute has_element?(view, "#add-board")
      render_hook(view, "add-board", %{"path" => decoy})
      refute Repo.get_by(Ontic.Bw.Board, path: decoy)
      refute Repo.get_by(Ontic.Bw.Board, path: bare.path)
    end
  end

  defp runs_on(agent) do
    version = Agents.current_version(agent)
    {version.harness, version.profile}
  end

  ## The form

  describe "the project form" do
    setup :seeded

    @tag spec: "ontic.web.project.req.project_form"
    test "create waits for a name and a short name, writes as the owner and lands on the project",
         %{
           conn: conn
         } do
      {:ok, view, _} = live(conn, ~p"/projects/new")
      assert has_element?(view, "#project-submit[disabled]", "Create project")

      view
      |> form("#project-form", project: %{name: "Vendor audit", kind: "unit", domain: "work"})
      |> render_change(%{"_target" => ["project", "name"]})

      assert has_element?(view, "#project-slug[value='vendor-audit']")
      refute has_element?(view, "#project-submit[disabled]")

      before = length(owner_changes())

      {:ok, _page, _} =
        view
        |> form("#project-form",
          project: %{name: "Vendor audit", slug: "vendor-audit", kind: "unit", domain: "work"}
        )
        |> render_submit()
        |> follow_redirect(conn, ~p"/projects/vendor-audit")

      assert %{name: "Vendor audit", kind: :unit, domain: :work} =
               Projects.get_by_slug("vendor-audit", as: :owner)

      assert length(owner_changes()) > before
    end

    @tag spec: "ontic.ontology.req.projects_have_nodes"
    test "creating Cedar from its Triage node shows the facts already filed there", ctx do
      slug = "cedar-#{System.unique_integer([:positive])}"
      {:ok, cedar_node} = node(ctx.triage, :project, slug)
      fact = note!(ctx, cedar_node, "Cedar has a release checklist")
      {:ok, view, _} = live(ctx.conn, ~p"/projects/new")

      {:ok, cedar, _} =
        view
        |> form("#project-form",
          project: %{name: slug, slug: slug, kind: "unit", domain: "work"}
        )
        |> render_submit()
        |> follow_redirect(ctx.conn, ~p"/projects/#{slug}")

      render_async(cedar)
      assert has_element?(cedar, "#fact-row-#{fact.ref}", "Cedar has a release checklist")
    end

    @tag spec: "ontic.web.project.req.project_form"
    test "a new short name keeps every file, and Takes over from can be set later", %{conn: conn} do
      attrs = %{name: "Harbor move", slug: "harbor-move", domain: :work}
      {:ok, project} = Projects.create(:owner, attrs)
      shared = Path.join(Paths.shared_dir("harbor-move"), "plan.md")
      File.mkdir_p!(Path.dirname(shared))
      File.write!(shared, "The plan")

      {:ok, view, _html} = live(conn, ~p"/projects/harbor-move/edit")
      assert has_element?(view, "#project-submit[disabled]", "Save changes")

      {:ok, page, _} =
        view
        |> form("#project-form", project: %{slug: "harbor", handover_from: "harbor-chief"})
        |> render_submit()
        |> follow_redirect(conn, ~p"/projects/harbor")

      render_async(page)
      assert has_element?(page, "a[href*='tab=handover']")

      renamed = Projects.get(project.id, as: :owner)
      assert %{slug: "harbor", folder: "harbor-move", handover_from: "harbor-chief"} = renamed
      assert {:ok, %{files: [%{path: path}]}} = Ontic.Shared.list(renamed)
      assert File.read!(path) == "The plan"

      # The old short name is free, and its next project gets folders of its own.
      assert {:ok, %{slug: "harbor-move", folder: "harbor-move-2"} = next} =
               Projects.create(:owner, attrs |> Map.put(:name, "Harbor move again"))

      assert {:ok, %{files: []}} = Ontic.Shared.list(next)
    end

    @tag spec: "ontic.web.project.req.form_domain_refusal"
    test "a project whose lead runs on a work login can be marked personal", %{
      conn: conn,
      triage: triage
    } do
      {:ok, view, _} = live(conn, ~p"/projects/triage/edit")
      view |> form("#project-form", project: %{domain: "personal"}) |> render_change()
      assert has_element?(view, "#project-submit:not([disabled])")

      render_submit(view, "save", %{
        "project" => %{"domain" => "personal", "name" => "Support triage"}
      })

      assert %{domain: :personal, lead_agent_id: lead} = Projects.get(triage.id, as: :owner)
      assert lead == Agents.get("triage-pm").id
    end

    @tag spec: "ontic.web.project.req.inline_pm"
    test "Make a new PM makes the project's PM in its domain, on create only", %{
      conn: conn,
      triage: triage
    } do
      for domain <- ~w(work personal) do
        name = "Vendor desk #{domain}"
        {:ok, view, _} = live(conn, ~p"/projects/new")

        assert has_element?(
                 view,
                 "#project-lead-menu [data-value=__new_pm__]",
                 "Make a new PM"
               )

        view
        |> form("#project-form",
          project: %{name: name, domain: domain, lead_agent_id: "__new_pm__"}
        )
        |> render_change(%{"_target" => ["project", "name"]})

        assert has_element?(view, "#project-new-pm-note", "Creates #{name} PM with the project")
        refute has_element?(view, "#project-submit[disabled]")

        slug = Ontic.Projects.Project.slugify(name)

        {:ok, page, _} =
          view
          |> form("#project-form",
            project: %{name: name, domain: domain, lead_agent_id: "__new_pm__"}
          )
          |> render_submit()
          |> follow_redirect(conn, "/projects/" <> slug)

        project = Projects.get_by_slug(slug, as: :owner)
        pm = Agents.get(project.lead_agent_id)
        assert %{name: ^name <> " PM", kind: :chat} = pm
        assert pm.project_id == project.id
        assert Domains.domain_of(runs_on(pm)) == project.domain
        assert has_element?(page, "#toast-info", "Created #{name} with #{name} PM as its PM.")
      end

      # Edit has its own way to start a PM: no option, and a forged pick
      # leaves the lead as it was.
      {:ok, view, _} = live(conn, ~p"/projects/triage/edit")
      refute has_element?(view, "#project-lead-menu [data-value=__new_pm__]")

      render_submit(view, "save", %{
        "project" => %{"name" => "Support triage", "lead_agent_id" => "__new_pm__"}
      })

      assert Projects.get(triage.id, as: :owner).lead_agent_id == Agents.get("triage-pm").id
    end

    @tag spec: "ontic.web.project.req.inline_pm"
    test "a new project starts on a new PM, has no empty pick, and starts no turn", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/projects/new")
      assert has_element?(view, "#project-lead-menu [data-value=__new_pm__]")
      refute has_element?(view, "#project-lead-menu", "No PM")
      refute has_element?(view, "#project-pm-machine")
      sessions = count("sessions")

      # The pick is left as the page opened, and a page that sends none gets one too.
      for {name, params} <- [{"Left alone", %{}}, {"Sent blank", %{"lead_agent_id" => ""}}] do
        {:ok, view, _} = live(conn, ~p"/projects/new")
        params = Map.merge(params, %{"name" => name, "domain" => "work"})
        render_submit(view, "save", %{"project" => params})
        project = Projects.get_by_slug(Projects.Project.slugify(name), as: :owner)
        assert Agents.get(project.lead_agent_id).name == name <> " PM"
      end

      assert count("sessions") == sessions
    end

    @tag spec: "ontic.web.project.req.inline_pm"
    test "with no login for a PM the project is made, and its page says why", %{conn: conn} do
      config = Ontic.Env.get(Ontic.Instances.Config, [])
      Ontic.TestEnv.put(Ontic.Instances.Config, Keyword.put(config, :enabled_harnesses, []))
      assert {:error, {:no_allowed_profile, :work}} = Domains.default_runtime(:work)
      no_agent = OnticWeb.Live.Shell.thread_error(:no_agent)
      {:ok, view, _} = live(conn, ~p"/projects/new")

      {:ok, page, _} =
        view
        |> form("#project-form", project: %{name: "No login", domain: "work"})
        |> render_submit()
        |> follow_redirect(conn, "/projects/no-login")

      assert has_element?(page, "#toast-error", "Created No login, but not its PM. #{no_agent}")
      project = Projects.get_by_slug("no-login", as: :owner)
      assert project.lead_agent_id == nil
      assert has_element?(page, "#start-pm-form #chat-lead", "Chat with No login PM")
      assert render_click(page, "start-pm", %{}) =~ no_agent
      assert Projects.get(project.id, as: :owner).lead_agent_id == nil
    end

    @tag spec: "ontic.web.project.req.pm_machine"
    test "Edit project moves the PM to a linked machine and back, and only when asked",
         %{conn: conn} do
      project = place_project!()
      {:ok, _pm} = Projects.Lead.ensure(:owner, project)
      {:ok, view, _} = live(conn, ~p"/projects/#{project.slug}/edit")
      refute has_element?(view, "#project-pm-machine")

      linked!("cedar", leading(project, %{"lead_pin" => nil}))
      Ontic.FleetStub.write_key!("cedar", "a-key-for-tests")
      here = Ontic.Instances.name()
      lead = Projects.get(project.id, as: :owner).lead_agent_id
      edit = ~p"/projects/#{project.slug}/edit"

      {:ok, view, _} = live(conn, edit)
      assert has_element?(view, "#project-pm-machine-menu [data-value='#{here}']")
      assert has_element?(view, "#project-pm-machine-menu [data-value=cedar]")
      assert has_element?(view, "#project-pm-machine-button", "Not picked yet")
      assert has_element?(view, "#project-pm-move", "Each machine keeps its own PM until")
      assert has_element?(view, "#project-submit[disabled]")

      # This machine can be picked too, though its PM runs already.
      mine = %{"project" => %{"name" => project.name}, "pm_machine" => here}
      render_change(view, "validate", mine)
      assert has_element?(view, "#project-pm-move", "The PM on #{here} runs the project.")
      assert has_element?(view, "#project-submit:not([disabled])")
      render_change(view, "validate", %{mine | "pm_machine" => ""})
      assert has_element?(view, "#project-submit[disabled]")

      form = %{"project" => %{"name" => project.name}, "pm_machine" => "cedar"}
      render_change(view, "validate", form)
      assert has_element?(view, "#project-pm-move", "The PM on cedar runs the project.")
      assert has_element?(view, "#project-submit:not([disabled])")

      # A second tap while cedar answers asks nothing more.
      render_submit(view, "save", form)
      assert_receive {:asked, peer, "POST", %{"take" => true}}
      assert has_element?(view, "#project-submit[disabled]", "Moving the PM to cedar")
      render_submit(view, "save", form)
      refute_receive {:asked, _, _, %{"take" => true}}, 50
      send(peer, {:answer, %{pin: pin(1, "cedar")}})
      {_path, flash} = assert_redirect(view, 5_000)
      assert flash["info"] == "Saved. The PM runs on cedar now."

      project = Projects.get(project.id, as: :owner)
      assert project.lead_agent_id == lead
      assert %{machine: "cedar"} = Projects.LeadPin.read(project)

      {:ok, view, _} = live(conn, edit)
      render_change(view, "validate", %{form | "pm_machine" => here})
      assert has_element?(view, "#project-pm-move", "The PM on #{here} takes over.")
      render_submit(view, "save", %{form | "pm_machine" => here})
      {_path, flash} = assert_redirect(view)
      assert flash["info"] == "Saved. The PM runs on #{here} now."
      project = Projects.get(project.id, as: :owner)
      assert %{here?: true} = Projects.LeadPin.read(project)
      assert project.lead_agent_id == lead

      # A move that fails says so, and a name the page does not offer moves nothing.
      {:ok, view, _} = live(conn, edit)
      render_submit(view, "save", form)
      assert_receive {:asked, peer, "POST", %{"take" => true}}
      send(peer, :time_out)
      {_path, flash} = assert_redirect(view, 5_000)
      assert flash["error"] =~ "Saved, but the PM did not move. cedar did not answer in time."

      {:ok, view, _} = live(conn, edit)
      render_submit(view, "save", %{form | "pm_machine" => "elsewhere"})
      refute_receive {:asked, _, _, %{"take" => true}}, 50
    end

    @tag spec: "ontic.web.project.req.form_domain_refusal"
    test "Work with a working folder that holds a personal repo is refused under the folder", %{
      conn: conn
    } do
      on_exit(&Ontic.Repos.Catalog.reset!/0)

      :ok =
        Ontic.Repos.Catalog.put_for_test(%{
          repo_key: "specleddev/specled_ex",
          basename: "specled_ex",
          display_name: "specled_ex",
          path: "/Users/example/dev/home/specled_ex",
          domain: :personal
        })

      {:ok, view, _} = live(conn, ~p"/projects/new")

      view
      |> form("#project-form",
        project: %{name: "Specled", domain: "work", workdir: "/Users/example/dev/home/specled_ex"}
      )
      |> render_change()

      assert has_element?(
               view,
               "#workdir-refusal",
               "This folder holds specled_ex, a personal repo. Pick Personal, or another folder."
             )

      assert has_element?(view, "#project-submit[disabled]")

      view
      |> form("#project-form", project: %{domain: "personal"})
      |> render_change()

      refute has_element?(view, "#workdir-refusal")
      refute has_element?(view, "#project-submit[disabled]")
    end

    @tag spec: "ontic.web.project.req.form_domain_refusal"
    test "Work takes a repo without a remote among the work folders", %{conn: conn} do
      on_exit(&Ontic.Repos.Catalog.reset!/0)
      root = Ontic.TestTmp.physical_dir!("begun")
      path = Path.join(root, "begun")
      File.mkdir_p!(Path.join(path, ".git"))
      File.write!(Path.join(path, ".git/HEAD"), "ref: refs/heads/main\n")
      rules = [roots: [], domain_rules: [{root, :work}], work_owners: ["northwind"]]
      Ontic.ToolsHelpers.put_env(Ontic.Repos, rules)
      entry = %{repo_key: "local:box:begun", basename: "begun", display_name: "begun"}
      :ok = Ontic.Repos.Catalog.put_for_test(Map.merge(entry, %{path: path, domain: :personal}))

      {:ok, view, _} = live(conn, ~p"/projects/new")
      fields = %{name: "Begun", domain: "work", workdir: path}
      view |> form("#project-form", project: fields) |> render_change()
      refute has_element?(view, "#workdir-refusal")
      refute has_element?(view, "#project-submit[disabled]")

      url = "[remote \"origin\"]\n  url = git@github.com:octocat/begun.git\n"
      File.write!(Path.join(path, ".git/config"), url)
      view |> form("#project-form", project: fields) |> render_change()
      assert has_element?(view, "#workdir-refusal", "This folder holds begun, a personal repo.")
    end
  end

  ## Overview

  describe "Overview" do
    setup :seeded

    @tag spec: "ontic.web.project.req.conversation_names"
    test "a fact names a session's conversation by its thread, else its agent and start", ctx do
      {:agent, agent_id, id, _turn} = ctx.pm
      {:ok, thread} = Ontic.Threads.create(ctx.triage, %{title: "Week two report"}, by: :owner)
      titled = Repo.get!(Session, id)
      titled = Repo.update!(Ecto.Changeset.change(titled, thread_id: thread.id))
      {:agent, _id, bare, _turn} = session!("triage-pm", 1)
      at = DateTime.utc_now()
      Repo.update!(Ecto.Changeset.change(Repo.get!(Session, bare), started_at: at))

      [row, untitled] =
        for {session_id, name} <- [{titled.id, "For Ana"}, {bare, "For Bo"}] do
          {:ok, page} = node(ctx.triage, :artifact, name)

          {:ok, conversation} =
            Ontology.create_node(:owner, %{
              kind: :conversation,
              name: "Triage PM session 2026-12-11 21:37 (#{String.slice(session_id, -8, 8)})",
              props: %{"session_id" => session_id},
              project_id: ctx.triage.id
            })

          {:ok, %{fact: fact}} =
            Ontology.assert({:agent, agent_id, session_id, 1}, %{
              subject_id: page.id,
              predicate: "made_in",
              object_id: conversation.id,
              project_id: ctx.triage.id,
              sources: [bw("triage-9")]
            })

          fact
        end

      {:ok, view, _html} = live(ctx.conn, ~p"/projects/triage?fact=#{row.ref}")
      render_async(view)
      assert has_element?(view, "#fact-row-#{row.ref}", "For Ana made in Week two report")
      clock = Ontic.Stamp.stamp(at)
      assert has_element?(view, "#fact-row-#{untitled.ref}", "For Bo made in Triage PM, #{clock}")
      assert has_element?(view, "#fact-panel", "For Ana made in Week two report")

      # Its History, read off the page, says the same.
      render_async(view)
      assert has_element?(view, "#fact-panel", "Added Week two report")
      refute render(view) =~ "Triage PM session 20"
    end

    @tag spec: "ontic.web.project.req.overview_sections"
    @tag spec: "ontic.ontology.req.repo_node_reconciled"
    test "sections in order with kind glyphs, no empty section, and the header's one ink button",
         ctx do
      {:ok, zuri} = node(ctx.triage, :person, "Zuri Yale")
      {:ok, pm} = node(ctx.triage, :agent, "Triage PM")
      {:ok, ticket} = node(ctx.triage, :ticket, "bw-7q2")
      {:ok, plan} = node(ctx.triage, :artifact, "Poller runbook")
      first = note!(ctx, zuri, "Owns the poller", sources: [slack("1.1")])
      second = note!(ctx, zuri, "Maintains the runbook")

      {:ok, %{fact: agent_fact}} =
        Ontology.assert(:owner, %{
          predicate: "works_on",
          subject_id: pm.id,
          object_id: ctx.case_triage.id,
          project_id: ctx.triage.id
        })

      note!(ctx, ctx.poller, "Poll every 60 seconds")
      note!(ctx, ticket, "Moves the poller to Oban")
      note!(ctx, plan, "Lives in the vault")

      {:ok, view, _html} = live(ctx.conn, ~p"/projects/triage")
      html = render_async(view)

      assert ids_in_order(html, "sec-") ==
               ~w(sec-tickets sec-decisions sec-people sec-agents sec-artifacts sec-sources)

      refute has_element?(view, "#sec-conversations")
      refute has_element?(view, "#sec-people #fact-row-#{first.ref}")
      assert has_element?(view, "#sec-people #fact-row-#{second.ref} svg[data-kind=person]")
      assert has_element?(view, "#sec-people #fact-row-#{second.ref}", "Zuri Yale")
      refute has_element?(view, "#count-people")
      refute has_element?(view, "#sec-people #fact-row-#{agent_fact.ref}")
      assert has_element?(view, "#sec-agents #fact-row-#{agent_fact.ref}", "Triage PM")
      assert has_element?(view, "#sec-agents #fact-row-#{agent_fact.ref} svg[data-kind=agent]")
      refute has_element?(view, "#count-agents")
      assert has_element?(view, "#sec-decisions svg[data-kind=decision]")
      assert has_element?(view, "#sec-tickets svg[data-kind=ticket]")
      assert has_element?(view, "#sec-artifacts svg[data-kind=artifact]")
      assert has_element?(view, "#chat-lead[href='/chat/triage-pm']", "Chat with Triage PM")

      assert view
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("[data-kind=ink]")
             |> Enum.count() == 1

      assert has_element?(view, "#project-more-menu #edit-project[href='/projects/triage/edit']")
      assert has_element?(view, "#project-more-menu #menu-upload", "Upload")
      assert has_element?(view, "#project-more-menu #menu-refresh", "Reload project")
      assert has_element?(view, "#project-more-button[aria-controls=project-more-menu]")
    end

    @tag spec: "ontic.web.project.req.overview_sections"
    @tag spec: "ontic.web.project.req.fact_panel"
    test "Overview caps its first section page and opens facts beyond it", ctx do
      {:ok, domain} = node(ctx.triage, :domain, "Operations")
      reference = note!(ctx, domain, "Runbooks live here")
      facts = for i <- 1..46, do: note!(ctx, ctx.poller, "Decision note #{i}")
      earliest = hd(facts)
      latest = List.last(facts)

      {:ok, view, _} = live(ctx.conn, ~p"/projects/triage")
      render_async(view)
      assert has_element?(view, "#sec-reference #fact-row-#{reference.ref}")
      assert length(ids_in_order(render(view), "fact-row-")) == 6
      refute has_element?(view, "#count-decisions")
      assert has_element?(view, "#sec-decisions [id^=fact-row-]:first-child", latest.value)
      refute has_element?(view, "#fact-row-#{earliest.ref}")

      render_patch(view, "/projects/triage?fact=#{earliest.ref}")
      assert has_element?(view, "#fact-statement", earliest.value)
      refute has_element?(view, "#fact-panel h3", "Why")
      refute has_element?(view, "#fact-row-#{earliest.ref}")

      view |> element("#view-all-decisions") |> render_click()
      render_async(view)
      assert has_element?(view, "#truth-rows #fact-row-#{earliest.ref}")
      view |> form("#decision-search", decisions: %{q: "note 46"}) |> render_change()
      render_async(view)
      assert has_element?(view, "#truth-rows #fact-row-#{latest.ref}")
      refute has_element?(view, "#truth-rows #fact-row-#{earliest.ref}")
      view |> element("#decision-filter-history") |> render_click()
      render_async(view)
      assert has_element?(view, "#truth-empty")
    end

    @tag spec: "ontic.web.project.req.stats_links"
    @tag spec: "ontic.web.project.req.section_counts"
    test "each count links to its filter, which lists that many rows, and zero counts hide",
         ctx do
      facts =
        for i <- 1..5,
            do:
              note!(ctx, ctx.poller, "Unreviewed #{i}",
                sources: (i <= 3 && [slack("2.#{i}")]) || []
              )

      {:ok, a} = node(ctx.triage, :decision, "Release date")
      poll!(ctx, a, "Dec 12", actor: ctx.pm, sources: [slack("3.1")])
      poll!(ctx, a, "Dec 19", actor: ctx.pm)

      for i <- 1..2 do
        {:ok, d} = node(ctx.triage, :decision, "Decision #{i}")
        first = poll!(ctx, d, "#{i}0 seconds")
        {:ok, _} = Ontology.confirm(:owner, first.id)

        {:ok, _} =
          Ontology.replace(ctx.pm, first.id, %{value: "#{i}5 seconds"}, fetched(slack("4.#{i}")))
      end

      assert %{"unreviewed" => 5, "conflict" => 2, "changed" => 2} = Facts.stats(ctx.triage)
      {:ok, view, _} = live(ctx.conn, ~p"/projects/triage")
      render_async(view)

      assert has_element?(
               view,
               "#stat-unreviewed[href='/projects/triage?review=unreviewed']",
               "5"
             )

      assert has_element?(view, "#stat-conflict[href='/projects/triage?review=conflict']", "2")
      assert has_element?(view, "#stat-changed[href='/projects/triage?review=changed']", "2")
      refute has_element?(view, "#stat-gone")

      for {review, n} <- [{"unreviewed", 5}, {"conflict", 2}, {"changed", 2}] do
        view |> element("#stat-#{review}") |> render_click()
        render_async(view)

        assert view
               |> render()
               |> LazyHTML.from_fragment()
               |> LazyHTML.query("#review-rows [id^=fact-row-]")
               |> Enum.count() == n

        render_patch(view, ~p"/projects/triage")
        render_async(view)
      end

      assert length(facts) == 5

      triage_ops =
        Repo.one!(
          from s in Source,
            where: s.title == "#triage-ops" and fragment("?->>'ts' = ?", s.locator, "2.1")
        )

      assert has_element?(view, "#source-count-#{triage_ops.id}", "1 fact")
      view |> element("#source-count-#{triage_ops.id}") |> render_click()
      render_async(view)

      assert view
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("#review-rows [id^=fact-row-]")
             |> Enum.count() == 1
    end

    @tag spec: "ontic.web.project.req.review_filters"
    test "each filter lists exactly its facts, never a retired row, and a row opens its panel",
         ctx do
      {:ok, ticket} = node(ctx.triage, :ticket, "bw-7q2")
      unrev = note!(ctx, ctx.poller, "Polls every 45 seconds", sources: [slack("5.1")])
      gone = note!(ctx, ticket, "Needs a retry", sources: [bw("bw-7q2")])
      {:ok, _} = Ontology.confirm(:owner, gone.id)
      old = note!(ctx, ctx.poller, "Polls every 10 seconds", sources: [slack("5.1")])
      {:ok, _} = Ontology.correct(:owner, old.id, %{value: "Polls hourly"})

      [%{source: bw_source}] =
        Ontology.explain(gone.id, as: :owner) |> elem(1) |> Map.fetch!(:sources)

      gone!(bw_source.id)

      [%{source: ops}] =
        Ontology.explain(unrev.id, as: :owner) |> elem(1) |> Map.fetch!(:sources)

      {:ok, view, _} = live(ctx.conn, ~p"/projects/triage?review=unreviewed")
      render_async(view)
      assert has_element?(view, "#fact-row-#{unrev.ref}")
      refute has_element?(view, "#fact-row-#{gone.ref}")
      refute has_element?(view, "#fact-row-#{old.ref}")

      render_patch(view, ~p"/projects/triage?review=gone")
      render_async(view)
      assert has_element?(view, "#fact-row-#{gone.ref}")
      refute has_element?(view, "#fact-row-#{unrev.ref}")

      render_patch(view, "/projects/triage?source=#{ops.id}")
      render_async(view)
      assert has_element?(view, "#fact-row-#{unrev.ref}")
      refute has_element?(view, "#fact-row-#{old.ref}")

      view |> element("#fact-row-#{unrev.ref}") |> render_click()
      assert has_element?(view, "#fact-panel #fact-statement", "Polls every 45 seconds")
    end
  end

  ## Source names and section counts

  describe "source names" do
    setup :seeded

    @tag spec: "ontic.web.project.req.source_names"
    test "rows, the panel, Sources and a source's list read names and days, never an id", ctx do
      channel = %{
        kind: :slack_message,
        locator: %{channel: "C0BJ5MW8Y3Z", ts: "1792339200.000100"},
        title: "#support-triage",
        observed_at: ~U[2026-10-19 15:00:00Z]
      }

      dm = fn ts ->
        %{
          kind: :slack_message,
          locator: %{channel: "D0C77KN4DR8", ts: ts},
          observed_at: ~U[2026-10-29 15:00:00Z]
        }
      end

      fact = fn text, at, sources ->
        {:ok, %{fact: fact}} =
          Ontology.assert({:system, :fixture}, %{
            subject_id: ctx.poller.id,
            predicate: "note",
            value: text,
            project_id: ctx.triage.id,
            valid_from: at,
            sources: sources
          })

        fact
      end

      # The fact's own day (Oct 18) differs from its source's (Oct 19).
      policy = fact.("The policy tool lists org info", ~U[2026-10-18 15:00:00Z], [channel])

      cedar =
        fact.("Cedar covers JS and TS", ~U[2026-10-29 15:00:00Z], [
          dm.("1793289600.000100"),
          dm.("1793289700.000100")
        ])

      both =
        fact.("Cedar reads the policy tool", ~U[2026-10-29 15:00:00Z], [
          channel,
          dm.("1793289600.000100")
        ])

      {:ok, %{sources: cited}} = Ontology.explain(both.id, as: :owner)
      cited = Map.new(cited, &{&1.source.locator["channel"], &1.source})
      %{"C0BJ5MW8Y3Z" => channel_source, "D0C77KN4DR8" => dm_source} = cited

      no_ids = fn html ->
        text = html |> LazyHTML.from_fragment() |> LazyHTML.text()
        refute text =~ "C0BJ5MW8Y3Z"
        refute text =~ "D0C77KN4DR8"
      end

      {:ok, view, _html} = live(ctx.conn, ~p"/projects/triage")
      html = render_async(view)
      no_ids.(html)
      assert has_element?(view, "#fact-row-#{policy.ref}", "#support-triage, Oct 19")
      refute has_element?(view, "#fact-row-#{policy.ref}", "Oct 18")
      assert has_element?(view, "#fact-row-#{cedar.ref}", "Direct message, Oct 29")
      refute has_element?(view, "#fact-row-#{cedar.ref}", ~r/Direct message.*Direct message/s)

      assert has_element?(
               view,
               "#fact-row-#{both.ref}",
               ~r/(#support-triage, Oct 19|Direct message, Oct 29) and 1 more/
             )

      assert has_element?(view, "#source-row-#{channel_source.id}", "#support-triage, Oct 19")
      assert has_element?(view, "#source-row-#{dm_source.id}", "Direct message, Oct 29")

      {:ok, view, _html} = live(ctx.conn, "/projects/triage?fact=#{policy.ref}")
      html = render_async(view)
      no_ids.(html)
      assert has_element?(view, "#fact-source-#{channel_source.id}", "#support-triage")
      assert has_element?(view, "#fact-source-#{channel_source.id}", "Oct 19")

      {:ok, view, _html} = live(ctx.conn, "/projects/triage?source=#{dm_source.id}")
      html = render_async(view)
      no_ids.(html)

      assert has_element?(
               view,
               "#review-title",
               ~r/^\s*2 facts from a direct message, Oct 29\s*$/
             )

      {:ok, view, _} = live(ctx.conn, "/projects/triage?review=conflict&source=#{dm_source.id}")
      render_async(view)

      assert has_element?(
               view,
               "#review-title",
               ~r/^\s*No facts in conflict from a direct message, Oct 29\s*$/
             )

      refute has_element?(view, "#review-list", ~r/No facts in conflict.*No facts in conflict/s)
    end
  end

  ## The fact panel

  describe "the fact panel" do
    setup :seeded

    setup ctx do
      upload = upload!(ctx.triage, "teams-2026-11-18.vtt", String.duplicate("WEBVTT line\n", 400))

      fact =
        note!(ctx, ctx.poller, "The Salesforce poller polls every 45 seconds",
          sources: [
            slack("1732112345.000100", "poller runs every 45s for now"),
            %{
              kind: :upload,
              locator: %{upload_id: upload.id, offset: 1840},
              title: "teams-2026-11-18.vtt",
              excerpt: "every 45 seconds"
            },
            bw("bw-7q2")
          ]
        )

      {:ok, %{sources: sources}} = Ontology.explain(fact.id, as: :owner)
      bw_source = Enum.find_value(sources, &(&1.source.kind == :bw_ticket && &1.source))
      gone!(bw_source.id)
      %{fact: fact, sources: Map.new(sources, &{&1.source.kind, &1.source}), upload: upload}
    end

    @tag spec: "ontic.web.project.req.fact_panel"
    @tag spec: "ontic.web.shell.req.current_state"
    test "?fact= shows the statement, every source with Open, the gone mark, History and Links",
         ctx do
      {:ok, zuri} = node(ctx.triage, :person, "Zuri Yale")

      {:ok, _} =
        Ontology.assert({:system, :fixture}, %{
          subject_id: ctx.poller.id,
          predicate: "relates_to",
          object_id: zuri.id,
          project_id: ctx.triage.id
        })

      {:ok, view, _} = live(ctx.conn, "/projects/triage?fact=#{ctx.fact.ref}")
      render_async(view)

      assert has_element?(
               view,
               "#fact-statement",
               "Salesforce poller note: The Salesforce poller polls every 45 seconds"
             )

      # The open fact's row is the selected one: aria-current and the ink
      # bar, never a ring or a fill a hover could match.
      row = "#fact-row-#{ctx.fact.ref}"
      assert has_element?(view, row <> "[aria-current=true][class*='current:before:bg-ink']")
      refute has_element?(view, row <> "[class*='ring-line']")

      assert view
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("[id^=fact-row-][aria-current]")
             |> Enum.count() == 1

      assert has_element?(view, "#fact-review", "Unreviewed")

      slack_src = ctx.sources.slack_message
      upload_src = ctx.sources.upload
      bw_src = ctx.sources.bw_ticket

      assert has_element?(view, "#fact-source-#{slack_src.id}", "#triage-ops")

      assert has_element?(
               view,
               "#fact-source-#{slack_src.id} blockquote",
               "poller runs every 45s for now"
             )

      assert has_element?(view, "#source-open-#{slack_src.id}[href^='https://slack.example/']")

      assert has_element?(
               view,
               "#source-open-#{upload_src.id}[href='/files/#{upload_src.id}#o-1840']"
             )

      assert has_element?(view, "#source-gone-#{bw_src.id}", "Source gone")
      refute has_element?(view, "#source-open-#{bw_src.id}")
      assert has_element?(view, "#fact-history")
      assert has_element?(view, "#fact-links", "Zuri Yale")

      view |> element("#fact-links a", "Zuri Yale") |> render_click()
      assert has_element?(view, "#fact-statement", "Salesforce poller relates to Zuri Yale")
    end

    @tag spec: ["ontic.web.project.req.confirm", "ontic.web.shell.req.toast_undo"]
    test "Confirm commits one change by the owner for that fact alone, and a confirmed fact has no Confirm",
         ctx do
      fact = note!(ctx, ctx.poller, "Polls every minute.")
      other = note!(ctx, ctx.poller, "Another unreviewed fact")
      {:ok, view, _} = live(ctx.conn, "/projects/triage?fact=#{fact.ref}")
      render_async(view)
      before = count("changes")

      view |> element("#fact-confirm") |> render_click()

      assert changes_since(before) == 1
      assert %Fact{review: :confirmed} = Repo.get!(Fact, fact.id)
      assert %Fact{review: :unreviewed} = Repo.get!(Fact, other.id)

      assert hd(Repo.all(from c in Change, order_by: [desc: c.at], limit: 1)).actor_kind ==
               :owner

      refute has_element?(view, "#fact-confirm")
      # The fact toast stacks in the shell's #toasts with the flash.
      assert has_element?(view, "#toasts #fact-toast #fact-toast-undo", "Undo")
      assert has_element?(view, "#fact-toast", ~r/Polls every minute\.(?!\.)/)
    end

    @tag spec: "ontic.web.project.req.correct"
    @tag spec: "ontic.web.project.req.history_names"
    test "Save correction writes a confirmed row, retires the old and names the owner in History",
         ctx do
      {:ok, zuri} = node(ctx.triage, :person, "Zuri Yale")

      {:ok, %{fact: stake}} =
        Ontology.assert({:backfill, Ecto.UUID.generate()}, %{
          subject_id: ctx.poller.id,
          predicate: "relates_to",
          object_id: zuri.id,
          project_id: ctx.triage.id
        })

      {:ok, view, _} = live(ctx.conn, "/projects/triage?fact=#{stake.ref}")
      render_async(view)
      view |> element("#fact-correct") |> render_click()
      assert has_element?(view, "#correct-value[value='Zuri Yale']")

      view |> form("#correct-form", correction: %{value: "Priya Shah"}) |> render_submit()

      assert %Fact{retired_at: %DateTime{}, review: :corrected} = Repo.get!(Fact, stake.id)
      assert has_element?(view, "#fact-statement", "Priya Shah")
      assert has_element?(view, "#fact-review", "Confirmed")
      refute has_element?(view, "#fact-row-#{stake.ref}")
      assert has_element?(view, "#sec-decisions [aria-current='true']", "Priya Shah")

      [last | _] =
        view
        |> render_async()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#fact-history li")
        |> Enum.reverse()

      text = LazyHTML.text(last)
      assert text =~ "You"
      assert text =~ "Zuri Yale"
      assert text =~ "Priya Shah"
    end

    @tag spec: "ontic.web.project.req.fact_undo"
    test "Undo after a correction and after a confirm names the undone change and puts each back",
         ctx do
      other = note!(ctx, ctx.poller, "Polls on weekends too")
      {:ok, view, _} = live(ctx.conn, "/projects/triage?fact=#{ctx.fact.ref}")
      render_async(view)

      view |> element("#fact-correct") |> render_click()

      view
      |> form("#correct-form", correction: %{value: "Polls every 60 seconds"})
      |> render_submit()

      action = Repo.one(from c in Change, order_by: [desc: c.at], limit: 1)
      view |> element("#fact-toast-undo") |> render_click()

      undo = Repo.one(from c in Change, order_by: [desc: c.at], limit: 1)
      assert undo.undoes_change_id == action.id
      assert %Fact{retired_at: nil, review: :unreviewed} = Repo.get!(Fact, ctx.fact.id)

      render_patch(view, "/projects/triage?fact=#{other.ref}")
      view |> element("#fact-confirm") |> render_click()
      confirm = Repo.one(from c in Change, order_by: [desc: c.at], limit: 1)
      view |> element("#fact-toast-undo") |> render_click()

      assert Repo.one(from c in Change, order_by: [desc: c.at], limit: 1).undoes_change_id ==
               confirm.id

      assert %Fact{review: :unreviewed} = Repo.get!(Fact, other.id)

      history =
        view
        |> render_async()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#fact-history li")
        |> Enum.map(&LazyHTML.text/1)

      assert Enum.any?(history, &(&1 =~ "Confirmed Polls on weekends too"))
      assert Enum.any?(history, &(&1 =~ "Undid: Confirmed Polls on weekends too"))
    end

    @tag spec: "ontic.web.project.req.phone_sheet"
    @tag spec: "ontic.web.shell.req.placement"
    @tag spec: "ontic.web.shell.req.sheets_and_menus"
    test "the panel is a sheet with a grab bar, a fixed header, a scrolling body and 44 px pinned actions; Back closes it",
         ctx do
      {:ok, view, _} = live(ctx.conn, "/projects/triage?fact=#{ctx.fact.ref}")
      render_async(view)

      [panel] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#fact-panel")
        |> Enum.to_list()

      # The shared sheet's hook, which opens it at 64 percent and drags it.
      assert [hook] = LazyHTML.attribute(panel, "phx-hook")
      assert hook =~ "Overlay"
      assert LazyHTML.attribute(panel, "data-detents") == ["medium large"]

      # Over the page on a narrow desk, inline beside the rows only from the
      # panel breakpoint, where they keep about 480 px.
      assert [class] = LazyHTML.attribute(panel, "class")
      assert class =~ "desk:fixed" and class =~ "panel:sticky"
      refute class =~ "desk:sticky"
      assert has_element?(view, "#fact-panel [data-sheet-grab]")
      assert has_element?(view, "#fact-panel #fact-panel-head")
      assert has_element?(view, "#fact-panel #fact-panel-body.overflow-y-auto")
      assert has_element?(view, "#fact-actions.grid.auto-cols-fr.grid-flow-col")

      for id <- ~w(fact-confirm fact-correct) do
        [button] =
          view
          |> render()
          |> LazyHTML.from_fragment()
          |> LazyHTML.query("#fact-actions #" <> id)
          |> Enum.to_list()

        assert hd(LazyHTML.attribute(button, "class")) =~ "max-desk:min-h-(--o-hit)"
      end

      assert has_element?(view, "#fact-panel[phx-hook$=Overlay][data-state=open]")
      assert has_element?(view, "#fact-panel-scrim.layer-sheet")
      assert has_element?(view, "#fact-panel[data-close*='/projects/triage']")
      render_patch(view, ~p"/projects/triage")
      refute has_element?(view, "#fact-panel")
    end
  end

  describe "a conflict in the fact panel" do
    setup :seeded

    @org_live "Live since 10-17 with all 80 UF and CF client pages, 13 days before the 10-30 target"
    @org_shipped "Shipped to prod on Cedar 0.98.0, live in the prod Slack app since 10:27Z on 2026-10-17; epic cedar-srj closed. Only Owner and Zuri can use it."
    @janet_idle "Idle since Wed 2026-09-09 22:26 UTC (18:26 EDT); no suggestions written since. Reason unknown, ask Zuri."
    @janet_stopped "Stopped writing suggestions since Wed Sep 9 (about 1,700 in Aug–Sep before); cause unknown, to ask Zuri"

    defp status!(ctx, name, value, at, sources) do
      {:ok, subject} = node(ctx.triage, :decision, name)

      {:ok, %{fact: fact}} =
        Ontology.assert({:system, :fixture}, %{
          subject_id: subject.id,
          predicate: "status",
          value: value,
          project_id: ctx.triage.id,
          valid_from: at,
          sources: sources
        })

      fact
    end

    defp standing(fact) do
      Repo.all(
        from f in Fact,
          where:
            f.subject_id == ^fact.subject_id and f.predicate == ^fact.predicate and
              is_nil(f.retired_at) and f.status != :replaced
      )
    end

    @tag spec: "ontic.attention.conflict_object"
    @tag spec: "ontic.attention.scn.combine_in_fact_panel"
    test "Combine and Keep this one resolve the conflict from the fact panel", ctx do
      archive = %{kind: :archive_turn, locator: %{archive: "triage-chief", chunk: 12}}
      live = status!(ctx, "/expense-policy", @org_live, ~U[2026-10-18 15:00:00Z], [slack("8.1")])
      shipped = status!(ctx, "/expense-policy", @org_shipped, ~U[2026-10-17 15:00:00Z], [archive])

      {:ok, view, _} = live(ctx.conn, "/projects/triage?fact=#{live.ref}")
      render_async(view)
      card = view |> element("#fact-conflict") |> render()
      refute card =~ ~r/\bf-[0-9a-z]{7}\b/
      assert has_element?(view, "#fact-conflict-from-a", "Slack, Oct 18")

      # The conflict heads the panel, the open fact's side carries the bar,
      # and the review state shows only on the sides.
      assert view |> element("#fact-statement") |> render() =~ "/expense-policy status"
      refute view |> element("#fact-statement") |> render() =~ @org_live
      refute has_element?(view, "#fact-review")
      assert has_element?(view, "#fact-conflict-side-a[aria-current=true]")
      refute has_element?(view, "#fact-conflict-side-b[aria-current]")
      refute has_element?(view, "#fact-panel [data-intent=primary]")

      assert has_element?(view, "#fact-conflict-from-b", "Archived conversation, Oct 17")
      assert has_element?(view, "#fact-conflict-keep-both")

      view |> element("#fact-conflict-combine") |> render_click()
      draft = @org_shipped <> " " <> @org_live <> "."
      assert has_element?(view, "textarea#fact-conflict-combine-text", draft)
      assert has_element?(view, "#fact-conflict-combine-save", "Save status")

      view |> form("#fact-conflict-combine-form", %{"text" => draft}) |> render_submit()
      assert [%Fact{review: :confirmed, value: ^draft} = combined] = standing(live)
      assert_patch(view, "/projects/triage?fact=#{combined.ref}")
      refute has_element?(view, "#fact-conflict")
      assert has_element?(view, "#fact-toast", "Combined into one status.")
      assert Repo.get!(Fact, shipped.id).replaced_by_id == combined.id
      assert has_element?(view, "#fact-row-#{combined.ref}[aria-current='true']")
      refute has_element?(view, "#fact-row-#{live.ref}")

      idle = status!(ctx, "Janet", @janet_idle, nil, [])
      stopped = status!(ctx, "Janet", @janet_stopped, ~U[2026-09-10 15:00:00Z], [slack("8.2")])
      render_patch(view, "/projects/triage?fact=#{idle.ref}")
      view |> element("#fact-conflict-keep-b") |> render_click()
      assert_patch(view, "/projects/triage?fact=#{stopped.ref}")
      assert [%Fact{id: id}] = standing(idle)
      assert id == stopped.id
      assert has_element?(view, "#fact-row-#{stopped.ref}[aria-current='true']", @janet_stopped)
      refute has_element?(view, "#fact-row-#{idle.ref}")
    end
  end

  describe "Retract" do
    setup :seeded

    @tag spec: "ontic.web.project.req.fact_retract"
    test "Retract takes a wrong value back, puts back what it replaced, and the panel says Retracted",
         ctx do
      sixty = poll!(ctx, ctx.poller, "60 seconds", at: ~U[2026-11-01 00:00:00.000000Z])

      {:ok, %{fact: wrong}} =
        Ontology.replace(
          :owner,
          sixty.id,
          %{value: "90 seconds", valid_from: ~U[2026-11-05 00:00:00.000000Z]},
          nil
        )

      {:ok, view, _} = live(ctx.conn, ~p"/projects/triage?fact=#{wrong.ref}")
      render_async(view)
      assert has_element?(view, "#fact-retract", "Retract")

      view |> element("#fact-retract") |> render_click()
      assert has_element?(view, "#fact-toast-text", "Retracted 90 seconds.")
      assert has_element?(view, "#fact-review", "Retracted")
      refute has_element?(view, "#fact-retract")
      refute has_element?(view, "#fact-now")
      assert %Fact{status: :current} = Repo.reload!(sixty)

      view |> element("#fact-toast-undo") |> render_click()
      assert %Fact{retired_at: nil, end_reason: nil} = Repo.reload!(wrong)
      assert %Fact{status: :replaced} = Repo.reload!(sixty)
    end
  end

  describe "Override" do
    setup :seeded

    @tag spec: "ontic.web.project.req.override"
    @tag spec: "ontic.ontology.req.confirmed_fact_change_needs_evidence"
    test "Override restores the value the agent's change replaced, and settles an open conflict",
         ctx do
      sixty = poll!(ctx, ctx.poller, "60 seconds", at: ~U[2026-11-01 00:00:00.000000Z])
      {:ok, _} = Ontology.confirm(:owner, sixty.id)

      {:ok, %{fact: ninety}} =
        Ontology.replace(
          ctx.pm,
          sixty.id,
          %{value: "90 seconds", valid_from: ~U[2026-11-20 00:00:00.000000Z]},
          fetched(slack("7.1"))
        )

      # An older value lands late: it reads replaced by the agent's fact too.
      {:ok, %{fact: late}} =
        Ontology.replace(
          ctx.pm,
          ninety.id,
          %{value: "45 seconds", valid_from: ~U[2026-11-10 00:00:00.000000Z]},
          fetched(slack("7.2"))
        )

      assert %Fact{status: :replaced, replaced_by_id: by} = Repo.get!(Fact, late.id)
      assert by == ninety.id

      assert {:ok, kept} = Ontology.override(:owner, ninety.id)
      assert kept.id == sixty.id

      {:ok, other} = node(ctx.triage, :decision, "Retry policy")
      three = poll!(ctx, other, "3 tries", at: ~U[2026-11-01 00:00:00.000000Z])
      {:ok, _} = Ontology.confirm(:owner, three.id)

      {:ok, %{fact: five}} =
        Ontology.replace(ctx.pm, three.id, %{value: "5 tries"}, fetched(slack("7.3")))

      {:ok, %{outcome: :conflict, fact: seven}} =
        Ontology.assert(ctx.pm, %{
          subject_id: other.id,
          predicate: "poll_interval_plive",
          value: "7 tries",
          project_id: ctx.triage.id
        })

      {:ok, view, _} = live(ctx.conn, ~p"/projects/triage?fact=#{five.ref}")
      render_async(view)
      view |> element("#fact-override") |> render_click()

      assert %Fact{status: :current, replaced_by_id: nil} = Repo.reload!(three)
      assert %Fact{status: :replaced, review: :overridden} = Repo.reload!(five)
      assert %Fact{status: :replaced, end_reason: :conflict_lost} = Repo.reload!(seven)

      refute Repo.exists?(
               from c in Ontic.Ontology.Conflict,
                 where: c.status == :open and (c.fact_a_id == ^five.id or c.fact_b_id == ^five.id)
             )

      # Undo opens the conflict again.
      view |> element("#fact-toast-undo") |> render_click()
      assert %Fact{status: :conflict} = Repo.reload!(five)
      assert %Fact{status: :conflict} = Repo.reload!(seven)
    end
  end

  ## Confirm these N

  describe "Confirm these N" do
    setup :seeded

    @tag spec: "ontic.web.project.req.confirm"
    test "a filtered unreviewed list confirms exactly its facts in one change, and one Undo returns them",
         ctx do
      from_slack =
        for i <- 1..5, do: note!(ctx, ctx.poller, "From Slack #{i}", sources: [slack("8.1")])

      rest = for i <- 1..7, do: note!(ctx, ctx.poller, "Elsewhere #{i}")

      [%{source: s}] =
        Ontology.explain(hd(from_slack).id, as: :owner) |> elem(1) |> Map.fetch!(:sources)

      {:ok, view, _} = live(ctx.conn, "/projects/triage?review=unreviewed&source=#{s.id}")
      render_async(view)
      assert has_element?(view, "#confirm-these", "Confirm these 5")
      before = count("changes")

      view |> element("#confirm-these") |> render_click()

      assert changes_since(before) == 1
      assert Enum.all?(from_slack, &(Repo.get!(Fact, &1.id).review == :confirmed))
      assert Enum.all?(rest, &(Repo.get!(Fact, &1.id).review == :unreviewed))

      assert hd(Repo.all(from c in Change, order_by: [desc: c.at], limit: 1)).actor_kind ==
               :owner

      view |> element("#fact-toast-undo") |> render_click()
      assert changes_since(before) == 2
      assert Enum.all?(from_slack, &(Repo.get!(Fact, &1.id).review == :unreviewed))

      render_patch(view, ~p"/projects/triage?review=unreviewed")
      render_async(view)
      assert has_element?(view, "#confirm-these", "Confirm these 12")
    end
  end

  ## Chips

  describe "citation chips" do
    setup :seeded

    @tag spec: "ontic.web.project.req.chip_states"
    test "dashed, solid, corrected, struck, gone and unknown, each 44 px tall on the phone",
         ctx do
      unrev = note!(ctx, ctx.poller, "Unreviewed", sources: [bw("bw-7q2")])
      solid = note!(ctx, ctx.poller, "Confirmed")
      {:ok, _} = Ontology.confirm(:owner, solid.id)
      wrong = note!(ctx, ctx.poller, "Zuri Yale")
      {:ok, %{fact: right}} = Ontology.correct(:owner, wrong.id, %{value: "Priya Shah"})
      old = poll!(ctx, ctx.poller, "30 seconds", at: ~U[2026-10-01 00:00:00.000000Z])
      {:ok, _} = Ontology.replace({:system, :fixture}, old.id, %{value: "60 seconds"}, nil)
      gone = note!(ctx, ctx.poller, "Gone", sources: [bw("bw-9k1")])
      [%{source: src}] = Ontology.explain(gone.id, as: :owner) |> elem(1) |> Map.fetch!(:sources)
      gone!(src.id)

      chip = fn fact, label, now ->
        fact = fact && Ontology.get(fact.ref, as: :owner) |> elem(1)
        ref = (fact && fact.ref) || "f-zz9q4kq"

        %{
          ref: ref,
          fact: fact,
          label: label,
          now: now,
          href: "/projects/triage?fact=" <> ref,
          id: nil,
          __changed__: nil
        }
        |> FactComponents.chip()
        |> rendered_to_string()
        |> LazyHTML.from_fragment()
      end

      first = chip.(unrev, "bw-7q2 comments", nil)
      assert LazyHTML.text(first) =~ "bw-7q2 comments"
      assert first |> LazyHTML.query("[data-chip=unreviewed].border-dashed") |> Enum.count() == 1

      assert chip.(solid, "Slack", nil) |> LazyHTML.query("[data-chip=solid]") |> Enum.count() ==
               1

      assert chip.(wrong, "Slack", "Priya Shah") |> LazyHTML.text() =~
               "Changed to Priya Shah"

      assert right.value == "Priya Shah"

      assert chip.(old, "Slack", nil)
             |> LazyHTML.query("[data-chip=replaced] .line-through")
             |> Enum.count() == 1

      assert chip.(gone, "bw-9k1 comments", nil)
             |> LazyHTML.query("path[d='M3 13L13 3']")
             |> Enum.count() == 1

      unknown = chip.(nil, nil, nil)
      assert LazyHTML.text(unknown) =~ ~r/Unknown fact\s+f-zz9q4kq/
      # Quiet graphite behind a slashed glyph: an unresolved citation is not a failure.
      assert unknown |> LazyHTML.query("[data-chip=unknown].text-graphite") |> Enum.count() == 1
      assert unknown |> LazyHTML.query(".hero-no-symbol-micro") |> Enum.count() == 1
      assert unknown |> LazyHTML.query(".text-stuck-ink") |> Enum.count() == 0
      assert unknown |> LazyHTML.query("a") |> Enum.count() == 0

      for fact <- [unrev, solid, nil] do
        [root] = chip.(fact, "x", nil) |> LazyHTML.query("[data-chip]") |> Enum.to_list()
        # 24 px in its line; o-chip's ring takes a 44 px tap on the phone.
        assert hd(LazyHTML.attribute(root, "class")) =~ "o-chip"
      end
    end
  end

  ## Uploads

  describe "uploads" do
    setup :seeded

    @tag spec: "ontic.web.project.req.uploads"
    test "a .vtt and a .docx land in the uploads dir with one row and one upload source each", %{
      conn: conn,
      triage: triage
    } do
      {:ok, view, _} = live(conn, ~p"/projects/triage")
      render_async(view)
      vtt = "WEBVTT\n\n" <> String.duplicate("00:00.000 --> 00:01.000\nPoller talk\n", 100)
      docx = :crypto.strong_rand_bytes(4096)

      for {name, content, type} <- [
            {"teams-2026-11-18.vtt", vtt, "text/vtt"},
            {"notes.docx", docx,
             "application/vnd.openxmlformats-officedocument.wordprocessingml.document"}
          ] do
        input =
          file_input(view, "#upload-form", :transcript, [
            %{name: name, content: content, type: type}
          ])

        assert render_upload(input, name, 50) =~ "50%"
        assert render_upload(input, name, 50) =~ "Uploaded #{name}."
      end

      dir = Paths.uploads_dir("triage")

      for {name, content} <- [{"teams-2026-11-18.vtt", vtt}, {"notes.docx", docx}] do
        upload =
          Repo.one!(
            from u in Ontic.Uploads.Upload, where: u.name == ^name and u.project_id == ^triage.id
          )

        assert Path.dirname(upload.path) == dir
        assert Path.basename(upload.path) =~ ~r/\A[0-9a-f-]{36}-#{Regex.escape(name)}\z/
        assert File.read!(upload.path) == content
        assert upload.size == byte_size(content)
        assert upload.sha256 == :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)

        assert [%Source{kind: :upload}] =
                 Repo.all(from s in Source, where: s.id == ^upload.source_id)
      end
    end

    @tag spec: "ontic.web.project.req.uploads"
    test "a .pdf is stored and Ontic says it cannot read it, and a transcript of any size is stored",
         %{conn: conn, triage: triage} do
      {:ok, view, _} = live(conn, ~p"/projects/triage")
      render_async(view)

      pdf =
        file_input(view, "#upload-form", :transcript, [
          %{name: "deck.pdf", content: "%PDF-1.4" <> <<0, 255>>, type: "application/pdf"}
        ])

      assert render_upload(pdf, "deck.pdf") =~
               "Uploaded deck.pdf. Ontic can&#39;t read this kind of file, so it finds no facts in it."

      deck = Repo.one!(from u in Ontic.Uploads.Upload, where: u.name == "deck.pdf")
      assert File.read!(deck.path) == "%PDF-1.4" <> <<0, 255>>
      refute Ontic.Sources.readable?(deck.path)

      big = :binary.copy("a", 21 * 1024 * 1024)

      vtt =
        file_input(view, "#upload-form", :transcript, [
          %{name: "allhands.vtt", content: big, type: "text/vtt"}
        ])

      assert render_upload(vtt, "allhands.vtt") =~ "Uploaded allhands.vtt."

      upload =
        Repo.one!(
          from u in Ontic.Uploads.Upload,
            where: u.name == "allhands.vtt" and u.project_id == ^triage.id
        )

      assert upload.size == byte_size(big)
      assert File.stat!(upload.path).size == byte_size(big)
    end
  end

  ## Live updates

  describe "live updates" do
    setup :seeded

    @tag spec: "ontic.web.project.req.live_updates"
    test "a commit elsewhere re-renders the stats, the rows and the open panel", ctx do
      facts = for i <- 1..5, do: note!(ctx, ctx.poller, "Fact #{i}")
      open = hd(facts)
      {:ok, view, _} = live(ctx.conn, "/projects/triage?fact=#{open.ref}")
      render_async(view)
      assert has_element?(view, "#stat-unreviewed", "5")

      fresh = note!(ctx, ctx.poller, "Said in a turn", actor: ctx.pm)

      {:ok, %{fact: corrected}} =
        Ontology.correct(:owner, open.id, %{value: "Fact 1, corrected"})

      notify = fn tables ->
        send(view.pid, {:ledger_changed, %{change_id: Ecto.UUID.generate(), tables: tables}})
        :sys.get_state(view.pid).socket.private[:project_refresh]
      end

      assert notify.(["archives", "eval_rehearsal_questions", "eval_slides"]) == nil
      assert {token, timer, _} = notify.(["facts"])
      assert {^token, ^timer, _} = notify.(["fact_sources"])
      refute has_element?(view, "#fact-row-#{fresh.ref}")
      flush_refresh(view)
      assert_patch(view, "/projects/triage?fact=#{corrected.ref}")
      assert :sys.get_state(view.pid).socket.private[:project_refresh] == nil

      assert has_element?(view, "#stat-unreviewed", "5")
      assert has_element?(view, "#fact-row-#{fresh.ref}")
      assert has_element?(view, "#fact-statement", "Fact 1, corrected")
      assert has_element?(view, "#fact-review", "Confirmed")
      assert corrected.review == :confirmed
      render_async(view)
      GenServer.stop(view.pid)
    end
  end

  ## Nav

  describe "nav" do
    setup :seeded

    @tag spec: "ontic.web.project.req.nav"
    test "parents, via links, lit place and project, and crumbs on every action", ctx do
      upload =
        Ontic.Uploads.store(:owner, ctx.triage, tmp_file!("t.vtt", "WEBVTT"), "t.vtt") |> elem(1)

      fact = note!(ctx, ctx.poller, "Cites the upload", sources: [%{source_id: upload.source.id}])

      assert Nav.parent("/projects/:slug") == %{place: :projects, via: "project-row-triage"}
      assert Nav.parent("/projects/new") == %{place: :projects, via: "new-project"}
      assert %{via: "edit-project", from: "/projects/triage"} = Nav.parent("/projects/:slug/edit")
      assert %{place: :projects} = Nav.parent("/files/:source_id")

      {:ok, list, _} = live(ctx.conn, ~p"/projects")
      assert has_element?(list, "#project-row-triage")
      assert has_element?(list, "#new-project")
      assert has_element?(list, "#nav-projects[aria-current=page]")

      {:ok, page, _} = live(ctx.conn, ~p"/projects/triage")
      render_async(page)
      assert has_element?(page, "#edit-project")
      assert has_element?(page, "#tab-handover")
      assert has_element?(page, "#nav-projects-triage[aria-current=page]")
      assert has_element?(page, "#crumbs", "Projects")
      assert has_element?(page, "#crumbs [aria-current=page]", "Support triage")

      render_patch(page, "/projects/triage?fact=#{fact.ref}")

      assert has_element?(
               page,
               "#source-open-#{upload.source.id}[href='/files/#{upload.source.id}']"
             )

      assert Nav.active(ProjectLive, :index, %{}) == :projects
      assert Nav.active(ProjectLive, :new, %{}) == :projects
      assert Nav.active(ProjectLive, :show, %{"slug" => "triage"}) == {:projects, "triage"}
      assert Nav.active(ProjectLive, :edit, %{"slug" => "triage"}) == {:projects, "triage"}

      labels = fn action, params ->
        ProjectLive |> Nav.crumbs(action, params) |> Enum.map_join(" / ", & &1.label)
      end

      assert labels.(:show, %{"slug" => "triage"}) == "Projects / Support triage"
      assert labels.(:edit, %{"slug" => "triage"}) == "Projects / Support triage / Edit"
      assert labels.(:new, %{}) == "Projects / New project"

      {:ok, edit, _} = live(ctx.conn, ~p"/projects/triage/edit")
      assert has_element?(edit, "#nav-projects-triage[aria-current=page]")
      {:ok, new, _} = live(ctx.conn, ~p"/projects/new")
      assert has_element?(new, "#nav-projects[aria-current=page]")
    end
  end

  ## Handover

  describe "the Handover tab" do
    setup :seeded

    setup do
      downloads = Paths.downloads_dir()
      File.rm_rf!(downloads)
      File.mkdir_p!(downloads)
      archive = Paths.archive_dir("triage")
      on_exit(fn -> File.rm_rf(archive) end)
      File.rm_rf!(archive)
      %{downloads: downloads}
    end

    @tag spec: "ontic.handover.questions_saved"
    @tag spec: "ontic.handover.tab_shown_with_handover_from"
    @tag spec: "ontic.handover.rows_in_order"
    test "six fields save six questions; the tenth saves the set and settles Write in the same change",
         %{conn: conn, triage: triage} do
      {:ok, view, _} = live(conn, ~p"/projects/triage?tab=handover")
      render_async(view)
      six = Map.new(1..6, &{"#{&1}", "Question #{&1}?"})

      view |> form("#questions-form", questions: six) |> render_submit()
      questions = Handover.questions(triage)
      assert questions |> Map.keys() |> Enum.sort() == Enum.to_list(1..6)
      assert has_element?(view, "#questions-count", "6 of 10 written")
      refute has_element?(view, "#questions-saved")
      assert [write] = Handover.items(triage, :questions)

      ten =
        six
        |> Map.put("3", "Who owns the Salesforce poller now?")
        |> Map.merge(Map.new(7..10, &{"#{&1}", "Question #{&1}?"}))

      view |> form("#questions-form", questions: ten) |> render_submit()

      questions = Handover.questions(triage)
      assert map_size(questions) == 10
      assert questions[3].text == "Who owns the Salesforce poller now?"

      assert has_element?(
               view,
               "#questions-saved",
               "Hidden from agents until the acceptance run."
             )

      assert has_element?(view, "#hs-questions-lamp", "Done")

      settled = Pending.get(write.id)
      assert settled.status == :settled
      q10 = questions[10]

      %{rows: [[change_id]]} =
        Repo.query!(
          "SELECT change_id FROM change_rows WHERE table_name = 'eval_questions' AND row_id = $1",
          [q10.id]
        )

      assert Ecto.UUID.cast!(change_id) == settled.settled_change_id
      refute settled.summary =~ "Question"
      assert [_archive_item] = Handover.items(triage)
    end

    @tag spec: "ontic.handover.archive_import"
    @tag spec: "ontic.handover.step_items_on_home"
    test "Import copies the picked .jsonl files, freezes them and refuses the same bytes again",
         ctx do
      a = jsonl!(ctx.downloads, "triage-chief-a.jsonl", 3)
      jsonl!(ctx.downloads, "triage-chief-b.jsonl", 2)
      File.write!(Path.join(ctx.downloads, "notes.txt"), "not an archive")

      {:ok, view, _} = live(ctx.conn, ~p"/projects/triage?tab=handover")
      render_async(view)
      assert has_element?(view, "#downloads", "triage-chief-a.jsonl")
      assert has_element?(view, "#downloads", "triage-chief-b.jsonl")
      refute has_element?(view, "#downloads", "notes.txt")

      picked = %{"files" => ["triage-chief-a.jsonl", "triage-chief-b.jsonl"]}
      view |> form("#import-form", import: picked) |> render_change()
      assert has_element?(view, "#import-archive", "Import 2 files")
      view |> form("#import-form", import: picked) |> render_submit()
      render_async(view)

      archive = Archive.for_project(ctx.triage)

      assert Enum.map(archive.files, & &1.name) == [
               "triage-chief-a.jsonl",
               "triage-chief-b.jsonl"
             ]

      assert archive.record_count == 5

      for file <- archive.files do
        assert Path.dirname(file.path) == Paths.archive_dir("triage")
        assert File.stat!(file.path).mode |> Bitwise.band(0o777) == 0o444
        assert_received {:frozen, path} when path == file.path
      end

      assert has_element?(view, "#hs-archive", "2 files from Nov")
      refute has_element?(view, "#hs-archive", "5 records")
      assert has_element?(view, "#archive-summary")
      refute has_element?(view, "#archive-summary", "in total")
      assert Handover.items(ctx.triage, :archive) == []

      archives = count("archives")

      view
      |> form("#import-form", import: %{"files" => ["triage-chief-a.jsonl"]})
      |> render_submit()

      render_async(view)

      imported = archive.files |> hd() |> Map.fetch!(:inserted_at)

      assert has_element?(
               view,
               "#archive-error",
               "You imported a file with the same content on #{OnticWeb.ProjectComponents.day(imported)}. Nothing changed."
             )

      assert count("archives") == archives

      assert File.ls!(Paths.archive_dir("triage")) |> Enum.sort() == [
               "triage-chief-a.jsonl",
               "triage-chief-b.jsonl"
             ]

      assert File.read!(a) =~ "triage-chief-a.jsonl 1"
    end
  end

  describe "fact authoring, session context cue and project autonomy" do
    @tag spec: "ontic.web.project.req.fact_authoring_and_autonomy"
    test "authors a confirmed fact via FactAuthorSheet with Undo toast and shows session context provenance cue",
         %{conn: conn} do
      u = System.unique_integer([:positive])
      {:ok, project} = Projects.create(:owner, %{name: "Author #{u}", domain: :work})
      value = "deploys only on weekdays #{u}"

      {:ok, view, _html} = live(conn, ~p"/projects/#{project.slug}")
      render_async(view)

      assert has_element?(view, "#project-memory-actions")
      assert has_element?(view, "#project-add-fact")
      assert has_element?(view, "#project-add-decision")

      view |> element("#project-add-fact") |> render_click()
      assert has_element?(view, "#fact-author-sheet")

      view
      |> form("#fact-author-form", %{
        "author" => %{
          "project_id" => project.id,
          "subject_kind" => "note",
          "subject_name" => "Release cadence #{u}",
          "predicate" => "note",
          "value" => value
        }
      })
      |> render_submit()

      refute has_element?(view, "#fact-author-sheet")
      assert has_element?(view, "#fact-toast", "Added fact")

      authored = Repo.get_by!(Fact, value: value, project_id: project.id)
      assert authored.review == :confirmed

      # Open the authored fact's panel and verify quiet "In session context" provenance cue
      render_patch(view, ~p"/projects/#{project.slug}?fact=#{authored.ref}")
      assert has_element?(view, "#fact-panel")
      assert has_element?(view, "#fact-session-context", "In session context")

      # Undo retracts the authored fact
      view |> element("#fact-toast-undo") |> render_click()
      assert Repo.get!(Fact, authored.id).end_reason == :retracted
    end

    @tag spec: ["ontic.domains.req.one_domain_messages", "ontic.access.req.shared_project"]
    @tag leak: 19
    test "the owner opens a project to the links for the other domain alone", %{conn: conn} do
      for {domain, other} <- [personal: "work", work: "personal"] do
        u = System.unique_integer([:positive])
        {:ok, project} = Projects.create(:owner, %{name: "Linked #{u}", domain: domain})
        {:ok, view, _html} = live(conn, ~p"/projects/#{project.slug}")
        render_async(view)

        assert has_element?(view, "#project-autonomy", "Share with #{other}-only machines")

        assert has_element?(
                 view,
                 "#project-autonomy",
                 "A linked machine that is only for #{other}"
               )

        assert has_element?(view, "#project-autonomy", "can be read there, also what it says")
        refute Ontic.Autonomy.linked_messages?(Repo.reload!(project))

        view |> element("#project-autonomy-linked_messages") |> render_click()
        assert Ontic.Autonomy.linked_messages?(Repo.reload!(project))
      end
    end

    @tag spec: "ontic.web.project.req.fact_authoring_and_autonomy"
    test "toggles project autonomy switches and saves Slack and Jira allowlists", %{conn: conn} do
      u = System.unique_integer([:positive])
      {:ok, project} = Projects.create(:owner, %{name: "Auto #{u}", domain: :work})

      {:ok, view, _html} = live(conn, ~p"/projects/#{project.slug}")
      render_async(view)

      assert has_element?(view, "#project-autonomy")
      assert has_element?(view, "#project-autonomy-quiet", "Drafts only")
      refute has_element?(view, "#project-autonomy-active")

      # Toggle Slack reply on -> lights active badge and count
      view |> element("#project-autonomy-slack_reply") |> render_click()

      assert has_element?(view, "#project-autonomy-active", "Autonomy active")
      assert has_element?(view, "#project-autonomy-count", "1")
      assert Repo.reload!(project).autonomy["slack_reply"] == true

      # Toggle Jira comment and Coordination routine activation on -> both count in active badge
      view |> element("#project-autonomy-jira_comment") |> render_click()
      view |> element("#project-autonomy-routines_auto") |> render_click()

      reloaded = Repo.reload!(project)
      assert reloaded.autonomy["jira_comment"] == true
      assert reloaded.autonomy["routines_auto"] == true
      assert has_element?(view, "#project-autonomy-count", "3")

      # Save Slack channel IDs and Jira project keys allowlists
      view
      |> form("#project-autonomy-allowlists", %{
        "autonomy" => %{
          "slack_channels" => "C01ALPHA, C02BETA",
          "jira_projects" => "OPS, ENG"
        }
      })
      |> render_submit()

      reloaded = Repo.reload!(project)
      assert reloaded.autonomy["slack_channels"] == ["C01ALPHA", "C02BETA"]
      assert reloaded.autonomy["jira_projects"] == ["OPS", "ENG"]

      # Toggling Slack reply & Jira comment off keeps Autonomy active (1) while routines_auto is ON
      view |> element("#project-autonomy-slack_reply") |> render_click()
      view |> element("#project-autonomy-jira_comment") |> render_click()
      assert has_element?(view, "#project-autonomy-active", "Autonomy active")
      assert has_element?(view, "#project-autonomy-count", "1")

      # Toggling routines_auto off as well returns to Drafts only
      view |> element("#project-autonomy-routines_auto") |> render_click()
      assert has_element?(view, "#project-autonomy-quiet", "Drafts only")
      refute has_element?(view, "#project-autonomy-active")

      # Fact panel role qualifier capitalizes "owner" -> "Owner"
      assert [{"role", "Role", "Owner"}] =
               OnticWeb.FactComponents.qualifier_rows(%{qualifiers: %{"role" => "owner"}})
    end

    @tag spec: "ontic.ontology.req.project_archive"
    test "Overview header shows Autonomy jump lamp, and projects can be archived with Undo and restored from /projects",
         %{conn: conn} do
      u = System.unique_integer([:positive])

      {:ok, project} =
        Projects.create(:owner, %{
          name: "Archive UI #{u}",
          slug: "archive-ui-#{u}",
          domain: :personal
        })

      {:ok, view, _html} = live(conn, ~p"/projects/#{project.slug}")
      render_async(view)

      # Overview header shows Autonomy jump link with Drafts only lamp.
      assert has_element?(view, "#project-autonomy-jump[href='#project-autonomy']")
      assert has_element?(view, "#project-overview-autonomy-lamp", "Drafts only")

      # Enabling an autonomy switch updates the Overview jump lamp too.
      view |> element("#project-autonomy-slack_reply") |> render_click()
      assert has_element?(view, "#project-overview-autonomy-lamp", "Autonomy active")
      assert has_element?(view, "#project-overview-autonomy-count", "1")

      # Archive from #project-more is visible on desktop too (no desk:hidden) and shows Undo toast.
      [more_class] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#project-more")
        |> LazyHTML.attribute("class")

      refute more_class =~ "desk:hidden"
      assert has_element?(view, "#project-more-menu #menu-archive", "Archive project")
      view |> element("#menu-archive") |> render_click()
      assert %DateTime{} = Repo.reload!(project).archived_at
      assert has_element?(view, "#archive-project-toast", "Archived Archive UI #{u}.")
      assert has_element?(view, "#project-archived-lamp", "Archived")

      # Clicking Undo in the toast restores it immediately.
      view |> element("#archive-project-toast-undo") |> render_click()
      assert is_nil(Repo.reload!(project).archived_at)
      refute has_element?(view, "#archive-project-toast")

      # Archive from /projects/:slug/edit also works with Undo toast.
      {:ok, edit, _html} = live(conn, ~p"/projects/#{project.slug}/edit")
      assert has_element?(edit, "#archive-project", "Archive project")
      edit |> element("#archive-project") |> render_click()
      assert %DateTime{} = Repo.reload!(project).archived_at
      assert has_element?(edit, "#archive-project-toast", "Archived Archive UI #{u}.")

      # On /projects, archived project is hidden by default until Show archived is toggled.
      {:ok, index, _html} = live(conn, ~p"/projects")
      refute has_element?(index, "#project-row-#{project.slug}")
      assert has_element?(index, "#projects-show-archived", "Show archived")

      index |> element("#projects-show-archived") |> render_click()
      assert has_element?(index, "#projects-archived #project-row-#{project.slug}")
      assert has_element?(index, "#project-restore-#{project.slug}", "Restore")

      # Clicking Restore brings the project back to active projects.
      index |> element("#project-restore-#{project.slug}") |> render_click()
      assert is_nil(Repo.reload!(project).archived_at)
      assert has_element?(index, "#projects #project-row-#{project.slug}")
    end
  end
end
