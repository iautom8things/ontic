defmodule Ontic.Fleet.Copies.KeptFile do
  @moduledoc """
  A file this machine keeps for a temporary one (ontic.platform.copy_transcripts). Each piece
  (`Ontic.Fleet.Copies.Pieces`) is a compressed file of its own under
  `Ontic.Paths.copies_dir/1`. What makes them one file is its list, a row of
  `Ontic.Fleet.Copies.Kept`: the name, the size and the sha256 of each piece.

  A piece is on the disk before the list names it. A piece that no list names yet is used when
  the run goes on. Nothing here deletes one.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.Copies.{Kept, Pieces}
  alias Ontic.Fleet.Unpack
  alias Ontic.{Paths, Repo}
  alias Ontic.Repo.Dialect

  @copies 5

  @type contents :: %{
          harness: String.t() | nil,
          domain: :work | :personal,
          name: String.t(),
          folder: String.t(),
          size: non_neg_integer(),
          pieces: [String.t()]
        }

  @doc "The list of `key` that this machine keeps for `machine`, or nil."
  @spec list(String.t(), String.t(), String.t()) :: contents() | nil
  def list(machine, kind, key) do
    row =
      Repo.one(from k in Kept, where: k.machine == ^machine and k.kind == ^kind and k.key == ^key)

    if row do
      body = Jason.decode!(row.body)

      %{
        harness: body["harness"],
        domain: row.domain,
        name: body["name"],
        folder: body["folder"],
        size: body["size"],
        pieces: body["pieces"]
      }
    end
  end

  @doc """
  The copies of `key`, the oldest first, each with the key it stands under. A file that was
  changed and not only longer gets another copy beside the first: `key`, then `key#2` and so on,
  #{@copies} at most.
  """
  @spec copies(String.t(), String.t(), String.t()) :: [{String.t(), contents()}]
  def copies(machine, kind, key) do
    for name <- names(key), list = list(machine, kind, name), do: {name, list}
  end

  @doc "The key for one more copy of `key`, or nil when there are #{@copies}."
  @spec beside(String.t(), String.t(), String.t()) :: String.t() | nil
  def beside(machine, kind, key),
    do: Enum.find(names(key), &(list(machine, kind, &1) == nil))

  defp names(key), do: [key | for(n <- 2..@copies, do: "#{key}##{n}")]

  @doc """
  Keeps `list`, whose pieces are all here, and waits until the disk has it. Answers the sha256
  of its text, which both machines get from the same file.
  """
  @spec keep!(String.t(), String.t(), String.t(), contents()) :: String.t()
  def keep!(machine, kind, key, list) do
    sync_dir!(dir(machine, kind, key))
    text = text(list)
    sha = Pieces.sha(text)

    Repo.insert!(
      %Kept{
        machine: machine,
        kind: kind,
        key: key,
        domain: list.domain,
        version: to_string(list.size),
        sha256: sha,
        body: text,
        at: DateTime.utc_now()
      },
      on_conflict: {:replace, [:domain, :version, :sha256, :body, :at]},
      conflict_target: [:machine, :kind, :key]
    )

    Dialect.flush!(Repo)
    sha
  end

  @doc "How many bytes the files of `kinds` are that this machine keeps for others, before it packed them."
  @spec total([String.t()]) :: non_neg_integer()
  def total(kinds) do
    Repo.one(
      from k in Kept,
        where: k.kind in ^kinds,
        select: type(sum(fragment("CAST(? AS BIGINT)", k.version)), :integer)
    ) || 0
  end

  @doc "As `total/1`, for each machine whose files or records are kept here."
  @spec by_machine([String.t()]) :: [{String.t(), non_neg_integer()}]
  def by_machine(kinds) do
    files =
      from(k in Kept,
        where: k.kind in ^kinds,
        group_by: k.machine,
        select: {k.machine, type(sum(fragment("CAST(? AS BIGINT)", k.version)), :integer)}
      )
      |> Repo.all()
      |> Map.new()

    for machine <-
          Repo.all(from k in Kept, distinct: true, order_by: k.machine, select: k.machine),
        do: {machine, files[machine] || 0}
  end

  @doc "The text of a list. The order of its fields is fixed, so that its sha256 is too."
  @spec text(contents()) :: String.t()
  def text(list) do
    Jason.encode!(
      Jason.OrderedObject.new(
        harness: list.harness,
        name: list.name,
        folder: list.folder,
        size: list.size,
        pieces: list.pieces
      )
    )
  end

  @doc "Piece `n` as it is here, or nil when it is missing or damaged."
  @spec piece(String.t(), String.t(), String.t(), non_neg_integer()) :: binary() | nil
  def piece(machine, kind, key, n) do
    with {:ok, packed} <- File.read(path(machine, kind, key, n)),
         do: unpack(packed),
         else: (_ -> nil)
  end

  @doc "Whether there is a piece `n` here."
  @spec piece?(String.t(), String.t(), String.t(), non_neg_integer()) :: boolean()
  def piece?(machine, kind, key, n), do: File.regular?(path(machine, kind, key, n))

  @doc "Puts piece `n` on the disk, in place of a shorter one."
  @spec put_piece!(String.t(), String.t(), String.t(), non_neg_integer(), binary()) :: :ok
  def put_piece!(machine, kind, key, n, bytes) do
    path = path(machine, kind, key, n)
    dir = Path.dirname(path)
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    partial = path <> ".partial"
    {:ok, file} = :file.open(partial, [:write, :raw, :binary])

    try do
      :ok = :file.change_mode(partial, 0o600)
      :ok = :file.write(file, pack(bytes))
      :ok = :file.sync(file)
    after
      :file.close(file)
    end

    File.rename!(partial, path)
  end

  @doc "The file as it was, piece by piece. Raises when one is missing or its sha256 differs."
  @spec stream!(String.t(), String.t(), String.t()) :: Enumerable.t()
  def stream!(machine, kind, key) do
    %{size: size, pieces: hashes} = list(machine, kind, key)

    hashes
    |> Stream.with_index()
    |> Stream.map(fn {sha, n} ->
      length = Pieces.length(n, size)

      # A run that broke off can have left a longer last piece than the list names.
      with <<piece::binary-size(^length), _later::binary>> <- piece(machine, kind, key, n),
           ^sha <- Pieces.sha(piece) do
        piece
      else
        _missing_or_damaged -> raise "piece #{n} of #{key} of #{machine} is missing or damaged"
      end
    end)
  end

  @doc "Whether every piece of the file is here as it was. It reads them all."
  @spec whole?(String.t(), String.t(), String.t()) :: boolean()
  def whole?(machine, kind, key) do
    machine |> stream!(kind, key) |> Stream.run()
    true
  rescue
    _missing_or_damaged in RuntimeError -> false
  end

  @doc "`bytes` packed, as they are stored and as they go over the link."
  @spec pack(binary()) :: binary()
  def pack(bytes), do: bytes |> :zstd.compress() |> IO.iodata_to_binary()

  @doc "The piece that `pack/1` packed, or nil when it is damaged or longer than a piece."
  @spec unpack(binary()) :: binary() | nil
  def unpack(packed) do
    case Unpack.zstd(packed, Pieces.bytes()) do
      {:ok, piece} -> piece
      _damaged_or_longer -> nil
    end
  end

  defp path(machine, kind, key, n), do: Path.join(dir(machine, kind, key), "#{n}.zst")

  # A key has a plain form (`Ontic.Fleet.Copies.Files.kind/1`), and no colon goes into a name.
  defp dir(machine, kind, key),
    do: Path.join([Paths.copies_dir(machine) | Enum.dedup([kind | String.split(key, ":")])])

  # So that the names of the new pieces outlive a power cut too.
  defp sync_dir!(dir) do
    with {:ok, handle} <- :file.open(dir, [:read, :raw, :directory]) do
      try do
        :ok = :file.sync(handle)
      after
        :file.close(handle)
      end
    end
  end
end
