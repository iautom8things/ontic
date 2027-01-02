defmodule Ontic.Concurrency.OwnerClaimTest do
  # Concurrent duplicate owner claim and create_owner races across real
  # PostgreSQL connections outside the SQL sandbox, proving exactly one owner
  # succeeds and the claim is consumed atomically.
  use ExUnit.Case, async: false

  alias Ontic.{Accounts, Repo, Settings}
  alias Ontic.Accounts.{SetupClaim, User}
  alias Ontic.Safety.Presets

  @moduletag :concurrency
  @moduletag timeout: 120_000

  setup do
    db = "ontic_claim_race_#{System.unique_integer([:positive])}"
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

  @tag spec: "ontic.access.req.loopback_owner_claim"
  @tag spec: "ontic.access.req.claim_preset"
  @tag spec: "ontic.access.req.single_owner"
  test "concurrent claim_owner submissions allow exactly one owner and consume the claim once",
       ctx do
    assert {:ok, %{code: code}} = Accounts.issue_setup_claim()

    results =
      ["first@example.com", "second@example.com", "third@example.com", "fourth@example.com"]
      |> Task.async_stream(
        fn email ->
          Repo.put_dynamic_repo(ctx.repo)

          Accounts.claim_owner(
            code,
            %{email: email, password: "correct horse battery staple"},
            preset: "locked"
          )
        end,
        max_concurrency: 4,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, result} -> result end)

    successes = Enum.filter(results, &match?({:ok, %User{}}, &1))
    refusals = Enum.filter(results, &(&1 == {:error, :owner_exists}))

    assert length(successes) == 1, inspect(results)
    assert length(refusals) == 3, inspect(results)
    assert Repo.aggregate(User, :count) == 1
    assert Enum.all?(Repo.all(SetupClaim), &(&1.consumed_at != nil))

    # The pick was saved once and counts as soon as the claim returns.
    assert Settings.current(:workspace).version == 1
    assert Presets.picked() == :locked
  end

  @tag spec: "ontic.access.req.single_owner"
  test "concurrent create_owner calls allow exactly one owner and consume open setup claims",
       ctx do
    assert {:ok, _claim} = Accounts.issue_setup_claim()

    results =
      ["alpha@example.com", "beta@example.com", "gamma@example.com", "delta@example.com"]
      |> Task.async_stream(
        fn email ->
          Repo.put_dynamic_repo(ctx.repo)

          Accounts.create_owner(%{
            email: email,
            password: "correct horse battery staple"
          })
        end,
        max_concurrency: 4,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, result} -> result end)

    successes = Enum.filter(results, &match?({:ok, %User{}}, &1))
    refusals = Enum.filter(results, &(&1 == {:error, :owner_exists}))

    assert length(successes) == 1, inspect(results)
    assert length(refusals) == 3, inspect(results)
    assert Repo.aggregate(User, :count) == 1
    assert Enum.all?(Repo.all(SetupClaim), &(&1.consumed_at != nil))
  end
end
