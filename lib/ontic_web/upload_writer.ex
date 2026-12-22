defmodule OnticWeb.UploadWriter do
  @moduledoc """
  Writes an upload to a temp file and hashes it chunk by chunk, so storing it
  by its SHA-256 afterwards is one rename, whatever its size
  (`Ontic.Attachments.put_file/4`). `opts/0` are the `allow_upload/3` options
  that use it; the upload's meta holds `path` and `sha256`.

  A write that fails, as on a full disk, ends the upload with
  `{:writer_failure, reason}`. LiveView's own writer drops that error and
  leaves a cut-off file.
  """
  @behaviour Phoenix.LiveView.UploadWriter

  # LiveView needs a number for the largest file. This is the largest integer
  # JavaScript holds exactly.
  @any_size 9_007_199_254_740_991

  @doc """
  The `allow_upload/3` options for a file of any size: chunks large enough
  that hundreds of MB arrive in seconds, and a minute for each, so a slow
  phone link never times one out.
  """
  @spec opts() :: keyword()
  def opts do
    [
      max_file_size: @any_size,
      chunk_size: 1_000_000,
      chunk_timeout: to_timeout(minute: 1),
      writer: fn _name, _entry, _socket -> {__MODULE__, []} end
    ]
  end

  @impl true
  def init(_opts) do
    with {:ok, path} <- Plug.Upload.random_file("live_view_upload"),
         {:ok, file} <- File.open(path, [:raw, :binary, :write]) do
      {:ok, %{path: path, file: file, hash: :crypto.hash_init(:sha256), sha256: nil}}
    end
  end

  @impl true
  def write_chunk(data, state) do
    case :file.write(state.file, data) do
      :ok -> {:ok, %{state | hash: :crypto.hash_update(state.hash, data)}}
      {:error, reason} -> {:error, reason, state}
    end
  end

  @impl true
  def close(state, _reason) do
    sha256 = state.hash |> :crypto.hash_final() |> Base.encode16(case: :lower)
    with :ok <- File.close(state.file), do: {:ok, %{state | sha256: sha256}}
  end

  @impl true
  def meta(state), do: Map.take(state, [:path, :sha256])
end
