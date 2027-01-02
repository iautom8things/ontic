defmodule Ontic.Paths do
  @moduledoc """
  Every host root Ontic reads or writes. No other module builds a path from
  the home directory: the gate reads a leading tilde in an agent's command
  through `expand_home/2`, and `home/0` is the OS user's home for a session
  whose env names none.

  The roots come from `config :ontic, Ontic.Paths`:

    * `:lib` - releases and the `current` link
    * `:state` - the archive, uploads, project workdirs and backups
    * `:config` - keys and passwords (mode 600)
    * `:logs` - log files
    * `:downloads` - where the owner's Mac puts AirDropped files, read only
      (default `~/Downloads`): the archive import lists its .jsonl files
    * `:vault` - the configured notes vault, read only:
      /files serves artifact paths inside it

  A value of `~`, or one that starts with `~/`, resolves against the OS user's
  home when it is read, so the release follows the home it runs under. Every
  root comes back absolute with `..` collapsed, and an empty value raises
  like a missing one. Linux uses XDG roots. Darwin keeps them in
  ~/.local/lib/ontic, ~/.local/state/ontic, ~/.config/ontic and
  ~/Library/Logs/ontic (config/prod.exs). Dev keeps them in the checkout's
  tmp/dev, and test in one tmp dir per run named with the OS pid.

  Each project has its own archive, uploads, workdir and shared folder.
  The shared folder is under the workdir. Nothing in Ontic deletes under a shared folder.
  """

  @configured [:lib, :state, :config, :logs]
  @slug ~r/\A[a-z0-9][a-z0-9_-]*\z/
  @worker_ref ~r/\A[A-Za-z0-9][A-Za-z0-9._-]*\z/

  @type roots :: %{
          releases: Path.t(),
          current: Path.t(),
          state: Path.t(),
          archive: Path.t(),
          uploads: Path.t(),
          projects: Path.t(),
          backups: Path.t(),
          config: Path.t(),
          logs: Path.t(),
          cache: Path.t(),
          downloads: Path.t(),
          vault: Path.t()
        }

  @doc """
  Every root, from the application config.
  """
  @spec roots() :: roots()
  def roots, do: roots(Keyword.merge(Ontic.Env.fetch!(__MODULE__), Ontic.Identity.file_roots()))

  @doc """
  Every root for a Paths config. `opts[:home]` replaces the OS user's home
  for values that start with `~/`.
  """
  @spec roots(keyword(), keyword()) :: roots()
  def roots(config, opts \\ []) do
    [lib, state, config_root, logs] = Enum.map(@configured, &configured!(config, &1, opts))

    read_only = [
      downloads: "~/Downloads",
      vault: Path.join("~/Documents", Ontic.Compat.HostDefaults.vault_folder())
    ]

    [downloads, vault] =
      for {key, default} <- read_only,
          do: configured!(Keyword.put_new(config, key, default), key, opts)

    %{
      releases: Path.join(lib, "releases"),
      current: Path.join(lib, "current"),
      state: state,
      archive: Path.join(state, "archive"),
      uploads: Path.join(state, "uploads"),
      projects: Path.join(state, "projects"),
      backups: Path.join(state, "backups"),
      config: config_root,
      logs: logs,
      cache:
        configured!(Keyword.put_new(config, :cache, Path.join(state, "cache")), :cache, opts),
      downloads: downloads,
      vault: vault
    }
  end

  @doc "Linux release paths. Relative and empty XDG values use the home fallback."
  def linux(home, env) do
    root = fn key, fallback ->
      base =
        case env[key] do
          "/" <> _ = absolute -> absolute
          _ -> Path.join(home, fallback)
        end

      Path.expand("ontic", base)
    end

    state = root.("XDG_STATE_HOME", ".local/state")

    [
      lib: root.("XDG_DATA_HOME", ".local/share"),
      state: state,
      config: root.("XDG_CONFIG_HOME", ".config"),
      cache: root.("XDG_CACHE_HOME", ".cache"),
      logs: Path.join(state, "logs")
    ]
  end

  def cache_dir, do: roots().cache

  def service_path(home, env) do
    extra = String.split(env["ONTIC_SERVICE_PATH"] || "", ":")
    inherited = String.split(env["PATH"] || "", ":")

    (extra ++ [Path.join(home, ".local/bin")] ++ inherited ++ ~w(/usr/local/bin /usr/bin /bin))
    |> Enum.filter(&String.starts_with?(&1, "/"))
    |> Enum.uniq()
    |> Enum.join(":")
  end

  @doc "Release directories, one per build."
  @spec releases_dir() :: Path.t()
  def releases_dir, do: roots().releases

  @doc "The link to the running release."
  @spec current_link() :: Path.t()
  def current_link, do: roots().current

  @doc "The state root."
  @spec state_dir() :: Path.t()
  def state_dir, do: roots().state

  @doc "Database backups."
  @spec backups_dir() :: Path.t()
  def backups_dir, do: roots().backups

  @doc "Keys and passwords."
  @spec config_dir() :: Path.t()
  def config_dir, do: roots().config

  @doc "Log files."
  @spec logs_dir() :: Path.t()
  def logs_dir, do: roots().logs

  @doc "Where AirDropped files land, read only."
  @spec downloads_dir() :: Path.t()
  def downloads_dir, do: roots().downloads

  @doc "The owner's notes vault, read only."
  @spec vault_dir() :: Path.t()
  def vault_dir, do: roots().vault

  @doc "The frozen archive for a project."
  @spec archive_dir(String.t()) :: Path.t()
  def archive_dir(slug), do: project_dir(roots(), :archive, slug)

  @doc "Uploaded files for a project."
  @spec uploads_dir(String.t()) :: Path.t()
  def uploads_dir(slug), do: project_dir(roots(), :uploads, slug)

  @doc "The image store for a thread, kept apart by domain."
  def attachments_dir(domain, thread) when domain in [:work, :personal, "work", "personal"] do
    {:ok, thread} = Ecto.UUID.cast(thread)
    Path.join([state_dir(), "attachments", to_string(domain), thread])
  end

  @doc "A project's working directory."
  @spec workdir(String.t()) :: Path.t()
  def workdir(slug), do: project_dir(roots(), :projects, slug)

  @doc """
  A helper session's own working directory, `helpers/<slug>--<session_id>`
  under the state root, beside its parent's workdir and never inside it.
  `slug` is the parent's project slug, or `"chief"` for the chief of staff;
  `session_id` must be a UUID. The basename keeps the slug first, so it still
  reads as the project's.
  """
  @spec helper_workdir(String.t(), String.t()) :: Path.t()
  def helper_workdir(slug, session_id) do
    with true <- is_binary(slug) and Regex.match?(@slug, slug),
         {:ok, id} <- Ecto.UUID.cast(session_id) do
      Path.join([state_dir(), "helpers", "#{slug}--#{id}"])
    else
      _ -> raise ArgumentError, "not a helper workdir: #{inspect({slug, session_id})}"
    end
  end

  @doc """
  A project thread's own working directory, `threads/<slug>--<thread_id>`
  under the state root, beside the project's workdir and never inside it,
  so ending one thread's session never reaps a sibling's processes.
  `thread_id` must be a UUID.
  """
  @spec thread_workdir(String.t(), String.t()) :: Path.t()
  def thread_workdir(slug, thread_id) do
    with true <- is_binary(slug) and Regex.match?(@slug, slug),
         {:ok, id} <- Ecto.UUID.cast(thread_id) do
      Path.join([state_dir(), "threads", "#{slug}--#{id}"])
    else
      _ -> raise ArgumentError, "not a thread workdir: #{inspect({slug, thread_id})}"
    end
  end

  @doc """
  An ad-hoc worker's brief, `workers/briefs/<ref>.md` under the state root
  (ontic.workers.prompt_workers). It waits there while the worker is queued,
  starting or failed, and goes once the kickoff reaches the worker's
  session. `ref` is a worker ref, letters, digits, `.`, `_` and `-` after
  a letter or digit, so it is always one path segment.
  """
  @spec worker_brief(String.t()) :: Path.t()
  def worker_brief(ref) do
    if is_binary(ref) and Regex.match?(@worker_ref, ref) do
      Path.join([state_dir(), "workers", "briefs", ref <> ".md"])
    else
      raise ArgumentError, "not a worker ref: #{inspect(ref)}"
    end
  end

  @doc "The files this machine keeps for the temporary machine `name` (ontic.platform.copy_transcripts)."
  @spec copies_dir(String.t()) :: Path.t()
  def copies_dir(name) do
    if is_binary(name) and Regex.match?(@slug, name),
      do: Path.join([state_dir(), "copies", name]),
      else: raise(ArgumentError, "not a machine: #{inspect(name)}")
  end

  @doc "What the widgets and charts of a session were drawn from (`Ontic.Artifacts.KeptInputs`)."
  @spec part_inputs_dir(String.t()) :: Path.t()
  def part_inputs_dir(session) do
    {:ok, session} = Ecto.UUID.cast(session)
    Path.join([state_dir(), "parts", session])
  end

  @doc "Documents shared by the agents of a project."
  @spec shared_dir(String.t()) :: Path.t()
  def shared_dir(slug), do: Path.join(workdir(slug), "shared")

  @doc """
  The root of kind `:archive`, `:uploads` or `:projects` for a project slug
  in `roots`. A slug is lowercase letters, digits, `-` and `_`, so it is
  always one path segment.
  """
  @spec project_dir(roots(), :archive | :uploads | :projects, String.t()) :: Path.t()
  def project_dir(roots, kind, slug) when kind in [:archive, :uploads, :projects] do
    if is_binary(slug) and Regex.match?(@slug, slug) do
      Path.join(Map.fetch!(roots, kind), slug)
    else
      raise ArgumentError, "not a project slug: #{inspect(slug)}"
    end
  end

  @doc """
  The file that may name this host, one line, read only
  (`Ontic.Instances.Config`).
  """
  @spec fleet_host_alias() :: Path.t()
  def fleet_host_alias,
    do: Path.join(home(), ".config/#{Ontic.Compat.HostDefaults.registry()}/fleet-host-alias")

  @doc "The OS user's home."
  @spec home() :: Path.t()
  def home, do: System.user_home!()

  @doc """
  `path` with a leading `~`, alone or before a slash, read against `home`.
  Any other path comes back unchanged.
  """
  @spec expand_home(String.t(), Path.t()) :: String.t()
  def expand_home("~", home), do: home
  def expand_home("~/" <> rest, home), do: Path.join(home, rest)
  def expand_home(path, _home), do: path

  # A home on this machine or another of theirs. macOS's shared folder is no
  # one's home.
  @any_home ~r{\A/(?:Users|home)/(?!Shared(?:/|\z))[^/]+(?=/|\z)}
  @uuid ~r/[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}/i
  @condensed 36
  @name 24

  @doc """
  `path` as a person reads it in a tight place: its home as `~`, whoever's
  home it is, so another machine's path reads as this one's does. Past
  #{@condensed} characters the middle goes and the last two segments stay
  (`~/…/worktrees/my-branch`), a UUID in them cut to its first and last
  four, and a name still past #{@name} characters cut in its middle, so its
  ending stays. It no longer names a file: copy and open the path it came
  from.
  """
  @spec condense(Path.t() | nil, Path.t()) :: String.t() | nil
  def condense(path, home \\ home())
  def condense(nil, _home), do: nil

  def condense(path, home) do
    short = tilde(path, home)
    if String.length(short) > @condensed, do: cut_middle(short), else: short
  end

  # An absolute path in a text, not the rest of a web address.
  @in_text ~r{(?<![\w:/.~-])~?/[^\s'"`,;]*/([^\s'"`,;/]+)}

  @doc "`text` with each full path in it cut to its last name, for a reader who may not see where it is."
  @spec names_only(String.t()) :: String.t()
  def names_only(text), do: Regex.replace(@in_text, text, "\\1")

  @doc "`path` in full, with its home as `~`, whoever's home it is."
  @spec tilde(Path.t(), Path.t()) :: String.t()
  def tilde(home, home), do: "~"

  def tilde(path, home) do
    if String.starts_with?(path, home <> "/"),
      do: "~" <> String.replace_prefix(path, home, ""),
      else: Regex.replace(@any_home, path, "~")
  end

  defp cut_middle(path) do
    [root | segments] = String.split(path, "/")

    kept = segments |> Enum.take(-2) |> Enum.map(&cut_name/1)
    middle = if length(segments) > 2, do: ["…"], else: []
    Enum.join([root] ++ middle ++ kept, "/")
  end

  defp cut_name(name) do
    name = Regex.replace(@uuid, name, &ends(&1, 4, 4))
    if String.length(name) > @name, do: ends(name, 11, 12), else: name
  end

  defp ends(text, first, last),
    do: String.slice(text, 0, first) <> "…" <> String.slice(text, -last, last)

  defp configured!(config, key, opts) do
    case Keyword.fetch(config, key) do
      {:ok, "~"} -> home(opts)
      {:ok, "~/" <> rest} -> opts |> home() |> Path.join(rest) |> Path.expand()
      {:ok, path} when is_binary(path) and path != "" -> Path.expand(path)
      _ -> raise ArgumentError, "config :ontic, Ontic.Paths needs #{inspect(key)} as a path"
    end
  end

  defp home(opts), do: Path.expand(Keyword.get_lazy(opts, :home, &System.user_home!/0))
end
