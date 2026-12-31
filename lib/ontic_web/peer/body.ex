defmodule OnticWeb.Peer.Body do
  @moduledoc "Takes a file that a linked machine sends as the body of its request."
  import Plug.Conn

  @doc """
  Gives `fun` the path of the whole body, written piece by piece to the disk, and removes it
  afterwards. A machine that stops sending raises, so half a file never passes for a whole one.
  """
  @spec with_file(Plug.Conn.t(), (Plug.Conn.t(), Path.t() -> result)) ::
          result | {:error, File.posix()}
        when result: term()
  def with_file(conn, fun) do
    path = Path.join(System.tmp_dir!(), "ontic-peer-" <> Ecto.UUID.generate())

    try do
      case File.open(path, [:write, :binary, :exclusive], &save(conn, &1)) do
        {:ok, {:error, reason}} -> {:error, reason}
        {:ok, conn} -> fun.(conn, path)
        {:error, reason} -> {:error, reason}
      end
    after
      File.rm(path)
    end
  end

  defp save(conn, device) do
    case read_body(conn, length: 1_000_000) do
      {:more, bytes, conn} -> with :ok <- IO.binwrite(device, bytes), do: save(conn, device)
      {:ok, bytes, conn} -> with :ok <- IO.binwrite(device, bytes), do: conn
      {:error, reason} -> raise "the other machine stopped sending: #{inspect(reason)}"
    end
  end
end
