defmodule Ontic.ScratchPostgres do
  @moduledoc """
  A throwaway Postgres cluster for :host tests: its own data dir, socket dir
  and port under this run's tmp root, with trust auth like brew's cluster.
  Tests run bin/ontic-db-setup here, never against homebox's real cluster,
  and give it a HOME of its own so it never reads ~/.config/ontic.
  """

  defstruct [:base, :data, :port, :home]

  @doc "Starts a cluster with initdb and pg_ctl."
  def start! do
    base = Ontic.TestTmp.dir!("pg")

    pg = %__MODULE__{
      base: base,
      data: Path.join(base, "data"),
      port: free_port(),
      home: Path.join(base, "home")
    }

    File.mkdir_p!(pg.home)

    run!("initdb", ["-D", pg.data, "--auth=trust", "-E", "UTF8", "--no-instructions"])

    run!("pg_ctl", [
      "-D",
      pg.data,
      "-l",
      Path.join(base, "postgres.log"),
      "-o",
      "-p #{pg.port} -k #{base} -c listen_addresses=127.0.0.1,::1",
      "-w",
      "start"
    ])

    pg
  end

  @doc "Stops the cluster at once."
  def stop(%__MODULE__{data: data}) do
    System.cmd("pg_ctl", ["-D", data, "-m", "immediate", "-w", "stop"], stderr_to_stdout: true)
    :ok
  end

  @doc "The libpq environment that reaches this cluster over its socket."
  def env(%__MODULE__{} = pg, extra \\ []) do
    [
      {"PGHOST", pg.base},
      {"PGPORT", Integer.to_string(pg.port)},
      {"PGUSER", nil},
      {"PGPASSWORD", nil},
      {"PGDATABASE", nil},
      {"HOME", pg.home}
    ] ++ extra
  end

  @doc "Runs bin/ontic-db-setup against the cluster; returns {output, status}."
  def db_setup(%__MODULE__{} = pg, args \\ [], extra_env \\ []) do
    System.cmd(Path.expand("bin/ontic-db-setup"), args,
      env: env(pg, extra_env),
      stderr_to_stdout: true
    )
  end

  @doc "Runs psql with `args`; returns {output, status}."
  def psql(%__MODULE__{} = pg, args, extra_env \\ []) do
    System.cmd("psql", ["-X", "-At", "-v", "ON_ERROR_STOP=1" | args],
      env: env(pg, extra_env),
      stderr_to_stdout: true
    )
  end

  @doc "pg_hba.conf of the cluster."
  def hba_file(%__MODULE__{data: data}), do: Path.join(data, "pg_hba.conf")

  @doc "The password file bin/ontic-db-setup wrote for a role."
  def password_file(%__MODULE__{home: home}, role),
    do: Path.join([home, ".config/ontic", "#{role}.password"])

  defp run!(cmd, args) do
    case System.cmd(cmd, args, stderr_to_stdout: true) do
      {_output, 0} -> :ok
      {output, status} -> raise "#{cmd} exited #{status}:\n#{output}"
    end
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end
end
