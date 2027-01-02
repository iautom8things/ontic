defmodule Ontic.Terminals.Backend.Rex do
  @moduledoc """
  Terminals in Rex, a terminal multiplexer with an app of its own, so the owner can also open them
  there. Ontic speaks to the server that runs on this machine, over its Unix socket. A new
  terminal starts one that is stopped (`start/0`).

  Ontic has one session in Rex, which the app shows as one window. Each conversation has a tab in
  it, and each of its terminals a pane of the tab. The tab goes with its last pane. A ref holds the
  ids of the session, the tab and the block. The session is found by the id in the last ref, and by
  its name only when that one is gone.

  `config :ontic, Ontic.Terminals.Backend.Rex, socket: path` names another socket than Rex's own,
  `program: path` another command, `open: path` another `/usr/bin/open`, and `os:` another system
  than `:os.type/0` tells.
  """
  @behaviour Ontic.Terminals.Backend

  alias Ontic.Ops.Cmd
  alias Ontic.Terminals.{Apart, ShellMarks}
  alias Ontic.Terminals.Backend.Rex.{Link, Stream}

  @terminal "com.superlogical.terminal."
  @app "com.superlogical.rex"
  # The most Rex answers at once.
  @most 983_040
  @session "Ontic"
  @text_bytes 256 * 1024
  @app_ms 5_000
  # Less than a linked machine waits for its answer.
  @start_ms 10_000
  @open_ms 5_000
  @shells ~w(sh bash zsh fish dash ksh tcsh csh nu elvish xonsh pwsh)

  @doc "The socket of this machine's Rex, when there is one."
  @spec socket() :: {:ok, Path.t()} | {:error, :unavailable}
  def socket do
    path = place()

    if path && not Ontic.Application.quiet?() && File.exists?(path),
      do: {:ok, path},
      else: {:error, :unavailable}
  end

  defp place, do: Ontic.Env.get(__MODULE__, [])[:socket] || default(:os.type(), System.get_env())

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
  def start do
    case not Ontic.Application.quiet?() && place() && program() do
      :app -> {:error, :app}
      program when is_binary(program) -> start(program)
      _none -> :none
    end
  end

  # Apart from Ontic, so that it goes on when Ontic ends. One that runs already stays as it is.
  defp start(program) do
    variables = for {name, value} <- Apart.environment(), do: "#{name}=#{value}"
    args = ["-i" | variables] ++ [program, "server", "start"]
    {command, args} = Apart.command("/usr/bin/env", args, "ontic-rex", "Rex, started by Ontic")
    ended = Cmd.run_leaf(command, args, timeout: @start_ms, stderr_to_stdout: true)

    cond do
      available?() -> :ok
      match?({:ok, _}, ended) -> {:error, ended |> elem(1) |> elem(0) |> String.trim()}
      true -> {:error, "Error: no answer after #{div(@start_ms, 1_000)} seconds"}
    end
  end

  # The `rex` command of this machine, `:app` on a Mac with the app alone, or nil without Rex.
  defp program do
    places = [Path.join(Ontic.Paths.home(), ".local/bin") | ~w(/opt/homebrew/bin /usr/local/bin)]

    Ontic.Env.get(__MODULE__, [])[:program] || System.find_executable("rex") ||
      places |> Enum.map(&Path.join(&1, "rex")) |> Enum.find(&File.exists?/1) ||
      if(File.dir?("/Applications/Rex.app"), do: :app)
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

    block = %{flavor: @terminal <> "shell", label: label(spec.title), options: options}
    new = %{idempotency_key: spec.idempotency_key, layout: %{block: block}, focus: false}

    # The tab can go while this looks at it, and then the terminal gets a new one.
    with {:ok, pane} <- pane(spec[:beside] || []),
         {:error, :gone} <- split(pane, new) do
      tab(spec, new)
    else
      :none -> tab(spec, new)
      answer -> answer
    end
  end

  defp with_marks(options, []), do: options
  defp with_marks(options, env), do: Map.put(options, :env, Map.new(env))

  # Rex takes 128 characters, and no line break.
  defp label(text) do
    case (text || "") |> String.replace(~r/[[:cntrl:]]+/u, " ") |> String.trim() do
      "" -> "Ontic"
      text -> String.slice(text, 0, 128)
    end
  end

  defp tab(spec, new) do
    new = Map.put(new, :window_label, label(spec[:tab] || spec.title))

    with {:ok, session} <- session(spec[:last]),
         {:ok, %{"block_ids" => [block], "window_id" => window}} <-
           Link.request("session.new_window", Map.put(new, :session_id, session)),
         do: {:ok, %{"session" => session, "window" => window, "block" => block}}
  end

  # The owner can give the session another name, so its id comes first. A ref without a window is
  # from when each domain had a session and each terminal a window.
  defp session(last) do
    with {:ok, %{"sessions" => sessions}} <- Link.request("session.list", %{}) do
      sessions = sessions || []
      known = if last["window"], do: Enum.find(sessions, &(&1["session_id"] == last["session"]))

      case known || Enum.find(sessions, &(&1["label"] == @session)) do
        %{"session_id" => id} ->
          {:ok, id}

        nil ->
          with {:ok, %{"session_id" => id}} <- Link.request("session.create", %{label: @session}),
               do: {:ok, id}
      end
    end
  end

  defp split({session, window, %{"block_id" => anchor, "rect" => [_x, _y, wide, high]}}, new) do
    # The shares of the tab, so the second pane goes beside the first and the next ones below.
    direction = if wide >= high, do: "horizontal", else: "vertical"
    place = %{session_id: session, anchor_id: anchor, direction: direction, side: "after"}

    with {:ok, %{"block_ids" => [block]}} <-
           Link.request("session.new_split", Map.merge(new, place)),
         do: {:ok, %{"session" => session, "window" => window, "block" => block}}
  end

  # The largest pane of the tab in which the conversation has a terminal. The owner can have moved
  # it to another tab, or closed it, so the tab is where the terminal is now.
  defp pane(refs) do
    refs = Enum.filter(refs, & &1["window"])

    Enum.find_value(Enum.uniq_by(refs, & &1["session"]), :none, fn %{"session" => session} ->
      with {:ok, %{"windows" => windows}} <-
             Link.request("session.view", %{session_id: session}) do
        ours = for %{"session" => ^session, "block" => block} <- refs, do: block

        Enum.find_value(windows || [], fn %{"window_id" => window} = tab ->
          panes = Enum.flat_map(tab["layers"] || [], &panes(&1["layout"]))

          if Enum.any?(panes, &(&1["block_id"] in ours)),
            do: {:ok, {session, window, Enum.max_by(panes, &area/1)}}
        end)
      else
        _no_answer -> nil
      end
    end)
  end

  defp panes(%{"split" => %{"before" => before, "after" => next}}),
    do: panes(before) ++ panes(next)

  defp panes(%{"block_id" => _, "rect" => [_, _, _, _]} = pane), do: [pane]
  defp panes(_floating), do: []

  defp area(%{"rect" => [_x, _y, wide, high]}), do: wide * high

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

  # On a Mac its own Rex.app takes a link, also while Remote Control is off in its settings, which is
  # the default. Elsewhere Rex's server asks an app that is connected to it, here or on another
  # machine, and that one can refuse.
  @impl true
  def open_native(ref) do
    case Ontic.Env.get(__MODULE__, [])[:os] || :os.type() do
      {:unix, :darwin} -> open_link(ref)
      _other -> ask_app(ref)
    end
  end

  # Rex.app shows the session in a window that has it, and else in one of its open windows.
  defp open_link(%{"session" => session, "block" => block} = ref) do
    with {:ok, window} <- window(ref),
         {:ok, %{"instance_id" => instance}} <- Link.request("server.status", %{}),
         {:ok, link} <- link(session, instance, window, block) do
      open(link)
    else
      {:error, :gone} -> {:error, "This terminal is no longer in Rex."}
      {:error, "" <> _ = words} -> {:error, words}
      _no_answer -> {:error, "Rex did not answer. Try again in a moment."}
    end
  end

  @doc false
  # The link as Rex.app reads it. `instance_id` names this run of the server.
  def link(session, instance, window, block) do
    if Enum.all?([session, instance, window, block], &(is_binary(&1) and &1 != "")) do
      query = [instance_id: instance, window_id: window, block_id: block]
      path = URI.encode(session, &URI.char_unreserved?/1)
      {:ok, "rex://session/#{path}?#{URI.encode_query(query, :rfc3986)}"}
    else
      :error
    end
  end

  defp open(link) do
    program = Ontic.Env.get(__MODULE__, [])[:open] || "/usr/bin/open"

    case Cmd.run_leaf(program, [link], timeout: @open_ms, stderr_to_stdout: true) do
      {:ok, {_output, 0}} ->
        # The link alone leaves Rex.app behind Ontic's own window. The terminal is open by now, so a
        # raise that fails is no error.
        Cmd.run_leaf(program, ["-b", @app], timeout: @open_ms, stderr_to_stdout: true)
        :ok

      _failed ->
        {:error, "Rex.app did not open. Check that it is installed on the Mac of this terminal."}
    end
  end

  # The tab can be another one than in the ref, since the owner moves panes.
  defp window(%{"session" => session, "block" => block}) do
    with {:ok, %{"blocks" => blocks}} <-
           Link.request("session.list_blocks", %{session_id: session}) do
      case Enum.find(blocks || [], &(&1["block_id"] == block)) do
        nil -> {:error, :gone}
        %{"window_id" => "" <> _ = window} -> {:ok, window}
        _in_none -> {:error, "This terminal stands in no window of Rex."}
      end
    end
  end

  # Rex can open a window, but not on a session that we name, and does not tell which sessions a
  # window shows.
  defp ask_app(%{"session" => session} = ref) do
    with {:ok, window} <- window(ref),
         {:ok, %{"clients" => clients}} <- Link.request("client.list", %{kinds: ["app"]}),
         [_ | _] = apps <- apps(clients || []),
         # The window can hold more than this terminal, and the app goes to the window.
         {:ok, _} <- Link.request("session.focus_block", block(ref)) do
      go(apps, %{session_id: session, window_id: window})
    else
      [] -> {:error, :no_app}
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
