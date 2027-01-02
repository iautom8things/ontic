defmodule OnticWeb.PeerUiTest do
  # The way of a setup page through this machine. The one that is shown asks nobody who is signed in
  # and knows no origin, so both are checked here alone.
  use OnticWeb.ConnCase, async: true

  alias Ontic.{Accounts, FleetStub}

  @moduletag :web_platform
  @moduletag spec: "ontic.access.req.setup_page_way"

  @sockets ~w(/peer-ui/annex/live/websocket /peer-ui/annex/live/uploads/websocket)

  setup do
    FleetStub.use_stub!()
    test = self()

    FleetStub.online!("annex", %{}, fn conn ->
      send(test, {:asked, conn.request_path, conn.req_headers})

      case conn.request_path do
        "/peer/v1/page/settings" ->
          conn
          |> Plug.Conn.put_resp_header("set-cookie", "_ontic_page=pass; path=/peer-ui/annex")
          |> Plug.Conn.prepend_resp_headers([{"set-cookie", "_ontic_key=theirs; path=/"}])
          |> Plug.Conn.put_resp_header("x-ontic-serves", "work")
          |> Plug.Conn.put_resp_content_type("text/html")
          |> Plug.Conn.send_resp(200, "the page of annex")

        _pass ->
          Plug.Conn.send_resp(conn, 403, "")
      end
    end)

    :ok
  end

  defp upgrade(conn, path, headers) do
    [{"upgrade", "websocket"}, {"connection", "upgrade"} | headers]
    |> Enum.reduce(conn, fn {key, value}, conn -> put_req_header(conn, key, value) end)
    |> get(path)
  end

  defp host(conn),
    do: %{conn | host: "localhost", req_headers: [{"host", "localhost"} | conn.req_headers]}

  defp signed_in(context), do: register_and_log_in_owner(context).conn

  test "a socket opens only for the owner who is signed in here", %{conn: conn} do
    for path <- @sockets do
      assert conn |> host() |> upgrade(path, [{"origin", "http://localhost"}]) |> response(401)
    end

    refute_received {:asked, "/peer/v1/page" <> _, _headers}
  end

  @tag :capture_log
  test "a socket opens only from a page of this Ontic", context do
    conn = context |> signed_in() |> host()

    for path <- @sockets do
      for origin <- [
            [],
            ["http://evil.example"],
            ["http://localhost:81"],
            ["http://localhost.evil.example"],
            ["null"]
          ] do
        headers = Enum.map(origin, &{"origin", &1})
        assert conn |> upgrade(path, headers) |> response(403) == "Forbidden", inspect(origin)
      end
    end

    refute_received {:asked, "/peer/v1/page" <> _, _headers}

    # From its own page it goes on, and annex is asked.
    for path <- @sockets do
      upgrade(conn, path, [{"origin", "http://localhost"}])
      assert_received {:asked, "/peer/v1/page/pass", _headers}
    end
  end

  @tag :capture_log
  test "a socket takes the origins the other sockets take, with their scheme", context do
    Ontic.TestEnv.put(OnticWeb.Endpoint,
      check_origin: ["http://127.0.0.1:4848", "https://ontic.tailnet-test.ts.net"]
    )

    own = "ontic.tailnet-test.ts.net"
    conn = signed_in(context)
    conn = %{conn | host: own, req_headers: [{"host", own} | conn.req_headers]}

    Ontic.TestEnv.put(OnticWeb.Plugs.TailnetUser,
      url: "https://" <> own,
      login: "owner@example.com"
    )

    conn = put_req_header(conn, "tailscale-user-login", "owner@example.com")

    for path <- @sockets do
      for origin <- ["http://" <> own, "https://" <> own <> ":8443", "https://other.example"] do
        assert conn |> upgrade(path, [{"origin", origin}]) |> response(403) == "Forbidden", origin
      end

      refute_received {:asked, "/peer/v1/page" <> _, _headers}
      upgrade(conn, path, [{"origin", "https://" <> own}])
      assert_received {:asked, "/peer/v1/page/pass", _headers}
    end
  end

  test "a page needs the sign-in too, and no cookie of this Ontic goes along or comes back",
       context do
    assert build_conn() |> get("/peer-ui/annex/settings") |> response(401)
    refute_received {:asked, "/peer/v1/page" <> _, _headers}

    conn =
      context
      |> signed_in()
      |> put_req_cookie("theme", "dark")
      |> put_req_cookie("_ontic_web_user_remember_me", "mine")
      |> put_req_cookie("_ontic_page", "old")
      |> get("/peer-ui/annex/settings")

    assert response(conn, 200) == "the page of annex"
    assert_received {:asked, "/peer/v1/page/settings", headers}
    assert {"cookie", "_ontic_page=old; theme=dark"} in headers
    assert {"x-ontic-domains", _domains} = List.keyfind(headers, "x-ontic-domains", 0)

    assert "_ontic_page=pass; path=/peer-ui/annex" in get_resp_header(conn, "set-cookie")
    refute Enum.any?(get_resp_header(conn, "set-cookie"), &(&1 =~ "theirs"))
    assert get_resp_header(conn, "x-ontic-serves") == []
  end

  @tag :capture_log
  test "while setup pages open only there, nothing is carried and the page around it says so",
       context do
    :ok = Ontic.Safety.Switches.switch(:owner, :setup_pages, false)
    conn = context |> signed_in() |> host()

    assert conn |> get("/peer-ui/annex/settings") |> response(403) =~ "do not open in here"
    assert conn |> get("/peer-ui/annex/assets/app.js") |> response(403)

    for path <- @sockets, dest <- ~w(websocket document) do
      conn = put_req_header(conn, "sec-fetch-dest", dest)
      assert conn |> upgrade(path, [{"origin", "http://localhost"}]) |> response(403)
    end

    refute_received {:asked, "/peer/v1/page" <> _, _headers}

    alone = conn |> put_req_header("sec-fetch-dest", "document") |> get("/peer-ui/annex/settings")
    assert redirected_to(alone) == "/instances/annex/setup/settings"
  end

  test "opened by itself it is the page around the frame, and no page of this Ontic stands in one",
       context do
    conn = signed_in(context)

    alone = conn |> put_req_header("sec-fetch-dest", "document") |> get("/peer-ui/annex/settings")
    assert redirected_to(alone) == "/instances/annex/setup/settings"

    tab =
      conn
      |> put_req_header("sec-fetch-dest", "document")
      |> get("/peer-ui/annex/instances?tab=mcp")

    assert redirected_to(tab) == "/instances/annex/setup/instances?tab=mcp"

    assert conn |> put_req_header("sec-fetch-dest", "iframe") |> get("/settings") |> response(404)
    assert conn |> get("/settings") |> html_response(200)
    assert Accounts.owner_exists?()
  end
end
