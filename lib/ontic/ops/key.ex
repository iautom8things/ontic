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

  @doc "Where the key lives."
  @spec path() :: Path.t()
  def path, do: Path.join(Ontic.Paths.config_dir(), "ops.key")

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
