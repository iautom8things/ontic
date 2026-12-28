"""The databases of the local CLI: Postgres and SQLite. Never configure the host cluster."""
import json
import os
import pwd
import re
import secrets
import shutil
import stat
import subprocess as sp
import sys
import tempfile
from functools import cached_property
from pathlib import Path


def postgres_env(release):
    search = os.environ.get("PATH") or os.defpath
    if release:
        tools = Path(release) / "postgres/bin"
        if tools.is_dir():
            search = str(tools) + os.pathsep + search
    return dict(os.environ, PATH=search)


class Error(Exception):
    pass


def require(condition, hint):
    if not condition:
        raise Error(hint)


def inherited(home, folder):
    """Whether folder is in the login home while Ontic was called with a home elsewhere."""
    try:
        login = Path(pwd.getpwuid(os.getuid()).pw_dir).resolve()
    except KeyError:
        return False
    home, folder = Path(home).resolve(), folder.resolve()
    # A container user can have / as its home, which holds every folder.
    return (login != login.parent and home != login and folder.is_relative_to(login)
            and not folder.is_relative_to(home))


def roots(home, isolated=False):
    def base(name, default):
        value = Path(os.getenv(name, ""))
        if sys.platform == "linux" and not isolated and value.is_absolute():
            require(not inherited(home, value),
                    f"HOME is {home}, but {name} is {value} in your login home. Unset {name} or set HOME back")
            return value
        return home / default

    return (base("XDG_CONFIG_HOME", ".config") / "ontic",
            base("XDG_STATE_HOME", ".local/state") / "ontic",
            base("XDG_DATA_HOME", ".local/share") / "ontic")


def unit_file(home, config):
    if sys.platform == "darwin":
        return home / "Library/LaunchAgents/io.ontic.server.plist"
    return config.parent / "systemd/user/ontic.service"


def installation_paths(home, isolated=False):
    config, state, data = roots(home, isolated)
    releases = (data if sys.platform == "linux" else state) / "local/releases"
    paths = dict(config=config, state=state, data=data, releases=releases, unit=unit_file(home, config))
    return {name: str(path.resolve()) for name, path in paths.items()}


def owned(directory):
    info = directory.lstat()
    require(stat.S_ISDIR(info.st_mode) and info.st_uid == os.getuid(),
            "Check private directory ownership")
    return info


def private(directory):
    directory.mkdir(parents=True, exist_ok=True, mode=0o700)
    info = owned(directory)
    fd = os.open(directory, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        require(os.path.samestat(info, os.fstat(fd)), "Private directory changed")
        os.fchmod(fd, 0o700)
    finally:
        os.close(fd)
    return directory


def socket_path(project, port):
    runtime = os.getenv("XDG_RUNTIME_DIR") if sys.platform == "linux" else None
    if sys.platform == "darwin":
        try:
            runtime = run("getconf", "DARWIN_USER_TEMP_DIR")
        except (OSError, sp.SubprocessError):
            runtime = None
    for base in (runtime, "/tmp"):
        if not base or not Path(base).is_absolute() or any(c in base for c in ",\\\n\r"):
            continue
        if base != "/tmp":
            try:
                if owned(Path(base)).st_mode & 0o022:
                    continue
            except (Error, OSError):
                continue
        directory = Path(base) / ("ontic-" + project)
        if len(os.fsencode(directory / (".s.PGSQL." + port))) < 104:
            return str(directory)
    raise Error("No suitable private Postgres socket path")


def write(file, content):
    file.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=file.parent, delete=False) as tmp:
        tmp.write(content if isinstance(content, bytes) else content.encode())
        tmp.flush()
        os.fsync(tmp.fileno())
    os.replace(tmp.name, file)


def save(file, value):
    write(file, json.dumps(value) + "\n")


def read(file):
    return json.loads(file.read_bytes())


def run(*args, env=None, sql="", timeout=120, cwd=None, stderr=sp.DEVNULL):
    # Child diagnostics can include credentials or arbitrary server text.
    return sp.run(args, env=env, text=True, input=sql, check=True, timeout=timeout,
                  cwd=cwd, stdout=sp.PIPE, stderr=stderr).stdout.strip()


