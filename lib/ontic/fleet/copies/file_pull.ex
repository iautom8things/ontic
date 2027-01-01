defmodule Ontic.Fleet.Copies.FilePull do
  @moduledoc """
  Takes one file of a temporary machine, such as a transcript, to this one, which keeps its copies
  (ontic.platform.copy_transcripts, ontic.platform.copy_files):

    1. It asks for the size of the file and the sha256 of its pieces, from the last whole piece
       that it has on. That one has to be as it was.
    2. It fetches each piece that is not here yet, checks it and puts it on the disk.
    3. It stores the list of the pieces, and only then sends the receipt.

  A run that breaks off goes on with the pieces that are missing. The file may grow meanwhile:
  the copy is of the size it had at the start. When what was copied before has changed, the file
  gets a second copy beside the first, which stays as it was (`KeptFile.copies/3`).
  `Ontic.Fleet.Copies.Run` says which file is next.
  """
  alias Ontic.Fleet.{Answer, Peer, Protocol, Served, Store}
  alias Ontic.Fleet.Copies.{Files, KeptFile, Pieces, Transcripts}
  alias Ontic.Instances

  @doc """
  Takes what is new of the file `key` on `machine`. Answers how many bytes came over the link.
  With `whole?` it compares all pieces and not only the last ones, as a check there asks for.
  """
  @spec run(String.t(), String.t(), boolean()) ::
          {:ok, non_neg_integer()} | {:error, :skipped | :gone | :changed | String.t()}
  def run(machine, key, whole? \\ false) do
    with kind when is_binary(kind) <- Files.kind(key),
         %{status: :online} = peer <- Store.get(machine),
         true <- Store.opens?(peer) and Protocol.knows?(peer, :copy_next),
         true <- Instances.accepts_offload?(machine) do
      {:ok, take(machine, key, List.last(KeptFile.copies(machine, kind, key)), whole?)}
    else
      _off_older_or_not_kept -> {:error, :skipped}
    end
  catch
    {:stop, why} -> {:error, why}
  end

  @doc """
  The file of `machine` that waits, without those in `skip`, or nil. With `more` and no
  key the other machine still searches.
  """
  @spec next(String.t(), [String.t()]) ::
          {:ok, %{key: String.t() | nil, more: boolean(), whole: boolean()}}
          | {:error, :skipped | String.t()}
  def next(machine, skip) do
    case machine |> ask("next", %{skip: skip, kinds: Files.kinds()}) |> Jason.decode() do
      {:ok, %{"key" => key, "more" => more} = next}
      when (is_nil(key) or is_binary(key)) and is_boolean(more) ->
        {:ok, %{key: key, more: more, whole: next["whole"] == true}}

      _other ->
        {:error, unreadable(machine)}
    end
  catch
    {:stop, :gone} -> {:error, unreadable(machine)}
    {:stop, why} -> {:error, why}
  end

  defp take(machine, key, nil, _whole?), do: copy(machine, key, key, nil, 0)

  # What is not the same file any more gets a copy of its own, and the one before stays.
  defp take(machine, key, {as, kept}, whole?) do
    from = if whole?, do: 0, else: from(machine, key, as, kept)
    copy(machine, key, as, kept, from)
  catch
    :other_file ->
      as =
        KeptFile.beside(machine, Files.kind(key), key) ||
          throw({:stop, "#{key} of #{machine} was changed too often to keep each copy."})

      copy(machine, key, as, nil, 0)
  end

  # The last whole piece is asked for again, and has to be the same. With one missing here, the
  # run goes on from there.
  defp from(machine, key, as, kept) do
    kind = Files.kind(key)
    whole = div(kept.size, Pieces.bytes())
    missing = Enum.find(0..(whole - 1)//1, &(not KeptFile.piece?(machine, kind, as, &1)))
    max((missing || whole) - 1, 0)
  end

  # `as` is the key of the copy here. Answers how many bytes came over the link.
  defp copy(machine, key, as, kept, from) do
    look = look(machine, key, from, nil)
    if kept && look.size < kept.size, do: throw(:other_file)

    before = if kept, do: Enum.take(kept.pieces, from), else: []
    {hashes, bytes} = pieces(machine, key, {as, kept}, look, from)
    list = %{look | pieces: before ++ hashes}
    sha = KeptFile.keep!(machine, Files.kind(key), as, list)
    ask(machine, "receipt", %{key: key, size: list.size, sha256: sha, at: look.at})
    bytes
  end

  # One look names at most some pieces. The next one asks of the same size.
  defp pieces(machine, key, copy, look, from) do
    unless look.pieces != [] or look.size == 0, do: throw({:stop, unreadable(machine)})

    bytes =
      look.pieces
      |> Enum.with_index(from)
      |> Enum.map(fn {sha, n} -> piece(machine, key, copy, look.size, n, sha) end)
      |> Enum.sum()

    next = from + length(look.pieces)

    if next < Pieces.count(look.size) do
      more = look(machine, key, next, look.size)
      {hashes, later} = pieces(machine, key, copy, more, next)
      {look.pieces ++ hashes, bytes + later}
    else
      {look.pieces, bytes}
    end
  end

  # Answers how many bytes it took over the link.
  defp piece(machine, key, {as, kept}, size, n, sha) do
    here = KeptFile.piece(machine, Files.kind(key), as, n)

    if here && Pieces.sha(here) == sha do
      0
    else
      {packed, bytes} = fetch(machine, key, size, n, sha)
      unless goes_on?(kept, n, bytes), do: throw(:other_file)
      KeptFile.put_piece!(machine, Files.kind(key), as, n, bytes)
      byte_size(packed)
    end
  end

  # What the list here names of this piece is still its beginning.
  defp goes_on?(nil, _n, _bytes), do: true

  defp goes_on?(kept, n, bytes) do
    case Enum.at(kept.pieces, n) do
      nil ->
        true

      sha ->
        length = Pieces.length(n, kept.size)
        byte_size(bytes) >= length and Pieces.sha(binary_part(bytes, 0, length)) == sha
    end
  end

  defp look(machine, key, from, size) do
    answer = machine |> ask("look", %{key: key, from: from, size: size}) |> Jason.decode()
    domains = domains(machine)

    with {:ok, %{"size" => size, "name" => name, "folder" => folder, "pieces" => pieces} = look}
         when is_integer(size) and size >= 0 and is_binary(name) and is_binary(folder) and
                is_list(pieces) <- answer,
         %{"at" => at} when is_binary(at) <- look,
         domain when domain != nil <- Enum.find(domains, &(to_string(&1) == look["domain"])),
         true <- Enum.all?(pieces, &is_binary/1) do
      %{
        harness: if(Files.kind(key) == Transcripts.kind(), do: Transcripts.harness(key)),
        domain: domain,
        name: name,
        folder: folder,
        size: size,
        pieces: pieces,
        at: at
      }
    else
      _other -> throw({:stop, unreadable(machine)})
    end
  end

  defp fetch(machine, key, size, n, sha) do
    packed = ask(machine, "piece", %{key: key, size: size, n: n})
    bytes = KeptFile.unpack(packed)

    if bytes && Pieces.sha(bytes) == sha,
      do: {packed, bytes},
      else: throw({:stop, "A piece of a file of #{machine} arrived damaged."})
  end

  # Each batch asks again, as the owner can change the link at any time.
  defp domains(machine) do
    with {:ok, %{peers: peers}} <- Instances.read_peers(),
         %{allowed_domains: domains} <- Enum.find(peers, &(&1.name == machine)),
         do: Served.both(machine, domains),
         else: (_unlisted -> [])
  end

  # The routes are named after the first kind of file there was.
  defp ask(machine, act, body) do
    with {:ok, req} <- Peer.stream(machine),
         {:ok, %Req.Response{status: 200, body: answer}} <-
           Req.post(req, url: "/peer/v1/operator/copies/transcripts/" <> act, json: body) do
      answer
    else
      {:error, :offline} ->
        throw({:stop, "#{machine} went offline."})

      {:ok, %Req.Response{status: 404}} ->
        throw({:stop, :gone})

      {:ok, %Req.Response{status: 409}} ->
        throw({:stop, :skipped})

      {:ok, %Req.Response{status: 410}} ->
        throw({:stop, :changed})

      {:ok, response} ->
        throw({:stop, Answer.words(response)})

      {:error, why} ->
        throw({:stop, "#{machine} could not be read: #{Ontic.Reason.connection(why)}."})
    end
  end

  defp unreadable(machine), do: "#{machine} sent an answer Ontic could not read."
end
