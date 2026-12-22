defmodule Ontic.Host.Editors do
  @moduledoc """
  Safe local detection and opening of installed macOS editors, terminals, and
  Finder for workspace folders and diff files.

  Commands are invoked directly with explicit argv lists through
  `Ontic.Ops.Cmd.run_leaf/3` (never through a shell). Paths are resolved and
  validated to exist on disk outside sensitive credential directories before
  any host command runs.

  Tests can override host detection, preference storage, and command execution
  per-owner through `Ontic.TestEnv.put(Ontic.Host.Editors, ...)`.
  """

  alias Ontic.{Env, Paths}
  alias Ontic.Ops.Cmd

  @type editor_id :: String.t()
  @type editor :: %{
          id: editor_id(),
          label: String.t(),
          kind: :editor | :terminal | :finder,
          bin: String.t() | nil,
          app: String.t(),
          cli_path: Path.t() | nil
        }

  @catalog [
    %{id: "zed", label: "Zed", kind: :editor, bin: "zed", app: "Zed"},
    %{id: "cursor", label: "Cursor", kind: :editor, bin: "cursor", app: "Cursor"},
    %{id: "code", label: "VS Code", kind: :editor, bin: "code", app: "Visual Studio Code"},
    %{id: "ghostty", label: "Ghostty", kind: :terminal, bin: "ghostty", app: "Ghostty"},
    %{id: "iterm", label: "iTerm", kind: :terminal, bin: nil, app: "iTerm"},
    %{id: "terminal", label: "Terminal", kind: :terminal, bin: nil, app: "Terminal"},
    %{id: "finder", label: "Finder", kind: :finder, bin: nil, app: "Finder"}
  ]

  @catalog_ids Enum.map(@catalog, & &1.id)
  @forbidden_segments [
    "/.config/ontic/",
    "/.config/mcpd/",
    "/.ssh/",
    "/.aws/",
    "/.gnupg/"
  ]
  @open_timeout to_timeout(second: 5)

  @doc "The full ordered catalog of supported local macOS editors and terminals."
  @spec catalog() :: [map()]
  def catalog, do: @catalog

  @doc "Whether this host supports opening local macOS editors and terminals."
  @spec supported_host?() :: boolean()
  def supported_host?(opts \\ []) do
    cfg = Keyword.merge(config(), opts)

    case Keyword.fetch(cfg, :os_type) do
      {:ok, os_type} -> os_type == {:unix, :darwin}
      :error -> :os.type() == {:unix, :darwin}
    end
  end

  @doc """
  Lists installed editors, terminals, and Finder on this host in default
  preference order. Returns `[]` on non-macOS hosts.
  """
  @spec available(keyword()) :: [editor()]
  def available(opts \\ []) do
    cfg = Keyword.merge(config(), opts)

    case Keyword.fetch(cfg, :available) do
      {:ok, list} when is_list(list) ->
        Enum.map(list, &normalize_editor/1)

      :error ->
        if supported_host?(cfg) do
          detect_installed(cfg)
        else
          []
        end
    end
  end

  @doc """
  Returns the preferred installed editor map, or `nil` when none are available.
  Falls back to the first installed editor when no preference is stored or the
  stored editor is not installed.
  """
  @spec preferred_editor(keyword()) :: editor() | nil
  def preferred_editor(opts \\ []) do
    installed = available(opts)
    pref = preferred_id(opts)

    Enum.find(installed, &(&1.id == pref)) || List.first(installed)
  end

  @doc "Returns the remembered preferred editor id, or `nil` if unset."
  @spec preferred_id(keyword()) :: editor_id() | nil
  def preferred_id(opts \\ []) do
    cfg = Keyword.merge(config(), opts)

    case Keyword.fetch(cfg, :preferred) do
      {:ok, id} ->
        if id in @catalog_ids, do: id, else: nil

      :error ->
        read_preferred_file(preference_path(cfg))
    end
  end

  @doc "Persists the preferred editor id locally."
  @spec set_preferred(editor_id(), keyword()) :: {:ok, editor_id()} | {:error, :unknown_editor}
  def set_preferred(id, opts \\ [])

  def set_preferred(id, opts) when id in @catalog_ids do
    cfg = Keyword.merge(config(), opts)

    case Keyword.get(cfg, :on_set_preferred) do
      fun when is_function(fun, 1) ->
        fun.(id)
        {:ok, id}

      nil ->
        path = preference_path(cfg)

        with :ok <- File.mkdir_p(Path.dirname(path)),
             :ok <- File.write(path, id <> "\n") do
          _ = File.chmod(path, 0o600)
          {:ok, id}
        end
    end
  end

  def set_preferred(_id, _opts), do: {:error, :unknown_editor}

  @doc """
  Opens `path` (a folder or file) in the requested or preferred local editor.

  Options:
    * `:editor` — explicit editor id (`"zed"`, `"cursor"`, `"code"`, `"ghostty"`,
      `"iterm"`, `"terminal"`, `"finder"`). Defaults to `preferred_editor/1`.
    * `:line` — optional 1-based line number for file opens in CLI editors.
    * `:remember` — when `true` and `:editor` is given, saves `:editor` as
      the preferred editor on success.
  """
  @spec open(Path.t(), keyword()) :: {:ok, editor()} | {:error, term()}
  def open(path, opts \\ []) when is_binary(path) do
    cfg = Keyword.merge(config(), opts)

    with {:ok, target} <- validate_path(path),
         {:ok, editor} <- resolve_editor(cfg),
         {:ok, {exe, args}} <- command_for(editor, target, opts[:line]),
         :ok <- run_command(exe, args, cfg) do
      if opts[:remember] == true and is_binary(opts[:editor]) do
        _ = set_preferred(editor.id, opts)
      end

      {:ok, editor}
    end
  end

  @doc "Validates and expands a local filesystem path before opening it."
  @spec validate_path(Path.t()) :: {:ok, Path.t()} | {:error, atom()}
  def validate_path(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    cond do
      trimmed == "" or String.contains?(trimmed, <<0>>) ->
        {:error, :invalid_path}

      true ->
        expanded =
          case if(trimmed != "~", do: Paths.expand_home(trimmed, Paths.home()), else: trimmed) do
            "/" <> _ = abs -> Path.expand(abs)
            _ -> :relative
          end

        cond do
          expanded == :relative ->
            {:error, :invalid_path}

          forbidden_path?(expanded) ->
            {:error, :forbidden_path}

          not File.exists?(expanded) ->
            {:error, :not_found}

          true ->
            {:ok, expanded}
        end
    end
  end

  def validate_path(_), do: {:error, :invalid_path}

  @doc "Builds the `{executable, argv}` tuple for opening `target` with `editor`."
  @spec command_for(editor(), Path.t(), pos_integer() | nil) ::
          {:ok, {String.t(), [String.t()]}} | {:error, atom()}
  def command_for(%{id: "finder"}, target, _line) do
    if File.dir?(target) do
      {:ok, {"open", [target]}}
    else
      {:ok, {"open", ["-R", target]}}
    end
  end

  def command_for(%{kind: :terminal, app: app}, target, _line) do
    dir = if File.dir?(target), do: target, else: Path.dirname(target)
    {:ok, {"open", ["-a", app, dir]}}
  end

  def command_for(%{id: "zed", cli_path: cli}, target, line) when is_binary(cli) do
    arg =
      if is_integer(line) and line > 0 and not File.dir?(target),
        do: "#{target}:#{line}",
        else: target

    {:ok, {cli, [arg]}}
  end

  def command_for(%{id: id, cli_path: cli}, target, line)
      when id in ["cursor", "code"] and is_binary(cli) do
    if is_integer(line) and line > 0 and not File.dir?(target) do
      {:ok, {cli, ["-g", "#{target}:#{line}"]}}
    else
      {:ok, {cli, [target]}}
    end
  end

  def command_for(%{app: app}, target, _line) when is_binary(app) do
    {:ok, {"open", ["-a", app, target]}}
  end

  def command_for(_editor, _target, _line), do: {:error, :unsupported_editor}

  ## Private helpers

  defp config, do: Env.get(__MODULE__, [])

  defp resolve_editor(cfg) do
    installed = available(cfg)

    case Keyword.get(cfg, :editor) do
      nil ->
        case preferred_editor(cfg) do
          %{} = editor -> {:ok, editor}
          nil -> {:error, :no_editor}
        end

      id when is_binary(id) ->
        case Enum.find(installed, &(&1.id == id)) do
          %{} = editor -> {:ok, editor}
          nil -> {:error, :editor_unavailable}
        end

      _ ->
        {:error, :unknown_editor}
    end
  end

  defp detect_installed(cfg) do
    find_exe = Keyword.get(cfg, :find_executable, &System.find_executable/1)
    app_exists? = Keyword.get(cfg, :app_exists?, &macos_app_exists?/1)

    Enum.flat_map(@catalog, fn item ->
      cli = item.bin && find_exe.(item.bin)

      if item.id == "finder" or cli != nil or app_exists?.(item.app) do
        [Map.put(item, :cli_path, cli)]
      else
        []
      end
    end)
  end

  defp macos_app_exists?(app_name) when is_binary(app_name) do
    bundle = app_name <> ".app"

    [
      Path.join("/Applications", bundle),
      Path.join([Paths.home(), "Applications", bundle]),
      Path.join("/System/Applications", bundle),
      Path.join("/System/Applications/Utilities", bundle)
    ]
    |> Enum.any?(&File.dir?/1)
  end

  defp normalize_editor(%{id: id} = item) do
    base = Enum.find(@catalog, &(&1.id == id)) || %{kind: :editor, bin: nil, app: id}
    base |> Map.merge(item) |> Map.put_new(:cli_path, nil)
  end

  defp run_command(exe, args, cfg) do
    case Keyword.get(cfg, :runner) do
      fun when is_function(fun, 2) ->
        fun.(exe, args)

      nil ->
        case Cmd.run_leaf(exe, args, timeout: @open_timeout, stderr_to_stdout: true) do
          {:ok, {_out, 0}} -> :ok
          {:ok, {_out, code}} -> {:error, {:exit, code}}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp forbidden_path?(expanded) do
    Path.basename(expanded) == "auth.json" or
      Enum.any?(@forbidden_segments, fn seg ->
        String.contains?(expanded, seg) or
          String.ends_with?(expanded, String.trim_trailing(seg, "/"))
      end)
  end

  defp preference_path(cfg) do
    Keyword.get_lazy(cfg, :preference_path, fn ->
      Path.join(Paths.config_dir(), "preferred-editor")
    end)
  end

  defp read_preferred_file(path) do
    case File.read(path) do
      {:ok, content} ->
        id = String.trim(content)
        if id in @catalog_ids, do: id, else: nil

      _ ->
        nil
    end
  end
end
