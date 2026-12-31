defmodule OnticWeb.Peer.PageControllerTest do
  # The setup pages of this machine in a frame on a linked one: which link gets them, what the page
  # holds, and what ends it.
  use OnticWeb.ConnCase, async: true, group: :logins

  import Phoenix.LiveViewTest

  import Ontic.RuntimeCase, only: [eventually: 1]

  alias Ontic.{FleetStub, Instances, Settings, UpdaterStub}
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
    assert links == ~w(/settings/services /domains /updates)

    for {path, page} <- [{"/settings/services", "#services-page"}, {"/domains", "#domains-page"}] do
      {:ok, view, html} = live(ask(build_conn(), "/peer/v1/page" <> path))
      assert has_element?(view, page)
      assert html =~ prefix <> "/assets/"
      refute has_element?(view, "#services-linked")
      refute has_element?(view, "#settings-watches")
      refute has_element?(view, "#domains-this-machine")
    end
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
end
