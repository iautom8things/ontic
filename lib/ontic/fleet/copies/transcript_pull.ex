defmodule Ontic.Fleet.Copies.TranscriptPull do
  @moduledoc """
  Takes one transcript of a temporary machine to this one, which keeps its copies
  (ontic.platform.copy_transcripts):

    1. It asks for the size of the file and the sha256 of its pieces, from the last whole piece
       that it has on. That one has to be as it was.
    2. It fetches each piece that is not here yet, checks it and puts it on the disk.
    3. It stores the list of the pieces, and only then sends the receipt.

  A run that breaks off goes on with the pieces that are missing. The file may grow meanwhile:
  the copy is of the size it had at the start. When what was copied before has changed, the run
  ends with `:changed`, and the copy here stays as it was. Nothing starts a run yet.
  """
  alias Ontic.Fleet.{Answer, Peer, Protocol, Served, Store}
  alias Ontic.Fleet.Copies.{KeptFile, Pieces, Transcripts}
  alias Ontic.Instances

  @kind Transcripts.kind()

  @doc "Takes what is new of the transcript `key` on `machine`. Answers how many bytes came over the link."
  @spec run(String.t(), String.t()) ::
          {:ok, non_neg_integer()} | {:error, :skipped | :gone | :changed | String.t()}
  def run(machine, key) do
    with {:ok, _harness, _id} <- Transcripts.parse(key),
         %{status: :online} = peer <- Store.get(machine),
         true <- Store.opens?(peer) and Protocol.knows?(peer, :copy_transcripts),
         true <- Instances.accepts_offload?(machine) do
      kept = KeptFile.list(machine, @kind, key)
      copy(machine, key, kept, from(machine, key, kept))
    else
      _off_older_or_not_kept -> {:error, :skipped}
    end
  catch
    {:stop, why} -> {:error, why}
  end

  # The last whole piece is asked for again, and has to be the same. With one missing here, the
  # run goes on from there.
  defp from(_machine, _key, nil), do: 0

  defp from(machine, key, kept) do
    whole = div(kept.size, Pieces.bytes())
    missing = Enum.find(0..(whole - 1)//1, &(not KeptFile.piece?(machine, @kind, key, &1)))
    max((missing || whole) - 1, 0)
  end

  defp copy(machine, key, kept, from) do
    look = look(machine, key, from, nil)
    if kept && look.size < kept.size, do: throw({:stop, :changed})

    before = if kept, do: Enum.take(kept.pieces, from), else: []
    {hashes, bytes} = pieces(machine, key, kept, look, from)
    list = %{look | pieces: before ++ hashes}
    sha = KeptFile.keep!(machine, @kind, key, list)
    ask(machine, "receipt", %{key: key, size: list.size, sha256: sha})
    {:ok, bytes}
  end

  # One look names at most some pieces. The next one asks of the same size.
  defp pieces(machine, key, kept, look, from) do
    unless look.pieces != [] or look.size == 0, do: throw({:stop, unreadable(machine)})

    bytes =
      look.pieces
      |> Enum.with_index(from)
      |> Enum.map(fn {sha, n} -> piece(machine, key, kept, look.size, n, sha) end)
      |> Enum.sum()

    next = from + length(look.pieces)

    if next < Pieces.count(look.size) do
      more = look(machine, key, next, look.size)
      {hashes, later} = pieces(machine, key, kept, more, next)
      {look.pieces ++ hashes, bytes + later}
    else
      {look.pieces, bytes}
    end
  end

  # Answers how many bytes it took over the link.
  defp piece(machine, key, kept, size, n, sha) do
    here = KeptFile.piece(machine, @kind, key, n)

    if here && Pieces.sha(here) == sha do
      0
    else
      {packed, bytes} = fetch(machine, key, size, n, sha)
      unless goes_on?(kept, n, bytes), do: throw({:stop, :changed})
      KeptFile.put_piece!(machine, @kind, key, n, bytes)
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
         domain when domain != nil <- Enum.find(domains, &(to_string(&1) == look["domain"])),
         {:ok, harness, _id} <- Transcripts.parse(key),
         true <- Enum.all?(pieces, &is_binary/1) do
      %{harness: harness, domain: domain, name: name, folder: folder, size: size, pieces: pieces}
    else
      _other -> throw({:stop, unreadable(machine)})
    end
  end

  defp fetch(machine, key, size, n, sha) do
    packed = ask(machine, "piece", %{key: key, size: size, n: n})
    bytes = KeptFile.unpack(packed)

    if bytes && Pieces.sha(bytes) == sha,
      do: {packed, bytes},
      else: throw({:stop, "A piece of a transcript of #{machine} arrived damaged."})
  end

  # Each batch asks again, as the owner can change the link at any time.
  defp domains(machine) do
    with {:ok, %{peers: peers}} <- Instances.read_peers(),
         %{allowed_domains: domains} <- Enum.find(peers, &(&1.name == machine)),
         do: Served.both(machine, domains),
         else: (_unlisted -> [])
  end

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