def local_env(home, settings, config, state, data):
    env = dict(os.environ, HOME=str(home), ONTIC_LOCAL_DATABASE=settings["database"],
               BROWSER_PORT=str(settings["browser"]), AGENT_PORT=str(settings["agent"]),
               RELEASE_TMP=str(state / "local/tmp"), ERL_CRASH_DUMP_BYTES="0")
    env.setdefault("SHELL", "/bin/sh")  # erlexec requires it, even under a service manager
    if sys.platform == "linux":
        env.update(XDG_CONFIG_HOME=str(config.parent), XDG_STATE_HOME=str(state.parent),
                   XDG_DATA_HOME=str(data.parent))
    require(re.fullmatch(r"[a-f0-9]{24}", settings["project"]), "Invalid local installation ID")
    require(re.fullmatch(r"ontic_local(_[a-f0-9]{16})?", settings["database"]), "Invalid database")
    private(state / "local/tmp")
    return env


def open_database(home, settings, *, isolated=False, **opts):
    # The settings name the folders they were made for. Others belong to another installation.
    require(isolated or settings.get("roots") in (None, installation_paths(home)),
            "These settings belong to other folders. Restore the original home and XDG settings")
    opts["isolated"] = isolated
    return (SQLite if settings["mode"] == "sqlite" else Database)(home, settings, **opts)


def release_eval(release, expression, *arguments, env=None):
    """Run a release's own code before its settings exist, which bin/ontic eval needs."""
    release = Path(release)
    erl, = release.glob("erts-*/bin/erl")
    boot, = release.glob("releases/*/start_clean.boot")
    return run(erl, "-noshell", "-boot", boot.with_suffix(""), "-boot_var", "RELEASE_LIB",
               release / "lib", "-pa", *release.glob("lib/*/ebin"), "-eval",
               f"application:ensure_all_started(elixir), {expression}, halt().", "-extra", *arguments,
               env=dict(env or os.environ, ERL_CRASH_DUMP_BYTES="0"))


def rows(release, file, query):
    """What a SQLite file holds, as psql -At prints it. Python's own SQLite can be too old for the schema."""
    return release_eval(release, "'Elixir.Ontic.Repo.Snapshot':print(init:get_plain_arguments())", file, query)


def self_id(release, file):
    if not Path(file).exists() or rows(
            release, file, "SELECT count(*) FROM sqlite_master WHERE name = 'instances'") == "0":
        return ""
    return rows(release, file, "SELECT id FROM instances WHERE self")


class SQLite:
    """One file per database. The app always opens ontic.db, a link to the one install.json names."""
    mode = "sqlite"

    def __init__(self, home, settings, *, isolated=False, cluster=None):
        self.settings = settings
        self.config, self.state, data = roots(home, isolated)
        self.root = self.state / "local"
        self.name = settings["database"]
        self.project = settings["project"]
        self.file = (cluster or self.root) / (self.name + ".db")
        self.link = self.state / "ontic.db"
        self.env = local_env(home, settings, self.config, self.state, data)

    def sql(self, query):
        return rows(self.settings["release"], self.file, query)

    def provisioned(self):
        return self.file.exists() or (self.config / ".bootstrap-journal.json").exists()

    def start(self, *, restoring=False):
        require(self.link.is_symlink() or not self.link.exists(),
                f"Another database is at {self.link}. Move it away first")
        link = self.state / ".ontic.db.link"
        link.unlink(missing_ok=True)
        link.symlink_to(self.file)
        os.replace(link, self.link)

    def stop(self, erase=False):
        pass

    def discard_clone(self):
        require(re.fullmatch(r"ontic_local_[a-f0-9]{16}", self.name), "Invalid staging database")
        for suffix in ("", "-wal", "-shm", "-journal"):
            Path(str(self.file) + suffix).unlink(missing_ok=True)

    def check(self):
        self.schema()

    def dump(self, file):
        # SQLite makes the copy, so it holds the writes that sit beside the file too.
        if file == os.devnull:
            with tempfile.TemporaryDirectory(dir=self.root / "tmp") as tmp:
                return self.dump(Path(tmp) / "copy.db")
        run(Path(self.settings["release"]) / "bin/ontic", "eval",
            'Ontic.Release.snapshot(System.fetch_env!("ONTIC_COPY"))',
            env=dict(self.env, ONTIC_COPY=str(file)), timeout=1800)

    def restore(self, file):
        shutil.copyfile(file, self.file)
        self.file.chmod(0o600)

    def schema(self):
        if not self.file.exists():
            return 0
        try:
            return int(self.sql("SELECT coalesce(max(version), 0) FROM schema_migrations"))
        except sp.CalledProcessError:
            # A first migration that was cut short.
            require(self.sql("SELECT count(*) FROM sqlite_master WHERE name = 'schema_migrations'") == "0",
                    f"Cannot read {self.file}")
            return 0


