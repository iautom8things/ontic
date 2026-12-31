defmodule Ontic.RuntimeCase do
  @moduledoc """
  The case for tests that run sessions on the fake harness: the seeded
  agents, the fake wired in (`Ontic.FakeHarness.setup/1`), secret-scan
  answering clean, and every session process stopped at the test's exit
  (`Ontic.DataCase.stop_sessions/0`), before the fake's and the sandbox's
  teardown. A key a stopped session leaves in Registry is harmless:
  lookups and new registrations skip a dead pid. Tests using it run
  async: false.
  """
  use ExUnit.CaseTemplate

  require ExUnit.Assertions

  using do
    quote do
      import Ecto.Query
      import Ontic.DataCase, only: [only: 1, table_texts: 0]
      import Ontic.RuntimeCase
      import Ontic.ToolsHelpers, only: [seed!: 0, count: 1, put_env: 2, mcp: 2]
    end
  end

  setup tags do
    owner = self()
    Ontic.DataCase.setup_sandbox(tags)
    Ontic.ToolsHelpers.clean_secrets(tags)
    seeded = Ontic.ToolsHelpers.seed!()
    fake = Ontic.FakeHarness.setup(Map.get(tags, :fake_opts, []))

    ExUnit.Callbacks.on_exit(fn ->
      if tags[:async] do
        Ontic.DataCase.stop_sessions_for(owner)
      else
        Ontic.DataCase.stop_sessions()
      end
    end)

    {:ok, seeded: seeded, fake: fake, log: fake.log}
  end

  @doc "Starts a session and subscribes the test to its topic."
  def start!(agent, opts \\ []) do
    {:ok, id} = Ontic.Runtime.start_session(agent, opts)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Runtime.topic(id))
    hear_start(id)
    id
  end

  # The program can report its start before the test listens. The session keeps that event, so
  # a test that did not hear it gets it here.
  defp hear_start(id) do
    with %{recent_events: events} <- Ontic.Runtime.info(id) do
      {:messages, heard} = Process.info(self(), :messages)

      for %{event: {:session_started, _}} = stamped <- events,
          message = {:session, id, {:event, stamped}},
          message not in heard,
          do: send(self(), message)
    end
  end

  @doc "Waits for a session's status broadcast."
  defmacro await_status(id, status, timeout \\ 5_000) do
    quote do
      id = unquote(id)

      ExUnit.Assertions.assert_receive(
        {:session, ^id, {:status, unquote(status)}},
        unquote(timeout)
      )
    end
  end

  @doc "Waits for an event broadcast matching `pattern`; returns the stamped event."
  defmacro await_event(id, pattern, timeout \\ 5_000) do
    quote do
      id = unquote(id)

      ExUnit.Assertions.assert_receive(
        {:session, ^id, {:event, %{event: unquote(pattern)} = stamped}},
        unquote(timeout)
      )

      stamped
    end
  end

  @doc "Sends Owner's message to a live session."
  def say!(id, message_id, text), do: :ok = Ontic.Runtime.send_message(id, message_id, text)

  @doc "Monitors the live session's process."
  def monitor!(id) do
    pid = Ontic.Runtime.whereis(id) || raise "session #{id} is not live"
    {pid, Process.monitor(pid)}
  end

  @doc """
  Kills `pid` as a crash does and waits until it is gone. It finishes the message it
  is on first: a process that dies in a query takes the test's connection along.
  """
  def kill!(pid) do
    ref = Process.monitor(pid)
    :ok = :sys.suspend(pid)
    Process.exit(pid, :kill)
    ExUnit.Assertions.assert_receive({:DOWN, ^ref, :process, ^pid, :killed}, 5_000)
    :ok
  end

  @doc "Ends the watcher of helper `id` as a stop of Ontic does, also never in a query."
  def stop_watcher!(id) do
    [{watcher, _}] = Registry.lookup(Ontic.Runtime.Registry, Ontic.Helpers.Watcher.key(id))
    :ok = GenServer.stop(watcher, :shutdown)
  end

  @doc "An open ask hold h-<n> on `session`, with its pending item offering Allow once and Deny."
  def ask_hold!(session, n) do
    {:ok, {_change, hold}} =
      Ontic.Ledger.transact({:system, :test}, "Asked Owner", fn _change ->
        hold =
          Ontic.Repo.insert!(%Ontic.Holds.Hold{
            n: n,
            ref: Ontic.Holds.Hold.ref(n),
            kind: :ask,
            agent_id: session.agent_id,
            session_id: session.id,
            project_id: session.project_id,
            tool: "Bash",
            target: "Bash"
          })

        Ontic.Pending.open!({:system, :test}, %{
          kind: :hold,
          summary: "Bash waits for you",
          refs: %{"hold_id" => hold.id, "hold" => hold.ref},
          offers: ["allow_once", "deny"],
          project_id: session.project_id
        })

        {:ok, hold}
      end)

    hold
  end

  @doc "The pending item of a hold."
  def hold_item(hold) do
    import Ecto.Query, only: [from: 2]

    Ontic.Repo.one(
      from(i in Ontic.Pending.Item,
        where: i.kind == :hold and fragment("?->>'hold_id' = ?", i.refs, ^hold.id)
      )
    )
  end

  @doc """
  Env PM's slug in the calling test. Each test has its own: a slug stays locked until the
  test that wrote it ends, and two tests that hold what the other wants deadlock.
  """
  def env_slug do
    test = List.last(Process.get(:"$callers", [])) || self()
    "env-pm-" <> (test |> :erlang.pid_to_list() |> to_string() |> String.replace(~r/\D/, ""))
  end

  @doc "Creates Env PM on a personal project (`Ontic.ToolsHelpers.env_project!/0`), on Claude personal."
  def env_pm! do
    env = Ontic.ToolsHelpers.env_project!()

    {:ok, %{agent: env_pm}} =
      Ontic.Agents.create(:owner, %{
        slug: env_slug(),
        name: "Env PM",
        kind: :chat,
        project_id: env.id,
        harness: :claude,
        model: "opus",
        profile: "personal",
        permission: :ask
      })

    %{project: env, agent: env_pm}
  end

  @doc """
  Writes `servers` as the owner's own where Claude has them for the live session `id`, with
  those of `here` for its folder alone. Answers how each is set up.
  """
  def claude_servers!(id, servers, here \\ %{}) do
    session = Ontic.Repo.get!(Ontic.Sessions.Session, id)
    {:ok, %{home: home}} = Ontic.Runtime.Profiles.fetch(:claude, session.profile)
    project = Ontic.Repo.get!(Ontic.Projects.Project, session.project_id)
    {:ok, cwd} = Ontic.Runtime.Launch.cwd(session, project)
    File.mkdir_p!(home)

    state = %{"mcpServers" => servers, "projects" => %{cwd => %{"mcpServers" => here}}}
    File.write!(Path.join(home, ".claude.json"), Jason.encode!(state))
    Ontic.OwnServers.Claude.digests(home, cwd)
  end

  @doc "Whether an OS process is alive."
  def os_alive?(pid) do
    {_, status} = System.cmd("kill", ["-0", to_string(pid)], stderr_to_stdout: true)
    status == 0
  end

  @doc "Polls `fun` until it returns true, for at most `ms`."
  def eventually(fun, ms \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + ms
    poll(fun, deadline)
  end

  defp poll(fun, deadline) do
    cond do
      fun.() -> true
      System.monotonic_time(:millisecond) > deadline -> false
      true -> receive(after: (50 -> poll(fun, deadline)))
    end
  end
end
