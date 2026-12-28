defmodule OnticWeb.InstancesLinkTest do
  # The owner links a machine on /instances, changes the link, unlinks it and
  # takes that back, against this test's own config folder. Then what lands in
  # peers.json, the key files and their copies, and what never shows.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag :tmp_dir

  import Phoenix.LiveViewTest

  alias Ontic.Instances
  alias Ontic.Fleet.{Links, Peer}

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
             "They may write to agents and read threads and memory. They may not start work."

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
