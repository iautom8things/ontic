defmodule Ontic.Fleet.Copies.Inventory do
  @moduledoc """
  Every file of this temporary machine that would go with it, for the check before its end
  (ontic.platform.copy_check). It reads names, sizes and times, and no content.

  An item has a `path`, a `domain` and a `stamp` that changes with the file. One that is not
  copied has `why` instead: `gone`, `large`, `closed` or `unknown`, a domain that nothing tells.
  """
  alias Ontic.Fleet.Copies.{
    AntigravityStores,
    ArtifactFiles,
    AttachmentFiles,
    FolderArchives,
    KeptFile,
    PartFiles,
    Pieces
  }

  alias Ontic.Fleet.Copies.{SessionFiles, Transcripts}

  @type item :: %{
          required(:key) => String.t(),
          required(:path) => Path.t() | nil,
          required(:domain) => :work | :personal | nil,
          required(:size) => non_neg_integer(),
          optional(:stamp) => term(),
          optional(:why) => atom(),
          optional(:place) => String.t() | nil
        }

  @doc "All of them as they are now."
  @spec all() :: [item()]
  def all do
    transcripts = Transcripts.all()
    stores = AntigravityStores.all()

    with_transcript(transcripts, stores) ++
      SessionFiles.all(transcripts) ++
      ArtifactFiles.all() ++
      PartFiles.all() ++ AttachmentFiles.all() ++ stores ++ FolderArchives.all()
  end

  # A conversation of Antigravity can have only its database, and then that one counts.
  defp with_transcript(transcripts, stores) do
    stores = MapSet.new(stores, fn %{key: "store:" <> id} -> "antigravity:" <> id end)
    Enum.reject(transcripts, &(&1[:why] == :gone and &1.key in stores))
  end

  @doc "The item for the file `key` at `path`."
  @spec file(String.t(), Path.t(), :work | :personal) :: item()
  def file("store:" <> _ = key, path, domain), do: AntigravityStores.item(key, path, domain)
  def file("folder:" <> _ = key, path, domain), do: FolderArchives.item(key, path, domain)

  def file(key, path, domain) do
    case File.stat(path, time: :posix) do
      {:ok, %File.Stat{type: :regular} = stat} ->
        stamp = {stat.size, stat.mtime, stat.inode}
        %{key: key, path: path, domain: domain, size: stat.size, stamp: stamp}

      _gone ->
        missed(key, path, :gone)
    end
  end

  @doc "The item for a file that is not copied."
  @spec missed(String.t(), Path.t() | nil, atom(), String.t() | nil) :: item()
  def missed(key, path, why, place \\ nil) do
    size = with "/" <> _ <- path, {:ok, stat} <- File.stat(path), do: stat.size, else: (_ -> 0)
    %{key: key, path: path, domain: nil, size: size, why: why, place: place}
  end

  @doc "`item`, or that it is too large to be copied."
  @spec up_to(pos_integer(), item()) :: item()
  def up_to(most, %{stamp: _, size: size} = item) when size > most,
    do: missed(item.key, item.path, :large)

  def up_to(_most, item), do: item

  @doc """
  Reads `item` whole and answers its key and the sha256 that a copy of just this content has.
  It pauses after each piece as long as the piece took, so that it takes half of a disk at most.
  """
  @spec read(item()) :: {:ok, String.t(), String.t()} | {:error, atom() | String.t()}
  def read(%{key: "artifact:" <> _ = key, path: path, size: size} = item) do
    with {:ok, bytes} <- File.read(path),
         true <- byte_size(bytes) == size || {:error, :short} do
      pieces = for n <- 0..(Pieces.count(size) - 1)//1, do: bytes |> part(n, size) |> Pieces.sha()
      {:ok, ArtifactFiles.key(key, bytes), sha(item, pieces)}
    end
  end

  # What is copied is the clean copy.
  def read(%{key: "store:" <> _} = item) do
    with {:ok, path} <- AntigravityStores.make(item),
         {:ok, %File.Stat{size: size}} <- File.stat(path),
         do: whole(%{item | path: path, size: size})
  end

  def read(%{key: "folder:" <> _} = item) do
    with {:ok, path} <- FolderArchives.make(item),
         {:ok, %File.Stat{size: size}} <- File.stat(path),
         do: whole(%{item | path: path, size: size})
  end

  def read(item), do: whole(item)

  defp whole(%{key: key, path: path, size: size} = item) do
    0..(Pieces.count(size) - 1)//1
    |> Enum.reduce_while({:ok, []}, fn n, {:ok, hashes} ->
      {us, read} = :timer.tc(fn -> Pieces.hashes(path, n, size, 1) end)
      Process.sleep(div(us, 1000))

      case read do
        {:ok, [hash]} -> {:cont, {:ok, [hash | hashes]}}
        {:error, why} -> {:halt, {:error, why}}
      end
    end)
    |> then(&with({:ok, hashes} <- &1, do: {:ok, key, sha(item, Enum.reverse(hashes))}))
  end

  defp part(bytes, n, size),
    do: binary_part(bytes, n * Pieces.bytes(), Pieces.length(n, size))

  # As `KeptFile.keep!/4` counts it.
  defp sha(%{key: key, path: path, size: size}, pieces) do
    Pieces.sha(
      KeptFile.text(%{
        harness: if(Transcripts.key?(key), do: Transcripts.harness(key)),
        name: Path.basename(path),
        folder: path |> Path.dirname() |> Path.basename(),
        size: size,
        pieces: pieces
      })
    )
  end
end
