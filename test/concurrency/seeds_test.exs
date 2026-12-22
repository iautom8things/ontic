defmodule Ontic.Concurrency.SeedsTest do
  # Ontology.Seeds.run!/0 from several processes at once, outside the SQL
  # sandbox, on a fresh scratch database this module migrates and drops.
  use ExUnit.Case, async: false

  alias Ontic.{Agents, Instances, Projects, Repo}
  alias Ontic.Ontology.Seeds
  alias Ontic.Projects.Instance

  @moduletag :concurrency
  @moduletag timeout: 120_000

  setup do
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
    %{repo: repo}
  end

  defp connection(overrides) do
    Repo.config()
    |> Keyword.drop([:pool, :pool_size, :name, :database])
    |> Keyword.merge(overrides)
  end

  @tag spec: "ontic.ontology.req.core_kinds_seeded"
  @tag spec: "ontic.platform.instances_local"
  test "six concurrent seed runs on a fresh database all succeed and write one of each", ctx do
    results =
      1..6
      |> Task.async_stream(
        fn _ ->
          Repo.put_dynamic_repo(ctx.repo)

          try do
            Seeds.run!()
          rescue
            error -> {:raised, Exception.message(error)}
          end
        end,
        max_concurrency: 6,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.all?(results, &(&1 == :ok)), inspect(results, pretty: true)
    name = Instances.name()
    assert [%Instance{name: ^name}] = Repo.all(Instance)
    assert Projects.get_by_slug("triage", as: :owner)
    assert Agents.get("triage-pm")
  end
end
