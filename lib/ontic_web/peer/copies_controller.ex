defmodule OnticWeb.Peer.CopiesController do
  @moduledoc """
  What the machine that keeps the copies of this temporary one asks here
  (ontic.platform.copy_receipts), behind the operator key:

    * `waiting` answers the next records, of the `kinds` it knows, that it has not confirmed.
    * `receipts` takes its receipts, each with `kind`, `key`, `version` and `sha256`.

  And of its files (`Ontic.Fleet.Copies.Files`), each by its `key`:

    * `next` answers the key of the one that waits, without those in `skip`. An Ontic that sends no
      `kinds` knows transcripts alone.
    * `look` answers its size and the sha256 of its pieces `from` one on. With `size` it counts
      only that many bytes, as the rest came later.
    * `piece` answers piece `n` of the first `size` bytes, packed with zstd.
    * `receipt` takes the receipt for the first `size` bytes, with the `at` of the look.

  A file that is gone, or of a domain the link does not have, answers 404. One that is
  shorter than `size` answers 410. All answer 409 unless this machine is temporary and that one said that it keeps its copies.
  Only the domains that both entries of the link have go over it.
  """
  use OnticWeb, :controller

  alias Ontic.Fleet.Copies.{Files, KeptFile, Pieces, Receipts}
  alias Ontic.Fleet.Served
  alias Ontic.Instances

  @most 500

  plug :kept_there

  def waiting(conn, %{"kinds" => kinds}) when is_list(kinds),
    do: json(conn, %{rows: Receipts.waiting(conn.assigns.peer_name, conn.assigns.copied, kinds)})

  def waiting(conn, _params), do: refuse(conn, 422, "Send kinds.")

  def receipts(conn, %{"receipts" => receipts})
      when is_list(receipts) and length(receipts) <= @most do
    read = Enum.map(receipts, &one/1)

    if nil in read,
      do: refuse(conn, 422, "Send receipts with kind, key, version and sha256."),
      else:
        json(conn, %{
          kept: Receipts.confirm(conn.assigns.peer_name, conn.assigns.copied, read)
        })
  end

  def receipts(conn, _params), do: refuse(conn, 422, "Send at most #{@most} receipts.")

  def next(conn, %{"skip" => skip} = params) when is_list(skip) do
    kinds = List.wrap(params["kinds"] || "transcript")
    json(conn, Files.next(conn.assigns.peer_name, conn.assigns.copied, skip, kinds))
  end

  def next(conn, _params), do: refuse(conn, 422, "Send skip.")

  def look(conn, %{"from" => from} = params) when is_integer(from) and from >= 0 do
    with_file(conn, params, fn found ->
      with {:ok, look} <- Files.look(found, from, params["size"]), do: json(conn, look)
    end)
  end

  def look(conn, _params), do: refuse(conn, 422, "Send a key and from.")

  def piece(conn, %{"n" => n, "size" => size} = params) when is_integer(n) and n >= 0 do
    with_file(conn, params, fn %{path: path} ->
      with {:ok, bytes} <- Pieces.read(path, n, size) do
        conn
        |> put_resp_content_type("application/zstd", nil)
        |> send_resp(200, KeptFile.pack(bytes))
      end
    end)
  end

  def piece(conn, _params), do: refuse(conn, 422, "Send a key, n and size.")

  def receipt(conn, %{"key" => key, "size" => size, "sha256" => sha, "at" => at} = params)
      when is_binary(sha) and is_integer(size) and is_binary(at) do
    with_file(conn, params, fn _found ->
      case DateTime.from_iso8601(at) do
        {:ok, at, _offset} ->
          :ok =
            Receipts.keep(conn.assigns.peer_name, Files.kind(key), key, to_string(size), sha, at)

          json(conn, %{kept: 1})

        {:error, _why} ->
          refuse(conn, 422, "Send at as a time.")
      end
    end)
  end

  def receipt(conn, _params), do: refuse(conn, 422, "Send a key, size, sha256 and at.")

  defp with_file(conn, %{"size" => size}, _fun)
       when not (is_nil(size) or (is_integer(size) and size >= 0)),
       do: refuse(conn, 422, "Send size as a number.")

  defp with_file(conn, params, fun) do
    with {:ok, found} <- Files.find(params["key"], conn.assigns.copied),
         %Plug.Conn{} = answered <- fun.(found) do
      answered
    else
      {:error, :short} -> refuse(conn, 410, "That file is shorter now.")
      {:error, _gone} -> refuse(conn, 404, "That file is not here.")
    end
  end

  defp one(%{"kind" => kind, "key" => key, "version" => version, "sha256" => sha})
       when is_binary(kind) and is_binary(key) and is_binary(version) and is_binary(sha),
       do: %{kind: kind, key: key, version: version, sha256: sha}

  defp one(_other), do: nil

  defp kept_there(conn, _opts) do
    %{peer_name: name, peer_domains: domains} = conn.assigns

    if Instances.temporary?() and Served.keeps_copies?(name),
      do: assign(conn, :copied, Served.both(name, domains)),
      else: conn |> refuse(409, "This machine has no copies made on yours.") |> halt()
  end

  defp refuse(conn, status, why), do: conn |> put_status(status) |> json(%{error: why})
end
