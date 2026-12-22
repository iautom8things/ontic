defmodule Ontic.Host.LedgerNoticeHostTest do
  # The commit notice after one large change, timed on a
  # scratch database migrated to the release before the fix and then to
  # the fix. One change writes 20,000 change_rows, ANALYZE runs, and a
  # one-row change commits again and again on one connection. The deferred
  # trigger builds the notice at each COMMIT, so the commit time is the
  # notice's cost.
  #
  # Before the fix the notice's plan came from n_distinct(change_id) alone.
  # The trace saw 1 and 2 on a young database, and with change ids in time
  # order the planner kept the index at 2 but seq-scanned at 1, so the bench
  # pins 1: the statistics of a database whose rows nearly all belong to
  # one change. The fixed notice plans for the id it reads and ignores it.
  use ExUnit.Case, async: false

  alias Ontic.Repo

  @moduletag :host
  @moduletag timeout: 300_000

  @before_fix 20_261_205_180_000
  @rows 20_000
  @commits 15

  setup do
    db = "ontic_notice_#{System.unique_integer([:positive])}"
    admin = start_supervised!({Postgrex, connection(database: "postgres")}, id: :admin)
    Postgrex.query!(admin, ~s(CREATE DATABASE "#{db}"), [])

    on_exit(fn ->
      {:ok, conn} = Postgrex.start_link(connection(database: "postgres"))
      Postgrex.query!(conn, ~s[DROP DATABASE "#{db}" WITH (FORCE)], [])
      GenServer.stop(conn)
    end)

    repo =
      start_supervised!(
        {Repo, name: nil, database: db, pool: DBConnection.ConnectionPool, pool_size: 2},
        id: :scratch_repo
      )

    %{db: db, repo: repo}
  end

  defp connection(overrides) do
    Repo.config()
    |> Keyword.drop([:pool, :pool_size, :name, :database])
    |> Keyword.merge(overrides)
  end

  defp migrate(repo, opts),
    do: Ecto.Migrator.run(Repo, :up, Keyword.merge([dynamic_repo: repo, log: false], opts))

  # A change on a plain connection, as the ledger writes it.
  defp change!(conn, sql, params \\ []) do
    id = Ecto.UUID.generate()

    {:ok, _} =
      Postgrex.transaction(conn, fn c ->
        Postgrex.query!(
          c,
          "INSERT INTO changes (id, actor_kind, actor_id, reason, at) VALUES ($1, 'system', 'bench', 'bench', now())",
          [Ecto.UUID.dump!(id)]
        )

        Postgrex.query!(c, "SELECT set_config('ontic.change_id', $1, true)", [id])
        Postgrex.query!(c, sql, params)
      end)

    id
  end

  # The median wall time, in ms, of one-row changes committed back to back.
  defp one_row_commits(conn) do
    times =
      for i <- 1..@commits do
        {us, _id} =
          :timer.tc(fn ->
            change!(conn, "UPDATE notice_bench SET note = $1 WHERE n = $2", ["again #{i}", i])
          end)

        us / 1000
      end

    times |> Enum.sort() |> Enum.at(div(@commits, 2))
  end

  defp notice(conn, id),
    do: Postgrex.query!(conn, "SELECT ontic_change_notice($1)", [Ecto.UUID.dump!(id)]).rows

  # The median time, in ms, of the notice alone for a change id with no rows.
  defp notice_calls(conn) do
    times =
      for _ <- 1..@commits do
        id = Ecto.UUID.generate()
        {us, _rows} = :timer.tc(fn -> notice(conn, id) end)
        us / 1000
      end

    times |> Enum.sort() |> Enum.at(div(@commits, 2))
  end

  @tag spec: "ontic.ledger.broadcast_only_after_commit"
  test "a one-row commit after a 20,000-row change and ANALYZE stays fast", %{db: db, repo: repo} do
    migrate(repo, to: @before_fix)
    conn = start_supervised!({Postgrex, connection(database: db)}, id: :bench)

    # Rows written before the triggers attach, so the one big change below
    # is an UPDATE whose change_rows carry each row's old values.
    Postgrex.query!(
      conn,
      "CREATE TABLE notice_bench (id uuid PRIMARY KEY, project_id uuid, n int UNIQUE, note text)",
      []
    )

    Postgrex.query!(
      conn,
      "INSERT INTO notice_bench SELECT gen_random_uuid(), NULL, n, repeat('x', 400) FROM generate_series(1, $1) n",
      [@rows]
    )

    for {up, _down} <- Ontic.Ledger.Migration.audit_sql(:notice_bench),
        do: Postgrex.query!(conn, up, [])

    big = change!(conn, "UPDATE notice_bench SET note = repeat('y', 400)")

    Postgrex.query!(
      conn,
      "ALTER TABLE change_rows ALTER COLUMN change_id SET (n_distinct = 1)",
      []
    )

    Postgrex.query!(conn, "ANALYZE change_rows", [])

    before_ms = one_row_commits(conn)
    before_notice = notice_calls(conn)
    small = change!(conn, "UPDATE notice_bench SET note = 'one' WHERE n = 1")
    old_notices = {notice(conn, big), notice(conn, small)}

    migrate(repo, all: true)
    conn = start_supervised!({Postgrex, connection(database: db)}, id: :bench_after)
    after_ms = one_row_commits(conn)
    after_notice = notice_calls(conn)

    IO.puts(
      "ontic_change_notice after one #{@rows}-row change and ANALYZE, medians of #{@commits}: " <>
        "one-row commit #{ms(before_ms)} ms before, #{ms(after_ms)} ms after; " <>
        "notice alone #{ms(before_notice)} ms before, #{ms(after_notice)} ms after"
    )

    assert {notice(conn, big), notice(conn, small)} == old_notices
    assert after_ms * 2 < before_ms
    # The old plan reads every row of the 20,000-row change, so a regression
    # lands near 1x; the fixed plan measures 10x to 12x on homebox.
    assert after_notice * 4 < before_notice
  end

  defp ms(value), do: :erlang.float_to_binary(value, decimals: 2)
end
