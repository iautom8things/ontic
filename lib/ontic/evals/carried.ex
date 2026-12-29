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
  @bytes %{"texts" => 512 * 1024, "files" => 256 * 1024}
  # As JSON. A new tunnel gives one answer 135 seconds.
  @all_bytes 2 * 1024 * 1024
  @files 50
  @named 100

  @doc "The evidence in `folder` as it may leave this machine."
  @spec pack(Path.t()) :: map()
  def pack(folder) do
    root = Path.join(folder, "files")
    texts = for name <- @texts, File.exists?(Path.join(folder, name)), do: {"texts", folder, name}
    files = for path <- regular(root), do: {"files", root, path}
    none = {%{"texts" => %{}, "files" => %{}}, [], @all_bytes}

    {packed, left, _room} =
      Enum.reduce(texts ++ files, none, fn {kind, root, path}, {packed, left, room} ->
        with :ok <- allowed(kind, path, map_size(packed["files"])),
             {:ok, text} <- read(Path.join(root, path), @bytes[kind]),
             {text, hidden} =
               if({kind, path} == {"texts", "changes.diff"}, do: shown(text), else: {text, []}),
             {:ok, text, bytes} <- screened(text, room) do
          {put_in(packed, [kind, path], text), left ++ hidden, room - bytes}
        else
          {:error, why} -> {packed, left ++ [left(path, why)], room}
        end
      end)

    Map.put(packed, "left_out", left |> Enum.uniq() |> named())
  end

  defp left(path, why), do: %{"path" => path, "why" => why}

  defp named(left) do
    case Enum.split(left, @named) do
      {left, []} -> left
      {left, more} -> left ++ [left("#{length(more)} more", "The list is too long.")]
    end
  end

  defp allowed("files", path, count) do
    cond do
      secret?(path) -> {:error, "It may hold secrets."}
      count >= @files -> {:error, "There are too many files."}
      true -> :ok
    end
  end

  defp allowed("texts", _name, _count), do: :ok

  # A link the agent made is no file of the room.
  defp regular(root) do
    for path <- Path.wildcard(Path.join(root, "**"), match_dot: true),
        match?({:ok, %{type: :regular}}, File.lstat(path)),
        do: Path.relative_to(path, root)
  end

  defp read(path, bytes) do
    case File.stat(path) do
      {:ok, %{size: size}} when size <= bytes -> File.read(path)
      _larger -> {:error, "It is too large."}
    end
  end

  defp secret?(path), do: Thread.secret_name?("/room/" <> path)

  # The text as it may leave, with the bytes it takes on the way.
  defp screened(text, room) do
    with true <- String.valid?(text) and not String.contains?(text, <<0>>),
         {:ok, text} <- screen(text),
         bytes when bytes <= room <- text |> Jason.encode!() |> byte_size() do
      {:ok, text, bytes}
    else
      false -> {:error, "It is no text."}
      {:error, why} -> {:error, why}
      _larger -> {:error, "It is too large."}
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
  is no evidence. A path that leads out of the folder or cannot be written is left out.
  """
  @spec keep!(Path.t(), term()) :: String.t() | nil
  def keep!(folder, %{"texts" => %{} = texts, "files" => %{} = files} = carried) do
    File.rm_rf!(folder)
    File.mkdir_p!(Path.join(folder, "files"))
    texts = for name <- @texts, text = texts[name], is_binary(text), do: {name, text}
    for {name, text} <- texts, do: File.write!(Path.join(folder, name), text)

    for {path, text} <- files, is_binary(text), {:ok, path} <- [Path.safe_relative(path)] do
      path = Path.join([folder, "files", path])
      with :ok <- File.mkdir_p(Path.dirname(path)), do: File.write(path, text)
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
