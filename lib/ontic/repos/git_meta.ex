defmodule Ontic.Repos.GitMeta do
  @moduledoc "Reads repository identity and activity from a checkout's Git files."

  alias Ontic.Git.Refs
  alias Ontic.Ops.Disk
  alias Ontic.Paths

  # Git adds a few lines to the config for each branch, so a busy repo's has hundreds of sections.
  @config_limit 1_048_576
  @section ~r/^\[\s*([\w.-]+)(?:\s+"((?:[^"\\]|\\.)*)")?\s*\]\s*(?:[#;].*)?$/
  @setting ~r/^([\w-]+)(?:\s*=\s*(.*))?$/
  @value ~r/^(?:"((?:[^"\\]|\\.)*)"|([^#;]*))\s*(?:[#;].*)?$/
  @scp ~r/^(?:[^\/\s@]+@)?([\w.-]+):([^\/\s].*|\/.*)$/

  @doc """
  Returns metadata, :ignored for an excluded checkout, or a disk error. With `details: true` it has
  the `branch` and the `remote` as host, owner and name too, each nil when there is none, and
  `no_remote?` says that its config names no remote at all.
  """
  def read(path, opts \\ []) do
    path = Path.expand(path)
    dot = Path.join(path, ".git")
    {primary_only?, opts} = Keyword.pop(opts, :primary_only, false)
    {details?, opts} = Keyword.pop(opts, :details, false)
    opts = Keyword.put_new(opts, :timeout, 1_000)

    with {:ok, git, common, mtime} <- checkout(dot, primary_only?, opts),
         {:ok, sections} <- config(common, git == dot, opts),
         false <- ignored?(sections),
         has_bw_board? when is_boolean(has_bw_board?) <- beadwork(common, opts) do
      {repo_key, remote_owner} = identity(remote(sections), path, opts)

      details = if details?, do: details(git, sections, opts), else: %{}

      {:ok,
       Map.merge(details, %{
         path: path,
         repo_key: repo_key,
         remote_owner: remote_owner,
         basename: Path.basename(path),
         has_bw_board?: has_bw_board?,
         last_activity_at: DateTime.from_unix!(mtime)
       })}
    else
      {:error, reason} when reason in [:enoent, :enotdir, :eloop] -> :ignored
      {:error, reason} -> {:error, reason}
      _ -> :ignored
    end
  end

  defp details(git, sections, opts) do
    branch =
      with {:ok, "ref: refs/heads/" <> name} <-
             Disk.read_bounded(Path.join(git, "HEAD"), 1_024, opts),
           true <- String.valid?(name) do
        String.trim(name)
      else
        _detached_or_unread -> nil
      end

    %{
      branch: branch,
      remote: peer_origin(remote(sections)),
      no_remote?: not Enum.any?(sections, &match?({{"remote", _name}, _settings}, &1))
    }
  end

  @doc "Finds the nearest checkout and its origin without following links or opening refs."
  def board_origin(board) do
    opts = [timeout: 1_000]

    case directory_path(Path.absname(board), opts) do
      {:ok, path} -> find_origin(path, opts)
      {:error, reason} when reason in [:enoent, :enotdir] -> :missing
      {:error, _} = error -> error
      :ignored -> {:error, :unsafe_git_path}
    end
  end

  defp find_origin(path, opts) do
    dot = Path.join(path, ".git")

    case checkout(dot, false, opts) do
      {:ok, git, common, _mtime} ->
        with {:ok, key} <- remote_key(common, git == dot, opts), do: {:ok, common, key}

      :no_git ->
        parent = Path.dirname(path)
        if parent == path, do: :no_git, else: find_origin(parent, opts)

      :ignored ->
        {:error, :unsafe_git_path}

      {:error, _} = error ->
        error
    end
  end

  @doc "Reads the hosted key from a saved common directory after validating each component."
  def remote_key(common) do
    opts = [timeout: 1_000]

    case directory_path(common, opts) do
      {:ok, dir} -> remote_key(dir, true, opts)
      :ignored -> {:error, :unsafe_git_path}
      {:error, _} = error -> error
    end
  end

  @doc """
  Every repo the remotes of a common directory fetch from or push to, as `remote_key/1`
  names one, with nil for an address that names none.
  """
  @spec remote_keys(Path.t()) :: {:ok, [String.t() | nil]} | {:error, term()}
  def remote_keys(common) do
    opts = [timeout: 1_000]

    with {:ok, dir} <- directory_path(common, opts),
         {:ok, sections} <- config(dir, true, opts) do
      urls =
        for {{"remote", name}, settings} <- sections,
            is_binary(name),
            {key, url} <- settings,
            key in ["url", "pushurl"],
            do: peer_origin(url)

      {:ok, Enum.uniq(urls)}
    else
      :ignored -> {:error, :unsafe_git_path}
      {:error, _} = error -> error
    end
  end

  defp remote_key(common, primary?, opts) do
    case config(common, primary?, opts) do
      {:ok, sections} ->
        {:ok, peer_origin(remote(sections))}

      :ignored ->
        {:error, :invalid_git_config}

      {:error, _} = error ->
        error
    end
  end

  # HEAD belongs to the worktree. Config and branch refs live in the common directory.
  defp checkout(dot, primary_only?, opts) do
    with {:ok, git} <- git_dir(dot, primary_only?, opts),
         {:ok, common} <- common_dir(git, opts),
         {:ok, %{type: :regular, mtime: mtime}} <- Disk.lstat(Path.join(git, "HEAD"), opts) do
      {:ok, git, common, mtime}
    else
      {:ok, _other} -> :ignored
      other -> other
    end
  end

  defp git_dir(dot, primary_only?, opts) do
    case Disk.lstat(dot, opts) do
      {:ok, %{type: :directory}} ->
        {:ok, dot}

      {:ok, %{type: :regular}} when not primary_only? ->
        pointer(dot, "gitdir: ", opts)

      {:error, :enoent} ->
        :no_git

      {:error, _} = error ->
        error

      _ ->
        :ignored
    end
  end

  defp common_dir(git, opts) do
    file = Path.join(git, "commondir")

    case Disk.lstat(file, opts) do
      {:error, :enoent} -> {:ok, git}
      {:ok, %{type: :regular}} -> pointer(file, "", opts)
      {:error, _} = error -> error
      _ -> :ignored
    end
  end

  defp pointer(file, prefix, opts) do
    with {:ok, line} <- Disk.read_bounded(file, 8_192, opts) do
      path =
        line
        |> String.replace_prefix(prefix, "")
        |> String.replace_suffix("\n", "")
        |> String.replace_suffix("\r", "")

      if String.starts_with?(line, prefix) and String.valid?(path) and String.trim(path) != "" and
           not String.contains?(path, ["\0", "\r", "\n"]) do
        directory_path(Path.absname(path, Path.dirname(file)), opts)
      else
        :ignored
      end
    end
  end

  # Check each component before processing ".." so a link cannot hide behind it.
  defp directory_path(path, opts) do
    path
    |> Path.split()
    |> Stream.scan(fn
      ".", parent -> parent
      "..", parent -> Path.dirname(parent)
      part, parent -> Path.join(parent, part)
    end)
    |> Enum.reduce_while(:ignored, fn current, _ ->
      case Disk.lstat(current, opts) do
        {:ok, %{type: :directory}} -> {:cont, {:ok, current}}
        {:ok, %{type: :symlink}} -> {:halt, :ignored}
        {:ok, _} -> {:halt, {:error, :enotdir}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp config(git, primary?, opts) do
    path = Path.join(git, "config")

    with {:ok, %{type: :regular}} <- Disk.lstat(path, opts),
         {:ok, content} <- Disk.read_bounded(path, @config_limit, opts) do
      if String.valid?(content), do: {:ok, sections(content)}, else: :ignored
    else
      {:error, :enoent} when primary? -> {:ok, []}
      {:error, reason} -> {:error, reason}
      _ -> :ignored
    end
  end

  defp sections(content) do
    content
    |> String.split("\n")
    |> Enum.reduce([], fn line, sections ->
      line = String.trim(line)

      case Regex.run(@section, line, capture: :all_but_first) do
        [section, subsection] -> [{{String.downcase(section), subsection}, []} | sections]
        [section] -> [{{String.downcase(section), nil}, []} | sections]
        nil -> setting(line, sections)
      end
    end)
    |> Enum.reverse()
  end

  defp setting("[" <> _, sections), do: [{{nil, nil}, []} | sections]

  defp setting(line, [{section, settings} | rest] = sections) do
    case Regex.run(@setting, line, capture: :all_but_first) do
      [key, value] -> [{section, [{String.downcase(key), value(value)} | settings]} | rest]
      [key] -> [{section, [{String.downcase(key), "true"} | settings]} | rest]
      nil -> sections
    end
  end

  defp setting(_line, []), do: []

  defp value(value) do
    case Regex.run(@value, value, capture: :all_but_first) do
      ["", bare] -> String.trim(bare)
      [quoted] -> String.replace(quoted, ~r/\\(["\\])/, "\\1")
      _ -> nil
    end
  end

  defp ignored?(sections) do
    sections
    |> Enum.reverse()
    |> Enum.find_value(fn
      {{"ontic", nil}, settings} -> List.keyfind(settings, "ignore", 0)
      _ -> nil
    end)
    |> case do
      {"ignore", value} when is_binary(value) ->
        String.downcase(value) in ["true", "yes", "on", "1"]

      _ ->
        false
    end
  end

  defp remote(sections) do
    remotes =
      for {{"remote", name}, settings} <- sections,
          is_binary(name),
          url = last_url(settings),
          do: {name, url}

    case List.keyfind(remotes, "origin", 0, List.first(remotes)) do
      {_name, url} -> url
      nil -> nil
    end
  end

  defp last_url(settings), do: :proplists.get_value("url", Enum.reverse(settings), nil)

  defp identity(url, path, opts) do
    remote_identity(url) ||
      {"local:#{Keyword.get_lazy(opts, :host, &host/0)}:#{Path.relative_to(path, Paths.home())}",
       nil}
  end

  # Peer identity keeps every namespace component. The catalog uses the
  # short owner/repo pair for display and domain rules.
  defp peer_origin(url) do
    with {host, path} <- hosted(url),
         [_ | _] = segments <- remote_segments(path) do
      Enum.join([host | segments], "/")
    else
      _ -> nil
    end
  end

  @doc "The key of the repo that `remote` names, as `read/2` gives both with `details: true`, or nil."
  @spec repo_key(String.t()) :: String.t() | nil
  def repo_key(remote) do
    with {key, _owner} <- remote_identity("https://" <> remote), do: key
  end

  defp remote_identity(url) do
    with {host, remote_path} <- hosted(url),
         segments when segments != [] <- remote_segments(remote_path) do
      case Enum.reverse(segments) do
        [repo, owner | _] when host == "github.com" -> {owner <> "/" <> repo, owner}
        [repo, owner | _] -> {Enum.join([host, owner, repo], "/"), owner}
        [repo] -> {host <> "/" <> repo, nil}
      end
    else
      _ -> nil
    end
  end

  defp hosted(nil), do: nil

  defp hosted(url) do
    if String.contains?(url, "://") do
      case URI.new(url) do
        {:ok, %URI{scheme: scheme, host: host, path: path}}
        when scheme != "file" and is_binary(host) and host != "" and is_binary(path) ->
          {String.downcase(host), path}

        _ ->
          nil
      end
    else
      case Regex.run(@scp, url, capture: :all_but_first) do
        [host, path] -> {String.downcase(host), path}
        nil -> nil
      end
    end
  end

  defp remote_segments(path) do
    path
    |> String.trim_trailing("/")
    |> String.replace_suffix(".git", "")
    |> String.downcase()
    |> String.split("/", trim: true)
  end

  defp host do
    {:ok, name} = :inet.gethostname()
    to_string(name)
  end

  defp beadwork(git, opts) do
    case Refs.has_beadwork?(git, opts) do
      {:error, {_path, {:stalled, _} = reason}} -> {:error, reason}
      {:error, {_path, :malformed_packed_refs}} -> {:error, :malformed_packed_refs}
      {:error, _} -> false
      found -> found
    end
  end
end