IMPORT = """
host = System.fetch_env!("ONTIC_SOURCE_HOST")
owner = "ONTIC_SOURCE_PASSWORD_FILE" |> System.fetch_env!() |> File.read!() |> String.trim()
Ontic.Release.import_postgres([
  {if(String.starts_with?(host, "/"), do: :socket_dir, else: :hostname), host},
  port: String.to_integer(System.fetch_env!("ONTIC_SOURCE_PORT")),
  database: System.fetch_env!("ONTIC_SOURCE_DATABASE"),
  username: "ontic_owner",
  password: owner
])
"""


def import_postgres(source, target, log):
    """Fill target's new file from the running Postgres source, with the release that will use it."""
    env = dict(target.env, ONTIC_SOURCE_HOST=source.host, ONTIC_SOURCE_PORT=source.port,
               ONTIC_SOURCE_DATABASE=source.name,
               ONTIC_SOURCE_PASSWORD_FILE=str(source.password_file(OWNER)))
    try:
        # The import refuses a name that is taken, so the link comes after it.
        run(Path(target.settings["release"]) / "bin/ontic", "eval", IMPORT, env=env, timeout=3600, stderr=log)
    except sp.CalledProcessError:
        raise Error("Could not import the Postgres database, which is unchanged. Check stage.log")
    os.replace(target.link, target.file)
    tables = source.sql("SELECT tablename FROM pg_tables WHERE schemaname = 'public' "
                        "AND tablename NOT IN ('oban_peers', 'schema_migrations')").split()
    count = " UNION ALL ".join(f"SELECT '{name}', count(*) FROM \"{name}\"" for name in tables)
    require(sorted(source.sql(count).split()) == sorted(target.sql(count).split()),
            "The SQLite file does not hold the rows Postgres has. Postgres is unchanged")


OWNER, APP = "ontic_owner", "ontic_app"
DEFAULTS = """
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO ontic_app;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT USAGE, SELECT, UPDATE ON SEQUENCES TO ontic_app;
"""


