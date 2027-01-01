Code.require_file("../../ontic/worktrees/fixtures.exs", __DIR__)

defmodule OnticWeb.PreviewLiveTest do
  # Open preview on a thread and the tab it opens (ontic.worktrees.preview), over
  # a host that starts nothing.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.WorktreeFixtures

  alias Ontic.{FleetStub, Previews, Projects, Threads, Worktrees}
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ThreadLive.{Act, Remote, RemotePreview, RemoteTabs, Thread}

  defmodule Host do
    @behaviour Ontic.Previews

    def available?, do: true
    def list, do: Agent.get(agent(), & &1)

    def run(slot, _port, path, %{log: log}) do
      File.write!(log, "\e[32mCompiling\e[0m\n")
      put(%{slot: slot, path: path, state: :starting})
    end

    def stop(slot), do: Agent.update(agent(), fn all -> Enum.reject(all, &(&1.slot == slot)) end)

    def put(preview) do
      Agent.update(agent(), fn all -> [preview | Enum.reject(all, &(&1.slot == preview.slot))] end)
    end

    defp agent, do: Ontic.Env.get(Ontic.Previews)[:agent]
  end

  setup :register_and_log_in_owner

  setup %{conn: conn} do
    Ontic.TestEnv.put(Previews, host: Host, agent: start_supervised!({Agent, fn -> [] end}))

    repo = repo!()
    feat = linked!(repo, "app-feat-x", "ref: refs/heads/feat/x")
    script = Path.join(feat, "bin/preview")
    File.mkdir_p!(Path.dirname(script))
    File.write!(script, "#!/bin/sh\n")
    File.chmod!(script, 0o755)

    %{project: project} = project!(repo)
    made!(project, feat)
    {:ok, thread} = Threads.create_in_worktree(project, feat, %{title: "Login fix"}, by: :owner)

    %{
      conn: %{conn | host: "localhost"},
      thread: thread,
      project: project,
      repo: repo,
      feat: feat,
      script: script
    }
  end

  @tag spec: "ontic.worktrees.preview"
  test "Open preview starts the worktree's app once, shows Starting and goes to it; Stop ends it",
       ctx do
    {:ok, thread, _html} = live(ctx.conn, "/chat/#{ctx.thread.id}")
    tab = "/chat/#{ctx.thread.id}/preview"
    assert has_element?(thread, "#thread-more-preview[target=_blank][href='#{tab}']")
    render_hook(thread, "workbench_room", %{"room" => "one"})
    assert has_element?(thread, "#workbench-changes #workbench-preview[href='#{tab}']")
    refute has_element?(thread, "#thread-preview-stop")

    {:ok, view, _html} = live(ctx.conn, tab)
    assert has_element?(view, "#preview-starting", "Starting")
    assert has_element?(view, "#preview-log", "Compiling")
    {:ok, _second, _html} = live(ctx.conn, tab)
    assert [%{state: :starting} = preview] = Host.list()
    assert has_element?(thread, "#thread-preview-stop")

    Host.put(%{preview | state: :ready})
    send(view.pid, :look)
    assert_redirect(view, Previews.url(preview))
    assert Previews.url(%{slot: 2}) == "http://preview-2.localhost:4862"

    thread |> element("#thread-preview-stop") |> render_click()
    assert Host.list() == []
    refute has_element?(thread, "#thread-preview-stop")
  end

  @tag spec: "ontic.worktrees.linked_preview"
  test "a linked thread stops its branch's preview from here, while it runs", ctx do
    FleetStub.use_stub!(thread_backoff: [20])
    thread = Thread.load(ctx.thread.id)
    send! = annex!(ctx.conn, thread)
    :ok = Phoenix.PubSub.subscribe(Ontic.PubSub, Previews.topic())

    refute has_element?(send!.(), "#thread-preview-stop")
    :ok = Previews.start(ctx.feat)
    assert has_element?(send!.(), "#thread-preview-stop", "Stop preview")

    open = "/instances/annex/chat/#{thread.slug}/preview"
    assert has_element?(send!.(), "#thread-more-preview[target=_blank][href='#{open}']")
    linked = send!.()
    render_hook(linked, "workbench_room", %{"room" => "one"})
    assert has_element?(linked, "#workbench-changes #workbench-preview[href='#{open}']")

    send!.() |> element("#thread-preview-stop") |> render_click()
    assert render_async(send!.()) =~ "Stopping the preview on annex."
    feat = ctx.feat
    assert_receive {:preview, ^feat}
    assert_receive {:preview, ^feat}
    assert Host.list() == []
    refute has_element?(send!.(), "#thread-preview-stop")
  end

  @tag spec: "ontic.worktrees.linked_preview"
  test "a link hears of no preview in a folder it may not read, and stops none there", ctx do
    :ok = Previews.start(ctx.feat)
    thread = Thread.load(ctx.thread.id)
    mine = ctx.project.domain
    other = if mine == :work, do: :personal, else: :work

    assert RemotePreview.json(thread, nil) == "starting"
    assert RemotePreview.json(thread, mine) == "starting"
    assert RemotePreview.json(thread, other) == nil
    assert {:error, "This thread has no preview."} = Act.run(thread, "stop_preview", %{}, [other])
    assert [_still] = Host.list()

    # An older Ontic says nothing of it.
    assert RemoteTabs.header(%{}).preview == nil
  end

  defmodule App do
    # What a branch runs: a Phoenix app that takes a WebSocket from its own origin alone.
    use Phoenix.Endpoint, otp_app: :ontic

    socket "/live", Phoenix.LiveView.Socket, websocket: [check_origin: true]
    plug :answer

    def answer(%{request_path: "/big"} = conn, _opts),
      do: Plug.Conn.send_resp(conn, 200, :binary.copy("0123456789", 400_000))

    def answer(conn, _opts), do: Plug.Conn.send_resp(conn, 200, "host " <> conn.host)
  end

  defmodule Annex do
    # The agent port of the linked machine, on a real socket and with this test's settings.
    def init(test), do: test

    def call(conn, test) do
      Process.put(:"$callers", [test])

      conn
      |> Plug.Conn.put_req_header("x-ontic-peer", "homebox")
      |> OnticWeb.AgentEndpoint.call([])
    end
  end

  defmodule Wire do
    @behaviour Ontic.Fleet.Transport
    defdelegate open(peer, gen), to: Ontic.FleetStub
    defdelegate close(handle), to: Ontic.FleetStub
    defdelegate handle_message(handle, message), to: Ontic.FleetStub
    def req_options(%{url: url}, _kind), do: [base_url: url]
  end

  # Annex runs `ctx.feat` for real: its agent port and the app both answer on loopback.
  defp wire!(ctx, domains \\ [:work, :personal]) do
    serve = [ip: {127, 0, 0, 1}, port: 0, startup_log: false]
    agent = {Bandit, [plug: {Annex, self()}] ++ serve}
    annex = start_supervised!(agent, id: :annex)
    {:ok, {_ip, port}} = ThousandIsland.listener_info(annex)
    url = "http://127.0.0.1:#{port}"

    FleetStub.use_stub!(
      transport: Wire,
      stub_open: fn _peer, gen -> {:ok, %{gen: gen, url: url}} end
    )

    FleetStub.write_key!("homebox", "key-for-annex")
    grant!(domains)
    test = self()
    FleetStub.online!("annex", FleetStub.snapshot(), &Annex.call(&1, test))

    start_supervised!(
      {App,
       server: true,
       adapter: Bandit.PhoenixAdapter,
       http: [ip: {127, 0, 0, 1}, port: 0, startup_log: false],
       url: [host: "localhost"],
       secret_key_base: String.duplicate("a", 64),
       live_view: [signing_salt: "preview"]}
    )

    {:ok, {_ip, port}} = App.server_info(:http)
    Host.put(%{slot: port - Previews.port(0), path: ctx.feat, state: :ready})
    port
  end

  defp grant!(domains, more \\ %{}) do
    path = Ontic.Instances.peers_path()
    peer = %{name: "homebox", ssh_target: "me@homebox", allowed_domains: domains}
    File.write!(path, Jason.encode!([Map.merge(peer, more)]))
    File.chmod!(path, 0o600)
  end

  # The address that Open preview goes to.
  defp open!(ctx) do
    {:ok, view, _html} = live(ctx.conn, "/instances/annex/chat/#{ctx.thread.id}/preview")
    render_async(view, 5_000)
    html = view |> element("#preview-go") |> render()
    [_, url] = Regex.run(~r/href="([^"]+)"/, html)
    URI.parse(url)
  end

  defp ask(port, host, path \\ "/", headers \\ "connection: close\r\n") do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    :ok = :gen_tcp.send(socket, "GET #{path} HTTP/1.1\r\nHost: #{host}\r\n#{headers}\r\n")
    socket
  end

  defp all(socket, read \\ "") do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, more} -> all(socket, read <> more)
      {:error, :closed} -> read
    end
  end

  defp upgrade(origin) do
    "Connection: Upgrade\r\nUpgrade: websocket\r\nOrigin: http://#{origin}\r\n" <>
      "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
  end

  @tag spec: "ontic.worktrees.linked_preview_open"
  @tag :capture_log
  test "Open preview shows a linked branch's app at an address of its own here", ctx do
    app = wire!(ctx)
    url = open!(ctx)
    assert "preview-" <> _ = url.host
    assert String.ends_with?(url.host, ".localhost")
    host = "#{url.host}:#{url.port}"

    page = all(ask(url.port, host))
    assert page =~ "200 OK" and page =~ "host " <> url.host
    assert byte_size(all(ask(url.port, host, "/big"))) > 4_000_000

    # The app takes no WebSocket from a name it does not know, and gets the one it knows.
    socket = "/live/websocket?vsn=2.0.0"
    direct = ask(app, host, socket, upgrade(host))
    assert {:ok, "HTTP/1.1 403" <> _} = :gen_tcp.recv(direct, 0, 5_000)
    live = ask(url.port, host, socket, upgrade(host))
    assert {:ok, "HTTP/1.1 101" <> _} = :gen_tcp.recv(live, 0, 5_000)

    # Another name gets nothing, and neither does one beside the right one.
    assert all(ask(url.port, "localhost:#{url.port}")) == ""
    assert all(ask(url.port, host, "/", "Host: other.example\r\n")) == ""

    # The link drops: what was open closes, and the door stays for its return.
    :ok = stop_supervised(:annex)
    assert all(live) == ""
    assert all(ask(url.port, host)) == ""
    assert {:ok, _socket} = :gen_tcp.connect({127, 0, 0, 1}, url.port, [])
  end

  @tag spec: "ontic.worktrees.linked_preview_open"
  @tag :capture_log
  test "more connections than a door takes wait for a place", ctx do
    wire!(ctx)
    url = open!(ctx)
    host = "#{url.host}:#{url.port}"
    socket = "/live/websocket?vsn=2.0.0"

    [first | _] = held = for _ <- 1..32, do: ask(url.port, host, socket, upgrade(host))
    for one <- held, do: assert({:ok, "HTTP/1.1 101" <> _} = :gen_tcp.recv(one, 0, 5_000))

    waits = ask(url.port, host)
    assert {:error, :timeout} = :gen_tcp.recv(waits, 0, 200)
    :gen_tcp.close(first)
    assert all(waits) =~ "200 OK"
  end

  @tag spec: "ontic.worktrees.linked_preview_open"
  @tag :capture_log
  test "a door shuts when nobody looks any more, and when the preview has ended", ctx do
    wire!(ctx)
    gone = open!(ctx)
    [%{slot: slot} = preview] = Host.list()
    Host.stop(slot)
    assert all(ask(gone.port, "#{gone.host}:#{gone.port}")) == ""
    assert shut?(gone.port)

    Host.put(preview)
    Ontic.TestEnv.put(Previews.Door, idle_ms: 50)
    assert shut?(open!(ctx).port)
  end

  @tag spec: ["ontic.worktrees.linked_preview_open", "ontic.access.req.shared_project"]
  test "a link that gets all of the opened project opens its preview, and with less no more",
       ctx do
    {:ok, _} = Projects.update_autonomy(:owner, ctx.project, %{"linked_messages" => true})
    other = if ctx.project.domain == :work, do: :personal, else: :work
    wire!(ctx, [other])
    grant!([other], %{shared_projects: "full"})
    thread = Thread.load(ctx.thread.id)
    assert %{"preview" => "ready"} = RemoteTabs.counts(thread, {:opened, other})
    assert {:ok, %{"state" => "ready"}} = Act.run(thread, "look_preview", %{}, [other])
    url = open!(ctx)
    assert all(ask(url.port, "#{url.host}:#{url.port}")) =~ "host "

    link = %{
      assigns: %{opened: true, peer_domains: [other], peer_name: "homebox", peer_shares: :full}
    }

    assert Scope.still?(link, thread)
    grant!([other], %{shared_projects: "files"})
    refute Scope.still?(link, thread)
    assert all(ask(url.port, "#{url.host}:#{url.port}")) == ""
  end

  defp shut?(port) do
    Ontic.RuntimeCase.eventually(fn ->
      # A connection that waited while the door shut is reset, and the next one refused.
      case :gen_tcp.connect({127, 0, 0, 1}, port, []) do
        {:ok, socket} -> :gen_tcp.close(socket) != :ok
        {:error, why} -> why == :econnrefused
      end
    end)
  end

  @tag spec: "ontic.worktrees.linked_preview_open"
  @tag :capture_log
  test "a link for the other domain opens none, and an open one ends when the link may not see it",
       ctx do
    mine = ctx.project.domain
    wire!(ctx, [mine])
    url = open!(ctx)
    grant!([if(mine == :work, do: :personal, else: :work)])
    assert all(ask(url.port, "#{url.host}:#{url.port}")) == ""
    assert shut?(url.port)
    {:ok, view, _html} = live(ctx.conn, "/instances/annex/chat/#{ctx.thread.id}/preview")
    render_async(view, 5_000)
    assert has_element?(view, "#preview-failed")
    refute has_element?(view, "#preview-go")
  end

  @tag spec: "ontic.worktrees.linked_preview_open"
  @tag :capture_log
  test "the page starts a linked preview, shows one that failed, and offers a full machine's idlest",
       ctx do
    wire!(ctx)
    for %{slot: slot} <- Host.list(), do: Host.stop(slot)
    path = "/instances/annex/chat/#{ctx.thread.id}/preview"

    {:ok, view, _html} = live(ctx.conn, path)
    render_async(view, 5_000)
    assert has_element?(view, "#preview-starting")
    assert has_element?(view, "#preview-log", "Compiling")
    assert [%{state: :starting} = preview] = Host.list()

    Host.put(%{preview | state: :failed})
    {:ok, view, _html} = live(ctx.conn, path)
    render_async(view, 5_000)
    assert has_element?(view, "#preview-failed", "The app did not start.")
    assert [%{state: :failed}] = Host.list()
    view |> element("#preview-retry") |> render_click()
    render_async(view, 5_000)
    assert [%{state: :starting, slot: slot}] = Host.list()

    Host.stop(slot)

    for slot <- 1..6 do
      other = linked!(ctx.repo, "app-#{slot}", "ref: refs/heads/p#{slot}")
      File.write!(Path.join([ctx.repo, ".git/worktrees/app-#{slot}/preview.log"]), "GET /\n")
      Host.put(%{slot: slot, path: other, state: :ready})
    end

    {:ok, view, _html} = live(ctx.conn, path)
    render_async(view, 5_000)
    assert has_element?(view, "#preview-full")
    [_, idle] = Regex.run(~r/data-worktree="([^"]+)"/, render(view))
    view |> element("#preview-replace") |> render_click()
    render_async(view, 5_000)
    refute Enum.any?(Host.list(), &(Path.basename(&1.path) == idle))
  end

  @tag spec: "ontic.worktrees.linked_preview_open"
  @tag :capture_log
  test "a machine that only connects here has no preview to open yet, and is asked nothing",
       ctx do
    test = self()
    open = fn _peer, gen -> {:ok, %{gen: gen, url: "http://annex"}} end
    FleetStub.use_stub!(transport: Wire, stub_open: open)

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      send(test, {:asked, conn.request_path})
      Plug.Conn.send_resp(conn, 404, "")
    end)

    {:ok, view, _html} = live(ctx.conn, "/instances/annex/chat/#{ctx.thread.id}/preview")

    assert has_element?(
             view,
             "#preview-failed",
             "annex only connects to this machine, so Open preview does not work from here yet."
           )

    refute_received {:asked, "/peer/v1/operator/threads/" <> _}
  end

  @tag spec: "ontic.worktrees.linked_preview_open"
  @tag :capture_log
  test "a page at another address opens none, and an older Ontic is asked to update", ctx do
    FleetStub.use_stub!()

    FleetStub.online!(
      "annex",
      FleetStub.snapshot(),
      &Req.Test.json(Plug.Conn.put_status(&1, 404), %{})
    )

    path = "/instances/annex/chat/#{ctx.thread.id}/preview"

    {:ok, phone, _html} = live(%{ctx.conn | host: "ontic.example"}, path)
    assert has_element?(phone, "#preview-failed", "only on the computer")

    {:ok, view, _html} = live(ctx.conn, path)
    assert render_async(view) =~ "annex runs an older Ontic"

    signed_out = %{build_conn() | host: "localhost"}
    assert {:error, {:redirect, %{to: "/login"}}} = live(signed_out, path)
  end

  # The page here of `thread`, which runs on annex. Each call sends its numbers as they are now.
  defp annex!(conn, thread) do
    test = self()
    path = "/instances/annex/chat/#{thread.slug}"

    page = %{
      "thread" => Remote.thread_json(thread, nil),
      "entries" => [],
      "cursor" => nil,
      "status" => "idle"
    }

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      cond do
        String.ends_with?(conn.request_path, "/stream") ->
          {owner, ref} = conn.private.req_private.ontic_thread
          send(owner, {:remote_thread, ref, {:data, sse("page", page)}})
          send(test, {:stream, owner, ref})
          receive do: (:close_stream -> Plug.Conn.send_resp(conn, 200, ""))

        String.ends_with?(conn.request_path, "/act/stop_preview") ->
          {:ok, answer} = Act.run(thread, "stop_preview", %{}, [:work, :personal])
          Req.Test.json(conn, answer)

        true ->
          Req.Test.json(conn, %{})
      end
    end)

    {:ok, view, _html} = live(conn, path)
    assert_receive {:stream, owner, ref}

    fn ->
      counts = RemoteTabs.counts(thread, :all)
      send(owner, {:remote_thread, ref, {:data, sse("counts", counts)}})
      view
    end
  end

  defp sse(event, data), do: "event: #{event}\ndata: #{Jason.encode!(data)}\n\n"

  @tag spec: "ontic.worktrees.preview"
  test "a start that failed shows the app's words and starts again only on Try again", ctx do
    :ok = Previews.start(ctx.feat)
    [preview] = Host.list()
    Host.put(%{preview | state: :failed})

    {:ok, view, _html} = live(ctx.conn, "/chat/#{ctx.thread.id}/preview")
    assert has_element?(view, "#preview-failed", "The app did not start.")
    assert has_element?(view, "#preview-log", "Compiling")
    assert [%{state: :failed}] = Host.list()

    view |> element("#preview-retry") |> render_click()
    assert [%{state: :starting}] = Host.list()
  end

  @tag spec: "ontic.worktrees.preview"
  test "only a linked worktree with bin/preview has one, and only for a browser on this address",
       ctx do
    assert Previews.available?(ctx.feat)
    refute Previews.available?(Path.dirname(ctx.feat))
    refute Previews.available?(nil)

    {:ok, phone, _html} = live(%{ctx.conn | host: "ontic.example"}, "/chat/#{ctx.thread.id}")
    refute has_element?(phone, "#thread-more-preview, #workbench-preview")

    File.chmod!(ctx.script, 0o644)
    refute Previews.available?(ctx.feat)
    {:ok, thread, _html} = live(ctx.conn, "/chat/#{ctx.thread.id}")
    refute has_element?(thread, "#thread-more-preview, #workbench-preview")

    signed_out = %{build_conn() | host: "localhost"}

    assert {:error, {:redirect, %{to: "/login"}}} =
             live(signed_out, "/chat/#{ctx.thread.id}/preview")
  end

  @tag spec: "ontic.worktrees.preview"
  test "the sign-in button works in a preview and nowhere else" do
    conn =
      build_conn(:get, "/dev/sign-in")
      |> Map.replace!(:secret_key_base, OnticWeb.Endpoint.config(:secret_key_base))
      |> Plug.Test.init_test_session(%{})

    assert %{status: 404} = OnticWeb.PreviewSessionController.create(conn, %{})
    {:ok, login, _html} = live(build_conn(), "/login")
    refute has_element?(login, "#login-preview")

    Ontic.TestEnv.put(:preview, true)
    assert %{status: 302} = signed_in = OnticWeb.PreviewSessionController.create(conn, %{})
    assert Plug.Conn.get_session(signed_in, :user_token)
    {:ok, login, _html} = live(build_conn(), "/login")
    assert has_element?(login, "#login-preview[href='/dev/sign-in']")
  end

  @tag spec: "ontic.worktrees.preview"
  test "a seventh offers to stop the one idle longest and starts in its place", ctx do
    for slot <- 1..6 do
      path = linked!(ctx.repo, "app-#{slot}", "ref: refs/heads/p#{slot}")
      log = Path.join([ctx.repo, ".git/worktrees/app-#{slot}/preview.log"])
      File.write!(log, "GET /\n")
      File.touch!(log, if(slot == 4, do: 1_000, else: 2_000))
      Host.put(%{slot: slot, path: path, state: :ready})
    end

    {:ok, view, _html} = live(ctx.conn, "/chat/#{ctx.thread.id}/preview")
    refute has_element?(view, "#preview-starting")
    assert has_element?(view, "#preview-full [data-worktree=app-4]")
    assert length(Host.list()) == 6

    view |> element("#preview-replace", "Stop it and start this one") |> render_click()
    refute Enum.any?(Host.list(), &(Path.basename(&1.path) == "app-4"))
    refute has_element?(view, "#preview-full [data-worktree=app-4]")
  end

  @tag spec: "ontic.worktrees.preview"
  test "six run at a time, a failed one gives up its slot, and a worktree put away stops its own",
       ctx do
    for slot <- 1..6, do: Host.put(%{slot: slot, path: "/w/app-#{slot}", state: :ready})
    assert {:error, {:full, %{state: :ready}}} = Previews.start(ctx.feat)

    Host.put(%{slot: 3, path: "/w/app-3", state: :failed})
    # Another program can hold the port on the machine that runs this test.
    if Previews.start(ctx.feat) == :ok do
      assert %{slot: 3} = Previews.get(ctx.feat)
      # The fixture is no real git repo, so git refuses after the preview is gone.
      assert {:error, _git_kept_it} = Worktrees.remove(ctx.feat, force: true)
      assert Previews.get(ctx.feat) == nil
    end
  end
end
