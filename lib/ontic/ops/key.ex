defmodule Ontic.Ops.Key do
  @moduledoc """
  The ops bearer. Every `/ops` route on the agent endpoint needs
  `Authorization: Bearer <key>`, where the key is the contents of `ops.key`
  in `Ontic.Paths.config_dir/0` (mode 600, written by bin/ontic-ship on the
  first ship).

  The file is read on every request, so a new key works without a restart.
  The comparison runs in constant time. A missing or empty key file refuses
  every request, an empty bearer included.
  """

  @max_key_bytes 4096

  @doc "Where the key lives."
  @spec path() :: Path.t()
  def path, do: Path.join(Ontic.Paths.config_dir(), "ops.key")

  @doc """
  Computes an HMAC-SHA256 digest of `message` using the trimmed contents of
  `ops.key`, returning `{:ok, digest}` or `:error` when `ops.key` is missing,
  unreadable, empty, oversized, or not a regular file (matching warden's key
  loader). The raw key never leaves this module.
  """
  @spec hmac_sha256(iodata()) :: {:ok, binary()} | :error
  def hmac_sha256(message) do
    case read_regular() do
      {:ok, key} -> {:ok, :crypto.mac(:hmac, :sha256, key, message)}
      :error -> :error
    end
  end

  @doc """
  `:ok` when the request's Authorization headers carry the ops key as a
  bearer, otherwise `{:error, reason}`. The reason never holds a key.
  """
  @spec check([String.t()]) :: :ok | {:error, String.t()}
  def check(authorization) do
    with {:ok, key} <- read(),
         {:ok, presented} <- bearer(authorization) do
      if Plug.Crypto.secure_compare(presented, key),
        do: :ok,
        else: {:error, "wrong ops bearer"}
    end
  end

  defp read_regular do
    file_path = path()

    with {:ok, %File.Stat{type: :regular, size: size}} when size > 0 and size <= @max_key_bytes <-
           File.lstat(file_path),
         {:ok, contents} when byte_size(contents) <= @max_key_bytes <- File.read(file_path),
         trimmed when byte_size(trimmed) > 0 <- String.trim(contents) do
      {:ok, trimmed}
    else
      _ -> :error
    end
  end

  defp read do
    case File.read(path()) do
      {:ok, contents} ->
        case String.trim(contents) do
          "" -> {:error, "ops.key is empty, so every /ops request is refused"}
          key -> {:ok, key}
        end

      {:error, _reason} ->
        {:error, "there is no ops.key, so every /ops request is refused"}
    end
  end

  defp bearer([header]) do
    case String.split(header, " ", parts: 2) do
      [scheme, token] when scheme in ["Bearer", "bearer"] ->
        case String.trim(token) do
          "" -> {:error, "empty ops bearer"}
          token -> {:ok, token}
        end

      _ ->
        {:error, "send Authorization: Bearer <ops key>"}
    end
  end

  defp bearer(_headers), do: {:error, "send Authorization: Bearer <ops key>"}
end
