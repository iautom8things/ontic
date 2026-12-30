defmodule Ontic.Fleet.SshTunnelTest do
  # The ssh command line, the socket path and its folder, a missing key
  # refused before ssh runs, and the thread's refusal to show a tunnel
  # socket. No ssh runs here; test/host/ssh_tunnel_host_test.exs runs one.
  use ExUnit.Case, async: true

  @moduletag :projects

  alias Ontic.Fleet.Transport.SshTunnel

  @peer %{
    name: "annex",
    ssh_target: "me@annex",
    remote_port: 4849,
    ssh_key_path: nil
  }

  setup do
    Ontic.TestEnv.mark_async()
    Ontic.TestEnv.put(Ontic.Fleet, ssh: "/usr/bin/false")
    :ok
  end

  @tag spec: "ontic.platform.fleet_transport"
  test "ssh offers only the peer's key and forwards the socket to the peer's loopback port" do
    argv =
      SshTunnel.argv(%{@peer | remote_port: 4949}, "/keys/annex", "/tmp/ontic-501/p-1-1.sock")

    assert ["/usr/bin/false", "-N", "-T" | _] = argv
    options = for ["-o", option] <- Enum.chunk_every(argv, 2, 1, :discard), do: option

    for option <-
          ~w(IdentitiesOnly=yes IdentityAgent=none BatchMode=yes ExitOnForwardFailure=yes StreamLocalBindMask=0177),
        do: assert(option in options)

    assert ["-i", "/keys/annex", "-L", "/tmp/ontic-501/p-1-1.sock:127.0.0.1:4949", "me@annex"] =
             Enum.take(argv, -5)

    assert SshTunnel.exec_options() -- [{:kill_timeout, 1}] ==
             [:kill_group, {:group, 0}, :stderr, :monitor]
  end

  @tag spec: "ontic.platform.fleet_transport"
  test "the socket of a single call is never one of the peer process's" do
    sockets = for gen <- [1, :once, :once], do: elem(SshTunnel.socket_path(@peer, gen), 1)
    assert ["p-" <> _, "c-" <> _, "c-" <> _] = Enum.map(sockets, &Path.basename/1)
    assert Enum.uniq(sockets) == sockets
    assert Enum.all?(sockets, &(byte_size(&1) < 80))
  end

  @tag spec: "ontic.platform.fleet_transport"
  test "a peer with no key, or a key file that is not there, is an auth error and ssh never runs" do
    assert {:error, :auth_error, "No SSH key is set" <> _} = SshTunnel.open(@peer, 1)

    assert {:error, :auth_error, "The SSH key for this machine is missing" <> _} =
             SshTunnel.open(%{@peer | ssh_key_path: "/no/such/key"}, 1)
  end

  # Req warns before it connects, so a socket that is not there is enough.
  @tag spec: "ontic.platform.fleet_transport"
  test "a request goes to the tunnel's socket and prints no warning" do
    for kind <- [:rpc, :stream] do
      options = SshTunnel.req_options(%{socket: "/no/such/tunnel.sock"}, kind)

      printed =
        ExUnit.CaptureIO.capture_io(:stderr, fn ->
          assert {:error, %Req.TransportError{reason: :enoent}} =
                   Req.get([url: "http://tunnel/healthz", retry: false] ++ options)
        end)

      refute printed =~ "deprecated"
    end
  end
end
