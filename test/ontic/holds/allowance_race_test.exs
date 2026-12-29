defmodule Ontic.Holds.AllowanceRaceTest do
  # The one-time allowance under real concurrency, outside the SQL sandbox,
  # on a scratch database this module migrates and drops (make gates-host).
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Holds, OwnServers, Repo}
  alias Ontic.Holds.Hold
  alias Ontic.OwnServers.{Allowance, Allowances}
  alias Ontic.Runtime.Gate
  alias Ontic.Runtime.Gate.Rows

  @moduletag :concurrency
  @moduletag timeout: 120_000

  @w "/Users/example/dev/home/triage/.worktrees/bw-9k1"

  setup_all do
    db = "ontic_gates_#{System.unique_integer([:positive])}"
    admin = start_supervised!({Postgrex, connection(database: "postgres")}, id: :admin)
    Postgrex.query!(admin, ~s(CREATE DATABASE "#{db}"), [])

    on_exit(fn ->
      {:ok, conn} = Postgrex.start_link(connection(database: "postgres"))
      Postgrex.query!(conn, ~s[DROP DATABASE "#{db}" WITH (FORCE)], [])
      GenServer.stop(conn)
    end)

    repo =
      start_supervised!(
        {Repo, name: nil, database: db, pool: DBConnection.ConnectionPool, pool_size: 10},
        id: :scratch_repo
      )

    [_ | _] = Ecto.Migrator.run(Repo, :up, all: true, dynamic_repo: repo, log: false)
    Repo.put_dynamic_repo(repo)
    Ontic.Ontology.Seeds.run!()
    %{repo: repo}
  end

  setup %{repo: repo} do
    Repo.put_dynamic_repo(repo)
    Ontic.ToolsHelpers.use_secrets(impl: Ontic.ToolsHelpers)
    :ok
  end

  defp connection(overrides) do
    Repo.config()
    |> Keyword.drop([:pool, :pool_size, :name, :database])
    |> Keyword.merge(overrides)
  end

  @tag spec: "ontic.runtime.floor.one_time_allowance"
  @tag spec: "ontic.runtime.floor.scenario.allowance_race"
  test "of 8 matching calls at once exactly one uses the allowance", %{repo: repo} do
    worker = Agents.get("worker")
    session = Ontic.ToolsHelpers.session!(worker, %{kind: :eval, cwd: @w})

    context =
      Gate.context(
        cwd: @w,
        worktree: @w,
        ticket: "bw-9k1",
        tmpdir: "/private/var/folders/q1/T",
        home: "/Users/example"
      )

    Rows.open(
      session.id,
      Map.merge(context, %{agent_id: worker.id, project_id: nil, kind: :eval, pid: self()})
    )

    on_exit(fn -> Rows.close(session.id) end)
    row = Rows.get(session.id)
    call = %{tool: "Bash", command: "rm -rf /Users/example/dev/home/other/tmp", cwd: @w}

    assert {:hold, _} = Gate.check(row, call)
    holds = from h in Hold, where: h.session_id == ^session.id
    {:ok, hold} = Holds.approve(:owner, Repo.one!(holds))

    results =
      1..8
      |> Task.async_stream(
        fn _ ->
          Repo.put_dynamic_repo(repo)
          Gate.check(row, call)
        end,
        max_concurrency: 8,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, result} -> elem(result, 0) end)

    assert Enum.frequencies(results) == %{allow: 1, hold: 7}
    assert %Hold{status: :approved, used_at: %DateTime{}} = Repo.get!(Hold, hold.id)
    assert Repo.aggregate(holds, :count) == 8
  end

  @tag spec: "ontic.runtime.own_servers.allowance_ends"
  test "a switch turned off beside an Allow in this thread waits for it, and leaves nothing allowed",
       %{repo: repo} do
    session = Ontic.ToolsHelpers.session!(Agents.get("worker"), %{kind: :eval, cwd: @w})
    on_exit(fn -> Rows.close(session.id) end)

    row = %{
      agent_id: session.agent_id,
      project_id: nil,
      kind: :eval,
      pid: self(),
      own_holder: {:thread, Ecto.UUID.generate()},
      own_sources: %{"mail" => "user"},
      own_same: %{{"mail", "user"} => "as-mail"}
    }

    Rows.open(session.id, row)
    row = Rows.get(session.id)

    call = %Gate.Call{
      tool: "mcp__mail__send",
      mcp_tool: "send",
      server: "mail",
      own?: true,
      source: "user"
    }

    :ok = OwnServers.set(:owner, :all, true)
    {:ok, hold} = Holds.open_tool(row, call, nil, "digest", true)
    test = self()

    # The owner's yes is written, and its transaction still stands open.
    yes =
      beside(repo, fn ->
        Repo.transaction(fn ->
          :ok = Allowances.grant(hold)
          send(test, :written)
          receive do: (:commit -> :ok)
        end)
      end)

    assert_receive :written, 5_000
    off = beside(repo, fn -> OwnServers.set(:owner, :all, false) end)
    assert Task.yield(off, 500) == nil

    send(yes.pid, :commit)
    assert {:ok, :ok} = Task.await(yes)
    assert Task.await(off) == :ok
    assert Repo.aggregate(Allowance, :count) == 0

    # And one that comes after the switch reads it.
    assert {:error, {:refused, "Your MCP servers are off" <> _}} =
             Holds.approve(:owner, hold, scope: :session)

    assert Repo.aggregate(Allowance, :count) == 0
  end

  defp beside(repo, act) do
    Task.async(fn ->
      Repo.put_dynamic_repo(repo)
      act.()
    end)
  end
end
