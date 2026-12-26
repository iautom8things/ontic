defmodule Ontic.Workers.Placement do
  @moduledoc """
  Moves a patch's finished files into a checkout, or puts everything back.

  Git writes the files into a private folder on the checkout's own disk, so each
  move is one rename. An original goes into the same folder first. If a later
  step fails it comes back as the same file, with its bytes, mode and times. A
  folder with an original that could not come back is never deleted.
  """
  import Bitwise

  @prefix ".ontic-patch-"

  @doc """
  Makes the private folder. It sits in the Git folder, or beside the checkout
  when the Git folder is on another disk. The caller holds the index lock, so
  any other folder of this checkout was left by a run that died.
  """
  def open(%{dir: dir, gitdir: gitdir, root: {disk, _, _}}) do
    base =
      Enum.find(
        [gitdir, Path.dirname(dir)],
        &match?({:ok, %{major_device: ^disk}}, File.lstat(&1))
      )

    key = :crypto.hash(:sha256, dir) |> Base.encode16(case: :lower) |> binary_part(0, 16)
    prefix = "#{@prefix}#{key}-"
    room = base && Path.join(base, prefix <> Ecto.UUID.generate())

    with true <- is_binary(base),
         {:ok, names} <- File.ls(base),
         for(name <- names, String.starts_with?(name, prefix), do: close(Path.join(base, name))),
         :ok <- File.mkdir(room),
         :ok <- File.chmod(room, 0o700),
         :ok <- File.mkdir(new(room)),
         :ok <- File.mkdir(old(room)) do
      {:ok, room}
    else
      _ ->
        if room, do: close(room)

        {:error,
         {:refused,
          "Ontic found no place on the checkout's own disk to prepare the patch. It needs to write to the Git folder, or beside the checkout when the Git folder is on another disk."}}
    end
  end

  def close(room) do
    File.rm_rf(new(room))
    File.rm(Path.join(room, "index"))
    File.rmdir(old(room))
    File.rmdir(room)
  end

  def new(room), do: Path.join(room, "new")
  defp old(room), do: Path.join(room, "old")

  @doc "The files at `paths` as they are now. Any later change to one stops the move."
  def originals(dir, paths) do
    for path <- paths, %{type: :regular} = file <- [look(Path.join(dir, path))], into: %{} do
      {path, file}
    end
  end

  @doc """
  Refuses paths that cannot be read under their folder. Git works from inside
  the checkout, so it can write a file whose full path is too long to open here.
  """
  def reachable(places) do
    if Enum.any?(places, fn {dir, paths} ->
         Enum.any?(paths, &match?(%{type: :unreadable}, look(Path.join(dir, &1))))
       end),
       do:
         refuse(
           "Ontic cannot reach a file in the patch. Its full path is probably too long. Use a checkout with a shorter path, then retry."
         ),
       else: :ok
  end

  @doc """
  What to move, or why the checkout cannot take it. `written` are the paths the
  patch does not delete. Git wrote each one, or a sparse checkout leaves it out
  (`left_out`). A left-out file that is on disk goes, unless it was already
  `skipped` before the patch: Git leaves that one alone.
  """
  def plan(room, %{dir: dir, root: {disk, _, _}}, originals, patch) do
    written = originals(new(room), patch.written)
    unwritten = patch.written -- Map.keys(written)
    originals = Map.drop(originals, unwritten -- (unwritten -- patch.skipped))
    gone = Map.drop(originals, Map.keys(written))
    leaving = MapSet.new(gone, fn {_, file} -> file.inode end)

    spots =
      for path <- Map.keys(written), not is_map_key(originals, path) do
        spot(dir, Path.split(path), leaving, disk)
      end

    taken = for {:taken, path, file} <- spots, do: {Path.relative_to(path, dir), file}

    cond do
      unwritten -- patch.left_out != [] ->
        {:error, :publish_failed}

      written |> Map.values() |> Enum.uniq_by(& &1.inode) |> length() < map_size(written) or
          Enum.any?(taken, &tracked?(dir, &1, patch.tracked)) ->
        refuse(
          "Two names are the same file or folder on this disk, and Git may already track one of them. Change the one in the patch."
        )

      taken != [] ->
        refuse(
          "The patch adds a file where the checkout already has one that Git does not track. Move that file away, then retry."
        )

      :elsewhere in spots or Enum.any?(originals, fn {_, file} -> file.disk != disk end) ->
        refuse("The patch changes a folder on a different disk from the checkout.")

      true ->
        {:ok,
         %{
           room: room,
           dir: dir,
           originals: originals,
           gone: Map.keys(gone),
           new: Map.keys(written)
         }}
    end
  end

  defp refuse(message), do: {:error, {:refused, message}}

  # Files the patch removes and empty folders are no obstacle to a new file.
  defp spot(dir, [name | rest], leaving, disk) do
    path = Path.join(dir, name)

    case look(path) do
      nil -> :free
      %{type: :directory, disk: other} when other != disk -> :elsewhere
      %{type: :directory} when rest != [] -> spot(path, rest, leaving, disk)
      file -> if leaves?(path, file, leaving), do: :free, else: {:taken, path, file}
    end
  end

  # Whether Git tracks what is at `path` under another spelling.
  defp tracked?(dir, {path, %{inode: inode}}, tracked) do
    depth = length(Path.split(path))

    Enum.any?(tracked, fn name ->
      name = name |> Path.split() |> Enum.take(depth) |> Path.join()
      fold(name) == fold(path) and match?(%{inode: ^inode}, look(Path.join(dir, name)))
    end)
  end

  defp tracked?(_dir, _taken, _tracked), do: false

  defp fold(name), do: name |> String.normalize(:nfc) |> String.downcase()

  defp leaves?(path, %{type: :directory}, leaving) do
    case File.ls(path) do
      {:ok, names} ->
        Enum.all?(names, fn name ->
          path = Path.join(path, name)
          leaves?(path, look(path), leaving)
        end)

      _ ->
        false
    end
  end

  defp leaves?(_path, file, leaving),
    do: match?(%{type: :regular}, file) and file.inode in leaving

  @doc """
  Moves the files, then calls `finish` to put the index in place. On
  `:publish_failed` every file is as it was.
  """
  def place(plan, finish) do
    steps = for(path <- plan.gone, do: {:remove, path}) ++ for(path <- plan.new, do: {:put, path})

    {moved, done} =
      Enum.reduce_while(steps, {:ok, []}, fn step, {:ok, done} ->
        case step(step, plan, done) do
          {:ok, done} -> {:cont, {:ok, done}}
          {:error, done} -> {:halt, {:error, done}}
        end
      end)

    cond do
      moved == :ok and finish.() == :ok ->
        File.rm_rf(old(plan.room))
        :ok

      done |> Enum.map(&undo/1) |> Enum.all?() ->
        {:error, :publish_failed}

      true ->
        {:error, :not_restored}
    end
  end

  defp step({:remove, path}, plan, done) do
    with {:ok, done} <- aside(path, plan, done),
         do: {:ok, prune(Path.dirname(path), plan, done)}
  end

  defp step({:put, path}, plan, done) do
    at = Path.join(plan.dir, path)

    with {:ok, done} <-
           if(is_map_key(plan.originals, path),
             do: aside(path, plan, done),
             else: clear(at, done)
           ),
         {:ok, done} <- folders(Path.dirname(path), plan, done),
         do: move(Path.join(new(plan.room), path), at, done)
  end

  defp aside(path, plan, done) do
    at = Path.join(plan.dir, path)

    if look(at) == plan.originals[path],
      do: move(at, Path.join(old(plan.room), "#{length(done)}"), done),
      else: {:error, done}
  end

  defp move(from, to, done) do
    if rename(from, to), do: {:ok, [{:moved, from, to} | done]}, else: {:error, done}
  end

  defp rename(from, to), do: File.lstat(to) == {:error, :enoent} and File.rename(from, to) == :ok

  # Git removes the folders a deletion empties.
  defp prune(".", _plan, done), do: done

  defp prune(path, plan, done) do
    case rmdir(Path.join(plan.dir, path), done) do
      {:ok, done} -> prune(Path.dirname(path), plan, done)
      {:error, done} -> done
    end
  end

  defp clear(path, done) do
    with %{type: :directory} <- look(path), {:ok, names} <- File.ls(path) do
      names
      |> Enum.reduce(done, fn name, done -> path |> Path.join(name) |> clear(done) |> elem(1) end)
      |> then(&rmdir(path, &1))
    else
      nil -> {:ok, done}
      _ -> {:error, done}
    end
  end

  # Only ever removes an empty folder.
  defp rmdir(path, done) do
    with %{type: :directory, mode: mode} <- look(path), :ok <- File.rmdir(path) do
      {:ok, [{:removed, path, mode} | done]}
    else
      _ -> {:error, done}
    end
  end

  defp folders(".", _plan, done), do: {:ok, done}

  defp folders(path, plan, done) do
    at = Path.join(plan.dir, path)

    with {:ok, done} <- folders(Path.dirname(path), plan, done) do
      case File.mkdir(at) do
        :ok -> {:ok, [{:made, at} | done]}
        {:error, :eexist} -> {:ok, done}
        _ -> {:error, done}
      end
    end
  end

  defp undo({:moved, from, to}), do: rename(to, from)
  defp undo({:removed, path, mode}), do: File.mkdir(path) == :ok and File.chmod(path, mode) == :ok

  defp undo({:made, path}) do
    File.rmdir(path)
    true
  end

  defp look(path) do
    case File.lstat(path, time: :posix) do
      {:ok, stat} ->
        %{
          type: stat.type,
          disk: stat.major_device,
          inode: stat.inode,
          mode: stat.mode &&& 0o7777,
          size: stat.size,
          mtime: stat.mtime
        }

      {:error, reason} when reason in [:enoent, :enotdir] ->
        nil

      _ ->
        %{type: :unreadable, disk: nil}
    end
  end

  @doc """
  The bytes of a Git index with the present change time of each file at `paths`.
  A rename gives a file a new one, and Git would then take the file for edited.
  `git update-index --refresh` would run every clean filter to find out.
  """
  def restamp(<<"DIRC", version::32, count::32, rest::binary>>, dir, paths, oid_size) do
    times =
      for path <- paths,
          {:ok, stat} <- [File.lstat(Path.join(dir, path), time: :posix)],
          into: %{},
          do: {path, stat.ctime}

    {entries, {_, rest}} =
      Enum.map_reduce(1..count//1, {"", rest}, fn _, {last, rest} ->
        entry(version, last, rest, times, oid_size)
      end)

    extensions = byte_size(rest) - oid_size
    <<extensions::binary-size(extensions), sum::binary>> = rest
    body = IO.iodata_to_binary(["DIRC", <<version::32, count::32>>, entries, extensions])

    # Zeros mean index.skipHash.
    if sum == <<0::size(oid_size)-unit(8)>>,
      do: body <> sum,
      else: body <> :crypto.hash(if(oid_size == 20, do: :sha, else: :sha256), body)
  end

  defp entry(version, last, data, times, oid_size) do
    <<_::binary-size(40 + oid_size), _::1, extended::1, _::14, _::binary>> = data
    fixed = 42 + oid_size + 2 * extended
    <<_::binary-size(fixed), tail::binary>> = data
    {name, size} = name(version, last, tail, fixed)
    <<ctime::binary-8, kept::binary-size(size - 8), rest::binary>> = data

    ctime =
      case times do
        %{^name => time} -> <<time::32, 0::32>>
        _ -> ctime
      end

    {[ctime, kept], {name, rest}}
  end

  # Version 4 stores how much of the last name to drop and what to add.
  defp name(4, last, tail, fixed) do
    {drop, rest} = varint(tail, 0)
    [added, _] = :binary.split(rest, <<0>>)
    name = binary_part(last, 0, byte_size(last) - drop) <> added
    {name, fixed + byte_size(tail) - byte_size(rest) + byte_size(added) + 1}
  end

  defp name(_version, _last, tail, fixed) do
    [name, _] = :binary.split(tail, <<0>>)
    {name, fixed + byte_size(name) + 8 &&& -8}
  end

  defp varint(<<0::1, n::7, rest::binary>>, acc), do: {(acc <<< 7) + n, rest}
  defp varint(<<1::1, n::7, rest::binary>>, acc), do: varint(rest, (acc <<< 7) + n + 1)
end
