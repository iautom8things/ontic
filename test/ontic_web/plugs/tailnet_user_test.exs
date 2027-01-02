defmodule OnticWeb.Plugs.TailnetUserTest do
  # Sets the plug's app config, so it runs apart from the async tests.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform

  import Ontic.AccountsFixtures

  alias OnticWeb.Plugs.TailnetUser
  alias OnticWeb.UserAuth

  setup do
    owner_fixture()
    :ok
  end

  defp configure(config), do: Ontic.TestEnv.put(TailnetUser, config)

  @url "https://ontic.tailnet-test.ts.net"

  # As tailscale serve hands a request on: the name that was asked for stays in Host.
  defp served(host \\ "ontic.tailnet-test.ts.net"), do: %{build_conn() | host: host}

  defp get_login(headers, conn \\ served()) do
    headers
    |> Enum.reduce(conn, fn {name, value}, conn -> put_req_header(conn, name, value) end)
    |> get(~p"/login")
  end

  defp document(conn, status), do: conn |> html_response(status) |> LazyHTML.from_document()
  defp form?(document), do: not Enum.empty?(LazyHTML.query(document, "#login-form"))
  defp refusal(document), do: document |> LazyHTML.query("#tailnet-refusal") |> LazyHTML.text()

  # GET / as the browser pipeline runs it for live_session :ontic, which has
  # no route until A3b.
  defp get_home(headers) do
    conn =
      Enum.reduce(headers, %{served() | request_path: "/"}, fn {name, value}, conn ->
        put_req_header(conn, name, value)
      end)
      |> init_test_session(%{})
      |> TailnetUser.call([])

    if conn.halted do
      conn
    else
      conn |> UserAuth.fetch_current_scope_for_user([]) |> UserAuth.require_authenticated_user([])
    end
  end

  @tag spec: "ontic.access.req.tailnet_login_required"
  test "wrong, duplicate, or unconfigured Tailscale-User-Login gets 403 before any form" do
    configure(url: @url, login: "owner@example.com")

    document =
      [{"tailscale-user-login", "someone-else@example.com"}] |> get_login() |> document(403)

    assert refusal(document) == "Tailscale-User-Login: someone-else@example.com"
    refute form?(document)

    dup =
      served()
      |> Map.update!(
        :req_headers,
        &[
          {"tailscale-user-login", "owner@example.com"},
          {"tailscale-user-login", "someone@example.com"} | &1
        ]
      )
      |> get(~p"/login")
      |> document(403)

    assert refusal(dup) == "Tailscale-User-Login: owner@example.com, someone@example.com"
    refute form?(dup)

    for config <- [[login: ""], [login: "  \n"], []] do
      configure([url: @url] ++ config)
      doc = [{"tailscale-user-login", "owner@example.com"}] |> get_login() |> document(403)
      assert refusal(doc) == "Tailscale-User-Login: owner@example.com"
      refute form?(doc)
    end
  end

  @tag spec: "ontic.access.req.tailnet_login_required"
  test "a forwarded request with no Tailscale-User-Login gets 403 with the missing-header line" do
    configure(url: @url, login: "owner@example.com")

    document = [{"x-forwarded-for", "100.101.102.103"}] |> get_login() |> document(403)

    assert refusal(document) =~
             "This request came through the tailnet with no Tailscale-User-Login header."

    refute form?(document)

    configure(url: @url, login: "owner@example.com", forwarding_headers: ["x-probe-forwarded"])
    assert [{"x-probe-forwarded", "1"}] |> get_login() |> html_response(403)
    assert [{"x-forwarded-for", "100.101.102.103"}] |> get_login() |> response(403)
  end

  @tag spec: "ontic.access.req.tailnet_login_required"
  test "the configured login and direct loopback get the form and still need the password" do
    configure(url: @url, login: "owner@example.com")
    headers = [{"tailscale-user-login", "owner@example.com"}, {"x-forwarded-for", "100.64.0.7"}]

    assert headers |> get_login() |> document(200) |> form?()
    assert headers |> get_home() |> redirected_to() == ~p"/login"
    assert [] |> get_login(build_conn()) |> document(200) |> form?()
    assert [] |> get_home() |> redirected_to() == ~p"/login"
  end

  @tag spec: "ontic.access.req.tailnet_login_required"
  test "a Tailscale-User-Login counts only at the tailnet address, and no login changes the answer" do
    own = "ontic.tailnet-test.ts.net"

    for {url, host} <- [
          {@url, "other.example"},
          {@url, "127.0.0.1"},
          {@url, "localhost"},
          {@url, own <> ".other.example"},
          {"", own},
          {nil, own}
        ] do
      configure(local_only: true, url: url, login: "owner@example.com")

      answers =
        for login <- ["owner@example.com", "someone-else@example.com"] do
          conn = get_login([{"tailscale-user-login", login}], served(host))
          {conn.status, conn.resp_body}
        end

      assert answers == [{403, "Forbidden"}, {403, "Forbidden"}], inspect({url, host})
    end

    for url <- [@url, @url <> "/", "https://Ontic.tailnet-test.ts.net"] do
      configure(local_only: true, url: url, login: "owner@example.com")

      assert [{"tailscale-user-login", "owner@example.com"}]
             |> get_login()
             |> document(200)
             |> form?()
    end
  end

  @tag spec: "ontic.access.req.loopback_listeners"
  test "legacy Fleet authority stays agent-only and raw Host must agree with the request URI" do
    alias OnticWeb.Plugs.LoopbackOnly
    peer = %{build_conn() | host: "peer", port: 4849, req_headers: [{"host", "peer:4849"}]}
    assert :ok == LoopbackOnly.check_conn(peer, :agent)
    assert {:error, :non_loopback_host} = LoopbackOnly.check_conn(peer)
    refute OnticWeb.AgentEndpoint.direct_only(peer, []).halted

    for bad <- [
          %{peer | remote_ip: {10, 0, 0, 2}},
          put_req_header(peer, "origin", "https://peer"),
          put_req_header(peer, "x-forwarded-for", "127.0.0.1"),
          %{peer | host: "localhost"},
          %{peer | req_headers: [{"host", "phone.example"}]},
          %{peer | req_headers: [{"host", "peer:1"}]},
          %{peer | req_headers: [{"host", "peer"}, {"host", "peer"}]}
        ] do
      assert OnticWeb.AgentEndpoint.direct_only(bad, []).halted
    end
  end

  @tag spec: "ontic.platform.trusted_proxy"
  test "authenticated ingress strips credentials and still requires owner sign-in" do
    token = String.duplicate("t", 32)

    proxy =
      OnticWeb.Plugs.TrustedProxy.config!("https://phone.example,https://tablet.example", token)

    configure(trusted_proxy: proxy)

    conn =
      %{build_conn() | host: "phone.example", port: 443}
      |> put_req_header("x-forwarded-proto", "https")
      |> put_req_header("x-ontic-proxy-token", token)
      |> put_req_header("origin", "https://phone.example")

    result = get(conn, "/")
    assert redirected_to(result) == "/login"
    assert result.scheme == :https
    assert get_req_header(result, "x-ontic-proxy-token") == []
    assert get_req_header(result, "x-forwarded-proto") == []
    assert form?(document(get(conn, "/login"), 200))

    for bad <- [
          %{conn | remote_ip: {10, 1, 1, 1}},
          %{conn | host: "evil.example"},
          put_req_header(conn, "origin", "https://tablet.example"),
          put_req_header(conn, "x-forwarded-proto", "http"),
          put_req_header(conn, "x-forwarded-host", "phone.example"),
          put_req_header(conn, "via", "another"),
          put_req_header(conn, "tailscale-user-login", "owner@example.com"),
          put_req_header(conn, "x-ontic-proxy-token", "bad"),
          delete_req_header(conn, "x-ontic-proxy-token"),
          Map.update!(conn, :req_headers, &[{"x-forwarded-proto", "https"} | &1])
        ] do
      assert response(get(bad, "/login"), 403)
    end

    assert response(get(conn, "/setup"), 403)
    assert response(get(conn, "/snaps/enter/guess"), 404)
    assert response(get(delete_req_header(conn, "origin"), "/live/websocket"), 403)
    assert response(get(delete_req_header(conn, "origin"), "/live/uploads/websocket"), 403)
    assert response(post(delete_req_header(conn, "origin"), "/login", %{}), 403)

    assert response(
             Phoenix.ConnTest.dispatch(conn, OnticWeb.AgentEndpoint, :get, "/healthz", nil),
             403
           )
  end

  @tag spec: "ontic.platform.trusted_proxy"
  test "only authenticated ingress can use phone origins and unexpected forwarding headers are refused" do
    alias OnticWeb.Plugs.TrustedProxy
    configure([])

    for key <- ~w(via x-real-ip x-forwarded-custom cf-connecting-ip x-ontic-proxy-token) do
      hdr_conn = put_req_header(build_conn(), key, "value")
      assert response(get(hdr_conn, "/login"), 403)

      assert response(
               Phoenix.ConnTest.dispatch(hdr_conn, OnticWeb.AgentEndpoint, :get, "/healthz", nil),
               403
             )
    end

    token = String.duplicate("p", 32)

    for host <- ~w(localhost phone.localhost 127.0.0.1 ::1 [::1] phone.example:8443) do
      assert_raise RuntimeError, fn -> TrustedProxy.config!("https://" <> host, token) end
    end

    proxy = TrustedProxy.config!("https://phone.example", token)
    configure(trusted_proxy: proxy)
    direct = put_req_header(build_conn(), "origin", "https://phone.example")
    assert response(get(direct, "/live/websocket"), 403)
    assert response(get(direct, "/live/longpoll"), 403)

    conn =
      %{direct | host: "phone.example", port: 443, path_info: ["100%"]}
      |> put_req_header("x-ontic-proxy-token", token)
      |> put_req_header("x-forwarded-proto", "https")

    refute TrustedProxy.call(conn, proxy).halted
    assert response(get(%{conn | port: 8443}, "/login"), 403)

    refute TrustedProxy.call(
             %{conn | port: 80, req_headers: [{"host", conn.host} | conn.req_headers]},
             proxy
           ).halted

    assert TrustedProxy.call(
             %{conn | req_headers: [{"host", conn.host <> ":80"} | conn.req_headers]},
             proxy
           ).halted

    for bad <- [%{build_conn() | host: "external.example"}, direct] do
      assert %{status: 403, halted: true} = OnticWeb.AgentEndpoint.direct_only(bad, [])
    end

    assert %{halted: false} = OnticWeb.AgentEndpoint.direct_only(build_conn(), [])
  end
end
