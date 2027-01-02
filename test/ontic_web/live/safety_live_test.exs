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
    assert has_element?(view, "#safety-linked-facts-switch[aria-checked=true]")
    # The presets are there and none is picked.
    for name <- ~w(locked standard open),
        do: assert(has_element?(view, "#safety-preset-#{name}[data-state=unchecked]"))

    refute has_element?(view, "#safety-differs")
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

  describe "a preset" do
    @describetag spec: "ontic.web.shell.req.safety_presets"

    defp pick(view, name), do: view |> element("#safety-preset-#{name}-input") |> render_click()
    defp set(view), do: view |> element("#preset-set") |> render_click()

    test "says what it changes, and sets it once confirmed, on every open page", %{conn: conn} do
      here = Instances.name()
      project!("Garden", %{"slack_post" => true, "linked_messages" => true})
      :ok = OwnServers.set(:owner, :all, true)
      links!([{"annex", ~w(work personal)}])
      {:ok, view, _html} = live(conn, ~p"/settings/safety")
      {:ok, other, _html} = live(conn, ~p"/settings/safety")

      pick(view, "locked")
      assert has_element?(view, "#preset-title", "Set #{here} to Locked?")
      assert has_element?(view, "#preset-says", "You can no longer manage #{here} from annex.")
      assert has_element?(view, "#preset-changes li", "off, open ones close")
      assert has_element?(view, "#preset-changes li", "will ask")

      for {what, ends} <- [
            {"Every right of a link", "annex"},
            {"Projects shared over a link", "Garden"},
            {"Post to Slack and Jira without you", "Garden"},
            {"Use your own MCP servers", "the default for all, when a turn ends"}
          ],
          do: assert(has_element?(view, "#preset-taken li", ~r/#{what}\s+#{ends}/))

      # Nothing is set before, nor by Cancel.
      view |> element("#preset-close") |> render_click()
      refute has_element?(view, "#preset-sheet")
      assert has_element?(view, "#safety-preset-locked[data-state=unchecked]")
      assert Terminals.on?()
      refute AskFirst.picked?()

      pick(view, "locked")
      set(view)
      refute has_element?(view, "#preset-sheet")

      for page <- [view, other] do
        assert has_element?(page, "#safety-now", "#{here} is set to Locked")
        assert has_element?(page, "#safety-preset-locked[data-state=checked]")
        assert has_element?(page, "#safety-summary", "linked machines may do nothing here")
        refute has_element?(page, "#safety-page", "You have not picked a preset")
        refute has_element?(page, "#safety-differs")
        assert has_element?(page, "#safety-rights [data-value]", "Off")
      end

      # The picked one has nothing to set.
      pick(view, "locked")
      refute has_element?(view, "#preset-sheet")
    end

    test "names what differs from it, and sets that back", %{conn: conn} do
      here = Instances.name()
      {:ok, view, _html} = live(conn, ~p"/settings/safety")
      pick(view, "open")
      set(view)
      assert has_element?(view, "#safety-now", "#{here} is set to Open")

      view |> element("#safety-terminals-switch") |> render_click()
      assert has_element?(view, "#safety-now", "#{here} is set to Open, except one switch")
      assert has_element?(view, "#safety-differs", "Terminals are off here. Open has them on.")
      assert has_element?(view, "#safety-terminals", "Differs from Open")
      refute has_element?(view, "#safety-free", "Differs")

      view |> element("#safety-set-back") |> render_click()
      assert has_element?(view, "#preset-changes li", "Terminals")
      refute has_element?(view, "#preset-changes li + li")
      refute has_element?(view, "#preset-taken")
      set(view)
      assert Terminals.on?()
      refute has_element?(view, "#safety-differs")
    end

    test "shows the list again when it changed, and what did not take", %{conn: conn} do
      garden = project!("Garden", %{"slack_post" => true})
      links!([{"annex", ~w(work)}])
      {:ok, view, _html} = live(conn, ~p"/settings/safety")
      pick(view, "locked")
      {:ok, _} = Projects.update_autonomy(:owner, garden, %{"cross_domain" => true})
      set(view)
      assert has_element?(view, "#preset-changed", "Something changed while this was open.")
      assert has_element?(view, "#preset-taken li", "Cross work and personal without you")
      assert Terminals.on?()

      # The list of links breaks, so their rights cannot be taken.
      good = File.read!(Instances.peers_path())
      File.write!(Instances.peers_path(), "{")
      set(view)
      assert has_element?(view, "#preset-changed")
      set(view)
      assert has_element?(view, "#preset-title", "#{Instances.name()} is not Locked yet")
      assert has_element?(view, "#preset-says", "One did not take. The rest is set.")
      assert has_element?(view, "#preset-left li", "The list of linked machines")
      assert has_element?(view, "#safety-now", "Closest to Standard")

      File.write!(Instances.peers_path(), good)
      assert has_element?(view, "#preset-set", "Try again")
      set(view)
      assert has_element?(view, "#preset-changed")
      set(view)
      assert has_element?(view, "#safety-now", "is set to Locked")
    end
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

  @tag spec: "ontic.web.shell.req.safety_presets"
  test "whether linked facts count changes in place, and Set back names it", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/settings/safety")
    {:ok, other, _html} = live(conn, ~p"/settings/safety")
    view |> element("#safety-linked-facts-switch") |> render_click()
    refute Switches.on?(:linked_facts)
    assert has_element?(view, "#safety-linked-facts", "They wait for your review")
    assert has_element?(other, "#safety-linked-facts-switch[aria-checked=false]")
    refute has_element?(view, "#safety-differs")
    assert {:error, :owner_only} = Switches.switch({:system, :test}, :linked_facts, true)

    :ok = Ontic.Settings.put_now(:owner, "safety_preset", "standard")
    send(view.pid, :again)
    line = "\"Linked facts count as confirmed\" is off here. Standard has it on."
    assert has_element?(view, "#safety-differs", line)
    assert has_element?(view, "#safety-linked-facts", "Differs from Standard")
    view |> element("#safety-set-back") |> render_click()
    assert has_element?(view, "#preset-changes", "on, also for those that wait")
    view |> element("#preset-set") |> render_click()
    assert Switches.on?(:linked_facts)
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
          {"setup-pages", "switch-setup-pages", :setup_pages},
          {"linked-facts", "switch-linked-facts", :linked_facts}
        ] do
      assert has_element?(view, "#safety-#{row}", "On")
      render_hook(view, event, %{})
      assert Switches.on?(name)
    end

    assert has_element?(view, "#safety-free", "On")
    render_hook(view, "switch-free", %{})
    refute AskFirst.picked?()
    assert Agents.current_version(Agents.get("worker")).permission == :run_free

    # It can say which preset is picked and what differs, and sets none.
    :ok = Ontic.Settings.put_now(:owner, "safety_preset", "locked")
    send(view.pid, :again)
    assert has_element?(view, "#safety-differs", "Terminals are on here. Locked has them off.")
    refute has_element?(view, "#safety-presets, #safety-set-back")
    for event <- ~w(pick-preset set-preset), do: render_hook(view, event, %{"preset" => "locked"})
    refute has_element?(view, "#preset-sheet")
    assert Terminals.on?()

    refute render(view) =~ "attic"
    assert has_element?(view, "#safety-shared", "Garden is shared.")
    refute has_element?(view, "#safety-shared", "No link uses it")
    # The sheet of its own link is the one that opens there.
    assert href(view, "#safety-rights-annex") =~ "/instances?link=open"
  end
end
