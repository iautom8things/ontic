defmodule Ontic.Jobs.Backup do
  @moduledoc """
  The nightly backup (ontic.deploy.req.nightly_backup). Oban's cron runs it at
  03:30 the host local time (config/runtime.exs). It writes
  `pg_dump -Fc ontic_prod` to nightly-<local date>.dump in
  `Ontic.Paths.backups_dir/0`, then deletes nightly dumps beyond the newest 14.
  A successful run also prunes orphan project uploads, command run folders and
  rows that are over (`Ontic.Retention`).

  A SQLite build writes a checked copy of its own database file there instead,
  to nightly-<local date>.db (`Ontic.Repo.Snapshot`), and keeps the newest 7 of
  those. It first renews the counts SQLite plans its queries by. It reads no Postgres option below.

  An update can leave a copy of the database as pre-<sha>.db or pre-<sha>-<id>.db,
  or as a .dump on Postgres, to go back to when a migration fails. The job keeps the
  newest 2 of those. An older .db goes once it is an hour old, so none goes while its
  update may still need it, and an older .dump after 14 days. A SQLite build cannot use
  the dumps an earlier Postgres build left, so there all go after 14 days, the nightly
  ones too.

  When Ontic starts and the newest nightly backup is over 26 hours old, one runs a few
  minutes later (`Ontic.Schedules.catch_up_backup/1`). At most one job waits or runs, so a
  restart adds none and two never write the same file.

  A failed dump deletes nothing and fails the job. The job never touches a link, a
  folder or a file of any other name, such as before-first-facts.db.

  pg_dump connects as ontic_owner. Its password goes through a PGPASSFILE
  that lives only for the dump, never through argv or PGPASSWORD.

  Options, from `config :ontic, Ontic.Jobs.Backup`: `:pg_dump` (the
  command), `:database`, `:username`, `:host`, `:port`, `:dir`,
  `:keep`, `:dump_timeout` (20 minutes by default) and `:password_file`
  (`false` for a cluster that trusts local connections). The job's
  `"date"` arg replaces today's local date.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [fields: [:worker], states: :incomplete, period: :infinity]

  require Logger

  alias Ontic.Ops.Cmd
  alias Ontic.Repo.Snapshot
  alias Ontic.Uploads

  @extension if Application.compile_env(:ontic, :db, :postgres) == :sqlite, do: "db", else: "dump"
  @nightly ~r/\Anightly-\d{4}-\d{2}-\d{2}\.#{@extension}\z/
  @keep if @extension == "db", do: 7, else: 14
  @before_update ~r/\Apre-[0-9a-f]{7,40}(-[A-Za-z0-9]+)*\.db\z/
  @before_update_dump ~r/\Apre-[0-9a-f]{7,40}(-[A-Za-z0-9]+)*\.dump\z/
  if @extension == "db", do: @nightly_dump(~r/\Anightly-\d{4}-\d{2}-\d{2}\.dump\z/)
  @keep_before_update 2
  @hour 3_600
  @two_weeks 14 * 86_400
  @dump_timeout to_timeout(minute: 20)

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    with {:ok, path} <- take("nightly-#{date(args)}") do
      rotate(Path.dirname(path), Keyword.get(Ontic.Env.get(__MODULE__, []), :keep, @keep))
      Ontic.CommandRoutines.Runs.tidy()
      Uploads.prune_orphans()
      clean_rows()
    end
  end

  # A failed job would take the whole backup again.
  defp clean_rows do
    Ontic.Retention.clean()
  rescue
    error ->
      Logger.warning("Rows that are over stay until the next night: #{Exception.message(error)}")
      :ok
  end

  @doc """
  Writes a backup of this database into the backups folder under `name`, in place of an
  older one of that name. The job deletes only its nightly ones.
  """
  @spec take(String.t()) :: {:ok, Path.t()} | {:error, String.t()}
  def take(name) do
    path = path(name)
    File.mkdir_p!(Path.dirname(path))
    save(path, Ontic.Env.get(__MODULE__, []))
  end

  @doc "Where `take/1` writes the backup `name`."
  @spec path(String.t()) :: Path.t()
  def path(name) do
    dir = Keyword.get_lazy(Ontic.Env.get(__MODULE__, []), :dir, &Ontic.Paths.backups_dir/0)
    Path.join(dir, "#{name}.#{@extension}")
  end

  @doc "Reads all of the backup at `path`, so a broken one is known before it is needed."
  @spec check(Path.t()) :: :ok | {:error, String.t()}
  if @extension == "db" do
    def check(path), do: Snapshot.check(path)
  else
    def check(path) do
      opts = Ontic.Env.get(__MODULE__, [])

      pg_restore =
        opts |> Keyword.get(:pg_dump, "pg_dump") |> String.replace_suffix("dump", "restore")

      timeout = Keyword.get(opts, :dump_timeout, @dump_timeout)

      case Cmd.run_leaf(pg_restore, ["-f", "/dev/null", path],
             timeout: timeout,
             stderr_to_stdout: true
           ) do
        {:ok, {_output, 0}} ->
          :ok

        {:ok, {output, _status}} ->
          {:error, "pg_restore cannot read #{path}: #{String.trim(output)}"}

        {:error, reason} ->
          {:error, "pg_restore did not finish: #{reason}"}
      end
    end
  end

  @doc "Whether a file name in the backups folder is one this job wrote on this build."
  @spec nightly?(String.t()) :: boolean()
  def nightly?(name), do: Regex.match?(@nightly, name)

  @doc "The size of the backups folder, its newest nightly backup and how many `keep` leaves of those."
  @spec kept() :: %{
          backups: non_neg_integer(),
          newest_backup: DateTime.t() | nil,
          nights: non_neg_integer(),
          keep: pos_integer()
        }
  def kept do
    opts = Ontic.Env.get(__MODULE__, [])
    dir = Keyword.get_lazy(opts, :dir, &Ontic.Paths.backups_dir/0)
    files = with {:ok, files} <- Ontic.Ops.Disk.files(dir), do: files, else: (_none -> [])
    nights = for {path, stat} <- files, nightly?(Path.basename(path)), do: stat.mtime

    %{
      backups: files |> Enum.map(fn {_path, stat} -> stat.size end) |> Enum.sum(),
      newest_backup: if(nights != [], do: nights |> Enum.max() |> DateTime.from_unix!()),
      nights: length(nights),
      keep: Keyword.get(opts, :keep, @keep)
    }
  end

  defp save(path, opts) do
    case Application.fetch_env!(:ontic, :db) do
      :postgres -> dump(path, opts)
      :sqlite -> snapshot(path)
    end
  end

  # The copy matters more, so a busy writer only leaves the counts for tomorrow.
  defp snapshot(path) do
    with {:error, error} <- Ontic.Repo.Pool.count_for_planner(Ontic.Repo),
         do: Logger.warning("SQLite's planner kept its old counts: #{Exception.message(error)}")

    with :ok <- Snapshot.take(Ontic.Repo.config()[:database], path), do: {:ok, path}
  end

  defp date(%{"date" => date}), do: Date.from_iso8601!(date)
  defp date(_args), do: :calendar.local_time() |> elem(0) |> Date.from_erl!()

  defp dump(path, opts) do
    partial = path <> ".partial"

    # Private from the start, since pg_dump writes into the file as it is.
    File.rm(partial)
    :ok = Snapshot.create(partial)

    with_password_file(opts, fn pgpass ->
      args =
        ["-Fc", "--no-password", "-f", partial] ++
          connection_args(opts) ++ ["-d", Keyword.get(opts, :database, "ontic_prod")]

      case run_dump(args, pgpass, opts) do
        {:ok, {_output, 0}} ->
          File.rename!(partial, path)
          {:ok, path}

        {:ok, {output, status}} ->
          File.rm(partial)
          {:error, "pg_dump exited #{status}: #{String.trim(output)}"}

        {:error, reason} ->
          File.rm(partial)
          {:error, "pg_dump did not finish: #{reason}"}
      end
    end)
  end

  defp run_dump(args, pgpass, opts) do
    pg_dump = Keyword.get(opts, :pg_dump, "pg_dump")
    timeout = Keyword.get(opts, :dump_timeout, @dump_timeout)

    # The shell changes only this process's environment, then exec keeps the
    # same OS pid for pg_dump so the leaf runner can kill it on timeout.
    script =
      ~S(unset PGPASSWORD; if [ -n "$1" ]; then export PGPASSFILE="$1"; fi; shift; exec "$@")

    command = ["env" | connection_env(opts)] ++ [pg_dump | args]

    Cmd.run_leaf("/bin/sh", ["-c", script, "pg_dump", pgpass | command],
      timeout: timeout,
      stderr_to_stdout: true
    )
  end

  # The OS user the server must run as, or pg_dump gives it no password, and how many
  # seconds a connection may take. pg_dump has no option for either.
  defp connection_env(opts) do
    for {name, key} <- [{"PGREQUIREPEER", :require_peer}, {"PGCONNECT_TIMEOUT", :connect_timeout}],
        value = opts[key],
        do: "#{name}=#{value}"
  end

  defp connection_args(opts) do
    [
      {"-U", Keyword.get(opts, :username, "ontic_owner")},
      {"-h", Keyword.get(opts, :host, "localhost")},
      {"-p", Keyword.get(opts, :port)}
    ]
    |> Enum.flat_map(fn
      {_flag, nil} -> []
      {flag, value} -> [flag, to_string(value)]
    end)
  end

  # pg_dump reads ontic_owner's password from a PGPASSFILE (mode 600) that is
  # removed once the dump ends.
  defp with_password_file(opts, fun) do
    case Keyword.get_lazy(opts, :password_file, fn ->
           Path.join(Ontic.Paths.config_dir(), "ontic_owner.password")
         end) do
      false ->
        fun.("")

      file ->
        password =
          file
          |> File.read!()
          |> String.trim()
          |> String.replace("\\", "\\\\")
          |> String.replace(":", "\\:")

        dir =
          Keyword.get_lazy(opts, :runtime_dir, fn ->
            Path.join(Ontic.Paths.state_dir(), "local/tmp")
          end)

        File.mkdir_p!(dir)
        private = Path.join(dir, ".pgpass-#{Ecto.UUID.generate()}")
        pgpass = Path.join(private, "pgpass")
        File.mkdir!(private)

        try do
          File.chmod!(private, 0o700)
          File.write!(pgpass, "", [:exclusive])
          File.chmod!(pgpass, 0o600)
          File.write!(pgpass, "*:*:*:*:#{password}\n")
          fun.(pgpass)
        after
          File.rm(pgpass)
          File.rmdir(private)
        end
    end
  end

  defp rotate(dir, keep) do
    files =
      for name <- File.ls!(dir),
          {:ok, %{type: :regular} = stat} <- [File.lstat(Path.join(dir, name), time: :posix)],
          do: {name, stat}

    nightly =
      files
      |> Enum.filter(fn {name, _stat} -> nightly?(name) end)
      |> Enum.sort_by(fn {name, _stat} -> name end, :desc)
      |> Enum.drop(keep)

    before_update = older(files, @before_update, @keep_before_update, @hour)

    for {name, stat} <- nightly ++ before_update ++ dumps(files) do
      File.rm!(Path.join(dir, name))
      Logger.info("Deleted the old backup #{name}, #{stat.size} bytes")
    end
  end

  if @extension == "db" do
    defp dumps(files),
      do: Enum.flat_map([@nightly_dump, @before_update_dump], &older(files, &1, 0, @two_weeks))
  else
    defp dumps(files), do: older(files, @before_update_dump, @keep_before_update, @two_weeks)
  end

  # The files of a name past the newest `keep` that are older than `seconds`.
  defp older(files, name, keep, seconds) do
    since = System.os_time(:second) - seconds

    files
    |> Enum.filter(fn {file, _stat} -> file =~ name end)
    |> Enum.sort_by(fn {_file, stat} -> stat.mtime end, :desc)
    |> Enum.drop(keep)
    |> Enum.filter(fn {_file, stat} -> stat.mtime < since end)
  end
end
