defmodule Ontic.Evals.Carried do
  @moduledoc """
  The evidence of a trial on its way to the machine that asked for it. `pack/1` screens it for
  secrets before it leaves, as the diff of a thread is screened. What a diff would hide, what is
  no text and what is too large stays behind and is named. `keep!/2` writes it down over there,
  laid out as `Ontic.Evals.Room.keep!/5` leaves it.
  """

  alias Ontic.Evals.Room
  alias Ontic.Secrets
  alias Ontic.Tools.Thread

  @texts ["reply.md", "calls.jsonl", "changes.diff", "changes.missing"]
  @text_bytes 1024 * 1024
  @file_bytes 256 * 1024
  @files_bytes 2 * 1024 * 1024
  @files 50

  @doc "The evidence in `folder` as it may leave this machine."
  @spec pack(Path.t()) :: map()
  def pack(folder) do
    {texts, left} =
      for name <- @texts,
          {:ok, text} <- [File.read(Path.join(folder, name))],
          reduce: {%{}, []} do
        {texts, left} ->
          {text, hidden} = if name == "changes.diff", do: shown(text), else: {text, []}

          case screened(text, @text_bytes) do
            {:ok, text} -> {Map.put(texts, name, text), left ++ hidden}
            {:error, why} -> {texts, left ++ hidden ++ [left(name, why)]}
          end
      end

    {files, left} = files(Path.join(folder, "files"), left)
    %{"texts" => texts, "files" => files, "left_out" => Enum.uniq(left)}
  end

  defp left(path, why), do: %{"path" => path, "why" => why}

  defp files(root, left) do
    {files, left, _bytes} =
      for path <- regular(root), reduce: {%{}, left, 0} do
        {files, left, bytes} ->
          room = min(@file_bytes, @files_bytes - bytes)

          with {:ok, text} <- file(root, path, map_size(files), room) do
            {Map.put(files, path, text), left, bytes + byte_size(text)}
          else
            {:error, why} -> {files, left ++ [left(path, why)], bytes}
          end
      end

    {files, left}
  end

  # A link the agent made is no file of the room.
  defp regular(root) do
    for path <- Path.wildcard(Path.join(root, "**"), match_dot: true),
        match?({:ok, %{type: :regular}}, File.lstat(path)),
        do: Path.relative_to(path, root)
  end

  defp file(root, path, count, bytes) do
    cond do
      secret?(path) -> {:error, "It may hold secrets."}
      count >= @files -> {:error, "There are too many files."}
      true -> with {:ok, text} <- read(Path.join(root, path), bytes), do: screened(text, bytes)
    end
  end

  defp read(path, bytes) do
    case File.stat(path) do
      {:ok, %{size: size}} when size <= bytes -> File.read(path)
      _larger -> {:error, "It is too large."}
    end
  end

  defp secret?(path), do: Thread.secret_name?("/room/" <> path)

  defp screened(text, bytes) do
    cond do
      byte_size(text) > bytes -> {:error, "It is too large."}
      not String.valid?(text) or String.contains?(text, <<0>>) -> {:error, "It is no text."}
      true -> screen(text)
    end
  end

  defp screen(text) do
    case Secrets.screen(text) do
      :clean -> {:ok, text}
      {:found, findings} -> {:ok, Secrets.redact(text, findings)}
      {:error, _reason} -> {:error, "Ontic could not check it for secrets."}
    end
  end

  # The diff without the files it may not show. A line of a file starts with a sign of its own,
  # so only a header stands at the edge.
  defp shown(diff) do
    {parts, hidden} =
      diff
      |> String.split(~r/^(?=diff --git )/m, trim: true)
      |> Enum.split_with(&(path(&1) != nil and not secret?(path(&1))))

    {Enum.join(parts),
     for(part <- hidden, do: left(path(part) || "a file", "It may hold secrets."))}
  end

  defp path(part) do
    case Regex.run(~r{\Adiff --git a/(?:before|files)/(.+) b/(?:before|files)/\1\n}, part) do
      [_, path] -> path
      nil -> nil
    end
  end

  @doc """
  Writes what `pack/1` made into `folder` and answers the digest of its texts, or nil when it
  is no evidence. A path that leads out of the folder is left out.
  """
  @spec keep!(Path.t(), term()) :: String.t() | nil
  def keep!(folder, %{"texts" => %{} = texts, "files" => %{} = files} = carried) do
    File.rm_rf!(folder)
    File.mkdir_p!(Path.join(folder, "files"))
    texts = for name <- @texts, text = texts[name], is_binary(text), do: {name, text}
    for {name, text} <- texts, do: File.write!(Path.join(folder, name), text)

    for {path, text} <- files, is_binary(text), {:ok, path} <- [Path.safe_relative(path)] do
      path = Path.join([folder, "files", path])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
    end

    beside = Map.take(carried, ["left_out", "unanswered"])
    File.write!(Path.join(folder, "beside.json"), Jason.encode!(beside))
    texts |> Enum.map(&elem(&1, 1)) |> Room.digest()
  end

  def keep!(_folder, _none), do: nil

  @doc "The tools the task had no answer for in the trial whose evidence is in `folder`."
  @spec unanswered(Path.t()) :: [String.t()]
  def unanswered(folder), do: for("" <> _ = tool <- beside(folder)["unanswered"] || [], do: tool)

  @doc "What stayed on the other machine, each with its path and why."
  @spec left_out(Path.t()) :: [%{path: String.t(), why: String.t()}]
  def left_out(folder) do
    for %{"path" => "" <> _ = path, "why" => "" <> _ = why} <- beside(folder)["left_out"] || [],
        do: %{path: path, why: why}
  end

  defp beside(folder) do
    with {:ok, text} <- File.read(Path.join(folder, "beside.json")),
         {:ok, %{} = beside} <- Jason.decode(text) do
      beside
    else
      _none -> %{}
    end
  end
end
