defmodule OnticWeb.InstancesLinkTest do
  # The owner links a machine on /instances, changes the link, unlinks it and
  # takes that back, against this test's own config folder. Then what lands in
  # peers.json, the key files and their copies, and what never shows.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag :tmp_dir

  import Phoenix.LiveViewTest

  alias Ontic.Instances
  alias Ontic.Fleet.{Links, Peer, Store}
  alias OnticWeb.Peer.PeerAuth

  setup :register_and_log_in_owner

  setup %{tmp_dir: dir} do
    Ontic.FleetStub.use_stub!()
    name = "annex-#{System.unique_integer([:positive])}"
    %{name: name, ssh_key: Path.join(dir, "ssh/#{name}")}
  end

  defp open(conn, path \\ ~p"/instances") do
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    view
  end

  defp entries, do: Instances.peers_path() |> File.read!() |> Jason.decode!()
  defp random_key, do: Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

  defp change_link(view, name, link) do
    view |> element("#peer-instance-#{name}") |> render_click()
    view |> element("#peer-sheet-link") |> render_click()
    view |> form("#link-form", link: link) |> render_change()
    said = view |> element("#link-keys") |> render()
    view |> form("#link-form") |> render_submit()
    said
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  @tag spec: "ontic.platform.peer_links"
  test "linking a machine writes its entry, its keys and an SSH key", %{
    conn: conn,
    name: name,
    ssh_key: ssh_key
  } do
    view = open(conn)
    view |> element("#link-machine") |> render_click()

    html =
      view
      |> form("#link-form", link: %{name: "Annex 1", ssh_target: "-oProxyCommand=x"})
      |> render_submit()

    assert html =~ "Use lowercase letters"
    assert html =~ "Enter its SSH address"
    assert html =~ "Make a key, or paste"
    refute File.exists?(Instances.peers_path())

    typed = "same-on-both"
    link = %{name: name, ssh_target: "me@annex", ssh_key_path: ssh_key, key_token: typed}
    html = view |> form("#link-form", link: link) |> render_submit()

    refute html =~ typed

    assert [
             %{
               "name" => ^name,
               "ssh_target" => "me@annex",
               "enabled" => true,
               "may_call_here" => true,
               "may_write_here" => true,
               "may_ask_here" => true,
               "may_start_here" => true,
               "allowed_domains" => ["work", "personal"]
             }
           ] = entries()

    keys = for scope <- [:operator, :agent_work, :agent_personal], do: Peer.key_path(name, scope)
    assert [^typed, work, personal] = Enum.map(keys, &File.read!/1)
    assert length(Enum.uniq([typed, work, personal])) == 3
    assert Enum.all?([Instances.peers_path() | keys], &(mode(&1) == 0o600))

    # The sheet stays open on the one step that is left.
    [_type, public | _] = String.split(File.read!(ssh_key <> ".pub"))
    command = view |> element("#link-allow-command") |> render()
    assert command =~ public
    assert command =~ "permitopen"
    assert command =~ "permitlisten=" and command =~ "127.0.0.1:1"
    assert has_element?(view, "#peer-instance-#{name}")
  end

  @tag spec: "ontic.platform.peer_links"
  test "a change keeps the fields it does not know, a rename moves the keys, and Undo relinks", %{
    conn: conn,
    name: name
  } do
    File.mkdir_p!(Path.dirname(Peer.key_path(name)))
    File.write!(Peer.key_path(name), "old-key")

    File.write!(
      Instances.peers_path(),
      Jason.encode!([
        %{name: name, enabled: false, allowed_domains: ["work"], note: "attic"},
        %{name: "sparebox", ssh_target: "me@sparebox", allowed_domains: ["work"], enabled: false}
      ])
    )

    {:ok, _fleet} = Instances.load_peers()
    renamed = name <> "-b"

    view = open(conn, ~p"/instances?item=#{name}")
    view |> element("#peer-sheet-link") |> render_click()
    refute has_element?(view, "#link-ssh")

    view
    |> form("#link-form", link: %{name: renamed, may_call_here: "false"})
    |> render_change(%{"_target" => ["link", "may_call_here"]})

    view |> form("#link-form") |> render_submit()
    refute has_element?(view, "#link-sheet")

    assert [%{"name" => ^renamed, "note" => "attic", "may_call_here" => false} = entry, _sparebox] =
             entries()

    # Turning the machine away turned its agents away too.
    assert %{"may_write_here" => false, "may_ask_here" => false, "may_start_here" => false} =
             entry

    assert File.read!(Peer.key_path(renamed)) == "old-key"
    refute File.exists?(Peer.key_path(name))
    refute Instances.may_call_here?(renamed)

    view |> element("#peer-instance-#{renamed}") |> render_click()
    view |> element("#peer-sheet-link") |> render_click()
    view |> element("#link-remove") |> render_click()

    assert [%{"name" => "sparebox"}] = entries()
    refute File.exists?(Peer.key_path(renamed))
    refute has_element?(view, "#peer-instance-#{renamed}")

    render_click(view, "undo-unlink", %{"name" => renamed})
    assert Enum.map(entries(), & &1["name"]) == ["sparebox", renamed]
    assert File.read!(Peer.key_path(renamed)) == "old-key"
    assert has_element?(view, "#peer-instance-#{renamed}")
  end

  @tag spec: "ontic.platform.peer_links"
  test "what its agents may do is picked one by one, and follows the whole link when that turns",
       %{conn: conn, name: name} do
    File.mkdir_p!(Path.dirname(Peer.key_path(name)))
    File.write!(Peer.key_path(name), "old-key")
    entry = %{name: name, enabled: false, may_call_here: false, allowed_domains: ["work"]}
    File.write!(Instances.peers_path(), Jason.encode!([Map.put(entry, :spillover_here, true)]))
    {:ok, _fleet} = Instances.load_peers()

    view = open(conn, ~p"/instances?item=#{name}")
    assert has_element?(view, "#peer-sheet-one-way")
    refute has_element?(view, "#peer-sheet-agents")
    view |> element("#peer-sheet-link") |> render_click()

    for act <- ~w(write ask start),
        do: refute(has_element?(view, "#link-agents-#{act} [checked]"))

    turn = fn on ->
      view
      |> form("#link-form", link: %{may_call_here: on})
      |> render_change(%{"_target" => ["link", "may_call_here"]})
    end

    turn.("true")

    for act <- ~w(write ask start),
        do: assert(has_element?(view, "#link-agents-#{act} [checked]"))

    turn.("false")

    for act <- ~w(write ask start),
        do: refute(has_element?(view, "#link-agents-#{act} [checked]"))

    # Save is tapped before the page has taken the ticks away.
    turn.("true")
    turn.("false")

    render_submit(element(view, "#link-form"), %{
      "link" => %{"agents" => ["write", "ask", "start"]}
    })

    assert [%{"may_write_here" => false, "may_ask_here" => false, "may_start_here" => false}] =
             entries()

    view |> element("#peer-instance-#{name}") |> render_click()
    view |> element("#peer-sheet-link") |> render_click()

    # The right to read also lets that machine change the memory here.
    assert view |> element("#link-agents-ask") |> render() =~
             "A fact or decision added or ended on #{name} is added or ended here too."

    view |> form("#link-form", link: %{agents: ["write", "ask"]}) |> render_change()
    view |> form("#link-form") |> render_submit()

    assert [
             %{
               "may_call_here" => false,
               "may_write_here" => true,
               "may_ask_here" => true,
               "may_start_here" => false,
               "spillover_here" => true
             }
           ] = entries()

    assert Instances.may_write_here?(name) and Instances.may_ask_here?(name)
    refute Instances.may_start_here?(name) or Instances.may_call_here?(name)

    view |> element("#peer-instance-#{name}") |> render_click()
    refute has_element?(view, "#peer-sheet-one-way")

    assert view |> element("#peer-sheet-agents p") |> render() =~
             "They may write to agents, read threads and read and change memory. They may not start work."

    # Work comes by itself only from a machine that may start some, and by its own tick.
    view |> element("#peer-instance-#{name}") |> render_click()
    view |> element("#peer-sheet-link") |> render_click()
    refute has_element?(view, "#link-spillover-here")
    view |> form("#link-form", link: %{agents: ["start"]}) |> render_change()
    assert has_element?(view, "#link-spillover-here[checked]")
    view |> form("#link-form", link: %{spillover_here: "false"}) |> render_change()
    view |> form("#link-form") |> render_submit()
    assert [%{"may_start_here" => true, "spillover_here" => false}] = entries()
  end

  @tag spec: "ontic.access.req.shared_project"
  test "a link for one domain says what it sees of shared projects", %{conn: conn, name: name} do
    view = open(conn)
    view |> element("#link-machine") |> render_click()
    refute has_element?(view, "#link-shared")

    link = %{name: name, enabled: "false", domains: ["work"]}
    view |> form("#link-form", link: link) |> render_change()
    assert has_element?(view, "#link-shared-messages [checked]")
    view |> form("#link-form", link: %{shared_projects: "files"}) |> render_change()
    assert has_element?(view, "#link-shared-files [checked]")
    view |> form("#link-form", link: %{key_token: random_key()}) |> render_submit()
    assert [%{"shared_projects" => "files"}] = entries()
    assert Instances.shared_projects(name) == :files
    assert Instances.shared_projects("nobody") == :messages
  end

  @tag spec: ["ontic.platform.peer_links", "ontic.platform.line_requests"]
  test "a change to the link of a machine that is connected here now leaves how they connect", %{
    conn: conn,
    name: name
  } do
    Ontic.FleetStub.write_key!(name, random_key())
    entry = %{"name" => name, "enabled" => false, "they_connect" => true}
    entry = Map.put(entry, "allowed_domains", ["work", "personal"])
    File.write!(Instances.peers_path(), Jason.encode!([entry]))
    File.chmod!(Instances.peers_path(), 0o600)
    {:ok, _peers} = Instances.load_peers()
    Store.update(name, &Store.on_line(&1, true))

    view = open(conn)
    change_link(view, name, %{domains: ["work"]})
    refute has_element?(view, "#link-form")

    assert [%{"enabled" => false, "they_connect" => true, "allowed_domains" => ["work"]}] =
             entries()

    assert %{enabled: true, line: true} = Store.get(name)
  end

  @tag spec: "ontic.access.req.shared_project"
  test "the owner lets a link work in shared projects, and takes it back", %{
    conn: conn,
    name: name
  } do
    Ontic.FleetStub.write_key!(name, random_key())
    entry = %{name: name, enabled: false, allowed_domains: ["work"]}
    File.write!(Instances.peers_path(), Jason.encode!([entry]))
    File.chmod!(Instances.peers_path(), 0o600)
    {:ok, _peers} = Instances.load_peers()

    view = open(conn)
    change_link(view, name, %{shared_projects: "full"})
    assert [%{"shared_projects" => "full"}] = entries()
    assert Instances.shared_projects(name) == :full

    # Another change of the link leaves it.
    change_link(view, name, %{may_call_here: "false"})
    assert [%{"may_call_here" => false, "shared_projects" => "full"}] = entries()

    view |> element("#peer-instance-#{name}") |> render_click()
    view |> element("#peer-sheet-link") |> render_click()
    assert has_element?(view, "#link-shared-full [checked]")

    assert view |> element("#link-shared-full") |> render() =~
             "For a project whose work is public."

    view |> form("#link-form", link: %{shared_projects: "messages"}) |> render_change()
    view |> form("#link-form") |> render_submit()
    assert Instances.shared_projects(name) == :messages
  end

  @tag spec: "ontic.access.req.manages_machine"
  test "a link says who manages this machine, and a domain less takes it back", c do
    view = open(c.conn)
    view |> element("#link-machine") |> render_click()
    assert has_element?(view, "#link-whole-machine[checked]")
    change = &(view |> form("#link-form", link: &1) |> render_change())

    change.(%{name: c.name, enabled: "false", domains: ["work"]})
    refute has_element?(view, "#link-whole-machine[checked]")
    change.(%{whole_machine: "true"})
    assert has_element?(view, "#link-whole-machine[checked]")
    view |> form("#link-form", link: %{key_token: random_key()}) |> render_submit()
    assert [%{"allowed_domains" => ["work"], "whole_machine" => true}] = entries()
    assert Instances.whole_machine?(c.name)
    refute Instances.whole_machine?("nobody")

    view |> element("#peer-instance-#{c.name}") |> render_click()
    view |> element("#peer-sheet-link") |> render_click()
    assert has_element?(view, "#link-whole-machine[checked]")
    change.(%{whole_machine: "false"})
    # Both domains bring it back, as for a new link.
    change.(%{domains: ["work", "personal"]})
    assert has_element?(view, "#link-whole-machine[checked]")
  end

  describe "with new links that start with no right" do
    @describetag spec: "ontic.platform.peer_links"

    setup do
      Ontic.TestEnv.put(Ontic.Terminals, backends: [], on?: true)
      :ok = Ontic.Safety.Switches.switch(:owner, :new_links, false)
    end

    defp touch(view, link) do
      [field] = Map.keys(link)
      form = form(view, "#link-form", link: link)
      render_change(form, %{"_target" => ["link", to_string(field)]})
    end

    test "nothing is ticked, a tick brings no other, and terminals are saved as a no", c do
      view = open(c.conn)
      view |> element("#link-machine") |> render_click()
      ticks = ~w(may-call-here agents-write agents-ask agents-start whole-machine domain-work
                 domain-personal may-terminal-here)

      ticked = fn ->
        for t <- ticks, has_element?(view, "#link-#{t}:is([checked], :has([checked]))"), do: t
      end

      assert ticked.() == []

      touch(view, %{name: c.name})
      touch(view, %{enabled: "false"})
      touch(view, %{may_call_here: "true"})
      assert ticked.() == ~w(may-call-here)
      view |> form("#link-form", link: %{key_token: random_key()}) |> render_submit()
      assert has_element?(view, "#link-form", "Pick at least one.")

      touch(view, %{domains: ["work"]})
      touch(view, %{domains: ["work", "personal"]})
      touch(view, %{agents: ["start"]})
      assert ticked.() == ~w(may-call-here agents-start domain-work domain-personal)
      view |> form("#link-form", link: %{key_token: random_key()}) |> render_submit()

      assert [%{"may_start_here" => true, "may_write_here" => false, "whole_machine" => false}] =
               entries()

      assert [%{"may_terminal_here" => false, "terminals_off" => true}] = entries()
      refute Instances.may_terminal_here?(c.name)
    end

    test "a link that is there keeps what it may do and gains only what is ticked", c do
      entry = %{name: c.name, enabled: false, allowed_domains: ["work"], may_start_here: false}
      Ontic.FleetStub.write_key!(c.name, "one-key")
      File.write!(Instances.peers_path(), Jason.encode!([entry]))
      File.chmod!(Instances.peers_path(), 0o600)
      {:ok, _} = Instances.load_peers()

      sheet = fn view ->
        view |> element("#peer-instance-#{c.name}") |> render_click()
        view |> element("#peer-sheet-link") |> render_click()
      end

      # Terminals are not shown, and still do not come later with the right to start work.
      Ontic.TestEnv.put(Ontic.Terminals, backends: [], on?: false)
      view = open(c.conn)
      sheet.(view)
      touch(view, %{agents: ["write", "ask", "start"]})
      view |> form("#link-form") |> render_submit()
      Ontic.TestEnv.put(Ontic.Terminals, backends: [], on?: true)
      assert Instances.may_start_here?(c.name)
      refute Instances.may_terminal_here?(c.name)

      # One that has them by its right to start work keeps them over another change.
      File.write!(Instances.peers_path(), Jason.encode!([%{entry | may_start_here: true}]))
      {:ok, _} = Instances.load_peers()
      view = open(c.conn)
      sheet.(view)
      touch(view, %{shared_projects: "files"})
      assert has_element?(view, "#link-may-terminal-here[checked]")
      view |> form("#link-form") |> render_submit()
      assert Instances.may_terminal_here?(c.name)

      # Taken away with that right, they do not come back with it.
      sheet.(view)
      touch(view, %{agents: ["write"]})
      touch(view, %{agents: ["write", "start"]})
      refute has_element?(view, "#link-may-terminal-here[checked]")
      touch(view, %{domains: ["work", "personal"]})
      refute has_element?(view, "#link-whole-machine[checked]")
      touch(view, %{whole_machine: "true"})
      touch(view, %{domains: ["work"]})
      refute has_element?(view, "#link-whole-machine[checked]")
    end
  end

  describe "Allow terminals here" do
    @describetag spec: "ontic.platform.peer_links"

    setup c do
      Ontic.TestEnv.put(Ontic.Terminals, backends: [], on?: true)
      Ontic.FleetStub.link!(c.name)
      [entry] = entries()
      # It only answers, so a save makes no SSH key.
      File.write!(Instances.peers_path(), Jason.encode!([Map.put(entry, "enabled", false)]))
      {:ok, _} = Instances.load_peers()
      Ontic.FleetStub.write_key!(c.name, "one-key")
      :ok
    end

    defp sheet(view, name) do
      view |> element("#peer-instance-#{name}") |> render_click()
      view |> element("#peer-sheet-link") |> render_click()
      view
    end

    defp tick(view, link) do
      [field] = Map.keys(link)
      form = form(view, "#link-form", link: link)
      render_change(form, %{"_target" => ["link", to_string(field)]})
    end

    defp save(view), do: view |> form("#link-form") |> render_submit()

    test "is on with nothing set, and every change tells the open sockets", c do
      view = c.conn |> open() |> sheet(c.name)
      assert has_element?(view, "#link-may-terminal-here[checked]")
      said = view |> element("#link-terminals") |> render()
      assert said =~ "The owner on #{c.name} can open and use terminals here."
      assert said =~ "also personal files"

      # A save without a word on it leaves the entry without one.
      save(view)
      assert Instances.may_terminal_here?(c.name)
      [entry] = entries()
      refute is_map_key(entry, "may_terminal_here")

      :ok = Ontic.Fleet.Manager.subscribe()
      view |> sheet(c.name) |> tick(%{may_terminal_here: "false"})
      save(view)
      refute Instances.may_terminal_here?(c.name)
      assert_received :links_changed
      assert [%{"may_terminal_here" => false, "terminals_off" => true}] = entries()

      # A later save of something else keeps the off.
      view |> sheet(c.name) |> tick(%{spillover_here: "true"})
      save(view)
      refute Instances.may_terminal_here?(c.name)
      assert [%{"spillover_here" => true, "terminals_off" => true}] = entries()

      view |> sheet(c.name) |> tick(%{may_terminal_here: "true"})
      save(view)
      assert Instances.may_terminal_here?(c.name)
      assert_received :links_changed
      assert [%{"may_terminal_here" => true} = entry] = entries()
      refute is_map_key(entry, "terminals_off")
    end

    test "is on where an earlier build stored an off by itself, and a save takes that away", c do
      [entry] = entries()
      old = [Map.put(entry, "may_terminal_here", false)]
      File.write!(Instances.peers_path(), Jason.encode!(old))
      {:ok, _} = Instances.load_peers()
      view = c.conn |> open() |> sheet(c.name)
      assert has_element?(view, "#link-may-terminal-here[checked]")
      save(view)
      assert Instances.may_terminal_here?(c.name)
      [entry] = entries()
      refute is_map_key(entry, "may_terminal_here")
    end

    test "goes and comes with the right to start work, and an off stays off", c do
      view = c.conn |> open() |> sheet(c.name)
      tick(view, %{whole_machine: "false"})
      assert has_element?(view, "#link-may-terminal-here[checked]")
      tick(view, %{agents: ["write", "ask"]})
      refute has_element?(view, "#link-may-terminal-here[checked]")
      tick(view, %{agents: ["write", "ask", "start"]})
      assert has_element?(view, "#link-may-terminal-here[checked]")

      tick(view, %{may_terminal_here: "false"})
      tick(view, %{may_call_here: "false"})
      refute has_element?(view, "#link-terminals")
      tick(view, %{may_call_here: "true"})
      assert has_element?(view, "#link-terminals")
      refute has_element?(view, "#link-may-terminal-here[checked]")
      save(view)
      refute Instances.may_terminal_here?(c.name)
    end

    test "a yes of its own goes with the right to connect", c do
      view = c.conn |> open() |> sheet(c.name)
      tick(view, %{whole_machine: "false"})
      tick(view, %{agents: ["write"]})
      tick(view, %{may_terminal_here: "true"})
      assert has_element?(view, "#link-may-terminal-here[checked]")
      tick(view, %{may_call_here: "false"})
      save(view)
      refute Instances.may_terminal_here?(c.name)
    end

    test "is not there while no page shows terminals, and a save keeps what the file says", c do
      [entry] = entries()
      on = [Map.put(entry, "may_terminal_here", true)]
      File.write!(Instances.peers_path(), Jason.encode!(on))
      Ontic.TestEnv.put(Ontic.Terminals, backends: [], on?: false)
      view = c.conn |> open() |> sheet(c.name)
      refute has_element?(view, "#link-terminals")
      save(view)
      assert Instances.may_terminal_here?(c.name)
    end
  end

  @tag spec: "ontic.platform.peer_links"
  test "a link for one domain gets that domain's agent key only", %{conn: conn, name: name} do
    scopes = [:operator, :agent_work, :agent_personal]
    has = fn name -> for s <- scopes, File.exists?(Peer.key_path(name, s)), do: s end
    copies = fn name -> for s <- scopes, File.exists?(Peer.key_path(name, s) <> ".bak"), do: s end
    line = fn view -> view |> element("#link-keys") |> render() end

    view = open(conn)
    view |> element("#link-machine") |> render_click()
    assert line.(view) =~ "Save makes three keys here"

    link = %{name: name, enabled: "false", domains: ["work"]}
    view |> form("#link-form", link: link) |> render_change()
    assert line.(view) =~ "Save makes two keys here: the shared one, and one for agents in Work."
    view |> form("#link-form", link: %{key_token: random_key()}) |> render_submit()
    assert has.(name) == [:operator, :agent_work]
    work = File.read!(Peer.key_path(name, :agent_work))
    if has_element?(view, "#link-close"), do: view |> element("#link-close") |> render_click()

    # A tick makes the key from the shared one that is here.
    said = change_link(view, name, %{domains: ["work", "personal"]})

    assert said =~
             "Save makes an agent key for Personal here. You see it on #{name} right away. " <>
               "Agents need it ticked in the Ontic on #{name} too"

    assert has.(name) == scopes
    personal = File.read!(Peer.key_path(name, :agent_personal))
    assert File.read!(Peer.key_path(name, :agent_work)) == work

    # A new shared key keeps copies of the old ones.
    view |> element("#peer-instance-#{name}") |> render_click()
    view |> element("#peer-sheet-link") |> render_click()
    view |> form("#link-form", link: %{key_token: random_key()}) |> render_submit()
    assert File.read!(Peer.key_path(name, :agent_personal)) != personal
    assert :agent_personal in copies.(name)

    # Unticked, it goes for good, also when the link gets another name at once.
    renamed = name <> "-b"
    said = change_link(view, name, %{name: renamed, domains: ["work"]})
    assert said =~ "Save takes the agent key for Personal away on this machine. Untick it"
    assert has.(renamed) == [:operator, :agent_work]
    assert has.(name) == []
    refute :agent_personal in copies.(name) or :agent_personal in copies.(renamed)
    assert [%{"allowed_domains" => ["work"]}] = entries()

    # Undo of an unlink brings back what the link had, and no more.
    :ok = Links.remove(renamed)
    File.write!(Peer.key_path(renamed, :agent_personal) <> ".bak", random_key())
    :ok = Links.restore(renamed)
    assert has.(renamed) == [:operator, :agent_work]
  end

  # Two links in one config folder stand for the two machines, each with the same shared key.
  @tag spec: "ontic.platform.peer_links"
  test "a link taken to work only and back works again on both sides with the same shared key",
       %{conn: conn, name: name} do
    {left, right} = {name <> "-left", name <> "-right"}
    typed = random_key()
    both = ["work", "personal"]

    for side <- [left, right] do
      view = open(conn)
      view |> element("#link-machine") |> render_click()
      link = %{name: side, enabled: "false", domains: both}
      view |> form("#link-form", link: link) |> render_change()
      view |> form("#link-form", link: %{key_token: typed}) |> render_submit()
    end

    # What a side that holds these keys gets from the other one.
    keys = fn side -> Map.new([:agent_work, :agent_personal], &{&1, read_key(side, &1)}) end
    before = keys.(left)
    assert before == keys.(right)

    answers = fn ->
      for {from, to} <- [{left, right}, {right, left}], scope <- [:agent_work, :agent_personal] do
        conn =
          build_conn()
          |> put_req_header("x-ontic-peer", to)
          |> put_req_header("authorization", "Bearer #{read_key(from, scope) || before[scope]}")
          |> PeerAuth.call([:agent_work, :agent_personal])

        conn.assigns[:peer_scope] || conn.status
      end
    end

    assert answers.() == [:agent_work, :agent_personal, :agent_work, :agent_personal]

    view = open(conn)
    for side <- [left, right], do: change_link(view, side, %{domains: ["work"]})
    assert answers.() == [:agent_work, 401, :agent_work, 401]

    # One side back is not enough for agents, and the sheet says so.
    said = change_link(view, left, %{domains: both})
    assert said =~ "Agents need it ticked in the Ontic on #{left} too"
    assert answers.() == [:agent_work, 401, :agent_work, :agent_personal]

    change_link(view, right, %{domains: both})
    assert answers.() == [:agent_work, :agent_personal, :agent_work, :agent_personal]
    assert keys.(left) == before and keys.(right) == before
  end

  defp read_key(name, scope) do
    case File.read(Peer.key_path(name, scope)) do
      {:ok, key} -> key
      {:error, :enoent} -> nil
    end
  end

  @tag spec: "ontic.platform.peer_links"
  test "an agent key that is missing for another reason stays missing", %{name: name} do
    File.mkdir_p!(Path.dirname(Peer.key_path(name)))
    File.write!(Peer.key_path(name), random_key())
    entry = %{name: name, enabled: false, allowed_domains: ["work", "personal"]}
    File.write!(Instances.peers_path(), Jason.encode!([entry]))

    link = %{
      name: name,
      enabled: false,
      may_call_here: true,
      may_write_here: true,
      may_ask_here: true,
      may_start_here: true,
      spillover_here: false,
      whole_machine: true,
      shared_projects: "messages",
      ssh_target: "",
      remote_port: "4849",
      ssh_key_path: "",
      domains: ["work", "personal"],
      key: ""
    }

    assert Links.save(name, link) == :ok
    refute File.exists?(Peer.key_path(name, :agent_work))
    refute File.exists?(Peer.key_path(name, :agent_personal))
  end

  @tag spec: "ontic.platform.host_files"
  test "a list Ontic can't read stays as it is", %{name: name} do
    File.mkdir_p!(Path.dirname(Instances.peers_path()))
    File.write!(Instances.peers_path(), "[{")

    link = %{
      name: name,
      enabled: false,
      may_call_here: true,
      may_write_here: true,
      may_ask_here: true,
      may_start_here: true,
      ssh_target: "",
      remote_port: "4849",
      ssh_key_path: "",
      domains: ["work"],
      key: "k"
    }

    assert {:error, %{base: text}} = Links.save(nil, link)
    assert text =~ "Repair it first"
    assert File.read!(Instances.peers_path()) == "[{"
  end
end