class Database:
    def __init__(self, home, settings, *, isolated=False, cluster=None):
        self.settings = settings
        self.config, state, data = roots(home, isolated)
        self.root = state / "local"
        self.data = (cluster or self.root) / "postgres17"
        self.admin = self.root / "admin.password"
        self.mode = settings["mode"]
        self.name = settings["database"]
        self.port = str(settings["port"])
        self.project = settings["project"]
        env = local_env(home, settings, self.config, state, data)
        self.host = settings["host"]
        if self.mode == "managed":
            # Keep the socket short even with a deep home path.
            self.host = socket_path(self.project, self.port)
        self.env = dict(env, PATH=postgres_env(settings.get("release"))["PATH"], PGHOST=self.host,
                        PGPORT=self.port, PGCONNECT_TIMEOUT="5")
        self.env.pop("PGPASSWORD", None)
        if self.host.startswith("/"):
            self.env["PGREQUIREPEER"] = pwd.getpwuid(os.getuid()).pw_name

    def password_file(self, role):
        return self.admin if role == "postgres" else self.config / (role + ".password")

    def client(self, role, *args, **opts):
        if self.mode == "managed":
            info = owned(Path(self.host))
            require(info.st_mode & 0o077 == 0 and self.running(),
                    "Start the private managed cluster first")
        file = self.password_file(role)
        require(file.is_file() and not file.is_symlink() and file.stat().st_mode & 0o077 == 0,
                "Provide private mode-0600 Postgres password files")
        password = file.read_text().strip()
        require(password and "\n" not in password and "\r" not in password, "Invalid password file")
        escaped = password.replace("\\", "\\\\").replace(":", "\\:")
        with tempfile.NamedTemporaryFile(dir=self.root / "tmp", mode="w") as pgpass:
            pgpass.write(f"*:*:*:{role}:{escaped}\n")
            pgpass.flush()
            return run(*args, env=dict(self.env, PGPASSFILE=pgpass.name), **opts)

    def sql(self, query, role=OWNER, database=None):
        return self.client(role, "psql", "-XAtqw", "-v", "ON_ERROR_STOP=1", "-U", role,
                           "-d", database or self.name, sql=query)

    def compose(self, *args):
        # Compose parses the secrets section even when only removing resources.
        admin = os.devnull if args[0] in ("down", "stop") and not self.admin.exists() else self.admin
        env = dict(self.env, ONTIC_ADMIN_FILE=str(admin), ONTIC_DB_PORT=self.port)
        run("docker", "compose", "-p", "ontic" + self.project, "-f",
            Path(__file__).resolve().parent.parent / "docker-compose.db.yml", *args, env=env)

    def managed(self):
        require("PostgreSQL) 17." in run("pg_ctl", "--version", env=self.env), "Install PostgreSQL 17 on PATH")
        private(Path(self.host))
        if not self.data.exists():
            require(not (self.root / "initialized").exists(), "Database missing. Restore a verified backup")
            run("initdb", "-D", self.data, "-U", "postgres", "--pwfile", self.admin,
                "--auth-local=scram-sha-256", "--auth-host=reject", "-E", "UTF8", env=self.env)
        if not self.running():
            # The runtime directory can change at login. Keep the current
            # socket location separate from the cluster initialization.
            conf = self.data / "postgresql.conf"
            include = "include = 'ontic.conf'"
            if include not in conf.read_text().splitlines():
                with conf.open("a") as stream:
                    stream.write("\n" + include + "\n")
            host = self.host.replace("'", "''")
            write(self.data / "ontic.conf",
                  f"listen_addresses = ''\nunix_socket_directories = '{host}'\nport = {self.port}\n")
            self.control("-l", "postgres.log", "-w", "start")

    def control(self, *args):
        # pg_ctl builds a shell command. Never interpolate the user's path.
        return run("pg_ctl", "-D", self.data.name, *args, cwd=self.data.parent, env=self.env)

    def running(self):
        if not self.data.exists():
            return False
        owned(self.data)
        try:
            self.control("status")
            return True
        except sp.CalledProcessError as exc:
            if exc.returncode == 3:
                return False
            raise

    def provisioned(self):
        if self.mode == "compose":
            return self.admin.is_file() or (self.root / "initialized").exists()
        return self.mode == "managed" and (self.data / "PG_VERSION").is_file()

    def start(self, *, restoring=False):
        if self.mode == "external":
            return
        if not self.admin.exists():
            require(not self.data.exists(), "Restore the private database credentials")
            write(self.admin, secrets.token_hex(32))
        if self.mode == "managed":
            self.managed()
        else:
            self.compose("up", "-d", "--wait", "db")
        if (self.root / "initialized").exists():
            return
        for role in (OWNER, APP):
            if self.sql(f"SELECT 1 FROM pg_roles WHERE rolname='{role}'", "postgres", "postgres"):
                continue
            password = secrets.token_hex(32)
            write(self.password_file(role), password)
            self.sql(f"CREATE ROLE {role} LOGIN PASSWORD '{password}'", "postgres", "postgres")
        if not self.sql(f"SELECT 1 FROM pg_database WHERE datname='{self.name}'", "postgres", "postgres"):
            self.create()
        # pg_restore applies the dump's default ACLs after its table grants.
        # Applying defaults first would give the app UPDATE on the ledger.
        if not restoring:
            self.sql("CREATE EXTENSION IF NOT EXISTS pg_trgm;" + DEFAULTS)
        write(self.root / "initialized", "17")

    def create(self):
        role = OWNER if self.mode == "external" else "postgres"
        self.sql(f"CREATE DATABASE {self.name} OWNER ontic_owner TEMPLATE template0;", role, "postgres")
        self.sql(f"REVOKE ALL ON DATABASE {self.name} FROM PUBLIC; "
                 f"GRANT CONNECT, TEMPORARY ON DATABASE {self.name} TO ontic_app;")

    def discard_clone(self):
        require(re.fullmatch(r"ontic_local_[a-f0-9]{16}", self.name), "Invalid staging database")
        role = OWNER if self.mode == "external" else "postgres"
        self.sql(f"DROP DATABASE {self.name}", role, "postgres")

    def stop(self, erase=False):
        if self.mode == "compose" and (erase or self.admin.is_file()):
            self.compose(*(["down", "-v"] if erase else ["stop", "db"]))
        if self.mode == "managed":
            install = self.root / "install.json"
            require(not install.exists() or read(install)["project"] == self.project,
                    f"The database in {self.data} belongs to another installation. It was not stopped")
            if self.running():
                self.control("-m", "fast", "-w", "stop")
            try:
                owned(Path(self.host))
            except FileNotFoundError:
                return
            require(not self.running(), "Managed cluster is still running")
            shutil.rmtree(self.host)

    @cached_property
    def audited_tables(self):
        # Read the compiled declarations before runtime config needs an instance.
        names = json.loads(release_eval(
            self.settings["release"],
            "io:put_chars('Elixir.Jason':'encode!'('Elixir.Ontic.Ledger.Schema':audited_tables()))", env=self.env))
        require(isinstance(names, list) and names and
                all(re.fullmatch("[a-z_][a-z_0-9]*", name) for name in names),
                "Check the release's audited tables")
        return ", ".join(f"'{name}'" for name in names)

    def check(self):
        require(self.sql("""
        SELECT current_user = 'ontic_owner' AND current_setting('server_version_num')::int / 10000 = 17
        AND pg_get_userbyid(datdba) = current_user AND has_schema_privilege('public','CREATE')
        AND EXISTS (SELECT FROM pg_extension WHERE extname='pg_trgm')
        FROM pg_database WHERE datname=current_database();
        """) == "t", "Use PostgreSQL 17 with pg_trgm and ontic_owner as database owner")
        require(self.sql("""
        SELECT current_user = 'ontic_app' AND NOT (rolsuper OR rolcreatedb OR rolcreaterole
        OR rolreplication OR rolbypassrls OR has_schema_privilege('public','CREATE')
        OR has_database_privilege(current_database(),'CREATE'))
        AND NOT EXISTS (SELECT FROM pg_auth_members WHERE member=pg_roles.oid)
        AND has_schema_privilege('public','USAGE') FROM pg_roles WHERE rolname=current_user;
        """, APP) == "t", "Remove elevated permissions and memberships from ontic_app")
        require(self.sql("""
        BEGIN;
        CREATE TABLE public.ontic_permission_probe (id bigserial);
        SELECT has_table_privilege('ontic_app','ontic_permission_probe','SELECT')
           AND has_table_privilege('ontic_app','ontic_permission_probe','INSERT')
           AND has_table_privilege('ontic_app','ontic_permission_probe','UPDATE')
           AND has_table_privilege('ontic_app','ontic_permission_probe','DELETE')
           AND has_sequence_privilege('ontic_app','ontic_permission_probe_id_seq','USAGE')
           AND NOT has_table_privilege('ontic_app','ontic_permission_probe','TRUNCATE');
        ROLLBACK;
        """) == "t", "Check ontic_owner default grants to ontic_app")
        require(self.sql(f"""
        SELECT NOT EXISTS (
          SELECT FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
          WHERE n.nspname='public' AND c.relkind IN ('r','p')
          AND (pg_get_userbyid(c.relowner) <> 'ontic_owner'
               OR has_table_privilege('ontic_app', c.oid, 'TRUNCATE')
               OR ((c.relname IN ({self.audited_tables})
                    OR EXISTS (SELECT FROM pg_trigger t WHERE t.tgrelid=c.oid
                               AND t.tgname IN ('ontic_require_change','ontic_change_rows')))
                   AND has_table_privilege('ontic_app', c.oid, 'DELETE'))
               OR ((c.relname IN ('changes','change_rows')
                    OR EXISTS (SELECT FROM pg_trigger t WHERE t.tgrelid=c.oid
                               AND t.tgname='ontic_append_only'))
                   AND has_table_privilege('ontic_app', c.oid, 'UPDATE,DELETE'))));
        """) == "t", "Check table ownership and ledger revokes")
        self.dump(os.devnull, "--schema-only")

    def dump(self, file, *extra):
        # Linux rejects fsync on /dev/null. Real backup files must still sync.
        if file == os.devnull:
            extra = (*extra, "--no-sync")
        self.client(OWNER, "pg_dump", "-Fc", "-w", "-U", OWNER, "-d", self.name, "-f", file,
            *extra, timeout=1800)

    def restore(self, file):
        self.client(OWNER, "pg_restore", "-w", "--exit-on-error", "--no-owner", "-U", OWNER,
            "-d", self.name, file, timeout=1800)

    def schema(self):
        if self.sql("SELECT to_regclass('public.schema_migrations') IS NULL") == "t":
            return 0
        return int(self.sql("SELECT coalesce(max(version),0) FROM schema_migrations"))
