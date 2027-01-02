defmodule OnticWeb.Peer.RelayTest do
  # Two linked installations on real sockets: a browser opens a WebSocket here, and the other
  # installation serves it.
  use Ontic.DataCase, async: true

  alias Ontic.Fleet.{Dial, Links, Manager, Peer}
  alias Ontic.{FleetStub, HostFiles, Instances, SecondInstall}
  alias Ontic.Safety.Switches
  alias OnticWeb.Peer.{LinkedSocket, PeerAuth, Relay}

  @moduletag :web_platform
  @moduletag spec: "ontic.access.req.linked_socket"

  defmodule Echo do
    @moduledoc "Says one thing as it opens, gives back what it gets, and ends when it is told to."
    @behaviour WebSock

    @impl true
    def init(test) do
      send(test, {:opened, self()})
      {:push, {:text, "first"}, test}
    end

    @impl true
    def handle_in({"end", opcode: :text}, test),
      do: {:stop, :normal, {4410, ""}, [{:binary, "last"}], test}

    def handle_in({data, opcode: kind}, test), do: {:push, {kind, data}, test}

    @impl true
    def handle_info(_message, test), do: {:ok, test}

    @impl true
    def terminate(_why, test), do: send(test, :ended)
  end

  setup do
    FleetStub.use_stub!()
    test = self()

    there =
      SecondInstall.start!("annex", fn
        %{path_info: ["echo"]} = conn -> echo(PeerAuth.call(conn, [:operator]), test)
        conn -> OnticWeb.AgentEndpoint.call(conn, OnticWeb.AgentEndpoint.init([]))
      end)

    SecondInstall.link!(there, "one-key")
    terminals!(there, true)
    signed_in = "users_sessions:" <> Ecto.UUID.generate()

    port =
      SecondInstall.serve!(fn conn ->
        setup_page? = conn.request_path == "/setup"

        case dial() do
          {:ok, way} ->
            state = Map.merge(way, %{signed_in: [signed_in, nil], setup_page?: setup_page?})
            WebSockAdapter.upgrade(conn, Relay, state, [])

          {:refused, status} ->
            Plug.Conn.send_resp(conn, status, "")
        end
      end)

    %{there: there, port: port, signed_in: signed_in}
  end

  # A changed link ends the event stream too, and there is no way until the next one is open.
  defp dial(tries \\ 50) do
    case Dial.open("annex", "/echo") do
      :offline when tries > 0 -> receive(after: (50 -> dial(tries - 1)))
      answer -> answer
    end
  end

  defp echo(%{halted: true} = conn, _test), do: conn

  defp echo(conn, test) do
    still? = fn -> Instances.may_terminal_here?(conn.assigns.peer_name) end
    LinkedSocket.upgrade(conn, Echo, test, still?, [])
  end

  # As the owner's editor would.
  defp terminals!(there, on?),
    do: change!(there, &Map.merge(&1, %{"may_terminal_here" => on?, "terminals_off" => not on?}))

  defp change!(there, change) do
    SecondInstall.at(there, fn ->
      :ok = HostFiles.update_json(Instances.peers_path(), [], &{:ok, Enum.map(&1, change)})
    end)
  end

  ## A browser

  defp connect(port, path \\ "/") do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", port, mode: :passive, protocols: [:http1])
    {:ok, conn, ref} = Mint.WebSocket.upgrade(:ws, conn, path, [])
    answer(conn, ref, [])
  end

  defp answer(conn, ref, seen) do
    {:ok, conn, parts} = Mint.WebSocket.recv(conn, 0, 5_000)
    seen = seen ++ parts

    if {:done, ref} in seen do
      {:status, _, status} = List.keyfind(seen, :status, 0)
      {:headers, _, headers} = List.keyfind(seen, :headers, 0)

      with {:ok, conn, websocket} <- Mint.WebSocket.new(conn, ref, status, headers) do
        early = for {:data, _, data} <- seen, into: "", do: data
        decode(%{conn: conn, ref: ref, websocket: websocket, frames: []}, early)
      else
        {:error, _conn, _why} -> status
      end
    else
      answer(conn, ref, seen)
    end
  end

  defp decode(browser, data) do
    {:ok, websocket, frames} = Mint.WebSocket.decode(browser.websocket, data)
    %{browser | websocket: websocket, frames: browser.frames ++ frames}
  end

  defp next(%{frames: [frame | rest]} = browser), do: {frame, %{browser | frames: rest}}

  defp next(browser) do
    {:ok, conn, parts} = Mint.WebSocket.recv(browser.conn, 0, 5_000)
    data = for {:data, _, data} <- parts, into: "", do: data
    next(decode(%{browser | conn: conn}, data))
  end

  defp say(browser, frame) do
    {:ok, websocket, data} = Mint.WebSocket.encode(browser.websocket, frame)
    {:ok, conn} = Mint.WebSocket.stream_request_body(browser.conn, browser.ref, data)
    %{browser | conn: conn, websocket: websocket}
  end

  defp opened(port, path \\ "/") do
    browser = connect(port, path)
    assert_receive {:opened, socket}, 5_000
    assert {{:text, "first"}, browser} = next(browser)
    {browser, socket}
  end

  defp code(browser) do
    assert {{:close, code, _why}, _browser} = next(browser)
    code
  end

  test "text and binary go both ways as they came, and the end comes with its code", c do
    {browser, _socket} = opened(c.port)
    large = :crypto.strong_rand_bytes(1_000_000)
    browser = browser |> say({:binary, large}) |> say({:text, "größer"}) |> say({:binary, <<0>>})
    assert {{:binary, ^large}, browser} = next(browser)
    assert {{:text, "größer"}, browser} = next(browser)
    assert {{:binary, <<0>>}, browser} = next(browser)

    assert {{:binary, "last"}, browser} = browser |> say({:text, "end"}) |> next()
    assert code(browser) == 4410
    assert_receive :ended, 5_000
  end

  test "a change of the link that takes something back closes an open socket at once", c do
    name = Instances.name()

    changes = [
      switch: &Manager.check_now/0,
      key: fn -> Links.save(name, SecondInstall.entry(name, "another-key")) end,
      domains: fn -> Links.save(name, SecondInstall.entry(name, "", ["work"])) end,
      calls: fn -> Links.save(name, %{SecondInstall.entry(name, "") | may_call_here: false}) end,
      link: fn -> Links.remove(name) end
    ]

    for {what, change} <- changes do
      {browser, _socket} = opened(c.port)
      if what == :switch, do: terminals!(c.there, false)
      assert :ok = SecondInstall.at(c.there, change)
      assert code(browser) == 4404, "#{what} left it open"
      assert_receive :ended, 5_000

      # As it was before, for the next change.
      old = if what != :link, do: name
      entry = SecondInstall.entry(name, "one-key")
      assert :ok = SecondInstall.at(c.there, fn -> Links.save(old, entry) end)
      terminals!(c.there, true)
    end
  end

  test "a change that takes nothing back leaves the socket open", c do
    {browser, _socket} = opened(c.port)
    name = Instances.name()
    entry = %{SecondInstall.entry(name, "") | may_start_here: false}
    :ok = SecondInstall.at(c.there, fn -> Links.save(name, entry) end)
    assert {{:text, "still"}, _browser} = browser |> say({:text, "still"}) |> next()
  end

  test "the look every 15 seconds finds a file that was changed by hand", c do
    for change <- [
          &Map.merge(&1, %{"may_terminal_here" => false, "terminals_off" => true}),
          &Map.put(&1, "allowed_domains", ["personal"])
        ] do
      {browser, socket} = opened(c.port)
      change!(c.there, change)
      send(socket, {LinkedSocket, :check})
      assert code(browser) == 4404

      change!(
        c.there,
        &Map.merge(&1, %{"may_terminal_here" => true, "allowed_domains" => ["work"]})
      )
    end

    name = Instances.name()
    {browser, socket} = opened(c.port)
    SecondInstall.at(c.there, fn -> FleetStub.write_key!(name, "new") end)
    send(socket, {LinkedSocket, :check})
    assert code(browser) == 4404
    assert connect(c.port) == 401
  end

  test "a link that may not at the start gets no frame", c do
    terminals!(c.there, false)
    assert code(connect(c.port)) == 4404
    refute_received {:opened, _socket}
  end

  test "a sign-out here closes it", c do
    {browser, _socket} = opened(c.port)
    OnticWeb.Endpoint.broadcast(c.signed_in, "disconnect", %{})
    assert code(browser) == 1000
    assert_receive :ended, 5_000
  end

  @tag spec: "ontic.access.req.setup_page_way"
  test "the socket of a setup page closes when they open only there, and no other one does", c do
    {page, _socket} = opened(c.port, "/setup")
    {terminal, _socket} = opened(c.port)
    :ok = Switches.switch(:owner, :new_links, false)
    assert {{:text, "still"}, page} = page |> say({:text, "still"}) |> next()

    :ok = Switches.switch(:owner, :setup_pages, false)
    assert code(page) == 1000
    assert_receive :ended, 5_000
    assert {{:text, "still"}, _browser} = terminal |> say({:text, "still"}) |> next()

    # Turned off while the way there was opening.
    assert code(connect(c.port, "/setup")) == 1000
  end

  test "the way is open while that machine is there, and offline after" do
    assert Dial.way("annex") == :open
    stop_supervised!({Peer, "annex"})
    assert Dial.way("annex") == :offline
    assert Dial.open("annex", "/echo") == :offline
  end
end
