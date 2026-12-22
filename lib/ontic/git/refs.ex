defmodule Ontic.Git.Refs do
  @moduledoc false

  alias Ontic.Ops.Disk

  @oid ~r/\A(?:[0-9a-fA-F]{40}|[0-9a-fA-F]{64})\z/
  @packed_limit 1_048_576

  def checkout_has_beadwork?(path) do
    with {:ok, %{type: :directory}} <- look(path, &Disk.stat/1),
         {:ok, git} <- git_dir(path),
         {:ok, common} <- common_dir(git) do
      has_beadwork?(common)
    else
      {:ok, _type} -> :missing
      other -> other
    end
  end

  defp git_dir(dir) do
    dot = Path.join(dir, ".git")
    parent = Path.dirname(dir)

    case look(dot, &Disk.stat/1) do
      {:ok, %{type: :directory}} -> {:ok, dot}
      {:ok, %{type: :regular}} -> linked_git_dir(dot, dir)
      {:ok, _other} when parent != dir -> git_dir(parent)
      {:ok, _other} -> :no_git
      {:error, _} = error -> error
    end
  end

  defp linked_git_dir(dot, dir) do
    case look(dot, &read_pointer/1) do
      {:ok, "gitdir:" <> rest} -> {:ok, Path.expand(String.trim(rest), dir)}
      {:ok, _other} -> :no_git
      {:error, _} = error -> error
    end
  end

  defp common_dir(git) do
    case look(Path.join(git, "commondir"), &read_pointer/1) do
      {:ok, :missing} -> {:ok, git}
      {:ok, common} -> {:ok, Path.expand(String.trim(common), git)}
      {:error, _} = error -> error
    end
  end

  defp read_pointer(path), do: Disk.read_bounded(path, 8_192)

  defp look(path, read) do
    case read.(path) do
      {:error, reason} when reason in [:enoent, :enotdir, :eisdir] -> {:ok, :missing}
      {:error, reason} -> {:error, {path, reason}}
      {:ok, _} = found -> found
    end
  end

  # Keep read errors distinct from a missing branch so callers can stop a
  # stalled scan or say which file could not be read.
  def has_beadwork?(git_dir, opts \\ []) do
    case beadwork(git_dir, opts) do
      {:ok, _sha} -> true
      :no_branch -> false
      {:error, {_path, _reason}} = error -> error
    end
  end

  def beadwork(git_dir, opts \\ []) do
    case loose(git_dir, opts) do
      {:ok, sha} ->
        # A loose ref wins, but Git may still consult packed refs for other names.
        case packed(git_dir, opts) do
          {:error, {_, :too_large}} -> {:ok, sha}
          {:error, _} = error -> error
          _ -> {:ok, sha}
        end

      :missing ->
        packed(git_dir, opts)

      {:error, _} = error ->
        error
    end
  end

  defp loose(git_dir, opts) do
    refs = Path.join(git_dir, "refs")
    heads = Path.join(refs, "heads")

    path = Path.join(heads, "beadwork")

    with :ok <- ref_dir(refs, opts),
         :ok <- ref_dir(heads, opts),
         {:ok, bytes} <- read_ref(path, 1_024, opts) do
      sha = String.replace_suffix(bytes, "\n", "")
      if Regex.match?(@oid, sha), do: {:ok, sha}, else: {:error, {path, :malformed_loose_ref}}
    end
  end

  defp ref_dir(path, opts) do
    case Disk.lstat(path, opts) do
      {:ok, %{type: :directory}} -> :ok
      {:error, :enoent} -> :missing
      {:ok, %{type: :symlink}} -> {:error, {path, :symlink}}
      {:ok, _other} -> {:error, {path, :enotdir}}
      {:error, reason} -> {:error, {path, reason}}
    end
  end

  defp packed(git_dir, opts) do
    path = Path.join(git_dir, "packed-refs")

    case read_ref(path, @packed_limit, opts) do
      {:ok, refs} ->
        case parse_packed(:binary.split(refs, "\n", [:global]), :no_branch, :first, nil) do
          :invalid -> {:error, {path, :malformed_packed_refs}}
          result -> result
        end

      :missing ->
        :no_branch

      {:error, _} = error ->
        error
    end
  end

  # Validate the entire file, including records after the desired branch.
  # A peeled object id may follow a ref once. Git ends each record with LF.
  @invalid_name ~r/[\x00-\x20\x7f~^:?*\[\\]|\.\.|@\{|\/\.|\/\/|\.lock(?:\/|$)|[.\/]$/

  defp parse_packed([""], result, _state, _width), do: result
  defp parse_packed([], _result, _state, _width), do: :invalid

  defp parse_packed(["# pack-refs with:" <> _ | rest], result, :first, nil),
    do: parse_packed(rest, result, :header, nil)

  defp parse_packed(["^" <> oid | rest], result, :ref, width) do
    if byte_size(oid) == width and Regex.match?(@oid, oid),
      do: parse_packed(rest, result, :peeled, width),
      else: :invalid
  end

  defp parse_packed([line | rest], result, _state, width) do
    case :binary.split(line, " ") do
      [oid, "refs/" <> _ = name] ->
        cond do
          width != nil and width != byte_size(oid) -> :invalid
          not Regex.match?(@oid, oid) or Regex.match?(@invalid_name, name) -> :invalid
          name != "refs/heads/beadwork" -> parse_packed(rest, result, :ref, byte_size(oid))
          result == :no_branch -> parse_packed(rest, {:ok, oid}, :ref, byte_size(oid))
          true -> :invalid
        end

      _ ->
        :invalid
    end
  end

  defp read_ref(path, limit, opts) do
    with :ok <- ref_file(path, opts) do
      case Disk.read_bounded(path, limit, opts) do
        {:ok, bytes} -> {:ok, bytes}
        {:error, :enoent} -> :missing
        {:error, reason} -> {:error, {path, reason}}
      end
    end
  end

  defp ref_file(path, opts) do
    case Disk.lstat(path, opts) do
      {:ok, %{type: :regular}} -> :ok
      {:error, :enoent} -> :missing
      {:ok, %{type: :symlink}} -> {:error, {path, :symlink}}
      {:ok, %{type: :directory}} -> {:error, {path, :eisdir}}
      {:ok, _other} -> {:error, {path, :non_regular}}
      {:error, reason} -> {:error, {path, reason}}
    end
  end
end
