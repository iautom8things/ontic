defmodule Ontic.Repo.StartAgain do
  @moduledoc """
  Starts the Postgres that bin/ontic made and that ended while Ontic runs
  (ontic.platform.database_started_again). `Ontic.Repo.Watch` decides when.

  It does what `bin/ontic start` does for a cluster that exists: a private folder for the
  socket, which a stop deletes, and `pg_ctl start` with the same folder and log. It writes no
  setting and makes no cluster. bin/ontic asks `pg_ctl` by the folder whether a server runs, so
  it stops this one as it stops its own.

  It only touches the managed Postgres of this install, the one in `local/install.json`, whose
  `ontic.conf` names the socket and port that `Ontic.Repo` uses. Each of the folders comes from
  the config, since the environment no longer has them.
  """
  import Bitwise, only: [&&&: 2]

  alias Ontic.Ops.Cmd
  alias Ontic.{Paths, Repo}
  alias Ontic.Runtime.ChildEnv

  @start_ms to_timeout(minute: 1)
  @ask_ms to_timeout(second: 10)

  @doc """
  Whether this install's database is the managed Postgres, which Ontic may start. An external
  or a compose one belongs to somebody else.
  """
  @spec ours?(keyword()) :: boolean()
  def ours?(opts \\ []) do
    with {:ok, text} <- File.read(Path.join(root(opts), "install.json")),
         {:ok, %{"mode" => "managed"}} <- Jason.decode(text) do
      true
    else
      _other -> false
    end
  end

  @doc """
  Starts it once, and waits until it takes connections. Refuses when a server runs on the
  folder, when something is not as bin/ontic leaves it, and once `:stopping?` says that Ontic
  stops. `:launcher` is `launcher/0` as it was when Ontic started. `:root`, `:repo` and
  `:bin` are for tests.
  """
  @spec run(keyword()) :: :ok | {:error, String.t()}
  def run(opts \\ []) do
    root = root(opts)
    data = Path.join(root, "postgres17")
    repo = Keyword.get_lazy(opts, :repo, &Repo.config/0)
    stopping? = Keyword.get(opts, :stopping?, &OnticWeb.Restarting.stopping?/0)

    with true <- ours?(opts) || {:error, "its Postgres is not Ontic's own"},
         :ok <- served(root, opts),
         {:ok, uid} <- owned(data),
         :ok <- same_place(data, repo),
         {:ok, pg_ctl} <- pg_ctl(opts, data),
         :ok <- no_server(pg_ctl, root),
         :ok <- private(repo[:socket_dir], uid),
         false <- stopping?.(),
         # Asked last, since a stop can come at any time.
         :ok <- served(root, opts) do
      case pg(pg_ctl, root, ["-l", "postgres.log", "-w", "start"], @start_ms) do
        {:ok, {_said, 0}} ->
          :ok

        {:ok, {_said, code}} ->
          {:error, "pg_ctl start ended with #{inspect(code)}, see postgres.log"}

        {:error, why} ->
          {:error, "pg_ctl start did not end well: #{inspect(why)}"}
      end
    else
      true -> {:error, "Ontic stops"}
      {:error, why} -> {:error, why}
    end
  end

  @doc """
  The process that started this Ontic: bin/ontic, which also stops the database. Taken when
  Ontic starts, for the `:launcher` of `run/1`.
  """
  @spec launcher() :: String.t() | nil
  def launcher do
    case Cmd.run_leaf("ps", ["-o", "ppid=", "-p", System.pid()], timeout: @ask_ms) do
      {:ok, {said, 0}} -> String.trim(said)
      _other -> nil
    end
  end

  # Without bin/ontic nobody would stop the server again. It can end alone, killed for its
  # memory, and then `ontic stop` and `ontic update` stop the database under an Ontic that
  # still runs. `ontic stop` leaves a file, and `ontic start` takes it away.
  defp served(root, opts) do
    launcher = Keyword.get_lazy(opts, :launcher, &launcher/0)

    cond do
      File.exists?(Path.join(root, "stop")) -> {:error, "ontic stop was run"}
      launcher in [nil, "1"] or launcher != launcher() -> {:error, "bin/ontic no longer runs"}
      true -> :ok
    end
  end

  defp root(opts),
    do: Keyword.get_lazy(opts, :root, fn -> Path.join(Paths.state_dir(), "local") end)

  # A folder of this user's, with a cluster in it.
  defp owned(data) do
    with {:ok, %{uid: uid}} <- File.stat(Path.dirname(data)),
         {:ok, %{type: :directory, uid: ^uid}} <- File.lstat(data),
         true <- File.regular?(Path.join(data, "PG_VERSION")) do
      {:ok, uid}
    else
      _other -> {:error, "there is no cluster of Ontic's in #{data}"}
    end
  end

  # What bin/ontic wrote for this cluster is what the pool connects to.
  defp same_place(data, repo) do
    with dir when is_binary(dir) <- repo[:socket_dir],
         {:ok, conf} <- File.read(Path.join(data, "ontic.conf")),
         lines = String.split(conf, "\n"),
         true <- "unix_socket_directories = '#{String.replace(dir, "'", "''")}'" in lines,
         true <- "port = #{repo[:port]}" in lines do
      :ok
    else
      _other -> {:error, "ontic.conf does not name the socket and port Ontic uses"}
    end
  end

  # The build's own Postgres, else the one on PATH, of the version that made the cluster.
  defp pg_ctl(opts, data) do
    bundled =
      with nil <- opts[:bin],
           root when is_binary(root) <- System.get_env("RELEASE_ROOT"),
           do: Path.join(root, "postgres/bin")

    own = bundled && Path.join(bundled, "pg_ctl")
    path = if own && File.regular?(own), do: own, else: System.find_executable("pg_ctl")

    with "" <> _ <- path,
         {:ok, version} <- File.read(Path.join(data, "PG_VERSION")),
         {:ok, {said, 0}} <- Cmd.run_group(path, ["--version"], timeout: @ask_ms, env: env()),
         true <- said =~ "PostgreSQL) #{String.trim(version)}." do
      {:ok, path}
    else
      _other -> {:error, "there is no pg_ctl for this cluster"}
    end
  end

  # pg_ctl ends with 3 when no server runs on the folder. Anything else is left alone.
  defp no_server(pg_ctl, root) do
    case pg(pg_ctl, root, ["status"], @ask_ms) do
      {:ok, {_said, 3}} -> :ok
      {:ok, {_said, 0}} -> {:error, "a server runs on its folder and does not answer"}
      other -> {:error, "pg_ctl status said #{inspect(other)}"}
    end
  end

  defp private(dir, uid) do
    _ = File.mkdir(dir)

    with {:ok, %{type: :directory, uid: ^uid}} <- File.lstat(dir),
         :ok <- File.chmod(dir, 0o700),
         {:ok, %{mode: mode}} when (mode &&& 0o077) == 0 <- File.lstat(dir) do
      :ok
    else
      _other -> {:error, "the folder of its socket is not private"}
    end
  end

  # pg_ctl puts the folder and the log into a shell line, so they are named from inside
  # their folder, as bin/ontic does.
  defp pg(pg_ctl, root, args, timeout),
    do: Cmd.run_group(pg_ctl, ["-D", "postgres17" | args], cd: root, env: env(), timeout: timeout)

  defp env,
    do: ChildEnv.cleared([{"HOME", Paths.home()}, {"PATH", System.get_env("PATH", "")}], [])
end
