defmodule Ontic.Host.SshTunnelHostTest do
  # The tunnel's teardown on homebox's real erlexec and /tmp. A stand-in for
  # ssh opens the forwarded Unix socket with nc and leaves a child in its
  # process group; closing the tunnel must end both and remove the socket.
  # The real ssh to annex is the Stage 0 check in fleet-transport.md.
  use ExUnit.Case, async: false

  alias Ontic.Fleet.Transport.SshTunnel
  alias Ontic.RuntimeCase

  @moduletag :host

  setup do
    dir = Ontic.TestTmp.dir!("ssh-tunnel-host")
    ssh = Path.join(dir, "ssh")
    key = Path.join(dir, "key")
    File.write!(key, "not a real key\n")

    # Reads the socket out of -L, listens on it with nc as a child in its
    # own process group, and writes the child's pid beside the socket.
    File.write!(ssh, """
    #!/bin/bash
    prev=""
    for a in "$@"; do
      if [ "$prev" = "-L" ]; then sock="${a%%:127.0.0.1:*}"; fi
      prev="$a"
    done
    /usr/bin/nc -lU "$sock" &
    echo $! > "$sock.child"
    wait
    """)

    File.chmod!(ssh, 0o755)
    Ontic.TestEnv.put(Ontic.Fleet, ssh: ssh, ready_ms: 5_000)
    %{key: key}
  end

  @tag spec: "ontic.platform.fleet_transport"
  test "closing the tunnel kills ssh's whole process group and removes its short socket", %{
    key: key
  } do
    peer = %{
      name: "host-#{System.unique_integer([:positive])}",
      ssh_target: "me@nowhere",
      remote_port: 4849,
      ssh_key_path: key
    }

    assert {:ok, %{os_pid: ssh_pid, socket: socket} = handle} = SshTunnel.open(peer, 1)
    assert byte_size(socket) < 80
    assert String.starts_with?(socket, "/tmp/ontic-")
    assert RuntimeCase.eventually(fn -> File.exists?(socket <> ".child") end)
    child = socket |> Kernel.<>(".child") |> File.read!() |> String.trim()

    assert RuntimeCase.os_alive?(ssh_pid)
    assert RuntimeCase.os_alive?(child)

    assert :ok = SshTunnel.close(handle)

    assert RuntimeCase.eventually(fn ->
             not RuntimeCase.os_alive?(ssh_pid) and not RuntimeCase.os_alive?(child)
           end)

    refute File.exists?(socket)
    File.rm(socket <> ".child")
  end
end
