defmodule Ontic.Bootstrap do
  @moduledoc """
  Outside-Phoenix preflight and identity reconciliation for fresh local
  installs (ontic.deploy.req.bootstrap_preflight).

  Runs before `config/runtime.exs` boots a release, with no dependency on
  Phoenix or an already-started Repo. Acquires an exclusive atomic directory
  lock inside the mode-0700 config directory, reconciles the config directory's
  `instance` file against the database's `instances` self row, and writes
  mode-0600 files atomically without ever rotating existing secrets or minting
  a second identity on crash or mismatch.

  Five states are distinguished explicitly:

    * `:empty` — neither config `instance` nor DB self row exists; creates
      starter config + secrets atomically (reusing any pending journal UUID so
      an interrupted preflight never mints a second identity).
    * `:matched` — config `instance` UUID equals DB self row UUID; idempotent,
      repairs missing secret files without ever rotating existing secrets.
    * `:lost_config` — DB self row exists but config `instance` is missing;
      refuses by default, or rewrites `instance` with the existing DB UUID when
      `recover_config: true`.
    * `:lost_db` — config `instance` exists but DB self row is missing; resumes
      only when `.bootstrap-journal.json` records `pending_migrate` for that
      exact UUID, otherwise refuses.
    * `:identity_mismatch` — config `instance` UUID differs from DB self row
      UUID; always refuses without modifying either side.
  """

  import Bitwise

  alias Ontic.Instances.Config

  @lock_dir_name ".bootstrap.lock.d"
  @lock_stage_prefix ".bootstrap.stage."
  @journal_name ".bootstrap-journal.json"
  @default_orphan_lock_seconds 300
  @default_harnesses [:claude, :codex, :antigravity, :grok]
  @default_domains [:personal]

  @type state ::
          :empty
          | :matched
          | :recovered_config
          | :resumed_pending_migrate

  @type preflight_result :: %{
          state: state(),
          id: String.t(),
          config_dir: Path.t(),
          needs_migrate?: boolean(),
          files_written: [String.t()]
        }

  @doc """
  Runs outside-Phoenix bootstrap preflight against `config_dir`.

  Options:
    * `:config_dir` (required) — path to Ontic's config directory (mode 0700).
    * `:db_self_id` — existing self row UUID string from Postgres, or `nil` when
      absent or before migrations run.
    * `:recover_config` — when `true`, rewrites a missing `instance` file using
      `:db_self_id` (default `false`).
    * `:domains` — non-empty list of `:personal` / `:work` domains for a newly
      initialized starter instance (default `[:personal]`).
    * `:enabled_harnesses` — non-empty list of enabled harnesses for a newly
      initialized starter instance (default `[:claude, :codex, :antigravity, :grok]`).
    * `:pg_port`, `:browser_port`, `:agent_port` — ports `1..65535` (defaults
      `5432`, `4848`, `4849`).
    * `:lock_token` — when `bin/ontic-bootstrap` holds the outer config-dir
      lock across all steps, verifies this token matches the active lock rather
      than taking a second nested lock.
    * `:now` — `%DateTime{}` clock override for tests.
    * `:stale_lock_seconds` — age before an ownerless orphan lock dir (crashed
      before writing `owner.json`) is quarantined (default `300`). A lock held
      by a live PID is never reclaimed regardless of age.
    * `:pid_alive?` — `pid_int -> boolean()` override for lock tests.
  """
  @spec preflight(keyword()) :: {:ok, preflight_result()} | {:error, term()}
  def preflight(opts) when is_list(opts) do
    config_dir = Keyword.fetch!(opts, :config_dir) |> Path.expand()

    with {:ok, validated} <- validate_opts(opts),
         :ok <- ensure_secure_dir(config_dir) do
      with_dir_lock(config_dir, opts, fn ->
        do_preflight(config_dir, validated, opts)
      end)
    end
  end

  @doc """
  Acquires the exclusive config-dir lock for an external multi-step runner
  (such as `bin/ontic-bootstrap`) and returns `{:ok, token}`.
  """
  @spec acquire_external_lock(Path.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def acquire_external_lock(config_dir, opts \\ []) do
    config_dir = Path.expand(config_dir)
    now = Keyword.get(opts, :now, DateTime.utc_now())
    orphan_seconds = Keyword.get(opts, :stale_lock_seconds, @default_orphan_lock_seconds)
    pid_alive? = Keyword.get(opts, :pid_alive?, &os_pid_alive?/1)
    owner_pid = Keyword.get(opts, :owner_pid, String.to_integer(System.pid()))

    with :ok <- ensure_secure_dir(config_dir) do
      acquire_lock(
        Path.join(config_dir, @lock_dir_name),
        owner_pid,
        now,
        orphan_seconds,
        pid_alive?,
        3
      )
    end
  end

  @doc "Releases an external lock previously acquired with `acquire_external_lock/2`."
  @spec release_external_lock(Path.t(), String.t()) :: :ok
  def release_external_lock(config_dir, token) when is_binary(token) do
    release_lock(Path.join(Path.expand(config_dir), @lock_dir_name), token)
  end

  @doc """
  Marks `.bootstrap-journal.json` completed for `id` after migrations and
  `Ontic.Instances.reconcile!/0` succeed.
  """
  @spec mark_migrated(Path.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def mark_migrated(config_dir, id, opts \\ []) when is_binary(id) do
    config_dir = Path.expand(config_dir)
    now = Keyword.get(opts, :now, DateTime.utc_now())

    with {:ok, uuid} <- cast_uuid(id),
         :ok <- ensure_secure_dir(config_dir) do
      with_dir_lock(config_dir, opts, fn ->
        write_journal!(config_dir, uuid, "completed", now)
        :ok
      end)
    end
  end

  @doc "Bang variant of `mark_migrated/3`."
  @spec mark_migrated!(Path.t(), String.t(), keyword()) :: :ok
  def mark_migrated!(config_dir, id, opts \\ []) when is_binary(id) do
    case mark_migrated(config_dir, id, opts) do
      :ok -> :ok
      {:error, reason} -> raise "Ontic.Bootstrap.mark_migrated! failed: #{format_error(reason)}"
    end
  end

  @doc """
  Pure state classifier given the parsed config id (or nil), DB self id (or nil),
  and journal map (or nil).
  """
  @spec classify(String.t() | nil, String.t() | nil, map() | nil) ::
          :empty
          | :matched
          | :lost_config
          | :lost_db
          | :resumed_pending_migrate
          | :identity_mismatch
  def classify(nil, nil, _journal), do: :empty
  def classify(id, id, _journal) when is_binary(id), do: :matched
  def classify(nil, db_id, _journal) when is_binary(db_id), do: :lost_config

  def classify(config_id, nil, %{"id" => config_id, "status" => "pending_migrate"})
      when is_binary(config_id),
      do: :resumed_pending_migrate

  def classify(config_id, nil, _journal) when is_binary(config_id), do: :lost_db

  def classify(config_id, db_id, _journal) when is_binary(config_id) and is_binary(db_id),
    do: :identity_mismatch

  @doc "Plain human error message for operator display (never prints secrets)."
  @spec format_error(term()) :: String.t()
  def format_error(:locked) do
    "Another ontic-bootstrap process holds the config directory lock. Wait for it to finish and retry."
  end

  def format_error(:lock_token_mismatch) do
    "Bootstrap config directory lock is no longer held by this process."
  end

  def format_error({:symlink_config_dir, dir}) do
    "Refusing to bootstrap: #{dir} is a symbolic link, not a real directory."
  end

  def format_error({:not_a_directory, dir, type}) do
    "Refusing to bootstrap: #{dir} is #{type}, not a directory."
  end

  def format_error({:config_dir_error, dir, reason}) do
    "Refusing to bootstrap: cannot prepare config directory #{dir} (#{:file.format_error(reason)}). Fix ownership or permissions before retrying."
  end

  def format_error({:lock_error, lock_dir, reason}) do
    "Refusing to bootstrap: cannot acquire lock #{lock_dir} (#{:file.format_error(reason)})."
  end

  def format_error({:invalid_secret_file, path, type}) do
    "Refusing to bootstrap: #{path} is #{type}, not a regular file. Fix it before retrying."
  end

  def format_error({:secret_read_error, path, reason}) do
    "Refusing to bootstrap: cannot read #{path} (#{:file.format_error(reason)}). Existing secret files are never overwritten on read errors."
  end

  def format_error({:secret_chmod_error, path, reason}) do
    "Refusing to bootstrap: cannot set mode 0600 on #{path} (#{:file.format_error(reason)}). Fix ownership or permissions before retrying."
  end

  def format_error({:invalid_instance_config, path, reason}) do
    "Refusing to bootstrap: #{path} #{reason}. Fix or move the broken file before retrying."
  end

  def format_error({:invalid_db_self_id, value}) do
    "Refusing to bootstrap: database self instance id #{inspect(value)} is not a valid UUID."
  end

  def format_error({:invalid_option, key, reason}) do
    "Refusing to bootstrap: invalid #{key} (#{reason})."
  end

  def format_error({:lost_config, %{db_id: db_id, config_path: path}}) do
    "Refusing to bootstrap: the database already has instance #{db_id}, but #{path} is missing. " <>
      "Re-run with --recover-config to rewrite #{path} using #{db_id} without minting a second identity."
  end

  def format_error({:lost_db, %{config_id: config_id, config_path: path}}) do
    "Refusing to bootstrap: #{path} names instance #{config_id}, but the database has no self instance row " <>
      "and no pending migration journal matches it. Point PGHOST/PGPORT at the original database or restore a backup."
  end

  def format_error({:identity_mismatch, %{config_id: config_id, db_id: db_id, config_path: path}}) do
    "Refusing to bootstrap: identity mismatch between #{path} (#{config_id}) and the database self row (#{db_id}). " <>
      "No files or database rows were changed. Align PGHOST/PGPORT or restore the matching instance file."
  end

  def format_error(reason), do: "Bootstrap failed: #{inspect(reason)}"

  @doc """
  CLI entrypoint invoked by `bin/ontic-bootstrap` before Phoenix starts.
  Never raises unhandled exceptions (which could trigger crash dumps); prints
  key=value lines on success or writes a clear message to stderr and halts.
  """
  @spec cli([String.t() | charlist()]) :: no_return()
  def cli(raw_args) do
    args = Enum.map(raw_args, &to_string/1)

    case dispatch_cli(args) do
      {:ok, lines} ->
        Enum.each(lines, &IO.puts/1)
        System.halt(0)

      {:error, code, message} ->
        IO.puts(:stderr, message)
        System.halt(code)
    end
  rescue
    error ->
      IO.puts(:stderr, "ontic-bootstrap: #{Exception.message(error)}")
      System.halt(1)
  end

  @doc false
  # Pure testable CLI dispatcher returning {:ok, output_lines} | {:error, exit_code, message}.
  @spec dispatch_cli([String.t()]) :: {:ok, [String.t()]} | {:error, pos_integer(), String.t()}
  def dispatch_cli(["lock" | rest]), do: run_cli_lock(rest)
  def dispatch_cli(["unlock" | rest]), do: run_cli_unlock(rest)
  def dispatch_cli(["preflight" | rest]), do: run_cli_preflight(rest)
  def dispatch_cli(["mark-migrated" | rest]), do: run_cli_mark_migrated(rest)

  def dispatch_cli(_) do
    {:error, 2,
     "usage: Ontic.Bootstrap.cli([\"lock\" | \"unlock\" | \"preflight\" | \"mark-migrated\", ...])"}
  end

  defp run_cli_lock(args) do
    {parsed, rest, invalid} =
      OptionParser.parse(args,
        strict: [config_dir: :string, owner_pid: :integer]
      )

    if invalid != [] or rest != [] or not Keyword.has_key?(parsed, :config_dir) do
      {:error, 2, "ontic-bootstrap: invalid lock arguments"}
    else
      opts = maybe_put([], :owner_pid, parsed[:owner_pid])

      case acquire_external_lock(parsed[:config_dir], opts) do
        {:ok, token} -> {:ok, ["token=#{token}"]}
        {:error, reason} -> {:error, 1, format_error(reason)}
      end
    end
  end

  defp run_cli_unlock(args) do
    {parsed, rest, invalid} =
      OptionParser.parse(args,
        strict: [config_dir: :string, token: :string]
      )

    if invalid != [] or rest != [] or not Keyword.has_key?(parsed, :config_dir) or
         not Keyword.has_key?(parsed, :token) do
      {:error, 2, "ontic-bootstrap: invalid unlock arguments"}
    else
      :ok = release_external_lock(parsed[:config_dir], parsed[:token])
      {:ok, []}
    end
  end

  defp run_cli_preflight(args) do
    {parsed, rest, invalid} =
      OptionParser.parse(args,
        strict: [
          config_dir: :string,
          db_self_id: :string,
          recover_config: :boolean,
          lock_token: :string,
          domains: :string,
          harnesses: :string,
          pg_port: :integer,
          browser_port: :integer,
          agent_port: :integer
        ]
      )

    if invalid != [] or rest != [] or not Keyword.has_key?(parsed, :config_dir) do
      {:error, 2, "ontic-bootstrap: invalid preflight arguments: #{inspect(invalid ++ rest)}"}
    else
      with {:ok, domains_opt} <- parse_domains_csv(parsed[:domains]),
           {:ok, harnesses_opt} <- parse_harnesses_csv(parsed[:harnesses]) do
        opts =
          [
            config_dir: parsed[:config_dir],
            db_self_id: blank_to_nil(parsed[:db_self_id]),
            persist_ports: System.get_env("ONTIC_LOCAL_DATABASE") != nil,
            recover_config: Keyword.get(parsed, :recover_config, false)
          ]
          |> maybe_put(:lock_token, blank_to_nil(parsed[:lock_token]))
          |> maybe_put(:domains, domains_opt)
          |> maybe_put(:enabled_harnesses, harnesses_opt)
          |> maybe_put(:pg_port, parsed[:pg_port])
          |> maybe_put(:browser_port, parsed[:browser_port])
          |> maybe_put(:agent_port, parsed[:agent_port])

        case preflight(opts) do
          {:ok, result} ->
            {:ok,
             [
               "state=#{result.state}",
               "id=#{result.id}",
               "needs_migrate=#{result.needs_migrate?}"
             ]}

          {:error, reason} ->
            {:error, 1, format_error(reason)}
        end
      else
        {:error, reason} -> {:error, 2, format_error(reason)}
      end
    end
  end

  defp run_cli_mark_migrated(args) do
    {parsed, rest, invalid} =
      OptionParser.parse(args,
        strict: [config_dir: :string, id: :string, lock_token: :string]
      )

    if invalid != [] or rest != [] or not Keyword.has_key?(parsed, :config_dir) or
         not Keyword.has_key?(parsed, :id) do
      {:error, 2, "ontic-bootstrap: invalid mark-migrated arguments"}
    else
      opts = maybe_put([], :lock_token, blank_to_nil(parsed[:lock_token]))

      case mark_migrated(parsed[:config_dir], parsed[:id], opts) do
        :ok -> {:ok, []}
        {:error, reason} -> {:error, 1, format_error(reason)}
      end
    end
  end

  defp validate_opts(opts) do
    domains = Keyword.get(opts, :domains, @default_domains)
    harnesses = Keyword.get(opts, :enabled_harnesses, @default_harnesses)
    pg_port = Keyword.get(opts, :pg_port, 5432)
    browser_port = Keyword.get(opts, :browser_port, 4848)
    agent_port = Keyword.get(opts, :agent_port, 4849)

    with {:ok, db_self_id} <- normalize_db_self_id(Keyword.get(opts, :db_self_id)),
         :ok <- validate_domains(domains),
         :ok <- validate_harnesses(harnesses),
         :ok <- validate_port(:pg_port, pg_port),
         :ok <- validate_port(:browser_port, browser_port),
         :ok <- validate_port(:agent_port, agent_port) do
      {:ok,
       %{
         db_self_id: db_self_id,
         domains: Enum.uniq(domains),
         enabled_harnesses: Enum.uniq(harnesses),
         pg_port: pg_port,
         browser_port: browser_port,
         agent_port: agent_port,
         recover?: Keyword.get(opts, :recover_config, false),
         now: Keyword.get(opts, :now, DateTime.utc_now())
       }}
    end
  end

  defp validate_domains(domains)
       when is_list(domains) and domains != [] do
    if Enum.all?(domains, &(&1 in [:personal, :work])),
      do: :ok,
      else: {:error, {:invalid_option, :domains, "must only contain :personal or :work"}}
  end

  defp validate_domains(_), do: {:error, {:invalid_option, :domains, "must be a non-empty list"}}

  defp validate_harnesses(harnesses)
       when is_list(harnesses) and harnesses != [] do
    if Enum.all?(harnesses, &(&1 in [:claude, :codex, :antigravity, :grok])),
      do: :ok,
      else: {:error, {:invalid_option, :enabled_harnesses, "contains an unknown harness"}}
  end

  defp validate_harnesses(_),
    do: {:error, {:invalid_option, :enabled_harnesses, "must be a non-empty list"}}

  defp validate_port(_key, port) when is_integer(port) and port >= 1 and port <= 65_535, do: :ok

  defp validate_port(key, port),
    do:
      {:error,
       {:invalid_option, key, "must be an integer between 1 and 65535, got #{inspect(port)}"}}

  defp do_preflight(config_dir, validated, opts) do
    instance_path = Path.join(config_dir, "instance")

    with {:ok, config_id} <- read_config_id(instance_path) do
      journal = read_journal(config_dir)

      case classify(config_id, validated.db_self_id, journal) do
        :empty ->
          id = pending_journal_id(journal) || Ecto.UUID.generate(version: 7)

          with {:ok, written} <- ensure_secret_files(config_dir) do
            write_journal!(config_dir, id, "pending_migrate", validated.now)
            write_instance_file!(instance_path, id, validated)

            {:ok,
             %{
               state: :empty,
               id: id,
               config_dir: config_dir,
               needs_migrate?: true,
               files_written: Enum.uniq(["instance" | written])
             }}
          end

        :matched ->
          with :ok <- enforce_regular_mode_600(instance_path),
               {:ok, written} <- ensure_secret_files(config_dir) do
            if opts[:persist_ports], do: persist_ports(instance_path, validated)
            write_journal!(config_dir, config_id, "completed", validated.now)

            {:ok,
             %{
               state: :matched,
               id: config_id,
               config_dir: config_dir,
               needs_migrate?: false,
               files_written: written
             }}
          end

        :resumed_pending_migrate ->
          with :ok <- enforce_regular_mode_600(instance_path),
               {:ok, written} <- ensure_secret_files(config_dir) do
            if opts[:persist_ports], do: persist_ports(instance_path, validated)

            {:ok,
             %{
               state: :resumed_pending_migrate,
               id: config_id,
               config_dir: config_dir,
               needs_migrate?: true,
               files_written: written
             }}
          end

        :lost_config when validated.recover? ->
          with {:ok, written} <- ensure_secret_files(config_dir) do
            write_instance_file!(instance_path, validated.db_self_id, validated)
            write_journal!(config_dir, validated.db_self_id, "completed", validated.now)

            {:ok,
             %{
               state: :recovered_config,
               id: validated.db_self_id,
               config_dir: config_dir,
               needs_migrate?: false,
               files_written: Enum.uniq(["instance" | written])
             }}
          end

        :lost_config ->
          {:error, {:lost_config, %{db_id: validated.db_self_id, config_path: instance_path}}}

        :lost_db ->
          {:error, {:lost_db, %{config_id: config_id, config_path: instance_path}}}

        :identity_mismatch ->
          {:error,
           {:identity_mismatch,
            %{config_id: config_id, db_id: validated.db_self_id, config_path: instance_path}}}
      end
    end
  end

  defp ensure_secure_dir(dir) do
    case File.lstat(dir) do
      {:ok, %File.Stat{type: :symlink}} ->
        {:error, {:symlink_config_dir, dir}}

      {:ok, %File.Stat{type: :directory}} ->
        case File.chmod(dir, 0o700) do
          :ok -> :ok
          {:error, reason} -> {:error, {:config_dir_error, dir, reason}}
        end

      {:ok, %File.Stat{type: other}} ->
        {:error, {:not_a_directory, dir, other}}

      {:error, :enoent} ->
        parent = Path.dirname(dir)

        with :ok <- if(parent != dir, do: File.mkdir_p(parent), else: :ok) do
          case :file.make_dir(dir) do
            :ok ->
              case File.chmod(dir, 0o700) do
                :ok -> :ok
                {:error, reason} -> {:error, {:config_dir_error, dir, reason}}
              end

            {:error, :eexist} ->
              ensure_secure_dir(dir)

            {:error, reason} ->
              {:error, {:config_dir_error, dir, reason}}
          end
        else
          {:error, reason} -> {:error, {:config_dir_error, dir, reason}}
        end

      {:error, reason} ->
        {:error, {:config_dir_error, dir, reason}}
    end
  end

  defp with_dir_lock(config_dir, opts, fun) do
    lock_dir = Path.join(config_dir, @lock_dir_name)

    case Keyword.get(opts, :lock_token) do
      token when is_binary(token) and token != "" ->
        if lock_held_by_token?(lock_dir, token) do
          fun.()
        else
          {:error, :lock_token_mismatch}
        end

      _ ->
        now = Keyword.get(opts, :now, DateTime.utc_now())
        orphan_seconds = Keyword.get(opts, :stale_lock_seconds, @default_orphan_lock_seconds)
        pid_alive? = Keyword.get(opts, :pid_alive?, &os_pid_alive?/1)
        owner_pid = Keyword.get(opts, :owner_pid, String.to_integer(System.pid()))

        case acquire_lock(lock_dir, owner_pid, now, orphan_seconds, pid_alive?, 3) do
          {:ok, token} ->
            try do
              fun.()
            after
              release_lock(lock_dir, token)
            end

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp acquire_lock(lock_dir, owner_pid, now, orphan_seconds, pid_alive?, tries_left) do
    token = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    stage_dir = Path.join(Path.dirname(lock_dir), "#{@lock_stage_prefix}#{token}")

    payload =
      Jason.encode!(%{
        "pid" => owner_pid,
        "token" => token,
        "started_at" => DateTime.to_iso8601(now)
      })

    # Stage a mode-0700 directory containing owner.<token>.json BEFORE publishing
    # it with rename(2). Because every live lock directory is born non-empty,
    # POSIX rename(stage, lock_dir) atomically fails with :eexist/:enotempty
    # against any live lock and atomically replaces an empty/absent directory.
    case stage_lock_dir(stage_dir, token, payload) do
      :ok ->
        case try_publish_lock(
               stage_dir,
               lock_dir,
               token,
               now,
               orphan_seconds,
               pid_alive?,
               tries_left
             ) do
          {:ok, ^token} ->
            {:ok, token}

          {:error, reason} ->
            _ = File.rm_rf(stage_dir)
            {:error, reason}
        end

      {:error, reason} ->
        _ = File.rm_rf(stage_dir)
        {:error, {:lock_error, lock_dir, reason}}
    end
  end

  defp stage_lock_dir(stage_dir, token, payload) do
    with :ok <- :file.make_dir(stage_dir),
         :ok <- File.chmod(stage_dir, 0o700) do
      write_file_atomic!(Path.join(stage_dir, owner_filename(token)), payload)
      :ok
    end
  end

  defp try_publish_lock(_stage_dir, _lock_dir, _token, _now, _orphan_seconds, _pid_alive?, 0),
    do: {:error, :locked}

  defp try_publish_lock(stage_dir, lock_dir, token, now, orphan_seconds, pid_alive?, tries_left) do
    case File.rename(stage_dir, lock_dir) do
      :ok ->
        {:ok, token}

      {:error, reason} when reason in [:eexist, :enotempty] ->
        case reclaim_if_dead(lock_dir, now, orphan_seconds, pid_alive?) do
          :reclaimed ->
            try_publish_lock(
              stage_dir,
              lock_dir,
              token,
              now,
              orphan_seconds,
              pid_alive?,
              tries_left - 1
            )

          :live ->
            {:error, :locked}
        end

      {:error, reason} ->
        {:error, {:lock_error, lock_dir, reason}}
    end
  end

  # Reclaims a lock directory ONLY by unlinking the specific dead
  # `owner.<dead_token>.json` (or legacy `owner.json`) file it inspected. Never
  # renames or recursively deletes `lock_dir`: if another contender already
  # reclaimed the dead lock and published a new non-empty `lock_dir` with
  # `owner.<live_token>.json`, `File.rm` returns `:enoent` and the live lock
  # remains completely untouched.
  defp reclaim_if_dead(lock_dir, now, orphan_seconds, pid_alive?) do
    case File.ls(lock_dir) do
      {:error, :enoent} ->
        :reclaimed

      {:ok, []} ->
        :reclaimed

      {:ok, entries} ->
        if Enum.all?(entries, &owner_file?/1) do
          reclaim_owner_entries(lock_dir, entries, now, orphan_seconds, pid_alive?)
        else
          :live
        end

      {:error, _} ->
        :live
    end
  end

  defp reclaim_owner_entries(lock_dir, entries, now, orphan_seconds, pid_alive?) do
    inspected =
      Enum.map(entries, fn entry ->
        path = Path.join(lock_dir, entry)

        case File.read(path) do
          {:ok, raw} ->
            case Jason.decode(raw) do
              {:ok, %{"pid" => pid}} when is_integer(pid) ->
                # A live PID's lock is NEVER reclaimed regardless of elapsed time.
                if pid_alive?.(pid), do: :live, else: {:dead, path}

              _ ->
                if expired_mtime?(path, now, orphan_seconds), do: {:dead, path}, else: :live
            end

          {:error, :enoent} ->
            :gone

          {:error, _} ->
            :live
        end
      end)

    if Enum.any?(inspected, &(&1 == :live)) do
      :live
    else
      for {:dead, path} <- inspected do
        _ = File.rm(path)
      end

      :reclaimed
    end
  end

  defp release_lock(lock_dir, token) do
    owner_path = Path.join(lock_dir, owner_filename(token))

    if File.rm(owner_path) == :ok do
      # rmdir(2) atomically fails with :eexist/:enotempty if another contender
      # already published a new live lock in lock_dir.
      _ = :file.del_dir(lock_dir)
    end

    :ok
  end

  defp lock_held_by_token?(lock_dir, token) do
    with {:ok, raw} <- File.read(Path.join(lock_dir, owner_filename(token))),
         {:ok, %{"token" => ^token}} <- Jason.decode(raw) do
      true
    else
      _ -> false
    end
  end

  defp owner_filename(token), do: "owner.#{token}.json"

  defp owner_file?("owner.json"), do: true

  defp owner_file?(name) when is_binary(name) do
    Regex.match?(~r/\Aowner\.[0-9a-f]+\.json\z/, name)
  end

  defp expired_mtime?(path, now, orphan_seconds) do
    case File.stat(path, time: :posix) do
      {:ok, %File.Stat{mtime: mtime}} -> DateTime.to_unix(now) - mtime > orphan_seconds
      {:error, :enoent} -> true
      _ -> false
    end
  end

  defp os_pid_alive?(pid) when is_integer(pid) and pid > 0 do
    case System.cmd("kill", ["-0", Integer.to_string(pid)], stderr_to_stdout: true) do
      {_out, 0} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  defp os_pid_alive?(_), do: false

  defp cast_uuid(id) when is_binary(id) do
    case Ecto.UUID.cast(String.trim(id)) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, {:invalid_option, :id, "not a valid UUID"}}
    end
  end

  defp normalize_db_self_id(nil), do: {:ok, nil}

  defp normalize_db_self_id(id) when is_binary(id) do
    trimmed = String.trim(id)

    cond do
      trimmed == "" ->
        {:ok, nil}

      match?({:ok, _}, Ecto.UUID.cast(trimmed)) ->
        {:ok, uuid} = Ecto.UUID.cast(trimmed)
        {:ok, uuid}

      true ->
        {:error, {:invalid_db_self_id, id}}
    end
  end

  defp normalize_db_self_id(other), do: {:error, {:invalid_db_self_id, other}}

  defp read_config_id(instance_path) do
    case File.lstat(instance_path) do
      {:error, :enoent} ->
        {:ok, nil}

      {:ok, %File.Stat{type: :regular}} ->
        case File.read(instance_path) do
          {:ok, body} ->
            with {:ok, json} <- decode_json(body),
                 {:ok, parsed} <- Config.parse(json, "bootstrap") do
              {:ok, parsed.id}
            else
              {:error, reason} -> {:error, {:invalid_instance_config, instance_path, reason}}
            end

          {:error, reason} ->
            {:error,
             {:invalid_instance_config, instance_path,
              "cannot be read (#{:file.format_error(reason)})"}}
        end

      {:ok, %File.Stat{type: other}} ->
        {:error, {:invalid_instance_config, instance_path, "is #{other}, not a regular file"}}

      {:error, reason} ->
        {:error,
         {:invalid_instance_config, instance_path,
          "cannot be read (#{:file.format_error(reason)})"}}
    end
  end

  defp decode_json(body) do
    case Jason.decode(body) do
      {:ok, map} when is_map(map) -> {:ok, map}
      {:ok, _} -> {:error, "is not a JSON object"}
      {:error, _} -> {:error, "is not valid JSON"}
    end
  end

  defp read_journal(config_dir) do
    path = Path.join(config_dir, @journal_name)

    with {:ok, %File.Stat{type: :regular}} <- File.lstat(path),
         {:ok, body} <- File.read(path),
         {:ok, %{"id" => id, "status" => status} = map} when is_binary(id) and is_binary(status) <-
           Jason.decode(body),
         {:ok, _uuid} <- Ecto.UUID.cast(id) do
      map
    else
      _ -> nil
    end
  end

  defp pending_journal_id(%{"id" => id, "status" => "pending_migrate"}), do: id
  defp pending_journal_id(_), do: nil

  defp write_journal!(config_dir, id, status, now) do
    payload =
      Jason.encode!(
        %{
          "id" => id,
          "status" => status,
          "updated_at" => DateTime.to_iso8601(now)
        },
        pretty: true
      ) <> "\n"

    write_file_atomic!(Path.join(config_dir, @journal_name), payload)
  end

  defp ensure_secret_files(config_dir) do
    with {:ok, s_written} <-
           ensure_one_secret(Path.join(config_dir, "secret_key_base"), "secret_key_base", fn ->
             (:crypto.strong_rand_bytes(64) |> Base.encode64()) <> "\n"
           end),
         {:ok, o_written} <-
           ensure_one_secret(Path.join(config_dir, "ops.key"), "ops.key", fn ->
             (:crypto.strong_rand_bytes(32) |> Base.encode16(case: :lower)) <> "\n"
           end) do
      {:ok, s_written ++ o_written}
    end
  end

  # Never overwrites a secret file on permission/IO errors or when it is a
  # symlink/non-regular file. Only :enoent or a readable empty regular file is
  # populated.
  defp ensure_one_secret(path, label, generator) do
    case File.lstat(path) do
      {:error, :enoent} ->
        write_file_atomic!(path, generator.())
        {:ok, [label]}

      {:ok, %File.Stat{type: :regular}} ->
        case File.read(path) do
          {:ok, body} ->
            if String.trim(body) == "" do
              write_file_atomic!(path, generator.())
              {:ok, [label]}
            else
              with :ok <- enforce_regular_mode_600(path), do: {:ok, []}
            end

          {:error, reason} ->
            {:error, {:secret_read_error, path, reason}}
        end

      {:ok, %File.Stat{type: other}} ->
        {:error, {:invalid_secret_file, path, other}}

      {:error, reason} ->
        {:error, {:secret_read_error, path, reason}}
    end
  end

  defp enforce_regular_mode_600(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} ->
        if (mode &&& 0o777) != 0o600 do
          case File.chmod(path, 0o600) do
            :ok -> :ok
            {:error, reason} -> {:error, {:secret_chmod_error, path, reason}}
          end
        else
          :ok
        end

      {:ok, %File.Stat{type: other}} ->
        {:error, {:invalid_secret_file, path, other}}

      {:error, reason} ->
        {:error, {:secret_read_error, path, reason}}
    end
  end

  defp persist_ports(path, validated) do
    original = path |> File.read!() |> Jason.decode!()

    updated =
      Map.merge(original, %{
        "pg_port" => validated.pg_port,
        "browser_port" => validated.browser_port,
        "agent_port" => validated.agent_port
      })

    if updated != original do
      write_file_atomic!(path, Jason.encode!(updated, pretty: true) <> "\n")
    end
  end

  defp write_instance_file!(instance_path, id, validated) do
    default_focus =
      case validated.domains do
        [:work] -> "work"
        [:personal] -> "personal"
        _ -> "all"
      end

    payload =
      %{
        "id" => id,
        "domains" => Enum.map(validated.domains, &Atom.to_string/1),
        "seed_set" => "starter",
        "enabled_harnesses" => Enum.map(validated.enabled_harnesses, &Atom.to_string/1),
        "tailnet_opt_in" => false,
        "pg_port" => validated.pg_port,
        "browser_port" => validated.browser_port,
        "agent_port" => validated.agent_port,
        "default_domain_focus" => default_focus
      }

    {:ok, _} = Config.parse(payload, "bootstrap")
    write_file_atomic!(instance_path, Jason.encode!(payload, pretty: true) <> "\n")
  end

  # Creates a mode-0600 temp file in the target directory, writes and fsyncs
  # before atomic rename, so no reader ever observes a partial or world-readable file.
  defp write_file_atomic!(dest, content) when is_binary(dest) and is_binary(content) do
    dir = Path.dirname(dest)
    base = Path.basename(dest)
    nonce = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    tmp = Path.join(dir, ".#{base}.tmp.#{nonce}")

    {:ok, fd} = :file.open(tmp, [:write, :exclusive, :raw])

    try do
      File.chmod!(tmp, 0o600)
      :ok = :file.write(fd, content)
      :ok = :file.sync(fd)
      :ok = :file.close(fd)
      File.rename!(tmp, dest)
      :ok
    rescue
      error ->
        _ = :file.close(fd)
        _ = File.rm(tmp)
        reraise error, __STACKTRACE__
    end
  end

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  defp parse_domains_csv(nil), do: {:ok, nil}

  defp parse_domains_csv(csv) when is_binary(csv) do
    parts = csv |> String.split(",", trim: true) |> Enum.map(&String.trim/1)

    if parts == [] do
      {:error, {:invalid_option, :domains, "must not be empty"}}
    else
      Enum.reduce_while(parts, {:ok, []}, fn
        "personal", {:ok, acc} ->
          {:cont, {:ok, [:personal | acc]}}

        "work", {:ok, acc} ->
          {:cont, {:ok, [:work | acc]}}

        other, _ ->
          {:halt, {:error, {:invalid_option, :domains, "unknown domain #{inspect(other)}"}}}
      end)
      |> case do
        {:ok, list} -> {:ok, list |> Enum.reverse() |> Enum.uniq()}
        err -> err
      end
    end
  end

  defp parse_harnesses_csv(nil), do: {:ok, nil}

  defp parse_harnesses_csv(csv) when is_binary(csv) do
    parts = csv |> String.split(",", trim: true) |> Enum.map(&String.trim/1)

    if parts == [] do
      {:error, {:invalid_option, :enabled_harnesses, "must not be empty"}}
    else
      Enum.reduce_while(parts, {:ok, []}, fn
        "claude", {:ok, acc} ->
          {:cont, {:ok, [:claude | acc]}}

        "codex", {:ok, acc} ->
          {:cont, {:ok, [:codex | acc]}}

        "antigravity", {:ok, acc} ->
          {:cont, {:ok, [:antigravity | acc]}}

        "agy", {:ok, acc} ->
          {:cont, {:ok, [:antigravity | acc]}}

        "grok", {:ok, acc} ->
          {:cont, {:ok, [:grok | acc]}}

        other, _ ->
          {:halt,
           {:error, {:invalid_option, :enabled_harnesses, "unknown harness #{inspect(other)}"}}}
      end)
      |> case do
        {:ok, list} -> {:ok, list |> Enum.reverse() |> Enum.uniq()}
        err -> err
      end
    end
  end
end
