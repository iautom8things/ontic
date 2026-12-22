defmodule Ontic.Concurrency.LedgerScreenTest do
  # Several agent writers at once, each screened through Ontic.Secrets.CLI
  # (erlexec) by the fake secret-scan. erlexec can report a clean exit as a
  # kill by SIGHUP when several children end together; no write may come
  # out of that stored unscreened. A scratch database lets the writers
  # commit on separate connections outside the SQL sandbox.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Ledger, Repo}
  alias Ontic.Ledger.Change

  @moduletag :concurrency
  @moduletag :capture_log
  @moduletag timeout: 300_000

  @fake_bin Path.expand("../support/bin", __DIR__)
  @writers 10
  @writes 500

  setup_all do
    db = "ontic_gates_#{Ecto.UUID.generate()}"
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
    %{repo: repo}
  end

  setup do
    previous =
      {Application.get_env(:ontic, Ontic.Secrets), Application.get_env(:ontic, Ontic.Secrets.CLI)}

    Application.put_env(:ontic, Ontic.Secrets, impl: Ontic.Secrets.CLI)

    Application.put_env(:ontic, Ontic.Secrets.CLI,
      timeout: 20_000,
      env: [{"PATH", @fake_bin <> ":/usr/bin:/bin"}, {"FAKE_SECRET_SCAN", "clean"}]
    )

    on_exit(fn ->
      {secrets, cli} = previous
      restore(Ontic.Secrets, secrets)
      restore(Ontic.Secrets.CLI, cli)
    end)
  end

  defp connection(overrides) do
    Repo.config()
    |> Keyword.drop([:pool, :pool_size, :name, :database])
    |> Keyword.merge(overrides)
  end

  defp restore(key, nil), do: Application.delete_env(:ontic, key)
  defp restore(key, value), do: Application.put_env(:ontic, key, value)

  @tag spec: "ontic.ledger.screens_before_transaction"
  test "agent writes from several writers at once all commit screened", %{repo: repo} do
    Repo.put_dynamic_repo(repo)
    session = Ecto.UUID.generate()

    results =
      1..@writes
      |> Task.async_stream(
        fn i ->
          Repo.put_dynamic_repo(repo)

          Ledger.transact({:agent, Ecto.UUID.generate(), session, 1}, "note #{i}", fn _ ->
            {:ok, i}
          end)
        end,
        max_concurrency: @writers,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.all?(results, &match?({:ok, {%Change{}, _}}, &1))

    flagged =
      Repo.all(
        from c in Change,
          where: c.session_id == ^session and c.unscreened_fields != ^[],
          select: c.reason
      )

    assert flagged == []
    assert Repo.aggregate(from(c in Change, where: c.session_id == ^session), :count) == @writes
  end
end
