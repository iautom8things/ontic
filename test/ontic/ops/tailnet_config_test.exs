defmodule Ontic.Ops.TailnetConfigTest do
  # config/runtime.exs's tailnet clauses as the release boots them, fed to
  # OnticWeb.Plugs.TailnetUser and to the LiveView socket's origin check. It
  # moves HOME and sets the plug's app config, so the module runs alone.
  # async: false -- moves OS HOME to read config/runtime.exs
  use OnticWeb.ConnCase, async: false

  @moduletag :ops

  import Ontic.AccountsFixtures

  alias OnticWeb.Plugs.TailnetUser

  @desk "http://127.0.0.1:4848"
  @localhost "http://localhost:4848"
  @tailnet_url "https://ontic.tailnet-test.ts.net"

  setup do
    home = Ontic.TestTmp.dir!("tailnet-home")
    config = Path.join(home, ".config/ontic")
    File.mkdir_p!(config)
    File.write!(Path.join(config, "secret_key_base"), String.duplicate("k", 64))
    File.write!(Path.join(config, "ontic_app.password"), "app-password-for-tests")
    Ontic.InstanceFixture.write!(home)

    owner_fixture()
    {:ok, home: home, config: config}
  end

  # The :ontic config the release builds at boot from this HOME.
  defp boot(home) do
    Ontic.InstanceFixture.runtime(home)[:ontic]
  end

  defp boot_plug!(home) do
    ontic = boot(home)
    Ontic.TestEnv.put(TailnetUser, ontic[TailnetUser])
    ontic
  end

  defp get_login(login, host \\ "ontic.tailnet-test.ts.net") do
    %{build_conn() | host: host}
    |> put_req_header("tailscale-user-login", login)
    |> put_req_header("x-forwarded-for", "100.101.102.103")
    |> get(~p"/login")
  end

  defp form?(conn, status) do
    conn
    |> html_response(status)
    |> LazyHTML.from_document()
    |> LazyHTML.query("#login-form")
    |> Enum.any?()
  end

  defp socket_from(origins, origin) do
    build_conn(:get, "/live/websocket")
    |> put_req_header("origin", origin)
    |> Phoenix.Socket.Transport.check_origin(
      Phoenix.LiveView.Socket,
      OnticWeb.Endpoint,
      check_origin: origins
    )
  end

  @tag spec: "ontic.access.req.tailnet_login_required"
  @tag spec: "ontic.access.req.secrets_at_rest"
  test "the plug serves the configured tailnet_login, refuses any other, and fails closed when missing or blank",
       %{home: home, config: config} do
    path = Path.join(config, "tailnet_login")
    File.write!(Path.join(config, "tailnet_url"), @tailnet_url <> "\n")

    for contents <- [nil, "", "  \n"] do
      if contents, do: File.write!(path, contents), else: File.rm_rf!(path)
      boot_plug!(home)
      refute "owner@example.com" |> get_login() |> form?(403)
    end

    File.write!(path, "owner@example.com\n")

    assert boot_plug!(home)[TailnetUser][:login] == "owner@example.com"
    assert "owner@example.com" |> get_login() |> form?(200)
    refute "someone-else@example.com" |> get_login() |> form?(403)
    assert "owner@example.com" |> get_login("other.example") |> response(403) == "Forbidden"
  end

  @tag spec: "ontic.access.req.socket_origins"
  @tag :capture_log
  test "the LiveView socket allows only loopback and tailnet URL origins and tracks BROWSER_PORT",
       %{home: home, config: config} do
    File.write!(Path.join(config, "tailnet_url"), @tailnet_url <> "\n")
    origins = boot(home)[OnticWeb.Endpoint][:check_origin]

    assert MapSet.new(origins) == MapSet.new([@desk, @localhost, @tailnet_url])
    refute socket_from(origins, @localhost).halted
    refute socket_from(origins, @desk).halted
    refute socket_from(origins, @tailnet_url).halted
    assert %{halted: true, status: 403} = socket_from(origins, "https://evil.example")
    assert %{halted: true, status: 403} = socket_from(origins, "http://ontic.tailnet-test.ts.net")

    File.rm!(Path.join(config, "tailnet_url"))
    origins = boot(home)[OnticWeb.Endpoint][:check_origin]
    assert MapSet.new(origins) == MapSet.new([@desk, @localhost])
    assert %{halted: true, status: 403} = socket_from(origins, "http://localhost:4849")
    assert %{halted: true, status: 403} = socket_from(origins, "http://evil.example:4848")

    moved = Ontic.InstanceFixture.runtime(home, %{"BROWSER_PORT" => "5848"})
    moved_origins = moved[:ontic][OnticWeb.Endpoint][:check_origin]
    refute socket_from(moved_origins, "http://127.0.0.1:5848").halted
    refute socket_from(moved_origins, "http://localhost:5848").halted
    assert %{halted: true, status: 403} = socket_from(moved_origins, @desk)
    assert %{halted: true, status: 403} = socket_from(moved_origins, @localhost)
  end
end
