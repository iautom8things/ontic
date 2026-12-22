defmodule Ontic.WorkersHelpers do
  @moduledoc """
  Setup for the worker tests: temp boards whose repos live under one
  physical tmp root, the fake bw, make, git and gh from bin/ on the PATH
  Ontic.Bw.CLI and Ontic.Worktrees use, and readers for the fakes' log.
  Each test file loads it with Code.require_file/2, since test/support is
  another stage's.
  """
  import ExUnit.Assertions

  alias Ontic.{Agents, Repo, ToolsHelpers, Workers}
  alias Ontic.Workers.Worker

  @bin Path.expand("bin", __DIR__)

  @doc "The fakes' directory."
  def bin, do: @bin

  @doc "A fresh tmp dir by its physical path, as the fakes print paths."
  def tmp!(label) do
    dir = Ontic.TestTmp.dir!(label)
    {path, 0} = System.cmd("pwd", ["-P"], cd: dir)
    String.trim(path)
  end

  @doc """
  Boards for one test, from `%{name => opts}`: `:project` (the slug of the
  project that holds the board), `:make` (vendors make/worktree.mk),
  `:tickets` (refs, {ref, title} or {ref, title, description}), `:prefix` (its entry in bw's
  registry) and `:listed` (on the configured list, default true).
  Returns the root, the tools log and each board's path by name.
  """
  def boards!(specs) do
    root = tmp!("workers")
    log = Path.join(root, "tools.log")
    registry = Path.join(root, "registry.json")
    File.write!(log, "")

    paths =
      Map.new(specs, fn {name, opts} ->
        path = Path.join(root, name)
        Ontic.TestTmp.board!(path)
        File.mkdir_p!(Path.join(path, ".fake-bw"))

        case opts[:make] do
          true ->
            File.mkdir_p!(Path.join(path, "make"))

            File.write!(
              Path.join(path, "make/worktree.mk"),
              "# the agentic worktree module\nWORKTREE_NEW_STACK ?= 1\n"
            )

          :legacy ->
            File.mkdir_p!(Path.join(path, "make"))
            File.write!(Path.join(path, "make/worktree.mk"), "# legacy worktree module\n")

          :docker ->
            File.mkdir_p!(Path.join(path, "make"))

            File.write!(
              Path.join(path, "make/worktree.mk"),
              "# module=docker-compose-elixir\nWORKTREE_NEW_STACK ?= 1\n"
            )

          :legacy_docker ->
            File.mkdir_p!(Path.join(path, "make"))
            File.write!(Path.join(path, "make/worktree.mk"), "# module=docker-compose-elixir\n")

          contents when is_binary(contents) ->
            File.mkdir_p!(Path.join(path, "make"))
            File.write!(Path.join(path, "make/worktree.mk"), contents)

          _ ->
            :ok
        end

        for ticket <- opts[:tickets] || [] do
          {ref, fields} =
            case ticket do
              {ref, title, description} -> {ref, %{title: title, description: description}}
              {ref, title} -> {ref, %{title: title}}
              ref -> {ref, %{title: "Ticket " <> ref}}
            end

          File.write!(
            Path.join([path, ".fake-bw", ref <> ".json"]),
            Jason.encode!(Map.merge(%{id: ref, status: "open"}, fields))
          )
        end

        {name, path}
      end)

    File.write!(
      registry,
      Jason.encode!(
        for {name, path} <- paths,
            prefix = specs[name][:prefix],
            do: %{path: path, prefix: prefix}
      )
    )

    env = [
      {"PATH", "#{@bin}:/usr/bin:/bin"},
      {"FAKE_TOOLS_LOG", log},
      {"FAKE_BW_REGISTRY", registry}
    ]

    ToolsHelpers.put_env(Ontic.Bw,
      impl: Ontic.Bw.CLI,
      boards:
        for {name, path} <- paths, Keyword.get(specs[name], :listed, true) do
          {path, Keyword.get(specs[name], :domain, :work)}
        end
    )

    ToolsHelpers.put_env(Ontic.Bw.CLI, env: env)
    ToolsHelpers.put_env(Ontic.Worktrees, env: env)

    ToolsHelpers.put_env(Ontic.Workers,
      boards:
        for(
          {name, path} <- paths,
          slug = specs[name][:project],
          into: %{},
          do: {path, [project: slug]}
        )
    )

    %{root: root, log: log, boards: paths, env: env}
  end

  @doc "Sets the cap for this test."
  def cap!(n) do
    ToolsHelpers.put_env(
      Ontic.Workers,
      Keyword.put(Ontic.Env.get(Ontic.Workers, []), :cap, n)
    )
  end

  @doc "Adds env entries the fakes read (such as FAKE_MAKE_EXIT) for this test."
  def fake_env!(entries) do
    for key <- [Ontic.Worktrees, Ontic.Bw.CLI] do
      config = Ontic.Env.get(key, [])
      ToolsHelpers.put_env(key, Keyword.update(config, :env, entries, &(&1 ++ entries)))
    end

    :ok
  end

  @doc "Empties the fakes' log."
  def clear!(log), do: File.write!(log, "")

  @doc "Each call the fakes logged, oldest first: tool, working directory and argv."
  def calls(log) do
    for line <- log |> File.read!() |> String.split("\n", trim: true) do
      [tool, cwd, args] = String.split(line, "\t", parts: 3)
      %{tool: tool, cwd: cwd, args: args}
    end
  end

  @doc "The calls one fake logged."
  def calls(log, tool), do: Enum.filter(calls(log), &(&1.tool == tool))

  @doc "A running session record of `agent` and its bearer, as a PM calls /mcp."
  def caller!(agent) do
    session = ToolsHelpers.session!(agent)
    %{session: session, bearer: ToolsHelpers.bearer!(session)}
  end

  @doc "Calls a workers tool over /mcp."
  def call!(bearer, name, args), do: ToolsHelpers.call_tool(bearer, name, args)

  @doc "The Worker template moved to `attrs` as a new version."
  def template!(attrs) do
    worker = Agents.get("worker")
    {:ok, _} = Agents.update(:owner, worker, attrs, worker.version)
    Agents.get("worker")
  end

  @doc "The worker row of `ref`."
  def worker!(ref), do: Repo.get_by!(Worker, ticket_ref: ref)

  @doc "Starts the Workers supervisor for this test."
  def workers_supervisor! do
    ExUnit.Callbacks.start_supervised!(Ontic.Workers.Supervisor)
    :ok
  end

  @doc "Starts a worker as `pm` over /mcp and returns its answer."
  def start_worker!(bearer, ref, args \\ %{}) do
    assert {:ok, answer} = call!(bearer, "workers.start", Map.put(args, "ticket_ref", ref))
    answer
  end

  @doc "Subscribes the test to a session's topic."
  def follow!(id) do
    :ok = Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Runtime.topic(id))
    id
  end

  @doc """
  Subscribes the test to a session's topic and waits until it is idle. A
  fake harness can finish its first turn before the subscription lands, so
  the session's row answers first, since a session records a status before
  it broadcasts it, and the broadcast is awaited only while it is busy.
  """
  def follow_idle!(id, timeout \\ 5_000) do
    follow!(id)

    case Repo.get!(Ontic.Sessions.Session, id) do
      %{status: :idle} ->
        receive do
          {:session, ^id, {:status, :idle}} -> :ok
        after
          0 -> :ok
        end

      _busy ->
        assert_receive {:session, ^id, {:status, :idle}}, timeout
    end

    id
  end

  @doc "A worker row written as the system would, for a state a test needs."
  def insert_worker!(attrs) do
    {:ok, {_change, worker}} =
      Ontic.Ledger.transact({:system, :test}, "A worker for the test", fn _change ->
        {:ok, Repo.insert!(struct!(Worker, Map.merge(%{session_ids: []}, attrs)))}
      end)

    worker
  end

  @doc "A worker session record of the Worker template, as start_session/2 would write it."
  def worker_session!(ref, attrs \\ %{}) do
    Ontic.ToolsHelpers.session!(
      Agents.get("worker"),
      Map.merge(%{kind: :worker, ticket_ref: ref, turn: 0}, attrs)
    )
  end

  @doc "Sends !hang to a worker session and awaits :running so it holds an active slot."
  def keep_busy!(id, timeout \\ 5_000) do
    follow_idle!(id, timeout)
    :ok = Ontic.Runtime.send_system(id, "!hang", "test")

    case Repo.get!(Ontic.Sessions.Session, id) do
      %{status: :running} -> :ok
      _ -> assert_receive {:session, ^id, {:status, :running}}, timeout
    end

    id
  end

  @doc "The live worker sessions."
  def live_workers, do: Workers.live_count()
end
