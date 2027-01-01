defmodule Ontic.Terminals.Backend.Rex do
  @moduledoc """
  Terminals in Rex, a terminal multiplexer with an app of its own, so the owner can also open them
  there. Ontic speaks to the server that runs on this machine, over its Unix socket, and never
  starts one.

  Each domain has a session in Rex, and each terminal a window of it. A ref holds the ids of the
  session and the block. Nothing is ever found by its label but the session for a new terminal.

  `config :ontic, Ontic.Terminals.Backend.Rex, socket: path` names another socket than Rex's own.
  """
  @behaviour Ontic.Terminals.Backend

  alias Ontic.Terminals.Backend.Rex.{Link, Stream}
  alias Ontic.Terminals.ShellMarks

  @terminal "com.superlogical.terminal."
  # The most Rex answers at once.
  @most 983_040
  @text_bytes 256 * 1024
  @app_ms 5_000
  @shells ~w(sh bash zsh fish dash ksh tcsh csh nu elvish xonsh pwsh)

  @doc "The socket of this machine's Rex, when there is one."
  @spec socket() :: {:ok, Path.t()} | {:error, :unavailable}
  def socket do
    path = Ontic.Env.get(__MODULE__, [])[:socket] || default(:os.type(), System.get_env())

    if path && not Ontic.Application.quiet?() && File.exists?(path),
      do: {:ok, path},
      else: {:error, :unavailable}
  end

  @doc false
  # Where Rex listens when nobody told it another place.
  def default({:unix, :darwin}, %{"HOME" => home}),
    do: Path.join(home, "Library/Application Support/rex/server.sock")

  def default({:unix, _linux}, %{"XDG_RUNTIME_DIR" => dir}), do: Path.join(dir, "rex/server.sock")
  def default(_os, _env), do: nil

  # A socket file outlives its server.
  @impl true
  def available? do
    with {:ok, path} <- socket(),
         {:ok, socket} <- :gen_tcp.connect({:local, path}, 0, [:binary, active: false], 1_000) do
      :gen_tcp.close(socket)
      true
    else
      _none -> false
    end
  end

  @impl true
  def capabilities,
    do:
      MapSet.new([
        :persistent,
        :native_attach,
        :vt_snapshot,
        :input_mode,
        :process,
        :resize_owner
      ])

  @impl true
  def create(spec) do
    {cols, rows} = spec.size
    options = %{cwd: spec.cwd, size: %{columns: cols, rows: rows}}

    options =
      case spec.launch do
        :shell ->
          with_marks(options, ShellMarks.env(ShellMarks.account_shell(), spec.idempotency_key))

        {:command, command} ->
          Map.put(options, :command, command)
      end

    with {:ok, session} <- session("ontic-#{spec.domain}"),
         {:ok, %{"block_ids" => [block]}} <-
           Link.request("session.new_window", %{
             session_id: session,
             idempotency_key: spec.idempotency_key,
             window_label: String.slice(spec.title || "Ontic", 0, 128),
             focus: false,
             layout: %{block: %{flavor: @terminal <> "shell", options: options}}
           }) do
      {:ok, %{"session" => session, "block" => block}}
    end
  end

  defp with_marks(options, []), do: options
  defp with_marks(options, env), do: Map.put(options, :env, Map.new(env))

  # The key makes one session of two that are asked for together.
  defp session(label) do
    with {:ok, %{"sessions" => sessions}} <- Link.request("session.list", %{}) do
      case Enum.find(sessions || [], &(&1["label"] == label)) do
        %{"session_id" => id} ->
          {:ok, id}

        nil ->
          new = %{label: label, idempotency_key: label}
          with {:ok, %{"session_id" => id}} <- Link.request("session.create", new), do: {:ok, id}
      end
    end
  end

  @impl true
  def open(ref, sink) do
    case Stream.start(ref, sink) do
      {:ok, conn} -> {:ok, conn}
      {:error, {:shutdown, why}} -> {:error, why}
      {:error, _crashed} -> {:error, :unavailable}
    end
  end

  @impl true
  def seed(conn, max_bytes), do: ask(conn, {:seed, max_bytes})

  @impl true
  def resize(conn, size, mode), do: ask(conn, {:resize, size, mode})

  defp ask(conn, message) do
    GenServer.call(conn, message, 25_000)
  catch
    :exit, _ -> {:error, :gone}
  end

  @impl true
  def input(conn, {:bytes, bytes}), do: GenServer.cast(conn, {:input, {:write, bytes}})
  def input(conn, {:paste, text}), do: GenServer.cast(conn, {:input, {:paste, text}})

  def input(conn, {:keys, keys}) do
    for key <- keys, do: GenServer.cast(conn, {:input, key(key)})
    :ok
  end

  @bytes %{
    ctrl_c: "\x03",
    ctrl_d: "\x04",
    ctrl_z: "\x1A",
    enter: "\r",
    esc: "\e",
    tab: "\t",
    space: " ",
    y: "y",
    n: "n"
  }

  # What an arrow sends depends on the mode the program set, which Rex knows.
  defp key(key) when key in [:up, :down, :left, :right], do: {:arrow, "arrow_#{key}"}
  defp key(key), do: {:write, Map.fetch!(@bytes, key)}

  @impl true
  def read_text(ref, lines: lines) do
    with {:ok, first} <-
           call(ref, "format", %{format: "text", unwrap: true, trim: true, max_bytes: @most}),
         {:ok, text} <- rest(ref, first, @text_bytes) do
      lines = text |> String.trim_trailing() |> String.split("\n") |> Enum.take(-lines)
      {:ok, Enum.map_join(lines, "\n", &String.trim_trailing(&1, "\r"))}
    end
  end

  @impl true
  def facts(ref) do
    with {:ok, process} <- call(ref, "process", %{}),
         {:ok, mode} <- input_mode(ref),
         {:ok, size} <- call(ref, "size", %{}) do
      front = process["foreground"]

      {:ok,
       %{
         alive?: process["last_exit"] == nil,
         cwd: (front && front["cwd"]) || :unknown,
         foreground: (front && name(front)) || :unknown,
         idle_shell?: idle_shell?(process),
         canonical?: Map.get(mode, "canonical", :unknown),
         echo?: Map.get(mode, "echo", :unknown),
         exit_code: process["last_exit"] && process["last_exit"]["exit_code"],
         size: {size["columns"], size["rows"]},
         size_owner: owner(size["owner"])
       }}
    end
  end

  # A machine without line modes refuses this, which makes them unknown. The block is there, or
  # the request before this one had said so.
  defp input_mode(ref) do
    with {:error, :gone} <- call(ref, "input_mode", %{}), do: {:ok, %{}}
  end

  defp name(process), do: Path.basename(process["script"] || process["name"])

  # On macOS the shell runs under login.
  defp idle_shell?(%{"foreground" => %{"pid" => pid} = front, "child" => %{} = child}),
    do: front["name"] in @shells and (child["pid"] == pid or child["name"] == "login")

  defp idle_shell?(_process), do: :unknown

  @impl true
  def close(ref) do
    case Link.request("block.close", block(ref)) do
      {:error, :gone} -> :ok
      {:ok, _} -> :ok
      error -> error
    end
  end

  # Rex starts no app. It asks one that is connected to this server, here or on another machine.
  @impl true
  def open_native(%{"session" => session, "block" => block} = ref) do
    with {:ok, %{"blocks" => blocks}} <-
           Link.request("session.list_blocks", %{session_id: session}),
         %{"window_id" => window} when window != nil <-
           Enum.find(blocks || [], {:error, :gone}, &(&1["block_id"] == block)),
         {:ok, %{"clients" => clients}} <- Link.request("client.list", %{kinds: ["app"]}),
         [_ | _] = apps <- apps(clients || []),
         # The window can hold more than this terminal, and the app goes to the window.
         {:ok, _} <- Link.request("session.focus_block", block(ref)) do
      go(apps, %{session_id: session, window_id: window})
    else
      [] -> {:error, :no_app}
      %{} -> {:error, "This terminal stands in no window of Rex."}
      error -> error
    end
  end

  # Ontic calls itself an app too. A desktop comes before a phone, and the newest first.
  defp apps(clients) do
    for(
      %{"client_id" => id, "info" => %{"name" => name} = info} = client <- Enum.reverse(clients),
      name != "ontic" and client["connection_state"] != "lost",
      do: {info["platform"] == "ios", id}
    )
    |> Enum.sort_by(fn {phone?, _id} -> phone? end)
    |> Enum.map(fn {_phone?, id} -> id end)
  end

  # The first app that does it counts.
  defp go([app | others], place) do
    ask = %{client_id: app, action: "session.select", args: place, timeout_ms: @app_ms}

    case Link.request("client.perform", ask) do
      {:ok, _} -> :ok
      {:error, _why} when others != [] -> go(others, place)
      # The app left, and not the terminal.
      {:error, :gone} -> {:error, :no_app}
      error -> error
    end
  end

  ## For the stream

  @doc false
  def block(%{"session" => session, "block" => block}),
    do: %{session_id: session, block_id: block}

  @doc false
  def call(ref, method, args), do: Link.request("block.method", method(ref, method, args))

  defp method(ref, method, args),
    do: Map.merge(block(ref), %{method: method, args: args})

  @doc false
  def owner(nil), do: nil
  def owner(client), do: if(client == Link.client_id(), do: :ontic, else: :other)

  @doc false
  def ask_format(ref, max) do
    args = %{
      format: "vt",
      max_bytes: min(max, @most),
      extra_cursor: true,
      extra_style: true,
      extra_modes: true,
      extra_keyboard: true,
      extra_kitty_keyboard: true,
      extra_scrolling_region: true,
      extra_charsets: true
    }

    Link.send_request("block.method", method(ref, "format", args))
  end

  @doc false
  def ask_input(ref, {:write, bytes}) do
    # The request is JSON, which holds no other bytes.
    args = %{data: String.replace_invalid(bytes, "")}
    Link.send_request("block.method", method(ref, "write", args))
  end

  def ask_input(ref, {:paste, text}),
    do: event(ref, "paste", %{text: String.replace_invalid(text, "")})

  def ask_input(ref, {:arrow, key}), do: event(ref, "key", %{key: key, action: "press"})

  defp event(ref, type, payload) do
    args = Map.put(block(ref), :event, %{type: type, payload: payload})
    Link.send_request("block.event", args)
  end

  @doc false
  # The end of a long output, from a whole line on, with the modes that stand at its start.
  def rest(ref, %{"id" => id, "total" => total, "content" => first}, max) do
    if total <= max do
      read(ref, id, byte_size(first), [first])
    else
      with {:ok, tail} <- read(ref, id, total - max, []) do
        [_cut | lines] = String.split(tail, "\n", parts: 2)
        {:ok, IO.iodata_to_binary([modes(first), "\e[0m" | lines])}
      end
    end
  end

  def rest(_ref, %{"content" => content}, _max), do: {:ok, content}

  defp modes(first) do
    [modes] = Regex.run(~r/\A(?:\e\[[?>=!]?[0-9;]*[a-zA-Z])*/, first)
    modes
  end

  defp read(ref, id, offset, parts) do
    case call(ref, "blob_read", %{id: id, offset: offset, max_bytes: @most}) do
      {:ok, %{"data" => data, "eof" => true}} -> {:ok, IO.iodata_to_binary([parts, data])}
      {:ok, %{"data" => ""}} -> {:error, :unavailable}
      {:ok, %{"data" => data}} -> read(ref, id, offset + byte_size(data), [parts, data])
      error -> error
    end
  end
end
