defmodule OnticWeb.Peer.PageControllerTest do
  # The setup pages of this machine in a frame on a linked one: which link gets them, what the page
  # holds, and what ends it.
  use OnticWeb.ConnCase, async: true, group: :logins

  import Phoenix.LiveViewTest

  import Ontic.RuntimeCase, only: [eventually: 1]

  alias Ontic.{FleetStub, HostCatalog, Instances, Settings, UpdaterStub}
  alias Ontic.Fleet.Peer
  alias OnticWeb.{PageEndpoint, PageRouter}

  @moduletag :web_platform
  @moduletag spec: "ontic.access.req.setup_page_there"

  @path "/peer/v1/page/settings"

  setup do
    FleetStub.use_stub!()

    for {name, scope} <- [{"annex", :operator}, {"annex", :agent_work}, {"attic", :operator}],
        do: FleetStub.write_key!(name, Ecto.UUID.generate(), scope)

    link!(%{})
  end

  # The links to annex and to attic, both for all of this machine unless `more` says less of annex.
  defp link!(more) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))

    entries =
      for name <- ~w(annex attic) do
        entry = %{
          name: name,
          ssh_target: "me@" <> name,
          allowed_domains: ~w(work personal),
          whole_machine: true
        }

        if name == "annex", do: Map.merge(entry, more), else: entry
      end

    File.write!(path, Jason.encode!(entries))
    File.chmod!(path, 0o600)
  end

  # As the machine `:name`, annex unless told, with the key it has for `:scope`.
  defp ask(conn \\ build_conn(), path \\ @path, more \\ []) do
    name = more[:name] || "annex"
    key = more[:key] || File.read!(Peer.key_path(name, more[:scope] || :operator))

    conn
    |> put_req_header("x-ontic-peer", name)
    |> put_req_header("authorization", "Bearer " <> key)
    |> put_req_header("x-ontic-domains", more[:serves] || "work,personal")
    |> dispatch(OnticWeb.AgentEndpoint, :get, path)
  end

  defp pass(conn), do: conn.resp_cookies["_ontic_page"]
  defp again(conn), do: put_req_cookie(build_conn(), "_ontic_page", pass(conn).value)

  test "the page comes alone, with its own prefix, and names nothing of the browser or a third machine" do
    conn = ask()
    page = html_response(conn, 200)
    prefix = "/peer-ui/" <> Instances.name()
    html = LazyHTML.from_document(page)

    assert page =~ ~s(name="prefix" content="#{prefix}")
    assert Enum.count(LazyHTML.query(html, "#limits")) == 1

    for gone <-
          ~w(#rail #tabbar #shell-ask-pill #shell-ask #settings-machine #display-zone) ++
            ["[href='/logout']"],
        do: assert(Enum.count(LazyHTML.query(html, gone)) == 0, gone)

    for script <- LazyHTML.attribute(LazyHTML.query(html, "script[src]"), "src"),
        do: assert(String.starts_with?(script, prefix <> "/assets/"), script)

    assert %{path: ^prefix, http_only: true, same_site: "Lax"} = pass(conn)
    assert Map.keys(conn.resp_cookies) == ["_ontic_page"]
  end

  test "the other setup pages stand in its lists, and show no linked machine" do
    FleetStub.peer!("attic", %{status: :online})
    prefix = "/peer-ui/" <> Instances.name()
    html = ask() |> html_response(200) |> LazyHTML.from_document()
    links = html |> LazyHTML.query("#settings-list a") |> LazyHTML.attribute("href")
    tabs = for tab <- ~w(profiles mcp skills), do: "/instances?tab=" <> tab

    assert links ==
             ["/settings/safety", "/settings/devices", "/settings/services"] ++
               tabs ++ ["/domains", "/instances", "/updates"]

    for {path, page} <- [{"/settings/services", "#services-page"}, {"/domains", "#domains-page"}] do
      {:ok, view, html} = live(ask(build_conn(), "/peer/v1/page" <> path))
      assert has_element?(view, page)
      assert html =~ prefix <> "/assets/"
      refute has_element?(view, "#services-linked")
      refute has_element?(view, "#settings-watches")
      refute has_element?(view, "#domains-this-machine")
    end
  end

  test "the tabs of Instances are pages, and the first is the card of this machine alone" do
    FleetStub.peer!("attic", %{status: :online})

    for path <- [
          "/instances?item=attic"
          | for(tab <- ~w(profiles mcp skills), do: "/instances?tab=" <> tab)
        ] do
      assert PageRouter.page?(path)
      {:ok, view, _html} = live(ask(build_conn(), "/peer/v1/page" <> path))
      render_async(view)
      assert has_element?(view, "#instances-page")
      refute render(view) =~ "attic", path
    end

    {:ok, view, _html} = live(ask(build_conn(), "/peer/v1/page/instances"))
    render_async(view)
    assert has_element?(view, "#page-head h1", Instances.name())
    refute has_element?(view, "#instance-local-label")

    for gone <- ~w(#peer-instances #link-machine #fleet-queue #machine-updates #peer-sheet),
        do: refute(has_element?(view, gone), gone)

    # Where to run a command is the machine that the page is of.
    {:ok, profiles, _html} = live(ask(build_conn(), "/peer/v1/page/instances?tab=profiles"))
    render_async(profiles)
    profiles |> element("#add-profile") |> render_click()
    assert has_element?(profiles, "#add-profile-sheet", "in a terminal on " <> Instances.name())

    # Terminals are the machine's own to switch, so the frame has no switch and takes no tap.
    refute has_element?(view, "#instance-terminals")
    Ontic.TestEnv.put(Ontic.Terminals, backends: [])
    render_hook(view, "switch-terminals", %{})
    assert Ontic.Terminals.on?()

    # The linked machines are why it has a weight.
    assert has_element?(view, "#machine-weight")
    view |> element("#instance-github-change") |> render_click()
    assert has_element?(view, "#github-sheet-title", "GitHub accounts on " <> Instances.name())
  end

  describe "the link to the machine that shows the frame" do
    setup do
      Ontic.TestEnv.put(Ontic.Terminals, backends: [], on?: true)
      {:ok, _} = Instances.load_peers()
      :ok
    end

    defp instances(query \\ "") do
      {:ok, view, _html} = live(ask(build_conn(), "/peer/v1/page/instances" <> query))
      render_async(view)
      view
    end

    defp entry(name) do
      entries = Instances.peers_path() |> File.read!() |> Jason.decode!()
      Enum.find(entries, &(&1["name"] == name))
    end

    test "is the one row that stands there, and opens its sheet" do
      view = instances()
      assert has_element?(view, "#instance-own-link", "annex")
      refute has_element?(view, "#link-sheet")
      view |> element("#instance-own-link-change") |> render_click()
      assert has_element?(view, "#link-sheet-title", "#{Instances.name()}'s link to annex")
      refute render(view) =~ "attic"

      # The address opens it too, and names no machine. Another one's name opens nothing else.
      for query <- ["?link=open", "?link=open&item=attic&name=attic"] do
        view = instances(query)
        assert has_element?(view, "#link-sheet-title", "link to annex")
        refute render(view) =~ "attic"
      end

      view |> element("#link-close") |> render_click()
      refute has_element?(view, "#link-sheet")
      render_hook(view, "link-machine", %{"name" => "attic"})
      refute has_element?(view, "#link-sheet")
    end

    test "has the box for terminals and nothing that would cut the way" do
      view = instances("?link=open")
      said = view |> element("#link-terminals") |> render()
      assert said =~ "Allow terminals on #{Instances.name()}"
      assert said =~ "The owner on annex can open and use terminals on #{Instances.name()}."

      for gone <- ~w(#link-name #link-key #link-may-call-here #link-domains #link-whole-machine
                     #link-remove #link-allow #link-other-side),
          do: refute(has_element?(view, gone), gone)

      key = File.read!(Peer.key_path("annex"))
      attic = entry("attic")

      forged = %{
        "name" => "attic",
        "key_token" => "another-key",
        "may_call_here" => "false",
        "whole_machine" => "false",
        "domains" => ["work"]
      }

      ticked = Map.put(forged, "may_terminal_here", "true")
      form = element(view, "#link-form")
      render_change(form, %{"link" => ticked, "_target" => ["link", "may_terminal_here"]})
      render_submit(form, %{"link" => ticked})

      assert %{
               "may_terminal_here" => true,
               "may_call_here" => true,
               "whole_machine" => true,
               "allowed_domains" => ["work", "personal"]
             } = entry("annex")

      assert entry("attic") == attic
      assert File.read!(Peer.key_path("annex")) == key
      assert Instances.may_terminal_here?("annex")

      view = instances("?link=open")
      view |> with_target("[data-phx-component]:has(> #link-sheet)") |> render_hook("remove", %{})
      assert entry("annex")
    end
  end

  test "a login with no mark says who sees it, and names no third machine" do
    HostCatalog.put_for_test(%{
      profiles: %{
        claude: ["fresh#{System.unique_integer([:positive])}"],
        codex: [],
        antigravity: [],
        grok: []
      }
    })

    for {domain, words} <- [work: "gets work only", personal: "gets personal only"] do
      FleetStub.peer!("attic", %{allowed_domains: [domain]})
      {:ok, view, _html} = live(ask(build_conn(), "/peer/v1/page/instances?tab=profiles"))
      render_async(view)
      assert has_element?(view, "#unmarked-logins-why", "A linked machine " <> words)
      refute render(view) =~ "attic"
    end
  end

  test "Check now in the frame checks this machine, and asks no other one to check itself" do
    test = self()

    FleetStub.online!("attic", %{}, fn conn ->
      send(test, {:asked_attic, conn.request_path})
      Plug.Conn.send_resp(conn, 404, "")
    end)

    assert_receive {:events_opened, _first}
    {:ok, view, _html} = live(ask(build_conn(), "/peer/v1/page/instances"))
    render_async(view)

    # This machine reads its own links again, which the one that shows the frame does not have.
    view |> element("#check-now") |> render_click()
    assert_receive {:events_opened, _again}, 5_000
    refute_received {:asked_attic, "/peer/v1/operator/machine/check"}
  end

  test "what starts a saved MCP server does not leave this machine, and stays when it is not typed" do
    program = Path.join(Ontic.TestTmp.dir!("server"), "notes")
    File.write!(program, "#!/bin/sh\nexit 1\n")
    File.chmod!(program, 0o755)
    typed = program <> " --shelf blue"
    server = %{name: "notes", run: typed, domains: ["work"], reads: %{}}
    :ok = Ontic.Mcp.Servers.save(true, server)

    {:ok, view, _html} = live(ask(build_conn(), "/peer/v1/page/instances?tab=mcp"))
    render_async(view)
    view |> element("#mcp-server-notes") |> render_click()
    assert has_element?(view, "#mcp-server-run[placeholder='Saved. Type to replace it.']")
    refute render(view) =~ "--shelf"

    view |> form("#mcp-server-form", server: %{domains: ["personal"]}) |> render_submit()
    assert {:ok, [%{run: ^typed, domains: [:personal]}]} = Ontic.Mcp.Servers.list()
  end

  test "Updates shows this machine's own row alone, and a tap asks its updater" do
    FleetStub.peer!("attic", %{status: :online})
    dir = UpdaterStub.install!(UpdaterStub.approval())
    Ontic.NightliesStub.github!()
    assert eventually(fn -> Ontic.Updates.Machine.status() != nil end)

    {:ok, view, _html} = live(ask(build_conn(), "/peer/v1/page/updates"))
    render_async(view)
    refute has_element?(view, "#linked-updates")
    refute has_element?(view, "#updates-not-listed")

    view |> element("#machine-update-approve") |> render_click()
    assert UpdaterStub.asked(dir) == ["approve " <> UpdaterStub.commit()]

    # A link to one build keeps its number.
    {:ok, view, _html} = live(ask(build_conn(), "/peer/v1/page/updates?build=0.1.7"))
    assert has_element?(view, "#asked-build", "0.1.7")
  end

  test "a space made in the frame is made here" do
    {:ok, view, _html} = live(ask(build_conn(), "/peer/v1/page/domains"))
    view |> element("#wall-work-new-space") |> render_click()
    view |> form("#space-form", space: %{label: "Harbour"}) |> render_submit()
    assert has_element?(view, "#space-harbour")
    assert Enum.any?(Ontic.Spaces.list(), &(&1.label == "Harbour"))
  end

  test "a save in the frame counts here" do
    {:ok, view, _html} = live(ask())
    cap = Settings.limit(:worker_cap) + 1
    view |> form("#limits", limits: %{worker_cap: cap}) |> render_submit()
    assert Settings.limit(:worker_cap) == cap
  end

  test "only a link that manages this machine and hides nothing of it gets a page" do
    assert ask(build_conn(), @path, scope: :agent_work).status == 403
    assert ask(build_conn(), @path, key: Ecto.UUID.generate()).status == 401

    for less <- [%{whole_machine: false}, %{allowed_domains: ["work"]}] do
      link!(less)
      assert ask().status == 403, inspect(less)
    end
  end

  test "a machine for work alone gets no page of a mixed one, also with both domains ticked" do
    assert ask(build_conn(), @path, serves: "work").status == 403
    assert ask(build_conn(), @path, serves: " ").status == 403
    assert ask(build_conn(), @path, serves: "personal").status == 200
  end

  test "no other page and no page outside the frame is there" do
    for path <- ~w(/ /threads /chat/plain /login), do: refute(PageRouter.page?(path), path)
    assert ask(build_conn(), "/peer/v1/page/threads").status == 404
    assert build_conn() |> get("/peer-ui/#{Instances.name()}/settings") |> response(401)
  end

  test "a pass goes on over its own link, and one of another link starts anew" do
    first = ask()
    id = get_session(first, "live_socket_id")
    assert get_session(ask(again(first)), "live_socket_id") == id
    assert ask(again(first), "/peer/v1/page/pass").status == 204

    attic = ask(again(first), @path, name: "attic")
    assert get_session(attic, "page_link") == "attic"
    assert get_session(attic, "live_socket_id") != id
  end

  test "an open page closes its sockets once the link does not manage this machine any more" do
    conn = ask()
    PageEndpoint.subscribe(get_session(conn, "live_socket_id"))
    {:ok, view, _html} = live(conn)

    send(view.pid, {PageRouter, :still?})
    render(view)
    refute_received %{event: "disconnect"}

    link!(%{whole_machine: false})
    send(view.pid, {PageRouter, :still?})
    render(view)
    assert_received %{event: "disconnect"}
  end

  test "an open page closes at once when the owner takes the rights of its link" do
    conn = ask()
    PageEndpoint.subscribe(get_session(conn, "live_socket_id"))
    {:ok, view, _html} = live(conn)

    # A change of another link closes nothing.
    {:ok, said} = Ontic.Fleet.Links.said()
    :ok = Ontic.Fleet.Links.take_back("attic", said["attic"])
    render(view)
    refute_received %{event: "disconnect"}

    :ok = Ontic.Fleet.Links.take_back("annex", said["annex"])
    render(view)
    assert_received %{event: "disconnect"}
  end

  test "a page that was fetched before opens no socket once the link is gone" do
    conn = ask()
    :ok = Ontic.Fleet.Links.remove("annex")
    there = PageEndpoint.prefix() <> "/settings"
    assert {:error, {:redirect, %{to: ^there}}} = live(conn)
  end

  test "what the setup pages sign counts on their own endpoint alone" do
    salt = & &1.config(:live_view)[:signing_salt]
    assert is_binary(salt.(PageEndpoint))
    assert salt.(PageEndpoint) != salt.(OnticWeb.Endpoint)
  end
end
