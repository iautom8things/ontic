defmodule Ontic.Fleet.Transport.SshTunnel do
  @moduledoc """
  A persistent SSH tunnel to a peer (ontic.decision.fleet_transport):
  `ssh -N -L <socket>:127.0.0.1:<remote_port> <ssh_target>` under
  erlexec, so the peer's agent endpoint answers on a Unix socket here and
  never listens on a network address.

    * The key is the peer's own `ssh_key_path`, with `IdentitiesOnly=yes`
      and `IdentityAgent=none`, so ssh offers that key and nothing from the
      agent. On the peer, authorized_keys pins it with
      `restrict,port-forwarding,permitopen="127.0.0.1:<port>",permitlisten="127.0.0.1:1",command="/usr/bin/false"`.
    * The socket is `/tmp/ontic-<uid>/p-<hash>-<gen>.sock`: short enough
      for the 104-byte Unix socket limit, in a folder of mode 0700, bound
      with mask 0177, new for every generation so a late close of an old
      tunnel never removes a new one's socket.
    * erlexec runs ssh with `:kill_group` in its own process group, so
      closing the tunnel, or the VM going down, ends ssh and anything it
      started.
    * Requests go through `Ontic.Fleet.Finch` (calls: 2 s to connect, 3 s
      to answer, no retry) and the event stream through
      `Ontic.Fleet.StreamFinch` (45 s between chunks, three 15 s
      heartbeats, unless the request says otherwise).
  """
  @behaviour Ontic.Fleet.Transport

  alias Ontic.Fleet.Transport

  @rpc_receive_ms to_timeout(second: 3)
  @stream_receive_ms to_timeout(second: 45)
  @ready_ms to_timeout(second: 10)
  @poll_ms 50

  @impl Transport
  def open(peer, gen) do
    if Ontic.Application.quiet?(),
      do: {:error, :offline, "Ontic runs quiet and opens no tunnel."},
      else: open_tunnel(peer, gen)
  end

  defp open_tunnel(peer, gen) do
    with {:ok, key} <- key(peer),
         {:ok, socket} <- socket_path(peer, gen) do
      _ = File.rm(socket)

      case :exec.run(argv(peer, key, socket), exec_options()) do
        {:ok, pid, os_pid} ->
          handle = %{pid: pid, os_pid: os_pid, socket: socket}
          await_socket(handle, System.monotonic_time(:millisecond) + ready_ms(), "")

        {:error, reason} ->
          {:error, :offline, "ssh did not start. " <> Ontic.Reason.words(reason, "Starting ssh")}
      end
    end
  end

  @impl Transport
  def close(%{os_pid: os_pid, socket: socket}) do
    Ontic.Ops.Cmd.stop(os_pid)
    _ = File.rm(socket)
    :ok
  end

  @impl Transport
  def req_options(%{socket: socket}, :rpc),
    do: [unix_socket: socket, finch: [name: Ontic.Fleet.Finch], receive_timeout: @rpc_receive_ms]

  def req_options(%{socket: socket}, :stream),
    do: [
      unix_socket: socket,
      finch: [name: Ontic.Fleet.StreamFinch],
      receive_timeout: @stream_receive_ms
    ]

  @impl Transport
  def handle_message(%{os_pid: os_pid}, {:stderr, os_pid, data}), do: {:stderr, data}
  def handle_message(%{os_pid: os_pid}, {:DOWN, os_pid, :process, _pid, why}), do: {:down, why}
  def handle_message(_handle, _message), do: :unknown

  @doc "The erlexec options ssh runs under."
  @spec exec_options() :: list()
  def exec_options, do: [:kill_group, {:group, 0}, :stderr, :monitor, {:kill_timeout, 1}]

  @doc """
  The ssh command line for `peer` with `key`, forwarding `socket` to the
  peer's 127.0.0.1:<remote_port>.
  """
  @spec argv(map(), Path.t(), Path.t()) :: [String.t()]
  def argv(peer, key, socket) do
    [ssh() | ~w(-N -T)] ++
      Enum.flat_map(ssh_options(), &["-o", &1]) ++
      ["-i", key, "-L", "#{socket}:127.0.0.1:#{peer.remote_port}", peer.ssh_target]
  end

  defp ssh_options do
    [
      "BatchMode=yes",
      "ExitOnForwardFailure=yes",
      "IdentitiesOnly=yes",
      "IdentityAgent=none",
      "ControlMaster=no",
      "ControlPath=none",
      "ConnectTimeout=10",
      "ServerAliveInterval=15",
      "ServerAliveCountMax=3",
      "StreamLocalBindMask=0177",
      "StreamLocalBindUnlink=yes"
    ]
  end

  @doc """
  The socket for `peer`'s generation `gen`, in `/tmp/ontic-<uid>/`,
  which it makes with mode 0700 when missing. A folder there that is not
  this user's, or is a link, is refused.

  One for a single call (`:once`) starts with `c-` and not `p-`. So it never takes the place
  of the peer process's socket, and no other call finds it and loses it when this one ends.
  """
  @spec socket_path(map(), pos_integer() | :once) ::
          {:ok, Path.t()} | {:error, :offline, String.t()}
  def socket_path(peer, gen) do
    dir = socket_dir()

    with :ok <- private_dir(dir) do
      hash =
        :crypto.hash(:sha256, peer.name <> "\0" <> peer.ssh_target)
        |> Base.encode16(case: :lower)
        |> binary_part(0, 8)

      name =
        if gen == :once,
          do: "c-#{hash}-#{System.unique_integer([:positive])}",
          else: "p-#{hash}-#{gen}"

      {:ok, Path.join(dir, name <> ".sock")}
    end
  end

  @doc "The folder every tunnel socket lives in: `/tmp/ontic-<uid>`."
  @spec socket_dir() :: Path.t()
  def socket_dir, do: "/tmp/ontic-#{uid()}"

  defp private_dir(dir) do
    _ = File.mkdir(dir)

    case File.lstat(dir) do
      {:ok, %File.Stat{type: :directory, uid: uid}} ->
        if uid === uid() do
          File.chmod!(dir, 0o700)
          :ok
        else
          {:error, :offline,
           "#{dir} belongs to another user, so Ontic will not put a socket in it."}
        end

      _link_or_missing ->
        {:error, :offline, "#{dir} is not a folder Ontic can use for its sockets."}
    end
  end

  defp uid do
    case :persistent_term.get({__MODULE__, :uid}, nil) do
      nil ->
        {out, 0} = System.cmd("id", ["-u"])
        uid = out |> String.trim() |> String.to_integer()
        :persistent_term.put({__MODULE__, :uid}, uid)
        uid

      uid ->
        uid
    end
  end

  defp key(%{ssh_key_path: path}) when is_binary(path) do
    path = Path.expand(path)

    if File.regular?(path),
      do: {:ok, path},
      else: {:error, :auth_error, "The SSH key for this machine is missing at #{path}."}
  end

  defp key(_peer),
    do:
      {:error, :auth_error,
       "No SSH key is set for this machine, so Ontic does not try to reach it."}

  defp await_socket(handle, deadline, stderr) do
    %{os_pid: os_pid, socket: socket} = handle

    receive do
      {:stderr, ^os_pid, data} ->
        await_socket(handle, deadline, stderr <> data)

      {:DOWN, ^os_pid, :process, _pid, _why} ->
        _ = File.rm(socket)
        {:error, Transport.classify(stderr), last_line(stderr)}
    after
      @poll_ms ->
        cond do
          socket_ready?(socket) ->
            {:ok, handle}

          System.monotonic_time(:millisecond) >= deadline ->
            close(handle)
            {:error, :offline, "ssh opened no tunnel within #{div(ready_ms(), 1000)} s."}

          true ->
            await_socket(handle, deadline, stderr)
        end
    end
  end

  defp socket_ready?(socket), do: match?({:ok, %File.Stat{type: :other}}, File.lstat(socket))

  defp last_line(""), do: "ssh exited before the tunnel opened."

  defp last_line(stderr) do
    stderr |> String.split(~r/\R/, trim: true) |> List.last() |> String.trim()
  end

  defp ssh, do: Keyword.get(Ontic.Env.get(Ontic.Fleet, []), :ssh, "/usr/bin/ssh")
  defp ready_ms, do: Keyword.get(Ontic.Env.get(Ontic.Fleet, []), :ready_ms, @ready_ms)
end
