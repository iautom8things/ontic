defmodule Ontic.SignIns do
  @moduledoc """
  Runs the sign-in of a program on this machine for the owner (ontic.platform.sign_ins), who
  follows its link and types its code in their own browser, here or on a linked machine.

  What can run stands in `@programs`, and no caller passes a command. One sign-in runs at a time.
  It ends when the program is through, on `cancel/2` or after ten minutes, and goes on while no page
  is open. Of what the program writes only its link and its code are told, and the link only when it
  leads to a host of that program. The rest is dropped with the sign-in and never logged.
  """
  use GenServer

  alias Ontic.Ops.Cmd

  require Logger

  @programs %{
    github: %{
      label: "GitHub",
      # Without a terminal gh shows the link and waits, and asks nothing.
      command: {"gh", ~w(auth login --web --hostname github.com)},
      # With one of these set gh signs in to nothing.
      unset: ~w(GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN),
      hosts: ["github.com"],
      code: ~S/one-time code: ([A-Z0-9]{4}-[A-Z0-9]{4})\b/
    }
  }
  @ends_ms to_timeout(minute: 10)
  @link_ms to_timeout(second: 30)
  @most_bytes 64_000

  @type program :: :github
  @type t :: %{
          id: String.t(),
          program: program(),
          state: :starting | :open | :done | :failed,
          url: String.t() | nil,
          code: String.t() | nil,
          why: String.t() | nil,
          ends_at: DateTime.t()
        }

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "The sign-in that runs or was the last to end, or nil."
  @spec current() :: t() | nil
  def current, do: GenServer.call(server(), :current)

  @doc "Starts the sign-in of `program`, or answers the one of it that runs."
  @spec start(program()) :: {:ok, t()} | {:error, String.t()}
  def start(program) do
    %{command: {name, args}, label: label} = Map.fetch!(@programs, program)

    # Tests put a made-up program in its place, and get none without one.
    command =
      case Ontic.Env.get(__MODULE__, [])[:commands] do
        nil -> if path = System.find_executable(name), do: [path | args]
        commands -> commands[program]
      end

    cond do
      Ontic.Application.quiet?() -> {:error, "Ontic is on trial and signs in to nothing."}
      command == nil -> {:error, "#{name} is not installed, so nothing can sign in to #{label}."}
      true -> GenServer.call(server(), {:start, program, command})
    end
  end

  @doc "Ends the sign-in `id`. One that is over stays as it ended."
  @spec cancel(String.t()) :: :ok
  def cancel(id), do: GenServer.call(server(), {:cancel, id})

  @doc "Whether `url` is a link that a page may show for `program`."
  @spec link?(program(), term()) :: boolean()
  def link?(program, "https://" <> _ = url) do
    case URI.new(url) do
      {:ok, %URI{host: host, userinfo: nil, port: 443}} -> host in @programs[program].hosts
      _other -> false
    end
  end

  def link?(_program, _url), do: false

  defp server, do: Ontic.Env.get(__MODULE__, [])[:server] || __MODULE__

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)
    {:ok, %{now: nil, run: nil, link_ms: Keyword.get(opts, :link_ms, @link_ms)}}
  end

  @impl GenServer
  def handle_call(:current, _from, state), do: {:reply, state.now, state}

  def handle_call({:start, program, _command}, _from, %{run: %{}, now: now} = state) do
    if now.program == program,
      do: {:reply, {:ok, now}, state},
      else: {:reply, {:error, "A sign-in to #{label(now)} is open. End it first."}, state}
  end

  def handle_call({:start, program, command}, _from, state) do
    unset = for name <- @programs[program].unset, do: {name, false}

    options = [
      {:group, 0},
      :kill_group,
      {:kill_timeout, 1},
      :stdout,
      :stderr,
      {:env, unset}
    ]

    case run(command, options) do
      {:ok, pid, os_pid} ->
        id = Ecto.UUID.generate()
        Process.send_after(self(), {:late, id}, @ends_ms)
        Process.send_after(self(), {:no_link, id}, state.link_ms)

        now = %{
          id: id,
          program: program,
          state: :starting,
          url: nil,
          code: nil,
          why: nil,
          ends_at: DateTime.add(DateTime.utc_now(:second), @ends_ms, :millisecond)
        }

        {:reply, {:ok, now}, %{state | now: now, run: %{pid: pid, os_pid: os_pid, wrote: ""}}}

      _error ->
        Logger.warning("the sign-in to #{@programs[program].label} did not start")
        {:reply, {:error, "The sign-in did not start. Try again."}, state}
    end
  end

  def handle_call({:cancel, id}, _from, %{run: %{} = run, now: %{id: id}} = state) do
    Cmd.stop(run.os_pid)
    {:reply, :ok, %{state | now: nil, run: nil}}
  end

  def handle_call({:cancel, _over}, _from, state), do: {:reply, :ok, state}

  defp run(command, options) do
    :exec.run_link(command, options)
  catch
    :exit, _reason -> :error
  end

  @impl GenServer
  def handle_info({stream, os_pid, text}, %{run: %{os_pid: os_pid} = run} = state)
      when stream in [:stdout, :stderr] do
    wrote = binary_slice(run.wrote <> text, 0, @most_bytes)
    {:noreply, read(%{state | run: %{run | wrote: wrote}})}
  end

  def handle_info({:EXIT, pid, reason}, %{run: %{pid: pid}} = state) do
    ended =
      if reason == :normal,
        do: %{state: :done, why: nil},
        else: %{state: :failed, why: not_done(state.now)}

    {:noreply, over(state, ended)}
  end

  def handle_info({:late, id}, %{run: %{}, now: %{id: id}} = state),
    do: {:noreply, stop(state, "Nobody finished it within 10 minutes. Try again.")}

  def handle_info({:no_link, id}, %{run: %{}, now: %{id: id, state: :starting}} = state),
    do: {:noreply, stop(state, "Ontic could not read the link.")}

  def handle_info(_message, state), do: {:noreply, state}

  # It writes the code and the link in one or more pieces.
  defp read(%{now: %{state: :starting, program: program} = now, run: run} = state) do
    text = String.replace(run.wrote, ~r/\e\[[0-9;?]*[A-Za-z]/, "")
    code = Regex.compile!(@programs[program].code)

    with [_, code] <- Regex.run(code, text),
         [_, url] <- Regex.run(~r{(https?://\S+)\s}, text) do
      if link?(program, url),
        do: %{state | now: %{now | state: :open, url: url, code: code}},
        else: stop(state, "Ontic could not read the link.")
    else
      nil -> state
    end
  end

  defp read(state), do: state

  defp stop(%{run: run} = state, why) do
    Cmd.stop(run.os_pid)
    over(state, %{state: :failed, why: why})
  end

  defp over(state, ended),
    do: %{state | run: nil, now: Map.merge(state.now, Map.merge(ended, %{url: nil, code: nil}))}

  defp not_done(%{program: program}) do
    %{label: label, command: {name, args}} = @programs[program]

    "#{label} did not sign in. Try again, or run #{Enum.join([name | Enum.take(args, 3)], " ")} in its terminal."
  end

  defp label(%{program: program}), do: @programs[program].label

  # What the program wrote stays out of a crash report.
  @impl GenServer
  def format_status(status) do
    Map.replace_lazy(status, :state, fn
      %{run: %{} = run} = state -> %{state | run: %{run | wrote: "..."}}
      state -> state
    end)
    |> Map.replace(:message, "...")
    |> Map.replace(:log, [])
  end
end
