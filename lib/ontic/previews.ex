defmodule Ontic.Previews do
  @moduledoc """
  The app of a branch, running beside this Ontic so the owner can look at it
  (ontic.worktrees.preview).

  A repository opts in with one executable file, `bin/preview`. It starts the app
  on `127.0.0.1:$PORT` and stays in the foreground. That is the whole contract:
  every linked worktree that has the file gets Open preview on its thread.

  `start/1` runs it in the worktree through `Ontic.Previews.Systemd`, apart from
  this machine's logins, databases and network. One worktree has at most one
  preview, and six run at a time, each in a slot. Slot 2 is
  `http://preview-2.localhost:4862`. The host name is the slot's own because a
  browser shares cookies between the ports of one host, and a preview must not
  see or replace the session of this Ontic.

  With six running, `start/1` answers the one idle longest, and `replace/2` stops
  that one for the new one. A preview with an open page is never idle longer than
  one without. Among equals the app that wrote to its log last was used last.

  systemd holds the state, so nothing is stored here and a restart of Ontic ends
  no preview. One stops by itself after 3 hours with no open page, and after a day
  in any case.
  """
  alias Ontic.Previews.Systemd

  @slots 1..6
  @first_port 4860
  @log_lines 15

  @type t :: %{slot: pos_integer(), path: Path.t(), state: :starting | :ready | :failed}

  @doc "Whether this host can run a preview apart from its logins and network."
  @callback available?() :: boolean()
  @callback list() :: [t()]
  @callback run(slot :: pos_integer(), port :: :inet.port_number(), path :: Path.t(), map()) ::
              :ok | {:error, String.t()}
  @callback stop(slot :: pos_integer()) :: :ok

  @doc "The topic that carries `{:preview, path}` when a preview starts or stops."
  @spec topic() :: String.t()
  def topic, do: Ontic.Env.test_topic("previews")

  @doc """
  Whether the folder at `path` can have a preview: a linked git worktree with an
  executable `bin/preview`, on a host that can keep it apart.
  """
  @spec available?(Path.t() | nil) :: boolean()
  def available?("/" <> _ = path),
    do: executable?(Path.join(path, "bin/preview")) and git(path) != nil and host().available?()

  def available?(_path), do: false

  @doc "The preview of the worktree at `path`, or nil."
  @spec get(Path.t()) :: t() | nil
  def get(path), do: Enum.find(host().list(), &(&1.path == path))

  @doc """
  Starts the preview of the worktree at `path`, unless it starts or runs already.
  `{:error, {:full, idle}}` names the preview idle longest when every slot is taken.
  """
  @spec start(Path.t()) :: :ok | {:error, String.t() | {:full, t()}}
  def start(path), do: locked(fn -> start_locked(path) end)

  @doc "Stops the preview of the worktree at `idle` and starts the one at `path`."
  @spec replace(Path.t(), Path.t()) :: :ok | {:error, String.t() | {:full, t()}}
  def replace(idle, path) do
    locked(fn ->
      if available?(path), do: stop_locked(idle)
      start_locked(path)
    end)
  end

  defp start_locked(path) do
    previews = host().list()

    case Enum.find(previews, &(&1.path == path)) do
      %{state: state} when state != :failed -> :ok
      failed -> if available?(path), do: run(path, failed, previews), else: {:error, gone()}
    end
  end

  @doc "Stops the preview of the worktree at `path`. Its data stays in the worktree."
  @spec stop(Path.t()) :: :ok
  def stop(path), do: locked(fn -> stop_locked(path) end)

  defp stop_locked(path) do
    with %{slot: slot} <- get(path) do
      host().stop(slot)
      broadcast(path)
    end

    :ok
  end

  @doc "Where the owner's browser finds a preview."
  @spec url(t()) :: String.t()
  def url(%{slot: slot}), do: "http://preview-#{slot}.localhost:#{port(slot)}"

  @doc "The port of this machine's loopback that a preview answers on."
  @spec port(pos_integer()) :: :inet.port_number()
  def port(slot), do: @first_port + slot

  @doc "The host that the app knows itself by, in its own network."
  @spec inner_host() :: String.t()
  def inner_host, do: "localhost:#{Systemd.port()}"

  @doc "The last lines the preview of `path` wrote, for a start that failed."
  @spec log(Path.t()) :: String.t()
  def log(path) do
    with %{log: file} <- git(path), {:ok, text} <- File.read(file) do
      text
      |> String.replace_invalid()
      |> String.replace(~r/\e\[[0-9;]*[A-Za-z]/, "")
      |> String.split("\n", trim: true)
      |> Enum.take(-@log_lines)
      |> Enum.join("\n")
    else
      _none -> ""
    end
  end

  defp run(path, failed, previews) do
    if failed, do: host().stop(failed.slot)

    case free(previews) do
      nil ->
        case Enum.reject(previews, &(&1.state == :failed)) do
          [] -> {:error, "Other programs hold every preview port on this machine."}
          running -> {:error, {:full, idle_longest(running)}}
        end

      slot ->
        with :ok <- host().run(slot, port(slot), path, git(path)), do: broadcast(path)
    end
  end

  # A slot whose preview failed is free, after the ones never used, so what it
  # wrote stays readable as long as possible.
  defp free(previews) do
    held = Map.new(previews, &{&1.slot, &1.state})

    slot =
      @slots
      |> Enum.reject(&(held[&1] in [:starting, :ready]))
      |> Enum.sort_by(&(held[&1] == :failed))
      |> Enum.find(&port_free?(port(&1)))

    if slot && held[slot], do: host().stop(slot)
    slot
  end

  defp idle_longest(previews) do
    open = open_ports()
    Enum.min_by(previews, &{MapSet.member?(open, port(&1.slot)), last_log(&1.path)})
  end

  # When the app last wrote to its log, in Unix seconds.
  defp last_log(path) do
    with %{log: file} <- git(path), {:ok, %{mtime: at}} <- File.stat(file, time: :posix) do
      at
    else
      _none -> 0
    end
  end

  # The local ports with a connection open now, from Linux's own table: an open
  # page holds one for its live updates.
  defp open_ports do
    case File.read("/proc/net/tcp") do
      {:ok, text} ->
        for line <- String.split(text, "\n"),
            [_, port] <- [Regex.run(~r/^\s*\d+: [0-9A-F]{8}:([0-9A-F]{4}) \S+ 01 /, line)],
            into: MapSet.new(),
            do: String.to_integer(port, 16)

      {:error, _} ->
        MapSet.new()
    end
  end

  defp port_free?(port) do
    case :gen_tcp.listen(port, ip: {127, 0, 0, 1}, reuseaddr: true) do
      {:ok, socket} -> :gen_tcp.close(socket) == :ok
      {:error, _taken} -> false
    end
  end

  defp gone, do: "This worktree is gone, or it has no bin/preview any more."

  # The repo's git folder, which the app reads, and a log in the worktree's own
  # part of it: git deletes that with the worktree and never lists it as a change.
  defp git(path) do
    with {:ok, "gitdir: " <> own} <- File.read(Path.join(path, ".git")),
         own = own |> String.trim() |> Path.expand(path),
         {:ok, common} <- Ontic.Worktrees.common_dir(path),
         true <- Path.dirname(own) == Path.join(common, "worktrees") do
      %{common: common, log: Path.join(own, "preview.log")}
    else
      _not_linked -> nil
    end
  end

  defp executable?(file) do
    case File.stat(file) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o100) != 0
      _none -> false
    end
  end

  defp locked(fun), do: :global.trans({__MODULE__, self()}, fun, [node()])

  defp broadcast(path), do: Phoenix.PubSub.broadcast(Ontic.PubSub, topic(), {:preview, path})

  defp host, do: Ontic.Env.get(__MODULE__, [])[:host] || Systemd
end
