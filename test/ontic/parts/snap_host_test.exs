defmodule Ontic.Parts.SnapHostTest do
  # Real captures in this machine's headless Chromium (Ontic.Parts.Snap):
  # sizes, themes, no network egress and a widget that never stops. The
  # tests in one module run one at a time, inside the capture's two slots.
  use ExUnit.Case, async: true

  @moduletag :host

  alias Ontic.Parts
  alias Ontic.Parts.{Html, Snap}

  setup do
    Ontic.TestEnv.mark_async()
    # `make gates-host` puts HOME in a tmp dir; resolve the host's read-only
    # Playwright shell from the real home so host tests exercise the same
    # binary prod runs (each capture still writes only under System.tmp_dir!/0).
    shell = Snap.newest_shell(Ontic.TestTripwire.real_home())

    if shell, do: Ontic.TestEnv.put(:snap_browser, shell)
    :ok
  end

  defp doc(html, opts \\ []) do
    {:ok, part} =
      Parts.validate(%{
        "kind" => "html",
        "spec" => %{
          "title" => "Probe",
          "html" => html,
          "inherit_theme" => opts[:inherit] || false
        }
      })

    Html.document(part, theme: opts[:theme] || "light", snap: true)
  end

  defp size(<<137, 80, 78, 71, 13, 10, 26, 10, _len::32, "IHDR", w::32, h::32, _::binary>>),
    do: {w, h}

  @tag :tmp_dir
  @tag spec: "ontic.tools.part_snap"
  test "real PNGs capture at requested width, scale, and light/dark theme using newest Playwright build",
       %{tmp_dir: home} do
    cache =
      if :os.type() == {:unix, :linux},
        do: ".cache/ms-playwright",
        else: "Library/Caches/ms-playwright"

    for suffix <- [
          "9/chrome-mac/headless_shell",
          "10/chrome-headless-shell-linux/chrome-headless-shell"
        ] do
      shell = Path.join([home, cache, "chromium_headless_shell-" <> suffix])
      File.mkdir_p!(Path.dirname(shell))
      File.touch!(shell)
      assert Snap.newest_shell(home) == shell
    end

    assert Snap.browser()

    block =
      ~s(<style>body{margin:0}</style><div style="height:345px;background:tomato">Card</div>)

    assert {:ok, png} = Snap.capture(doc(block), width: 768)
    assert size(png) == {768, 345}

    assert {:ok, png2} = Snap.capture(doc(block), width: 390, dpr: 2)
    assert size(png2) == {780, 690}

    themed = ~s(<style>body{margin:0}</style><div style="height:120px">Ontic colors</div>)
    assert {:ok, light} = Snap.capture(doc(themed, inherit: true, theme: "light"), width: 390)

    assert {:ok, dark} =
             Snap.capture(doc(themed, inherit: true, theme: "dark"), width: 390, theme: "dark")

    assert size(light) == size(dark)
    refute light == dark
  end

  @tag spec: "ontic.tools.part_snap"
  test "a height given is the picture's height, in one pass outside the two slots" do
    tall = ~s(<style>body{margin:0}</style><div style="height:3000px;background:tomato"></div>)
    opts = [width: 1280, height: 800, dpr: 0.75, slot: :caller]
    assert {:ok, png} = Snap.capture(doc(tall), opts)
    assert size(png) == {960, 600}
  end

  @tag spec: "ontic.tools.part_snap"
  test "a widget that reaches for local files or the network reaches nothing" do
    dir = Ontic.TestTmp.dir!("snap-file")
    spy = Path.join(dir, "spy.html")
    File.write!(spy, ~s|<script>parent.postMessage({onticH: 1234}, "*")</script>|)

    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, reuseaddr: true])

    {:ok, port} = :inet.port(listen)
    test_pid = self()
    spawn_link(fn -> accept(listen, test_pid) end)
    url = "http://127.0.0.1:#{port}"

    widget = """
    <style>body{margin:0}</style><div style="height:150px">Card</div>
    <img src="#{url}/img"><link rel="stylesheet" href="#{url}/css">
    <script>
      fetch("#{url}/fetch").catch(() => {})
      try { new WebSocket("ws://127.0.0.1:#{port}/ws") } catch (_e) {}
      try { navigator.sendBeacon("#{url}/beacon", "x") } catch (_e) {}
      setTimeout(() => { location = "file://#{spy}" }, 10)
    </script>
    """

    assert {:ok, png} = Snap.capture(doc(widget), width: 390)
    refute match?({390, 1234}, size(png))
    refute_receive {:hit, _}, 500
    :gen_tcp.close(listen)
  end

  @tag spec: "ontic.tools.part_snap"
  test "a frame inside a widget gets no packet out over WebRTC either" do
    {:ok, udp} = :gen_udp.open(0, [:binary, active: true, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(udp)

    # A capture can end before the first packet, so it asks often and is drawn three times.
    call = """
    for (let i = 0; i < 20; i++) {
      const c = new RTCPeerConnection({iceServers: [{urls: "stun:127.0.0.1:#{port}"}]})
      c.createDataChannel("x")
      c.createOffer().then(offer => c.setLocalDescription(offer))
    }
    """

    widget = """
    <div style="height:150px">Card</div>
    <iframe srcdoc="#{Plug.HTML.html_escape("<script>#{call}</script>")}"></iframe>
    """

    for _ <- 1..3, do: Snap.capture(doc(widget), width: 390)
    refute_receive {:udp, ^udp, _ip, _port, _packet}, 500
    :gen_udp.close(udp)
  end

  defp accept(listen, test) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        send(test, {:hit, :gen_tcp.recv(socket, 0, 200)})
        accept(listen, test)

      {:error, _closed} ->
        :ok
    end
  end

  @tag spec: "ontic.tools.part_snap"
  test "a widget that never stops ends in a timeout with no browser left running" do
    started = System.monotonic_time(:millisecond)
    assert {:error, :timeout} = Snap.capture(doc("<script>for(;;){}</script>"), width: 390)
    # Allow scheduling and process group cleanup around the eight-second pass.
    assert System.monotonic_time(:millisecond) - started < to_timeout(second: 15)
    assert {_out, 1} = System.cmd("pgrep", ["-f", "ontic-snap-"])
  end

  # The copy of a page as the browser sent it: a modal dialog closed, a #main
  # that was scrolled, a picture still to load and nothing that may run.
  defmodule Page do
    @moduledoc false
    import Plug.Conn

    def init(test), do: test

    def call(%{request_path: "/slow.svg"} = conn, _test) do
      Process.sleep(400)

      conn
      |> put_resp_content_type("image/svg+xml")
      |> send_resp(200, ~s(<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"/>))
    end

    def call(conn, test) do
      send(test, {:hit, conn.request_path})

      conn
      |> put_resp_content_type("text/html")
      |> send_resp(200, """
      <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
      <style>body{margin:0}#main{height:100vh;overflow:auto;scroll-behavior:smooth}
      #top{height:900px;background:#f00}#rest{height:1100px;background:#0f0}
      dialog{position:fixed;inset:0;margin:0;border:0;padding:0;width:20px;height:20px;max-width:none;background:#00f}
      dialog::backdrop{background:transparent}
      @media (prefers-color-scheme:dark){#rest{background:#ff0}}</style>
      <main id="main" data-copy-scroll="0 900"><div id="top"></div><div id="rest"></div></main>
      #{if conn.request_path == "/modal", do: "<dialog data-copy-modal></dialog>"}
      <img src="/slow.svg" style="position:absolute;top:0;left:100px">
      """)
    end
  end

  defp page!(shot, path \\ "/page") do
    server =
      start_supervised!({Bandit, plug: {Page, self()}, ip: :loopback, port: 0}, id: :page)

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    shot =
      Map.merge(
        %{width: 390, height: 844, dpr: 1, theme: "light", full: false},
        shot
      )

    result = Snap.Browser.capture(Snap.browser(), "http://127.0.0.1:#{port}#{path}", shot)
    stop_supervised!(:page)
    result
  end

  # The color of a PNG's pixel at the top left, read back by the browser's
  # own rules: 8-bit RGB or RGBA, the first scanline's filter undone for one
  # pixel, which every filter leaves as it is.
  defp corner(<<_sig::binary-size(8), rest::binary>>) do
    idat = rest |> chunks() |> IO.iodata_to_binary()
    <<_filter, r, g, b, _::binary>> = :zlib.uncompress(idat)
    {r, g, b}
  end

  defp chunks(<<n::32, "IDAT", data::binary-size(n), _crc::32, rest::binary>>),
    do: [data | chunks(rest)]

  defp chunks(<<_::32, "IEND", _::binary>>), do: []

  defp chunks(<<n::32, _type::binary-size(4), _::binary-size(n), _crc::32, rest::binary>>),
    do: chunks(rest)

  @tag spec: "ontic.web.shell.req.page_snap_capture"
  test "a copy is drawn at their size, theme and scroll, with its modal dialog over it" do
    assert {:ok, png} = page!(%{})
    assert size(png) == {390, 844}
    assert corner(png) == {0, 255, 0}

    assert {:ok, png} = page!(%{theme: "dark", dpr: 2})
    assert size(png) == {780, 1688}
    assert corner(png) == {255, 255, 0}

    assert {:ok, png} = page!(%{}, "/modal")
    assert corner(png) == {0, 0, 255}
  end

  @tag spec: "ontic.web.shell.req.page_snap_capture"
  test "a full page is as tall as what it scrolls, from its top, and leaves no browser running" do
    assert {:ok, png} = page!(%{full: true})
    assert size(png) == {390, 2000}
    assert corner(png) == {255, 0, 0}

    shot = %{width: 390, height: 844, dpr: 1, theme: "light", full: false}
    assert {:error, :failed} = Snap.Browser.capture(Snap.browser(), "http://127.0.0.1:9/", shot)
    assert {"", 1} = System.cmd("pgrep", ["-f", "ontic-page-snap-"])
  end

  @tag spec: "ontic.web.shell.req.page_picker"
  test "the picker names what they point at, takes it on a click without the click landing, and Escape leaves nothing behind" do
    js = File.read!(Application.app_dir(:ontic, "priv/parts/picker.js"))
    out = Path.join(Ontic.TestTmp.dir!("picker"), "page.html")

    File.write!(out, """
    <!doctype html><title>t</title><body data-phx-session="signed">
    <!-- <OnticWeb.Done.item> lib/done.ex:9 (ontic) --><i>x</i><!-- </OnticWeb.Done.item> -->
    <!-- <OnticWeb.Live.render> lib/live.ex:12 (ontic) --><form id="f" data-phx-session="signed"><input type="hidden" value="csrf"><button id="go" type="button">Start  trial</button></form>
    <div id="box"><span id="label"></span></div><pre id="out"></pre>
    <script type="module">
    #{js}
    const log = [], box = document.getElementById("box"), label = document.getElementById("label"), go = document.getElementById("go")
    go.addEventListener("click", () => log.push("the click landed"))
    for (const type of ["pointerdown", "mousedown", "pointerup", "mouseup"])
      document.addEventListener(type, e => log.push(type + " landed on " + (e.target.id || "body")), true)
    const fire = (el, type, init = {}) => el.dispatchEvent(new (type === "keydown" ? KeyboardEvent : PointerEvent)(type, {bubbles: true, cancelable: true, ...init}))
    const run = () => picker(document, {box, label, skip: el => el === document.body, tag: el => name(el) + " #" + el.id,
      onPick: (picked, el) => log.push(picked ? {...picked, source: source(el)} : "gave up")})
    run()
    fire(go, "pointerover")
    log.push(label.textContent, box.style.display)
    fire(document.body, "click")
    for (const type of ["pointerdown", "mousedown", "pointerup", "mouseup"]) log.push(fire(go, type))
    fire(go, "click")
    log.push(box.style.display)
    run()
    fire(go, "pointerover")
    fire(document.body, "keydown", {key: "Escape"})
    fire(go, "pointerover")
    log.push(box.style.display)
    fire(go, "pointerdown")
    fire(go, "click")
    log.push(describe(document.getElementById("f")).html)
    document.getElementById("out").textContent = btoa(JSON.stringify(log))
    </script>
    """)

    flags =
      ~w(--headless --no-first-run --virtual-time-budget=1000 --dump-dom) ++
        ["--user-data-dir=" <> Path.join(Path.dirname(out), "profile"), "file://" <> out]

    {:ok, {{dom, _err}, 0}} =
      Ontic.Ops.Cmd.run_group(Snap.browser(), flags, timeout: 20_000, separate_stderr?: true)

    [encoded] = Regex.run(~r{<pre id="out">([^<]+)</pre>}, dom, capture: :all_but_first)

    assert [
             ~s(button "Start trial" #go),
             "block",
             # No press reached the page, and the mousedown would focus nothing.
             true,
             false,
             true,
             true,
             picked,
             "none",
             "gave up",
             "none",
             "pointerdown landed on go",
             "the click landed",
             form
           ] = encoded |> Base.decode64!() |> Jason.decode!()

    assert %{"selector" => "#go", "text" => "Start trial", "source" => "lib/live.ex:12"} = picked
    assert %{"w" => _, "h" => _} = picked["viewport"]
    assert %{"x" => _, "y" => _, "w" => _, "h" => _} = picked["rect"]

    # What signs the page never rides to an agent.
    assert form =~ "<form id=\"f\">"
    refute form =~ "signed"
    refute form =~ "csrf"
  end
end
