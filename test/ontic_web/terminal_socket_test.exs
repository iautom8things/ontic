defmodule OnticWeb.TerminalSocketTest do
  # async: false -- the server's processes have no caller to find this test's settings by.
  use Ontic.DataCase, async: false

  import Ontic.AccountsFixtures

  alias Ontic.Accounts
  alias Ontic.Accounts.{Devices, Scope, UserToken}
  alias Ontic.FakeTerminals, as: Fake
  alias Ontic.Terminals
  alias Ontic.Threads.Thread
  alias OnticWeb.TerminalSocket

  @moduletag :web_platform
  @moduletag spec: "ontic.terminals.socket"

  setup do
    Ontic.TestEnv.put(Ontic.Terminals, backends: [{"fake", Fake}])
    agent = Repo.one!(from a in Ontic.Agents.Agent, where: a.slug == "triage-pm")
    row = %Thread{agent_id: agent.id, harness: :claude, profile: "work", permission: :ask}
    thread = Repo.insert!(row)

    {:ok, terminal} =
      Terminals.create("thread:" <> thread.id, :work, %{origin: :human, cwd: "/work/app"})

    # Signing out writes down what may not come back.
    paths = Keyword.put(Ontic.Env.get(Ontic.Paths), :state, Ontic.TestTmp.dir!("terminal-socket"))
    Ontic.TestEnv.put(Ontic.Paths, paths)
    user = owner_fixture()
    sign_in = Accounts.generate_user_session_token(user)
    device = Devices.meet(Repo.one!(UserToken.by_token_query(sign_in)), "Safari")
    {:ok, token} = TerminalSocket.token(Scope.for_user(user, device), terminal)

    server =
      start_supervised!(
        {Bandit, plug: OnticWeb.Endpoint, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    %{
      port: port,
      terminal: terminal,
      ref: terminal.backend_ref,
      token: token,
      device: device,
      sign_in: sign_in
    }
  end

  ## A browser

  defp connect(port, token) do
    path = "/live/terminal/websocket?" <> URI.encode_query(%{token: token, vsn: "2.0.0"})
    {:ok, conn} = Mint.HTTP.connect(:http, "localhost", port, protocols: [:http1])
    offers = [extensions: [Mint.WebSocket.PerMessageDeflate]]
    headers = [{"origin", "http://localhost:#{port}"}]
    {:ok, conn, ref} = Mint.WebSocket.upgrade(:ws, conn, path, headers, offers)
    answer(%{conn: conn, ref: ref, websocket: nil, frames: []}, %{})
  end

  defp answer(browser, %{done: true, status: 101} = got) do
    {:ok, conn, websocket} = Mint.WebSocket.new(browser.conn, browser.ref, 101, got.headers)
    assert List.keyfind(got.headers, "sec-websocket-extensions", 0) == nil
    browser = %{browser | conn: conn, websocket: websocket}
    Enum.reduce(Map.get(got, :data, []), browser, &decode(&2, &1))
  end

  defp answer(_browser, %{done: true, status: status}), do: status

  defp answer(browser, got) do
    {conn, parts} = read(browser.conn)

    got =
      Enum.reduce(parts, got, fn
        {:status, _, status}, got -> Map.put(got, :status, status)
        {:headers, _, headers}, got -> Map.put(got, :headers, headers)
        {:data, _, data}, got -> Map.update(got, :data, [data], &(&1 ++ [data]))
        {:done, _}, got -> Map.put(got, :done, true)
      end)

    answer(%{browser | conn: conn}, got)
  end

  # Two browsers of one test share its mailbox.
  defp read(conn) do
    socket = Mint.HTTP.get_socket(conn)

    receive do
      message when elem(message, 0) in [:tcp, :tcp_closed] and elem(message, 1) == socket ->
        {:ok, conn, parts} = Mint.WebSocket.stream(conn, message)
        {conn, parts}
    after
      5_000 -> flunk("the server sent nothing")
    end
  end

  defp decode(browser, data) do
    {:ok, websocket, frames} = Mint.WebSocket.decode(browser.websocket, data)
    %{browser | websocket: websocket, frames: browser.frames ++ frames}
  end

  defp next(%{frames: [frame | rest]} = browser) do
    frame = with {:text, text} <- frame, do: Jason.decode!(text)
    {frame, %{browser | frames: rest}}
  end

  defp next(browser) do
    {conn, parts} = read(browser.conn)
    browser = %{browser | conn: conn}
    next(Enum.reduce(parts, browser, fn {:data, _, data}, browser -> decode(browser, data) end))
  end

  defp send_frame(browser, frame) do
    {:ok, websocket, data} = Mint.WebSocket.encode(browser.websocket, frame)
    {:ok, conn} = Mint.WebSocket.stream_request_body(browser.conn, browser.ref, data)
    %{browser | conn: conn, websocket: websocket}
  end

  defp say(browser, message), do: send_frame(browser, {:text, Jason.encode!(message)})

  # Skips what came before the end.
  defp closed(browser) do
    case next(browser) do
      {{:close, code, _}, _browser} -> code
      {_frame, browser} -> closed(browser)
    end
  end

  defp seeded(c) do
    browser = connect(c.port, c.token)
    {%{"type" => "seed_start", "cols" => 80, "rows" => 24}, browser} = next(browser)
    {%{"type" => "seed_end"}, browser} = next(browser)

    {%{
       "type" => "state",
       "access" => "private",
       "foreground" => "sh",
       "idle" => true,
       "hidden_input" => false
     }, browser} = next(browser)

    browser
  end

  ## Tests

  test "the terminal's bytes go both ways, uncompressed, also a burst that deflate would refuse",
       c do
    browser = seeded(c)
    Fake.print(c.ref, "hi")
    assert {{:binary, "hi"}, browser} = next(browser)

    burst = String.duplicate("a", 200 * 1024)
    browser = send_frame(browser, {:binary, burst})
    browser = say(browser, %{type: "paste", text: "two\nlines"})
    browser = say(browser, %{type: "ack", bytes: 2})
    browser = say(browser, %{type: "ping"})
    browser = say(browser, %{type: "resize", cols: 100, rows: 30, mode: "take"})

    assert {%{"type" => "size", "cols" => 100, "rows" => 30, "owner" => "ontic"}, _} =
             next(browser)

    inputs = Fake.inputs(c.ref)
    assert {:paste, "two\nlines"} = List.last(inputs)
    assert for({:bytes, bytes} <- inputs, into: "", do: bytes) == burst
  end

  test "a proposed command waits on the page, and its answer runs it", c do
    browser = seeded(c)
    {:ok, _id} = Ontic.Terminals.Hub.stage(c.terminal.id, "mix test", "Triage")

    {%{"type" => "staged", "staged" => %{"id" => id, "command" => "mix test", "by" => "Triage"}},
     browser} = next(browser)

    browser = say(browser, %{type: "hand_back"})
    browser = say(browser, %{type: "answer", id: id, answer: "run"})
    assert {%{"type" => "staged", "staged" => nil}, _} = next(browser)
    assert {:paste, "mix test"} in Fake.inputs(c.ref)
  end

  test "they take the keyboard of an agent's terminal without a key, and give it back", c do
    browser = seeded(c)
    Repo.update!(Ecto.Changeset.change(c.terminal, access: :type))
    Ontic.Terminals.Hub.look_again(c.terminal.id)
    assert {%{"type" => "state", "access" => "type"}, browser} = next(browser)
    browser = say(browser, %{type: "take_over"})
    assert {%{"type" => "keyboard", "who" => "owner"}, browser} = next(browser)
    browser = say(browser, %{type: "hand_back"})
    assert {%{"type" => "keyboard", "who" => "agent"}, _} = next(browser)
    assert Fake.inputs(c.ref) == []
  end

  test "signing the device out closes it at once, and its token opens nothing more", c do
    browser = seeded(c)
    :ok = Devices.sign_out(c.sign_in)
    assert closed(browser) == 4401
    assert closed(connect(c.port, c.token)) == 4401
  end

  test "a token opens the one terminal it names, and only while the row agrees", c do
    assert connect(c.port, "made up") == 403
    Repo.update_all(Ontic.Terminals.Terminal, set: [domain: :personal])
    assert closed(connect(c.port, c.token)) == 4404
    assert :error = TerminalSocket.token(%Scope{device_id: nil}, c.terminal)
  end

  test "it says why it ends: the program ended, or a frame it does not know", c do
    browser = seeded(c)
    strange = seeded(c)
    assert strange |> say(%{type: "resize", cols: 0, rows: 1, mode: "take"}) |> closed() == 4400
    Fake.exit_program(c.ref)
    assert closed(browser) == 4410
    assert closed(connect(c.port, c.token)) == 4404
  end
end
