defmodule Ontic.Fleet.Copies.FolderArchives do
  @moduledoc """
  The folders of agents that the owner picked on this temporary machine, for the one that keeps its
  copies (ontic.platform.copy_folders). Each goes as one tar archive with all its paths, under the
  key `folder:ROOT/NAME`, such as `folder:threads/tides--ID`. `Ontic.Fleet.Copies.Check` makes them
  one at a time (`make/1`), and one whose folder changed is made again.

  The domain is that of the project, else of the thread or session (`Folders.owner/1`), else
  personal, which the fewest machines may see.
  """
  @behaviour Ontic.Fleet.Copies.Files

  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.Copies.{Files, Folders, Inventory, Receipt, Room}
  alias Ontic.Ops.Cmd
  alias Ontic.{Paths, Repo}

  @kind "folder"
  # The column of a key holds 255 characters, and a second copy adds some.
  @key ~r/\Afolder:(?:chief|(?:threads|helpers|projects|uploads|archive|boards)\/[A-Za-z0-9][A-Za-z0-9._-]{0,199})\z/
  @make_ms to_timeout(hour: 1)
  @spare 1_000_000_000

  @impl true
  def kind, do: @kind

  @impl true
  def key?(key), do: Regex.match?(@key, key)

  @doc "Whether `folder` has a name that a key can hold."
  @spec fits?(Path.t()) :: boolean()
  def fits?(folder), do: folder |> key() |> key?()

  @doc """
  The archive of `key`, as it was packed last. It is asked for with each piece of a few MB, so it
  does not look at the folder. When that changed since, the check reads another sha256 and it goes
  once more.
  """
  @impl true
  def find("folder:" <> name = key, domains) do
    folder = Path.join(Paths.state_dir(), name)

    with true <- folder in Folders.picked() and packed?(key),
         domain = domain(folder),
         true <- domain in domains || :closed do
      {:ok, %{path: made(key), domain: domain}}
    else
      false -> {:error, :gone}
      :closed -> {:error, :closed}
    end
  end

  @doc "The one that is ready and has no receipt."
  @impl true
  def next(%{keeper: keeper} = ask) do
    known =
      Repo.all(from r in Receipt, where: r.keeper == ^keeper and r.kind == @kind, select: r.key)

    Enum.find_value(all(), fn item ->
      cond do
        Files.late?(ask) -> :late
        item.key in known or item.key in ask.skip or item.domain not in ask.domains -> nil
        made?(item) -> item.key
        true -> nil
      end
    end)
  end

  @doc "Every folder that is picked, as it is now."
  @spec all() :: [Inventory.item()]
  def all do
    for folder <- Folders.picked(), do: item(key(folder), folder, domain(folder))
  end

  @doc "The item of `key` for `folder`. Its stamp changes with each of its files."
  @spec item(String.t(), Path.t(), :work | :personal) :: Inventory.item()
  def item(key, folder, domain) do
    if File.dir?(folder) do
      walk = Folders.walk(folder)
      stamp = :erlang.phash2({walk.files, walk.closed}, 4_294_967_296)
      %{key: key, path: folder, domain: domain, size: Folders.bytes(walk), stamp: stamp}
    else
      Inventory.missed(key, folder, :gone)
    end
  end

  @doc """
  The archive of `item`, made when there is none of it as it is now. `:busy` when somebody writes
  there meanwhile, `:gone` when the folder is no more, and words when it cannot be made.
  """
  @spec make(Inventory.item()) :: {:ok, Path.t()} | {:error, :busy | :gone | String.t()}
  def make(%{key: key, path: folder} = item) do
    now = item(key, folder, item.domain)

    cond do
      now[:why] == :gone ->
        {:error, :gone}

      made?(now) ->
        {:ok, made(key)}

      # Packing one can take minutes, so one that failed waits until something in it changed.
      File.read(failed(key)) == {:ok, to_string(now.stamp)} ->
        {:error, "Ontic could not pack the folder."}

      not room?(now) ->
        {:error, "This machine has too little free disk space to pack the folder."}

      true ->
        pack(now)
    end
  end

  @doc "Puts away all archives."
  @spec clear() :: :ok
  def clear do
    File.rm_rf!(dir())
    :ok
  end

  defp pack(%{key: key, path: folder, stamp: stamp} = item) do
    made = made(key)
    new = "#{made}.#{System.unique_integer([:positive])}-#{System.pid()}.new"
    File.mkdir_p!(dir())
    File.chmod!(dir(), 0o700)
    state = Paths.state_dir()
    list = new <> ".list"

    walk = Folders.walk(folder)

    # Only files by name, so that what is left out never gets in.
    names =
      for {path, _size, _at} <- walk.files, do: [Path.relative_to(path, state), 0]

    File.write!(list, names)

    args = ["-c", "-f", new, "-C", state, "--no-recursion", "--null", "-T", list]

    try do
      with 0 <- walk.closed,
           {:ok, {_out, 0}} <-
             Cmd.run_leaf("tar", args, timeout: @make_ms, stderr_to_stdout: true),
           %{stamp: ^stamp} <- item(key, folder, item.domain),
           :ok <- File.chmod(new, 0o600),
           :ok <- File.rename(new, made),
           :ok <- File.write(made <> ".stamp", to_string(stamp)) do
        {:ok, made}
      else
        _failed ->
          if item(key, folder, item.domain)[:stamp] == stamp do
            File.write!(failed(key), to_string(stamp))
            {:error, "Ontic could not pack the folder."}
          else
            {:error, :busy}
          end
      end
    after
      File.rm(list)
      File.rm(new)
    end
  end

  defp made?(%{key: key, stamp: stamp}),
    do: File.read(made(key) <> ".stamp") == {:ok, to_string(stamp)} and packed?(key)

  defp made?(_gone), do: false

  defp packed?(key), do: File.regular?(made(key))

  defp room?(%{size: size}) do
    free = Room.free()
    free == nil or free > size + @spare
  end

  defp key(folder), do: "folder:" <> Path.relative_to(folder, Paths.state_dir())
  defp made("folder:" <> name), do: Path.join(dir(), String.replace(name, "/", "--") <> ".tar")
  defp failed(key), do: made(key) <> ".failed"
  defp dir, do: Path.join(Paths.state_dir(), "folder-archives")

  defp domain(folder), do: Folders.owner(folder).domain || :personal
end
