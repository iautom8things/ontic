defmodule OnticWeb.ConnCase do
  @moduledoc """
  This module defines the test case to be used by
  tests that require setting up a connection.

  Such tests rely on `Phoenix.ConnTest` and also
  import other functionality to make it easier
  to build common data structures and query the data layer.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. If you are using
  PostgreSQL, you can even run database tests asynchronously
  by setting `use OnticWeb.ConnCase, async: true`, although
  this option is not recommended for other databases.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      # The default endpoint for testing
      @endpoint OnticWeb.Endpoint

      use OnticWeb, :verified_routes

      # Import conveniences for testing with connections
      import Plug.Conn
      import Phoenix.ConnTest, except: [build_conn: 0, build_conn: 2, build_conn: 3]
      import Ontic.DataCase, only: [awaits: 1, committed: 1, only: 1, table_texts: 0]
      import OnticWeb.ConnCase
    end
  end

  @doc "Report one Personal and one Work profile through the fixture executable."
  def use_usage_fixture do
    bin = Path.expand("bin", __DIR__)
    file = Path.expand("../fixtures/claude/agent_usage.json", __DIR__)

    Ontic.TestEnv.put(Ontic.Usage,
      env: [{"PATH", bin <> ":" <> System.get_env("PATH", "")}, {"FAKE_AGENT_USAGE_OUT", file}]
    )
  end

  def build_conn, do: build_conn(:get, "/")

  def build_conn(method, path, params \\ nil) do
    conn = Phoenix.ConnTest.build_conn(method, path, params)
    if URI.parse(path).host, do: conn, else: %{conn | host: "127.0.0.1"}
  end

  setup tags do
    Ontic.DataCase.setup_sandbox(tags)
    {:ok, conn: build_conn()}
  end

  @doc """
  Creates the owner and signs `conn` in as the owner.

      setup :register_and_log_in_owner

  Adds `:conn`, `:owner` and `:scope` to the test context.
  """
  def register_and_log_in_owner(%{conn: conn}) do
    owner = Ontic.AccountsFixtures.owner_fixture()
    %{conn: log_in_user(conn, owner), owner: owner, scope: Ontic.Accounts.Scope.for_user(owner)}
  end

  @doc "Signs `user` in on `conn` with a fresh session token."
  def log_in_user(conn, user) do
    token = Ontic.Accounts.generate_user_session_token(user)

    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> Plug.Conn.put_session(:user_token, token)
  end

  @doc """
  Pins the default rail mode for the test's pages, Keep threads in place off,
  so the rail and /threads draw Needs you and Running as sections.

      setup [:register_and_log_in_owner, :rail_by_attention]
  """
  def rail_by_attention(%{conn: conn}) do
    %{conn: Plug.Test.put_req_cookie(conn, OnticWeb.Plugs.RailModeCookie.cookie(), "flow")}
  end
end
