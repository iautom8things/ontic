defmodule Ontic.Previews.Systemd do
  @moduledoc """
  Runs previews as services of the user's systemd (ontic.worktrees.preview).

  The code of a branch is new, so it runs with less than this Ontic has:

    * Its own network with nothing in it. It reaches no database, no other Ontic,
      no cloud address and not the internet. Many development databases take any
      local connection without a password, the live one included.
    * An empty home and an empty `/run`: no logins, keys, agent sockets or sudo.
      Only the tools in `@tools` show, and what they downloaded, read only.
    * Beside the system's own files it sees its worktree, which it may write, and the
      repo's git folder. Other checkouts are hidden. The worktree's `.git` is read only, since
      it says which git config Ontic reads there afterwards.
    * A clean environment.

  The one way in is the slot's port. systemd listens there, on loopback, and
  `systemd-socket-proxyd` hands each connection into that network. It ends the
  service once no connection was open for 3 hours, and the socket goes with it.

  A host that cannot give a service its own network would run it without, so the
  script checks that first and refuses. Only Linux with systemd has any of this.
  """
  @behaviour Ontic.Previews

  alias Ontic.Ops.Cmd

  @unit "ontic-preview-"
  @proxy "/usr/lib/systemd/systemd-socket-proxyd"
  @tools ~w(.local/share/mise .mix .asdf .bun .cargo/bin .rustup
            .cache/rustler_precompiled .cache/elixir_make)
  # Inside the preview's own network, so every preview can have the same one. Even
  # and under 4800, as an Ontic lane wants it.
  @port 4700
  # systemd-run splits a list of paths at spaces and colons.
  @plain ~r{\A/[\w./@+-]+\z}u

  @script ~S"""
  if [ "$(readlink /proc/self/ns/net)" = "$HOST_NET" ] || [ -e "$XDG_RUNTIME_DIR/bus" ]; then
    echo "This machine cannot keep a preview apart from its logins and databases, so it did not start."
    exit 1
  fi
  env -i HOME="$HOME" USER="$USER" SHELL=/bin/bash PATH="$PATH" LANG=C.UTF-8 PORT="$PORT" \
    MISE_TRUSTED_CONFIG_PATHS="$PWD" bin/preview </dev/null 3<&- &
  app=$!
  until (exec 4<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null; do
    kill -0 "$app" 2>/dev/null || { echo "bin/preview ended before it answered on port $PORT."; exit 1; }
    sleep 0.5
  done
  systemd-notify --ready
  (export LISTEN_PID=$BASHPID; exec "$PROXY" --exit-idle-time=3h "127.0.0.1:$PORT") &
  sleep 1d &
  wait -n -p ended
  [ "$ended" != "$app" ]
  """

  @doc "The port the app listens on, inside its own network."
  @spec port() :: :inet.port_number()
  def port, do: @port

  @impl Ontic.Previews
  def available?, do: File.exists?(@proxy) and System.get_env("XDG_RUNTIME_DIR") != nil

  @impl Ontic.Previews
  def list do
    show = ~w(--user show --all -p Id -p Description -p ActiveState) ++ [@unit <> "*.service"]

    case Cmd.run_leaf("systemctl", show, timeout: 5_000) do
      {:ok, {out, 0}} -> out |> String.split("\n\n", trim: true) |> Enum.flat_map(&parse/1)
      _no_answer -> []
    end
  end

  @impl Ontic.Previews
  def run(slot, port, path, %{common: common, log: log}) do
    if Enum.all?([path, common], &Regex.match?(@plain, &1)) do
      command = argv(slot, port, path, common, log)

      case Cmd.run_leaf("systemd-run", command, timeout: 15_000, stderr_to_stdout: true) do
        {:ok, {_out, 0}} -> :ok
        {:ok, {out, _failed}} -> {:error, "systemd did not start it: #{String.trim(out)}"}
        {:error, _reason} -> {:error, "systemd did not answer."}
      end
    else
      {:error, "A preview needs a folder name without spaces and special characters."}
    end
  end

  @impl Ontic.Previews
  def stop(slot) do
    for verb <- ~w(stop reset-failed), unit <- [unit(slot, "service"), unit(slot, "socket")] do
      Cmd.run_leaf("systemctl", ["--user", verb, unit], timeout: 20_000, stderr_to_stdout: true)
    end

    :ok
  end

  @doc false
  def argv(slot, port, path, common, log) do
    home = Ontic.Paths.home()
    runtime = System.get_env("XDG_RUNTIME_DIR")

    properties = [
      "NotifyAccess=all",
      "TimeoutStartSec=20min",
      "TimeoutStopSec=10",
      "WorkingDirectory=#{path}",
      "StandardOutput=truncate:#{log}",
      "StandardError=inherit",
      "MemoryMax=8G",
      "Nice=5",
      "NoNewPrivileges=yes",
      "PrivateNetwork=yes",
      "PrivateTmp=yes",
      "ProtectSystem=strict",
      "ProtectHome=tmpfs",
      "TemporaryFileSystem=#{Enum.join(["/run" | hidden([path, common])], " ")}",
      "BindPaths=#{path} #{runtime}/systemd/notify",
      "BindReadOnlyPaths=#{Enum.join(git_paths(path, common) ++ tools(home), " ")}"
    ]

    environment = [
      "HOME=#{home}",
      "PATH=#{path(home)}",
      "HOST_NET=#{host_net()}",
      "PORT=#{@port}",
      "PROXY=#{@proxy}"
    ]

    ["--user", "--quiet", "--unit=" <> @unit <> to_string(slot), "--description=" <> path] ++
      ["--service-type=notify", "--no-block"] ++
      ["--socket-property=ListenStream=127.0.0.1:#{port}"] ++
      ["--socket-property=BindsTo=" <> unit(slot, "service")] ++
      Enum.flat_map(properties, &["-p", &1]) ++
      Enum.flat_map(environment, &["-E", &1]) ++
      ["/bin/bash", "-c", @script]
  end

  defp git_paths(path, common), do: Enum.uniq([common, Path.join(path, ".git")])
  defp tools(home), do: Enum.map(@tools, &"-#{home}/#{&1}")

  # The top folders that hold checkouts. ProtectHome hides the homes.
  defp hidden(paths) do
    for path <- paths, ["/", top | _] = Path.split(path), top not in ~w(home root), uniq: true do
      "/" <> top
    end
  end

  # The tools of @tools and the system's, and none of this release's.
  defp path(home),
    do: "#{home}/.local/share/mise/shims:#{home}/.asdf/shims:/usr/local/bin:/usr/bin:/bin"

  defp host_net, do: with({:ok, net} <- File.read_link("/proc/self/ns/net"), do: net)

  defp unit(slot, kind), do: "#{@unit}#{slot}.#{kind}"

  @doc false
  def parse(block) do
    fields =
      for line <- String.split(block, "\n"),
          [key, value] <- [String.split(line, "=", parts: 2)],
          into: %{},
          do: {key, value}

    with %{"Id" => @unit <> id, "Description" => path, "ActiveState" => active} <- fields,
         {slot, ".service"} <- Integer.parse(id),
         state when state != nil <- state(active) do
      [%{slot: slot, path: path, state: state}]
    else
      _other -> []
    end
  end

  defp state("activating"), do: :starting
  defp state("active"), do: :ready
  defp state("failed"), do: :failed
  defp state(_stopping), do: nil
end
