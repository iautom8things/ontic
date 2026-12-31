defmodule Ontic.SignIns do
  @moduledoc """
  Runs the sign-in of a program on this machine for the owner (ontic.platform.sign_ins), who
  follows its link in their own browser, here or on a linked machine.

  What can run stands in `@programs`, and no caller passes a command: a login is named by its
  profile, which has to be one of this machine. One sign-in runs at a time. It ends when the program
  is through, on `cancel/1` or after ten minutes, and goes on while no page is open.

  Some programs show a code to type in the browser. The others wait for one that the browser shows,
  a secret, which goes to the program and stands nowhere else (`send_code/2`). Of what a program
  writes only its link and its code are told, and only a link to a host of that program. The rest is
  dropped with the sign-in and never logged.

  Codex signs a login out before it signs it in. So it works in an empty home of its own, and its
  new login file takes the place of the old one when the sign-in is done, in one rename. Until then
  the old login stays. Ontic moves that file and never opens it.
  """
  use GenServer

  alias Ontic.{GithubAccounts, HostCatalog, Ops}
  alias Ontic.Runtime.{Executables, Profiles}

  require Logger

  # `code` finds the code that the program shows. One without it waits for a code, at a terminal,
  # which Ontic gives it. `login` is the variable of its home and the file there that is the login.
  @programs %{
    github: %{
      label: "GitHub",
      # Without a terminal gh shows the link and waits, and asks nothing.
      args: ~w(auth login --web --hostname github.com),
      hosts: ["github.com"],
      code: ~S/one-time code: ([A-Z0-9]{4}-[A-Z0-9]{4})\b/
    },
    codex: %{
      label: "Codex",
      args: ~w(login --device-auth),
      hosts: ["auth.openai.com"],
      code: ~S/one-time code[^\n]*\n\s*([A-Z0-9]{4,}-[A-Z0-9]{4,})\b/,
      login: {"CODEX_HOME", "auth.json"}
    },
    grok: %{
      label: "Grok",
      args: ~w(login --device-auth),
      hosts: ["accounts.x.ai", "auth.x.ai"],
      code: ~S/this code[^\n:]*:\s*([A-Z0-9][A-Z0-9-]{3,19})\b/,
      login: {"GROK_HOME", "auth.json"}
    },
    claude: %{
      label: "Claude",
      args: ~w(auth login),
      hosts: ["claude.ai", "claude.com", "platform.claude.com", "console.anthropic.com"],
      code: nil
    },
    antigravity: %{
      label: "Antigravity",
      args: ~w(login --no-browser),
      hosts: ["accounts.google.com"],
      code: nil
    }
  }
  # With one of these set gh signs in to nothing.
  @gh_unset ~w(GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN)
  @new_profiles [:claude, :codex, :grok]
  @name ~r/\A[a-z0-9][a-z0-9-]{0,31}\z/
  @ends_ms to_timeout(minute: 10)
  @link_ms to_timeout(second: 30)
  @code_ms to_timeout(second: 20)
  @make_ms to_timeout(second: 15)
  @most_bytes 64_000
  @no_room "Ontic could not make room for the new login, so the one that is there stays."

  @type program :: :github | :codex | :grok | :claude | :antigravity
  @type t :: %{
          id: String.t(),
          program: program(),
          profile: String.t() | nil,
          state: :starting | :open | :checking | :done | :failed,
          url: String.t() | nil,
          code: String.t() | nil,
          asks_code?: boolean(),
          why: String.t() | nil,
          ends_at: DateTime.t()
        }

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "The programs that sign in to a login of an agent."
  @spec harnesses() :: [program()]
  def harnesses, do: [:claude, :codex, :antigravity, :grok]

  @spec label(program()) :: String.t()
  def label(program), do: @programs[program].label

  @doc "The sign-in that runs or was the last to end, or nil."
  @spec current() :: t() | nil
  def current, do: GenServer.call(server(), :current)

  @doc """
  Starts the sign-in of `program` to its login `profile`, or answers the one of it that runs.
  GitHub has no profiles.
  """
  @spec start(program(), String.t() | nil) :: {:ok, t()} | {:error, String.t()}
  def start(program, profile \\ nil) when is_map_key(@programs, program) do
    with :ok <- allowed(),
         {:ok, env} <- env(program, profile),
         {:ok, path} <- executable(program) do
      begin(program, profile, path, env)
    end
  end

  # A sign-in makes the new account the one of plain gh commands, so the old one is asked first.
  defp begin(program, profile, path, env) do
    case if(program == :github, do: GithubAccounts.active(path, env), else: {:ok, nil}) do
      {:ok, before} ->
        start = %{
          program: program,
          profile: profile,
          command: [path | @programs[program].args],
          env: env,
          file: login_file(program, profile),
          back: before && {path, env, before}
        }

        GenServer.call(server(), {:start, start})

      :error ->
        {:error, "Ontic could not see which account gh uses now. Try again."}
    end
  end

  @doc """
  What a sign-in does to the login that is there: it stays until the new one takes its place, or the
  program takes it away first, or nobody knows. Codex takes it first when it is told to keep its
  logins in the keyring of the system, where Ontic can put none in place. Claude keeps one in several
  places and Antigravity in none that can be chosen, so theirs may go at once.
  """
  @spec old_login(program(), String.t()) :: :stays | :goes_first | :may_go
  def old_login(program, profile) do
    cond do
      login_file(program, profile) -> :stays
      program == :codex -> :goes_first
      true -> :may_go
    end
  end

  # The file that is the login, behind any link, or nil for a program that has no such file.
  defp login_file(program, profile) do
    with {_home, name} <- @programs[program][:login],
         {:ok, %{home: "" <> _ = home}} <- Profiles.fetch(program, profile),
         false <- keyring?(program, home) do
      path = Path.join(home, name)

      case Ops.Disk.realpath(path) do
        {:ok, real} -> real
        _none -> path
      end
    else
      _none -> nil
    end
  end

  defp keyring?(:codex, home) do
    case File.read(Path.join(home, "config.toml")) do
      {:ok, text} -> text =~ ~r/^\s*cli_auth_credentials_store\s*=\s*["'](keyring|auto)["']/m
      {:error, _none} -> false
    end
  end

  defp keyring?(_program, _home), do: false

  defp allowed do
    if Ontic.Application.quiet?(),
      do: {:error, "Ontic is on trial and signs in to nothing."},
      else: :ok
  end

  # Tests put a made-up program in the place of each, and get none without one.
  defp executable(program) do
    path =
      case Ontic.Env.get(__MODULE__, [])[:commands] do
        nil -> installed(program)
        commands -> commands[program]
      end

    if path,
      do: {:ok, path},
      else:
        {:error,
         "#{if program == :github, do: "gh", else: label(program)} is not installed, so nothing can sign in."}
  end

  defp installed(:github), do: System.find_executable("gh")

  defp installed(harness) do
    case Executables.resolve(harness) do
      {:ok, path} -> path
      {:error, _why} -> nil
    end
  end

  # BROWSER keeps the program from opening a window on this machine, where nobody may sit.
  defp env(:github, nil), do: {:ok, [{"BROWSER", "true"} | Enum.map(@gh_unset, &{&1, false})]}

  defp env(harness, "" <> _ = profile) when harness != :github do
    with true <- profile in Profiles.list(harness),
         {:ok, home} <- Profiles.fetch(harness, profile) do
      {:ok, Profiles.process_env(harness, home) ++ [{"BROWSER", "true"}, {"TERM", "dumb"}]}
    else
      _none -> {:error, "That login is not there any more."}
    end
  end

  defp env(_program, _profile), do: {:error, "That login is not there any more."}

  @doc "The programs that this machine can make another login for: its profile manager has them."
  @spec makes() :: [program()]
  def makes, do: Enum.filter(@new_profiles, &manager/1)

  @doc "Makes the login `name` of `program` with this machine's profile manager."
  @spec make(program(), String.t()) :: :ok | {:error, String.t()}
  def make(program, name) when is_map_key(@programs, program) do
    cond do
      not (name =~ @name) ->
        {:error, "Use small letters, digits and dashes, at most 32."}

      name in Profiles.list(program) ->
        {:error, "A login with that name is here already."}

      manager = program in @new_profiles && manager(program) ->
        with :ok <- allowed(), do: run_manager(manager, program, name)

      true ->
        {:error, "No profile manager for #{label(program)} is installed."}
    end
  end

  defp run_manager(manager, program, name) do
    case Ops.Cmd.run_group(manager, ["create", name], timeout: @make_ms) do
      {:ok, {_text, 0}} -> :ok
      _failed -> {:error, "The profile manager could not make that #{label(program)} login."}
    end
  end

  defp manager(program) do
    case Ontic.Env.get(__MODULE__, [])[:managers] do
      nil -> System.find_executable("#{program}-profile")
      managers -> managers[program]
    end
  end

  @doc """
  Gives the program the code that the browser showed. It is a secret, so it travels inside a
  function, which no crash report opens.
  """
  @spec send_code(String.t(), (-> String.t())) :: :ok | {:error, String.t()}
  def send_code(id, code) when is_function(code, 0),
    do: GenServer.call(server(), {:code, id, code})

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

    {:ok,
     %{
       now: nil,
       run: nil,
       link_ms: Keyword.get(opts, :link_ms, @link_ms),
       code_ms: Keyword.get(opts, :code_ms, @code_ms)
     }}
  end

  @impl GenServer
  def handle_call(:current, _from, state), do: {:reply, state.now, state}

  def handle_call({:start, %{program: program, profile: profile}}, _from, %{run: %{}} = state) do
    if match?(%{program: ^program, profile: ^profile}, state.now),
      do: {:reply, {:ok, state.now}, state},
      else: {:reply, {:error, "A sign-in to #{named(state.now)} is open. End it first."}, state}
  end

  def handle_call({:start, %{program: program, file: file} = start}, _from, state) do
    id = Ecto.UUID.generate()

    case room(program, file, id) do
      {:ok, room} -> start_in(room, id, start, state)
      # In its own home the program could take the old login away first.
      {:error, _why} -> {:reply, {:error, @no_room}, state}
    end
  end

  def handle_call({:code, id, code}, _from, state) do
    case state do
      %{run: %{os_pid: os_pid}, now: %{id: ^id, state: :open, asks_code?: true} = now} ->
        # Return, as a key at the terminal.
        _ = :exec.send(os_pid, code.() <> "\r")
        Process.send_after(self(), {:not_taken, id}, state.code_ms)
        {:reply, :ok, %{state | now: %{now | state: :checking, why: nil}}}

      _over ->
        {:reply, {:error, "That sign-in is over. Start it again."}, state}
    end
  end

  def handle_call({:cancel, id}, _from, %{run: %{} = run, now: %{id: id}} = state) do
    Ops.Cmd.stop(run.os_pid)
    leave(run)
    {:reply, :ok, %{state | now: nil, run: nil}}
  end

  def handle_call({:cancel, _over}, _from, state), do: {:reply, :ok, state}

  defp start_in(room, id, %{program: program, file: file} = start, state) do
    env = if room, do: in_room(start.env, program, room), else: start.env
    asks_code? = @programs[program].code == nil

    # A wide terminal, so the program breaks no link. It repeats nothing that is typed.
    input = if asks_code?, do: [:stdin, :pty, {:winsz, {50, 4000}}], else: []
    options = [{:group, 0}, :kill_group, {:kill_timeout, 1}, :stdout, :stderr, {:env, env}]

    case run(start.command, options ++ input) do
      {:ok, pid, os_pid} ->
        Process.send_after(self(), {:late, id}, @ends_ms)
        Process.send_after(self(), {:no_link, id}, state.link_ms)

        now = %{
          id: id,
          program: program,
          profile: start.profile,
          state: :starting,
          url: nil,
          code: nil,
          asks_code?: asks_code?,
          why: nil,
          ends_at: DateTime.add(DateTime.utc_now(:second), @ends_ms, :millisecond)
        }

        run = %{
          pid: pid,
          os_pid: os_pid,
          wrote: "",
          room: room,
          file: file,
          back: start.back,
          last: nil
        }

        {:reply, {:ok, now}, %{state | now: now, run: run}}

      _error ->
        if room, do: File.rm_rf(room)
        Logger.warning("the sign-in to #{label(program)} did not start")
        {:reply, {:error, "The sign-in did not start. Try again."}, state}
    end
  end

  defp run(command, options) do
    :exec.run_link(command, options)
  catch
    :exit, _reason -> :error
  end

  defp room(_program, nil, _id), do: {:ok, nil}

  # Beside the login, so that one rename puts the new one in place. What a crash left goes.
  defp room(program, file, id) do
    home = Path.dirname(file)
    for old <- Path.wildcard(Path.join(home, ".sign-in-*"), match_dot: true), do: File.rm_rf(old)
    room = Path.join(home, ".sign-in-" <> id)

    with :ok <- File.mkdir_p(home),
         :ok <- File.mkdir(room),
         :ok <- File.chmod(room, 0o700) do
      # The program keeps the rules it has, such as which accounts may sign in.
      config = Path.join(home, "config.toml")

      if program == :codex and File.exists?(config),
        do: File.ln_s(config, Path.join(room, "config.toml"))

      {:ok, room}
    end
  end

  defp in_room(env, program, room) do
    {home, _file} = @programs[program].login
    Enum.reject(env, &match?({^home, _}, &1)) ++ [{home, room}]
  end

  # The new login, once the program says that it is there.
  defp move_in(%{room: nil}), do: :ok

  defp move_in(%{room: room, file: file}) do
    new = Path.join(room, Path.basename(file))
    with :ok <- File.chmod(new, 0o600), do: File.rename(new, file)
  end

  defp leave(%{room: nil}), do: :ok
  defp leave(%{room: room}), do: File.rm_rf(room)

  @impl GenServer
  def terminate(_reason, %{run: %{} = run}) do
    Ops.Cmd.stop(run.os_pid)
    leave(run)
  end

  def terminate(_reason, _state), do: :ok

  @impl GenServer
  def handle_info({stream, os_pid, text}, %{run: %{os_pid: os_pid} = run} = state)
      when stream in [:stdout, :stderr] do
    wrote = binary_slice(run.wrote <> text, 0, @most_bytes)
    {:noreply, read(%{state | run: %{run | wrote: wrote}})}
  end

  def handle_info({:EXIT, pid, :normal}, %{run: %{pid: pid} = run, now: now} = state) do
    case move_in(run) do
      :ok when now.program == :github and run.back != nil ->
        # It is done once agents run gh as before, which takes gh a moment.
        {gh, env, before} = run.back
        last = Task.async(fn -> GithubAccounts.put_back(gh, env, before) end)
        {:noreply, %{state | run: %{run | last: last.ref}}}

      :ok ->
        if now.program != :github, do: HostCatalog.login_changed()
        {:noreply, over(state, %{state: :done, why: nil})}

      {:error, _why} ->
        why =
          "#{label(now.program)} signed in, but Ontic could not put the login in its place. " <>
            "The one that was there stays."

        {:noreply, over(state, %{state: :failed, why: why})}
    end
  end

  def handle_info({:EXIT, pid, _reason}, %{run: %{pid: pid}} = state),
    do: {:noreply, over(state, %{state: :failed, why: not_done(state.now)})}

  def handle_info({ref, put_back}, %{run: %{last: ref}} = state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    why =
      case put_back do
        :ok -> nil
        {:error, text} -> text
      end

    {:noreply, over(state, %{state: :done, why: why})}
  end

  def handle_info({:DOWN, ref, :process, _pid, _why}, %{run: %{last: ref} = run} = state)
      when is_reference(ref) do
    {_gh, _env, before} = run.back
    why = "Ontic could not see that gh uses #{before} again for agents that run it."
    {:noreply, over(state, %{state: :done, why: why})}
  end

  def handle_info({:late, id}, %{run: %{}, now: %{id: id}} = state),
    do: {:noreply, stop(state, "Nobody finished it within 10 minutes. Try again.")}

  def handle_info({:no_link, id}, %{run: %{}, now: %{id: id, state: :starting}} = state),
    do: {:noreply, stop(state, "Ontic could not read the link.")}

  # Some programs say no and wait for another one.
  def handle_info({:not_taken, id}, %{run: %{}, now: %{id: id, state: :checking} = now} = state) do
    why = "#{label(now.program)} did not take that code. Copy it again, or start over."
    {:noreply, %{state | now: %{now | state: :open, why: why}}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # It writes the link and its code in one or more pieces.
  defp read(%{now: %{state: :starting, program: program} = now, run: run} = state) do
    text = plain(run.wrote)

    with "" <> _ = url <- link(program, text),
         {:ok, code} <- code(@programs[program].code, text) do
      %{state | now: %{now | state: :open, url: url, code: code}}
    else
      _not_yet -> state
    end
  end

  defp read(state), do: state

  # Without colors and without the marks that make a text a link.
  defp plain(text) do
    text
    |> String.replace(~r/\e\][^\a\e]*(\a|\e\\)/, "")
    |> String.replace(~r/\e\[[0-9;?]*[A-Za-z]/, "")
  end

  defp link(program, text) do
    ~r{(https://\S+)\s}
    |> Regex.scan(text)
    |> Enum.find_value(fn [_, url] -> if link?(program, url), do: url end)
  end

  defp code(nil, _text), do: {:ok, nil}

  defp code(pattern, text) do
    with [_, code] <- pattern |> Regex.compile!() |> Regex.run(text), do: {:ok, code}
  end

  defp stop(%{run: run} = state, why) do
    Ops.Cmd.stop(run.os_pid)
    over(state, %{state: :failed, why: why})
  end

  defp over(state, ended) do
    leave(state.run)
    %{state | run: nil, now: Map.merge(state.now, Map.merge(ended, %{url: nil, code: nil}))}
  end

  defp not_done(%{program: :github}),
    do: "GitHub did not sign in. Try again, or run gh auth login --web in its terminal."

  defp not_done(%{program: program}), do: "#{label(program)} did not sign in. Try again."

  defp named(%{program: program, profile: nil}), do: label(program)
  defp named(%{program: program, profile: profile}), do: "#{label(program)}, #{profile},"

  # What the program wrote stays out of a crash report.
  @impl GenServer
  def format_status(status) do
    status
    |> Map.replace_lazy(:state, fn
      %{run: %{} = run} = state -> %{state | run: %{run | wrote: "..."}}
      state -> state
    end)
    |> Map.replace(:message, "...")
    |> Map.replace(:log, [])
  end
end
