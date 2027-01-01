defmodule Ontic.Terminals.Backend.Tmux do
  @moduledoc """
  Keeps terminals in tmux 3.2 or newer.

  Every installation of Ontic has a tmux server of its own (`Ontic.Terminals.Backend.Tmux.Server`),
  apart from the owner's, and every terminal is one session in it. A ref is the name of that
  session, made from the idempotency key, so tmux itself refuses a second one.

  `open/2` follows a terminal through a control client (`Ontic.Terminals.Backend.Tmux.Conn`). What
  needs no order with the output runs as a command of its own.

  Ontic alone decides the size, so a tmux client the owner attaches shows the terminal as it is.
  """
  @behaviour Ontic.Terminals.Backend

  alias Ontic.Ops.Cmd
  alias Ontic.Terminals.Backend.Tmux.{Conn, Server}
  alias Ontic.Terminals.ShellMarks

  @oldest {3, 2}
  @key ~r/\A[A-Za-z0-9_-]+\z/
  @shells ~w(bash zsh fish sh dash ksh mksh ash tcsh csh nu)

  # Programs that find these think they run in the owner's own tmux: they refuse to start
  # another one, or wrap what they write for it.
  @unset Enum.flat_map(~w(TMUX TMUX_PANE TERM_PROGRAM TERM_PROGRAM_VERSION), &["-u", &1])

  @facts ~w(pane_dead pane_dead_status pane_dead_signal window_width window_height pane_pid
            pane_tty pane_current_command pane_current_path)

  @impl true
  def available? do
    version = version()
    version != nil and new_enough?(version)
  end

  @doc "The version of this machine's tmux, such as 3.4, or nil when there is none."
  @spec version() :: String.t() | nil
  def version do
    with exe when is_binary(exe) <- Server.executable(),
         {:ok, {said, 0}} <- Cmd.run_leaf(exe, ["-V"], timeout: 5_000),
         do: said |> String.trim() |> String.replace_prefix("tmux ", ""),
         else: (_ -> nil)
  end

  @doc false
  def new_enough?(version) do
    case Regex.run(~r/(\d+)\.(\d+)/, version) do
      [_, major, minor] -> {String.to_integer(major), String.to_integer(minor)} >= @oldest
      nil -> false
    end
  end

  @impl true
  def capabilities do
    known = MapSet.new([:vt_snapshot, :input_mode, :process])
    if Server.persistent?(), do: MapSet.put(known, :persistent), else: known
  end

  @impl true
  def create(%{idempotency_key: key, cwd: cwd} = spec) do
    cond do
      not (key =~ @key) -> {:error, "A terminal's key has only letters, digits, - and _."}
      # tmux would start in the home folder and say nothing.
      not File.dir?(cwd) -> {:error, "The folder #{cwd} does not exist."}
      true -> new_session("ontic_" <> key, spec)
    end
  end

  defp new_session(session, spec) do
    args = new_session_args(session, spec)

    result =
      with {:error, :gone} <- Server.run(args),
           :ok <- Server.start(),
           do: Server.run(args)

    case result do
      {:ok, _out} -> {:ok, %{"session" => session}}
      {:error, "duplicate session" <> _} -> {:ok, %{"session" => session}}
      error -> error
    end
  end

  @doc false
  def new_session_args(session, %{cwd: cwd, size: {cols, rows}} = spec) do
    {program, env} = program(spec)
    env = [{"COLORTERM", "truecolor"} | env]

    # tmux reads the folder as a format, in which #(command) runs a command.
    cwd = String.replace(cwd, "#", "##")
    size = ["-x", to_string(cols), "-y", to_string(rows)]

    # Never for all windows: with that, tmux 3.4 crashes at the next new-session.
    ["new-session", "-d", "-s", session, "-c", cwd] ++
      size ++
      Enum.flat_map(env, fn {name, value} -> ["-e", name <> "=" <> value] end) ++
      program ++
      [";", "set-option", "-s", "exit-empty", "on"] ++
      [";", "set-option", "-w", "-t", "=#{session}:", "window-size", "manual"]
  end

  # One argument is a line for a shell, which would take the hook of the marks for itself. More are
  # a program and what it gets.
  defp program(%{launch: :shell, idempotency_key: id}) do
    case ShellMarks.shell() do
      nil ->
        {[Enum.join(["exec /usr/bin/env" | @unset], " ") <> ~s( "$SHELL" -l)], []}

      shell ->
        {["/usr/bin/env"] ++ @unset ++ [shell, "-l"],
         ShellMarks.env(shell, id, Map.new(Server.environment()))}
    end
  end

  defp program(%{launch: {:command, command}}), do: {["/usr/bin/env"] ++ @unset ++ command, []}

  @impl true
  def open(ref, sink) do
    with {:ok, %{pane: pane}} <- look(ref), do: Conn.open(session(ref), pane, sink)
  end

  @impl true
  def seed(conn, max_bytes), do: Conn.call(conn, {:seed, max_bytes})

  @impl true
  def input(conn, input), do: Conn.call(conn, {:input, input})

  @impl true
  def resize(conn, {cols, rows}, _mode), do: Conn.call(conn, {:resize, cols, rows})

  @impl true
  def read_text(ref, lines: lines) do
    args = ["capture-pane", "-p", "-J", "-S", "-#{lines}", "-t", target(ref)]

    with {:ok, text} <- Server.run(args) do
      text =
        text
        |> String.trim_trailing()
        |> String.split("\n")
        |> Enum.take(-lines)
        |> Enum.map_join("\n", &String.trim_trailing/1)

      {:ok, text}
    end
  end

  @impl true
  def facts(ref) do
    with {:ok, state} <- look(ref), do: {:ok, facts_of(state)}
  end

  @impl true
  def close(ref) do
    case Server.run(["kill-session", "-t", "=" <> session(ref)]) do
      {:ok, _out} -> :ok
      {:error, :gone} -> :ok
      error -> error
    end
  end

  ## What tmux and the system know

  defp look(ref) do
    with {:ok, %{"pane_dead" => "1", "pane_dead_status" => "", "pane_dead_signal" => ""}} <-
           read(ref),
         {:ok, _out} <- Server.run(["run-shell", "true"]),
         do: read(ref)
  end

  defp read(ref) do
    format = Enum.map_join(["session_name", "pane_id" | @facts], "|", &"\#{#{&1}}")

    with {:ok, out} <- Server.run(["display-message", "-p", "-t", target(ref), format]) do
      read_state(out, session(ref))
    end
  end

  # For a session it does not have, tmux answers all the same, with nothing in most fields.
  @doc false
  def read_state(line, session) do
    case String.split(String.trim_trailing(line, "\n"), "|", parts: 2 + length(@facts)) do
      [^session, pane | values] when length(values) == length(@facts) ->
        # Version 3.4 puts a backslash before each $ that a name follows.
        values = Enum.map(values, &String.replace(&1, ~r/\\\$(?=[A-Za-z_{])/, "$"))
        {:ok, @facts |> Enum.zip(values) |> Map.new() |> Map.put(:pane, pane)}

      _other ->
        {:error, :gone}
    end
  end

  defp facts_of(%{"pane_dead" => "1"} = state) do
    Map.merge(unknown(state), %{
      alive?: false,
      idle_shell?: false,
      exit_code: exit_code(state["pane_dead_status"], state["pane_dead_signal"])
    })
  end

  defp facts_of(state) do
    {canonical?, echo?} = input_mode(state["pane_tty"])

    Map.merge(unknown(state), %{
      alive?: true,
      cwd: known(state["pane_current_path"]),
      foreground: known(state["pane_current_command"]),
      idle_shell?: idle_shell?(state, canonical?),
      canonical?: canonical?,
      echo?: echo?
    })
  end

  defp unknown(state) do
    %{
      cwd: :unknown,
      foreground: :unknown,
      canonical?: :unknown,
      echo?: :unknown,
      exit_code: nil,
      size: {String.to_integer(state["window_width"]), String.to_integer(state["window_height"])},
      size_owner: :ontic
    }
  end

  defp known(""), do: :unknown
  defp known(value), do: value

  @doc "The exit code as a shell tells it: 128 and the number for a signal. nil when tmux has neither."
  @spec exit_code(String.t(), String.t()) :: integer() | nil
  def exit_code(status, signal) do
    case {Integer.parse(status), Integer.parse(signal)} do
      {{code, ""}, _} -> code
      {_, {number, ""}} -> 128 + number
      _neither -> nil
    end
  end

  defp input_mode(tty) do
    flag = if :os.type() == {:unix, :linux}, do: "-F", else: "-f"

    case Cmd.run_leaf("stty", ["-a", flag, tty], timeout: 5_000, stderr_to_stdout: true) do
      {:ok, {out, 0}} -> read_input_mode(out)
      _no_answer -> {:unknown, :unknown}
    end
  end

  @doc false
  def read_input_mode(out) do
    words = String.split(out, [" ", "\n", "\t", ";"], trim: true)
    {flag(words, "icanon"), flag(words, "echo")}
  end

  defp flag(words, name) do
    cond do
      name in words -> true
      ("-" <> name) in words -> false
      true -> :unknown
    end
  end

  # An idle shell stands in the foreground of its own terminal with its line editor on. One
  # that runs a loop of its own, or that has no line editor, reads whole lines.
  defp idle_shell?(state, canonical?) do
    pid = state["pane_pid"]

    with true <- state["pane_current_command"] in @shells,
         {:ok, {out, 0}} <- Cmd.run_leaf("ps", ["-o", "tpgid=", "-p", pid], timeout: 5_000) do
      cond do
        String.trim(out) != pid -> false
        canonical? == false -> true
        true -> :unknown
      end
    else
      false -> false
      _no_answer -> :unknown
    end
  end

  defp session(%{"session" => session}), do: session
  defp target(ref), do: "=#{session(ref)}:"
end
