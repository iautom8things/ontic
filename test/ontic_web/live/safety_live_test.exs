defmodule OnticWeb.SafetyLiveTest do
  # /settings/safety here and in the frame of a linked machine.
  # async: false -- its first switch writes every agent, the seeded ones too.
  use OnticWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ontic.{Agents, Instances, OwnServers, Projects, Terminals, Threads}
  alias Ontic.Safety.{AskFirst, Switches}
  alias OnticWeb.FramedPage

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.safety_page"

  setup :register_and_log_in_owner

  # No `on?` here, so the owner's own switch decides.
  setup do
    Ontic.FleetStub.use_stub!()
    Ontic.TestEnv.put(Terminals, backends: [])
    :ok
  end

  defp links!(entries) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))

    full =
      for {name, domains} <- entries,
          do: %{name: name, ssh_target: "me@" <> name, allowed_domains: domains}

    File.write!(path, Jason.encode!(full))
    File.chmod!(path, 0o600)
  end

  defp project!(name, autonomy) do
    slug = "#{String.downcase(name)}-#{System.unique_integer([:positive])}"
    {:ok, project} = Projects.create(:owner, %{name: name, slug: slug, domain: :personal})
    {:ok, project} = Projects.update_autonomy(:owner, project, autonomy)
    project
  end

  defp href(view, id) do
    view
    |> element(id)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute("href")
    |> hd()
  end

  test "a machine with nothing allowed by name says where to allow it", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/settings/safety")
    assert has_element?(view, "#page-head h1", "Safety")

    assert has_element?(
             view,
             "#safety-page",
             "You have not picked a preset for #{Instances.name()}."
           )

    for row <- ~w(post routines domains programs) do
      assert has_element?(view, "#safety-#{row} [data-value]", "Off")
      assert has_element?(view, "#safety-#{row} summary + p", "under Autonomy")
    end

    assert has_element?(view, "#safety-servers [data-value]", "Off")
    assert has_element?(view, "#safety-servers", "You allow it for all in Harnesses and MCP")

    # Nothing is linked and nothing shared, so only what goes for the next link is there.
    refute has_element?(view, "#safety-rights, #safety-shared")
    assert has_element?(view, "#safety-new-links-switch[aria-checked=true]")
    assert has_element?(view, "#safety-setup-pages-switch[aria-checked=true]")
    # No preset can be picked yet.
    refute has_element?(view, "#safety-page :is([role=radio], input)")
    assert has_element?(view, "#safety-page [role=switch]#safety-terminals-switch")
    assert has_element?(view, "#safety-ask-first-switch[aria-checked=true]")
  end

  test "all agents ask or run free with one tap, before any preset, on every open page", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/settings/safety")
    {:ok, other, _html} = live(conn, ~p"/settings/safety")
    assert has_element?(view, "#safety-free-switch[aria-checked=true]")

    view |> element("#safety-free-switch") |> render_click()
    assert has_element?(view, "#safety-free-switch[aria-checked=false]")
    assert has_element?(view, "#safety-free", "agents ask before they change a file")
    assert has_element?(other, "#safety-free-switch[aria-checked=false]")
    assert AskFirst.picked?()
    assert Agents.current_version(Agents.get("worker")).permission == :ask
    # It is no preset, so the card still names the nearest one.
    assert has_element?(view, "#safety-now", "Closest to Standard")
    assert has_element?(view, "#safety-page", "You have not picked a preset")

    view |> element("#safety-free-switch") |> render_click()
    assert has_element?(view, "#safety-free-switch[aria-checked=true]")
    assert has_element?(view, "#safety-now", "Closest to Open")
  end

  test "what agents that ask can start changes in place", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/settings/safety")
    {:ok, other, _html} = live(conn, ~p"/settings/safety")
    row = "#safety-ask-first"
    assert has_element?(view, row, "They can start a worker or a thread that runs free")

    view |> element(row <> "-switch") |> render_click()
    refute AskFirst.starts_free?()
    assert has_element?(view, row, "What they start asks too. They cannot turn on Run free or")
    assert has_element?(other, row <> "-switch[aria-checked=false]")
  end

  test "each line leads to the page where its switch is", %{conn: conn} do
    garden = project!("Garden", %{"slack_post" => true, "linked_messages" => true})
    triage = Agents.get("worker")
    {:ok, _} = Agents.update_autonomy(:owner, triage, %{"slack_reply" => true})
    {:ok, thread} = Threads.create_standalone(%{title: "Seed order"}, by: :owner)
    :ok = OwnServers.set(:owner, :all, true)
    :ok = OwnServers.set(:owner, {:thread, thread.id}, true)
    links!([{"annex", ~w(work personal)}, {"harbor", ~w(work)}])

    {:ok, view, _html} = live(conn, ~p"/settings/safety")
    autonomy = "/projects/#{garden.slug}#project-autonomy"
    assert has_element?(view, "#safety-post [data-value]", "2 on")

    for {id, path} <- [
          {"#safety-post-project-#{garden.slug}", autonomy},
          {"#safety-post-agent-worker", "/agents/worker"},
          {"#safety-servers-all-", "/instances?tab=mcp"},
          {"#safety-servers-thread-#{thread.id}", "/chat/#{thread.id}"},
          {"#safety-rights-harbor", "/instances?item=harbor"},
          {"#safety-shared-#{garden.slug}", autonomy}
        ],
        do: assert(href(view, id) == path)

    assert has_element?(view, "#safety-rights [data-value]", "2 links")
    assert has_element?(view, "#safety-rights summary", "harbor sees Work plus shared projects")
    assert has_element?(view, "#safety-rights-annex", "May connect to")

    assert has_element?(
             view,
             "#safety-shared-#{garden.slug}",
             "harbor sees the threads and messages of it."
           )
  end

  test "links that allow nothing still stand there, and a shared project needs no link", %{
    conn: conn
  } do
    project!("Garden", %{"linked_messages" => true})
    {:ok, view, _html} = live(conn, ~p"/settings/safety")
    refute has_element?(view, "#safety-rights")
    assert has_element?(view, "#safety-shared summary", "Garden is shared. No link uses it now.")

    links!([{"annex", ~w(work)}])

    :ok =
      Ontic.HostFiles.update_json(Instances.peers_path(), [], fn entries ->
        {:ok, Enum.map(entries, &Map.put(&1, "may_call_here", false))}
      end)

    send(view.pid, :again)
    assert has_element?(view, "#safety-rights [data-value]", "Off")
    assert has_element?(view, "#safety-rights-annex", "May do nothing here.")

    File.write!(Instances.peers_path(), "{")
    send(view.pid, :again)

    assert has_element?(
             view,
             "#safety-links-error",
             "is not valid JSON. No linked machine gets in"
           )
  end

  @tag spec: "ontic.terminals.switch"
  test "the switch turns terminals off and on, here and on every open page", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/settings/safety")
    {:ok, other, _html} = live(conn, ~p"/settings/safety")
    assert has_element?(view, "#safety-terminals-switch[aria-checked=true]")

    view |> element("#safety-terminals-switch") |> render_click()
    refute Terminals.on?()
    assert has_element?(view, "#safety-terminals-switch[aria-checked=false]")
    assert has_element?(view, "#safety-terminals", "No page shows a terminal")
    assert has_element?(other, "#safety-terminals-switch[aria-checked=false]")

    view |> element("#safety-terminals-switch") |> render_click()
    assert Terminals.on?()
  end

  test "what linked machines start with and where their pages open change in place, on every open page",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/settings/safety")
    {:ok, other, _html} = live(conn, ~p"/settings/safety")
    assert has_element?(view, "#safety-summary", "Setup pages of linked machines")

    view |> element("#safety-new-links-switch") |> render_click()
    refute Switches.on?(:new_links)
    assert Switches.on?(:setup_pages)
    assert has_element?(view, "#safety-new-links", "The form starts with no right ticked.")
    assert has_element?(other, "#safety-new-links-switch[aria-checked=false]")

    view |> element("#safety-setup-pages-switch") |> render_click()
    refute Switches.on?(:setup_pages)
    assert has_element?(view, "#safety-setup-pages", "They open on that machine, never in here.")
    refute has_element?(view, "#safety-summary", "Setup pages of linked machines")
    assert has_element?(other, "#safety-setup-pages-switch[aria-checked=false]")

    view |> element("#safety-setup-pages-switch") |> render_click()
    assert Switches.on?(:setup_pages)
    assert {:error, :owner_only} = Switches.switch({:system, :test}, :setup_pages, false)
  end

  @tag spec: ["ontic.terminals.switch", "ontic.access.req.setup_page_there"]
  test "in a frame it is there to read, takes no tap and names no third machine" do
    FramedPage.link!()
    project!("Garden", %{"linked_messages" => true})

    :ok =
      Ontic.HostFiles.update_json(Instances.peers_path(), [], fn [annex] ->
        {:ok,
         [annex, %{"name" => "attic", "ssh_target" => "me@attic", "allowed_domains" => ["work"]}]}
      end)

    view = FramedPage.open("/settings/safety")
    refute has_element?(view, "#safety-page [role=switch]")
    assert has_element?(view, "#safety-terminals", "On")
    render_hook(view, "switch-terminals", %{})
    assert Terminals.on?()

    for {row, event, name} <- [
          {"ask-first", "switch-ask-first", :ask_first},
          {"new-links", "switch-new-links", :new_links},
          {"setup-pages", "switch-setup-pages", :setup_pages}
        ] do
      assert has_element?(view, "#safety-#{row}", "On")
      render_hook(view, event, %{})
      assert Switches.on?(name)
    end

    assert has_element?(view, "#safety-free", "On")
    render_hook(view, "switch-free", %{})
    refute AskFirst.picked?()
    assert Agents.current_version(Agents.get("worker")).permission == :run_free

    refute render(view) =~ "attic"
    assert has_element?(view, "#safety-shared", "Garden is shared.")
    refute has_element?(view, "#safety-shared", "No link uses it")
    # The sheet of its own link is the one that opens there.
    assert href(view, "#safety-rights-annex") =~ "/instances?link=open"
  end
end
