defmodule Ontic.Fleet.Copies.Unpacked do
  @moduledoc """
  The conversations of a retired machine's threads, as files that the readers of each program
  read (ontic.platform.copy_archive). A conversation stays packed until somebody reads it. Then
  `file/1` writes its file, and `sweep/1` deletes that file again after a week. The copy it
  came from stays.

  It knows no link and no other machine, so that agents' tools can read through it.
  """
  require Logger

  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.Copies.{Kept, KeptFile}
  alias Ontic.{Paths, Repo}
  alias Ontic.Sessions.Session

  @week_s 7 * 24 * 60 * 60

  @doc "Where the conversation `id` of `harness` stands once it is unpacked, and the copy it comes from."
  @spec pointer(String.t(), String.t() | nil, String.t() | nil) :: map()
  def pointer(machine, harness, id) when is_binary(harness) and is_binary(id) do
    {kind, key, ending} =
      if harness == "antigravity",
        do: {"antigravity_store", "store:#{id}", ".db"},
        else: {"transcript", "#{harness}:#{id}", ".jsonl"}

    %{
      "harness" => harness,
      "from" => machine,
      "kept" => %{"machine" => machine, "kind" => kind, "key" => key},
      "external_path" => Path.join(dir(machine), "#{harness}-#{Path.basename(id)}#{ending}")
    }
  end

  def pointer(machine, _harness, _none), do: %{"from" => machine}

  @doc "The folder of the unpacked files of `machine`."
  @spec dir(String.t()) :: Path.t()
  def dir(machine), do: Path.join(root(), machine)

  @doc "`session` with the file of its conversation in its place, when that is kept packed here."
  @spec file(Session.t() | nil) :: Session.t() | nil
  def file(%Session{pointer: %{"kept" => kept, "external_path" => path}} = session) do
    unpack(kept, path)
    session
  end

  def file(session), do: session

  @doc "Whether the conversation of `session` is kept here."
  @spec kept?(Session.t() | nil) :: boolean()
  def kept?(%Session{pointer: %{"kept" => kept}}), do: newest(kept) != nil
  def kept?(_session), do: false

  @doc "Where the file `name` of the artifact `id` stands once it is unpacked, from its copy `sha`."
  @spec artifact(String.t(), String.t(), String.t(), String.t()) :: Path.t()
  def artifact(machine, id, sha, name),
    do: Path.join([dir(machine), "artifact", id, sha, Path.basename(name)])

  @doc "Unpacks the file of an artifact when `path` is the place of one and it is not there."
  @spec at(Path.t()) :: :ok
  def at(path) do
    with [machine, "artifact", id, sha, _name] <- path |> Path.relative_to(root()) |> Path.split(),
         false <- File.regular?(path) do
      unpack(
        %{"machine" => machine, "kind" => "artifact", "key" => "artifact:#{id}:#{sha}"},
        path
      )
    end

    :ok
  end

  @doc "Unpacks what the part `name` of `session` was drawn from to `path`, where a copy is kept."
  @spec part(String.t(), String.t(), Path.t()) :: :ok
  def part(session, name, path) do
    key = "part:#{session}:#{name}"

    if machine =
         Repo.one(
           from k in Kept, where: k.kind == "part" and k.key == ^key, select: k.machine, limit: 1
         ),
       do: unpack(%{"machine" => machine, "kind" => "part", "key" => key}, path)

    :ok
  end

  # Two readers can come at once, so each writes a file of its own first.
  defp unpack(%{"machine" => machine, "kind" => kind} = kept, path) do
    cond do
      File.regular?(path) ->
        File.touch(path)

      key = newest(kept) ->
        File.mkdir_p!(Path.dirname(path))
        File.chmod!(Path.dirname(path), 0o700)
        part = "#{path}.#{System.unique_integer([:positive])}"

        try do
          File.touch!(part)
          File.chmod!(part, 0o600)
          machine |> KeptFile.stream!(kind, key) |> Enum.into(File.stream!(part))
          File.rename!(part, path)
        rescue
          error ->
            File.rm(part)
            Logger.warning("Could not unpack #{key} of #{machine}: #{Exception.message(error)}")
        end

      true ->
        :none
    end
  end

  # The last copy of a file that was changed, and not only longer, is the one it ended as.
  defp newest(%{"machine" => machine, "kind" => kind, "key" => key}) do
    with {key, _list} <- machine |> KeptFile.copies(kind, key) |> List.last(), do: key
  end

  @doc "Deletes the unpacked files that nobody read for a week. Their copies stay."
  @spec sweep(integer()) :: :ok
  def sweep(now \\ System.os_time(:second)) do
    for path <- Path.wildcard(Path.join(root(), "**")),
        {:ok, %{type: :regular, mtime: mtime}} <- [File.stat(path, time: :posix)],
        mtime < now - @week_s,
        do: File.rm(path)

    :ok
  end

  @doc "The name its program gave the file of `session`, or nil."
  @spec name(Session.t() | nil) :: String.t() | nil
  def name(%Session{pointer: %{"kept" => %{"machine" => machine, "kind" => kind} = kept}}) do
    with key when is_binary(key) <- newest(kept), do: KeptFile.list(machine, kind, key).name
  end

  def name(_session), do: nil

  defp root, do: Path.join(Paths.state_dir(), "unpacked")
end
