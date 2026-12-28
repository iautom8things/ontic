defmodule Ontic.Runtime.ChildEnv do
  @moduledoc """
  Keep child processes independent of the running OTP release and any parent agent.

  Shared across worktree commands, harness session launches, protocol canaries,
  and model probes so no subprocess inherits BEAM/release boot variables
  (`ROOTDIR`, `BINDIR`, `EMU`, `PROGNAME`, `PHX_SERVER`, `RELEASE_*`, `ERL_*`,
  `MIX_*`, `ELIXIR_*`, `HEART_*`) or the running release's `bin` / `erts-*/bin` PATH
  entries.
  """

  @release_exact ~w(ROOTDIR BINDIR EMU PROGNAME PHX_SERVER)
  @release_prefixes ~w(RELEASE_ ERL_ MIX_ ELIXIR_ HEART_)

  # Canonical OTP/Elixir/Mix/Heart release variables always explicitly unset
  # when spawning a child that inherits the host environment. Combined with a
  # live scan of `System.get_env/0` so any additional `RELEASE_*`, `ERL_*`,
  # `MIX_*`, `ELIXIR_*`, or `HEART_*` variable set in the running BEAM is also
  # cleared.
  @known_release_vars ~w(
    ROOTDIR BINDIR EMU PROGNAME PHX_SERVER
    RELEASE_ROOT RELEASE_NAME RELEASE_VSN RELEASE_NODE RELEASE_COOKIE
    RELEASE_DISTRIBUTION RELEASE_TMP RELEASE_SYS_CONFIG
    RELEASE_BOOT_SCRIPT RELEASE_BOOT_SCRIPT_CLEAN RELEASE_PROG RELEASE_MODE
    RELEASE_COMMAND RELEASE_REMOTE
    ERL_FLAGS ERL_AFLAGS ERL_ZFLAGS ERL_LIBS ERL_EPMD_PORT
    ERL_CRASH_DUMP ERL_CRASH_DUMP_BYTES ERL_CRASH_DUMP_SECONDS
    MIX_ENV MIX_TARGET MIX_BUILD_PATH MIX_DEPS_PATH MIX_HOME
    MIX_ARCHIVES MIX_EXS MIX_PATH MIX_QUIET MIX_DEBUG MIX_TEST_PARTITION
    ELIXIR_ERL_OPTIONS
    HEART_COMMAND
  )

  @owner_tools ~w(SHELL SSH_AUTH_SOCK
                  GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL
                  GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM GIT_CONFIG_NOSYSTEM GIT_SSH_COMMAND
                  DOCKER_HOST DOCKER_CONTEXT DOCKER_CONFIG
                  AWS_PROFILE AWS_CONFIG_FILE AWS_SHARED_CREDENTIALS_FILE
                  ASDF_DATA_DIR ASDF_DIR MISE_DATA_DIR MISE_CONFIG_DIR
                  OP_ACCOUNT
                  XDG_CONFIG_HOME XDG_CACHE_HOME XDG_DATA_HOME XDG_STATE_HOME
                  SSL_CERT_FILE NODE_EXTRA_CA_CERTS NO_PROXY)

  @doc """
  The variables that tell the owner's own tools where their settings and logins
  are. Worktree commands and command routines pass them on.
  """
  @spec owner_tools() :: [String.t()]
  def owner_tools, do: @owner_tools

  def native(home, extra \\ []) do
    for_harness(:codex, home, extra)
  end

  def for_harness(harness, home, extra \\ []) do
    # The other CLIs find their default home from HOME. Claude on macOS looks
    # for another keychain login once CLAUDE_CONFIG_DIR is set.
    override = if harness == :codex, do: [{"CODEX_HOME", home}], else: []

    user_home =
      if harness == :codex and Ontic.Instances.starter?() and not Ontic.Runtime.Profiles.native?(),
        do: Ontic.Paths.home(),
        else: Path.dirname(home)

    service_path =
      Ontic.Env.get(
        :service_path,
        "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"
      )
      |> strip_release_path()

    values = [
      {"HOME", user_home},
      {"PATH", service_path}
      | extra
    ]

    cleared(values ++ override, [])
  end

  def cleared(entries, keep) do
    keys = ~w(LANG LC_ALL LC_CTYPE TMPDIR USER LOGNAME TERM) ++ keep

    inherited =
      for key <- keys,
          not List.keymember?(entries, key, 0),
          value = System.get_env(key),
          do: {key, value}

    [:clear | entries ++ inherited]
  end

  # What bin/ontic sets for the Ontic it starts, whatever the owner had, and the folders
  # with their defaults.
  @own_names ~w(ONTIC_LOCAL_DATABASE ONTIC_STARTER_ROOT ONTIC_UPDATE_KEY BROWSER_PORT AGENT_PORT)
  @own_folders %{
    "XDG_CONFIG_HOME" => ".config",
    "XDG_STATE_HOME" => ".local/state",
    "XDG_DATA_HOME" => ".local/share"
  }

  @doc """
  The variables in `os_env` that say where Ontic's own database, folders and ports are
  (ontic.runtime.session.req.own_places). A program that reads them, such as psql or
  another Ontic, would work on the real ones.

  Only bin/ontic sets `ONTIC_LOCAL_DATABASE`. It takes every `PG*` out before it sets
  its own, so all of them are Ontic's. On Linux it also sets the folders: to the owner's
  own value, which stays, or to the default, which means the same as none.
  """
  @spec own_places(%{optional(String.t()) => String.t()}, boolean()) ::
          %{optional(String.t()) => String.t()}
  def own_places(os_env, linux? \\ :os.type() == {:unix, :linux})

  def own_places(%{"ONTIC_LOCAL_DATABASE" => database, "HOME" => home} = os_env, linux?)
      when database != "" do
    Map.filter(os_env, fn
      {name, _} when name in @own_names -> true
      {"PG" <> _, _} -> true
      {name, value} -> linux? and own_folder?(name, value, home)
    end)
  end

  def own_places(_os_env, _linux?), do: %{}

  defp own_folder?(name, value, home) do
    case @own_folders do
      %{^name => default} -> Path.expand(value) == Path.expand(default, home)
      _ -> false
    end
  end

  @doc """
  Takes `own_places/2` out of this process's environment and returns the folders, which a
  profile may name. config/runtime.exs calls it last: erlexec's helper starts after that,
  and every command gets its environment from there or from this process.
  """
  @spec forget_own_places() :: %{optional(String.t()) => String.t()}
  def forget_own_places do
    own = own_places(System.get_env())
    Enum.each(own, fn {name, _value} -> System.delete_env(name) end)
    Map.take(own, Map.keys(@own_folders))
  end

  @doc "Whether `key` is an OTP release, Erlang, Mix, Elixir, or Heart env var."
  @spec release_env_var?(term()) :: boolean()
  def release_env_var?(key) when is_binary(key) do
    key in @release_exact or String.starts_with?(key, @release_prefixes)
  end

  def release_env_var?(_other), do: false

  @doc """
  Sorted unique list of OTP release env var names to unset: every known release
  variable plus any variable in `os_env` matching `release_env_var?/1`.
  """
  @spec release_env_names(%{optional(String.t()) => String.t()}) :: [String.t()]
  def release_env_names(os_env \\ System.get_env()) when is_map(os_env) do
    dynamic =
      for {key, _val} <- os_env,
          release_env_var?(key),
          do: key

    (@known_release_vars ++ dynamic)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc """
  Builds explicit unset entries for every OTP release env var in the target
  spawn API format:

    * `:exec` — `{binary, false}` for `erlexec` (`:exec.run` / `:exec.run_link`)
    * `:cmd` — `{binary, nil}` for `System.cmd/3`
    * `:port` — `{charlist, false}` for `Port.open/2`
  """
  @spec unset_release_env(:exec | :cmd | :port, %{optional(String.t()) => String.t()}) :: [
          {String.t() | charlist(), false | nil}
        ]
  def unset_release_env(format \\ :exec, os_env \\ System.get_env())

  def unset_release_env(:exec, os_env) when is_map(os_env) do
    Enum.map(release_env_names(os_env), &{&1, false})
  end

  def unset_release_env(:cmd, os_env) when is_map(os_env) do
    Enum.map(release_env_names(os_env), &{&1, nil})
  end

  def unset_release_env(:port, os_env) when is_map(os_env) do
    Enum.map(release_env_names(os_env), &{String.to_charlist(&1), false})
  end

  @doc """
  Removes the running release's `bin`, `erts-*/bin`, and `releases/*/bin`
  directories from a colon-delimited `PATH` string.
  """
  @spec strip_release_path(String.t(), String.t() | nil) :: String.t()
  def strip_release_path(path, release_root \\ System.get_env("RELEASE_ROOT"))

  def strip_release_path(path, root) when is_binary(path) and root in [nil, ""], do: path

  def strip_release_path(path, release_root)
      when is_binary(path) and is_binary(release_root) do
    root = Path.expand(release_root)

    path
    |> String.split(":", trim: true)
    |> Enum.reject(&release_bin?(&1, root))
    |> Enum.join(":")
  end

  @doc "Whether `dir` is a bin directory belonging to the running OTP release `root`."
  @spec release_bin?(String.t(), String.t() | nil) :: boolean()
  def release_bin?(_dir, root) when root in [nil, ""], do: false

  def release_bin?(dir, root) when is_binary(dir) and is_binary(root) do
    case Path.split(Path.relative_to(Path.expand(dir), Path.expand(root))) do
      ["bin"] -> true
      ["erts-" <> _, "bin"] -> true
      ["releases", _, "bin"] -> true
      _ -> false
    end
  end

  @doc """
  Sanitizes an `erlexec` env list so the child never inherits OTP release env
  vars or release `PATH` entries, without clobbering intentional non-release
  entries or `PATH` tool directories.
  """
  @spec scrub_exec_env(
          [:clear | {String.t(), String.t() | false}],
          %{optional(String.t()) => String.t()}
        ) :: [:clear | {String.t(), String.t() | false}]
  def scrub_exec_env(entries, os_env \\ System.get_env())

  def scrub_exec_env([:clear | entries], os_env) when is_map(os_env) do
    root = Map.get(os_env, "RELEASE_ROOT")

    cleaned =
      entries
      |> Enum.reject(fn
        {key, _val} -> release_env_var?(key)
        _ -> false
      end)
      |> Enum.map(fn
        {"PATH", path} when is_binary(path) -> {"PATH", strip_release_path(path, root)}
        other -> other
      end)

    [:clear | cleaned]
  end

  def scrub_exec_env(entries, os_env) when is_list(entries) and is_map(os_env) do
    root = Map.get(os_env, "RELEASE_ROOT")

    cleaned =
      Enum.map(entries, fn
        {"PATH", path} when is_binary(path) -> {"PATH", strip_release_path(path, root)}
        other -> other
      end)

    path_entry =
      if List.keymember?(cleaned, "PATH", 0) do
        []
      else
        case Map.get(os_env, "PATH") do
          path when is_binary(path) ->
            stripped = strip_release_path(path, root)
            if stripped != path, do: [{"PATH", stripped}], else: []

          _ ->
            []
        end
      end

    existing_keys =
      cleaned
      |> Enum.flat_map(fn
        {k, _v} when is_binary(k) -> [k]
        _ -> []
      end)
      |> MapSet.new()

    unsets =
      os_env
      |> release_env_names()
      |> Enum.reject(&MapSet.member?(existing_keys, &1))
      |> Enum.map(&{&1, false})

    cleaned ++ path_entry ++ unsets
  end
end
