defmodule Ontic.Fleet.Copies.Files do
  @moduledoc """
  The files of this temporary machine, for the one that keeps its copies
  (ontic.platform.copy_files_run). A file goes by its key and never by a path. Each kind of
  file is a module with this behaviour: transcripts, what Claude saved beside one, artifacts, what
  widgets were drawn from, attachments, the databases of Antigravity, and folders of agents.
  """
  alias Ontic.Fleet.Copies.{
    AntigravityStores,
    ArtifactFiles,
    AttachmentFiles,
    FolderArchives,
    PartFiles,
    Pieces,
    Receipts,
    SessionFiles,
    Transcripts
  }

  alias Ontic.Fleet.Served

  # In the order in which they are copied.
  @sources [
    Transcripts,
    SessionFiles,
    ArtifactFiles,
    PartFiles,
    AttachmentFiles,
    AntigravityStores,
    FolderArchives
  ]
  # 1 GiB is hashed in a few seconds, and a reader waits 45.
  @most 256
  # A reader waits 45 seconds for an answer.
  @search_ms 10_000
  @most_bytes 32 * 1024 * 1024

  @type found :: %{path: Path.t(), domain: Served.domain()}
  @type ask :: %{
          keeper: String.t(),
          domains: [Served.domain()],
          skip: MapSet.t(String.t()),
          until: integer()
        }

  @doc "The name under which the receipts and copies of this kind stand."
  @callback kind() :: String.t()

  @doc "Whether `key` is one of this kind."
  @callback key?(String.t()) :: boolean()

  @doc "The file of `key`. It is closed when its domain is not one of `domains`."
  @callback find(String.t(), [Served.domain()]) ::
              {:ok, found()} | {:error, :gone | :closed | :unknown}

  @doc "The key of the next file that waits, `:late` once `late?/1` says so, or nil."
  @callback next(ask()) :: String.t() | :late | nil

  @doc "The names of all kinds."
  @spec kinds() :: [String.t()]
  def kinds, do: Enum.map(@sources, & &1.kind())

  @doc "The name of the kind of `key`, or nil for what is no key."
  @spec kind(term()) :: String.t() | nil
  def kind(key), do: if(source = source(key), do: source.kind())

  @doc "`key` without the sha256 that the key of an artifact ends with."
  @spec without_content(String.t()) :: String.t()
  def without_content(key),
    do: if(ArtifactFiles.key?(key), do: String.replace(key, ~r/:[a-f0-9]{64}\z/, ""), else: key)

  @doc "The file of `key`."
  @spec find(term(), [Served.domain()]) :: {:ok, found()} | {:error, :gone | :closed | :unknown}
  def find(key, domains) do
    case source(key) do
      nil -> {:error, :gone}
      source -> source.find(key, domains)
    end
  end

  @doc """
  The file of `domains` and of `kinds` that waits for `keeper`, without those in `skip`. With
  `more` and no key the search took too long and goes on with the next call.
  """
  @spec next(String.t(), [Served.domain()], [String.t()], [String.t()]) ::
          %{key: String.t() | nil, more: boolean()}
  def next(keeper, domains, skip, kinds) do
    until = now() + @search_ms
    ask = %{keeper: keeper, domains: domains, skip: MapSet.new(skip), until: until}

    case Enum.find_value(@sources, &if(&1.kind() in kinds, do: &1.next(ask))) do
      nil -> %{key: nil, more: false}
      :late -> %{key: nil, more: true}
      key -> %{key: key, more: true}
    end
  end

  @doc "Whether the search of `ask` took too long."
  @spec late?(ask()) :: boolean()
  def late?(ask), do: now() > ask.until

  @doc "How large an artifact or an attachment may be to be copied, in bytes."
  @spec most_bytes() :: pos_integer()
  def most_bytes, do: @most_bytes

  @doc """
  What the file is now: its size, its name and folder, and the sha256 of up to #{@most} pieces
  from piece `from` on. With `size` it says so of the file's first `size` bytes. `at` goes back
  with the receipt: a transcript whose session changed after it waits again.
  """
  @spec look(found(), non_neg_integer(), non_neg_integer() | nil) ::
          {:ok, map()} | {:error, :short | File.posix()}
  def look(%{path: path, domain: domain}, from, size \\ nil) do
    at = Receipts.looked_at()

    with {:ok, %File.Stat{type: :regular, size: now}} <- File.stat(path),
         size = size || now,
         true <- size <= now || {:error, :short},
         {:ok, hashes} <- Pieces.hashes(path, from, size, @most) do
      {:ok,
       %{
         domain: domain,
         name: Path.basename(path),
         folder: path |> Path.dirname() |> Path.basename(),
         size: size,
         pieces: hashes,
         at: at
       }}
    else
      {:error, why} -> {:error, why}
      _no_file -> {:error, :enoent}
    end
  end

  defp source(key) when is_binary(key), do: Enum.find(@sources, & &1.key?(key))
  defp source(_none), do: nil

  defp now, do: System.monotonic_time(:millisecond)
end
