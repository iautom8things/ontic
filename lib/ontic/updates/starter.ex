defmodule Ontic.Updates.Starter do
  @moduledoc "Check the signed bundle and pass its digest to the running starter supervisor."
  alias Ontic.Ops.Cmd

  @doc "The folder bin/ontic keeps this install in, or nil when it did not start this Ontic."
  def root, do: config()[:root]

  def check, do: check(root(), System.get_env("RELEASE_ROOT"), config()[:key])

  defp config, do: Ontic.Env.get(__MODULE__, [])

  @doc false
  def check(root, release, key) do
    with true <- is_binary(root) and is_binary(release) and is_binary(key),
         manifest = Path.join(root, "update/update.json"),
         true <- File.regular?(manifest),
         {:ok, raw} <- File.read(manifest),
         {:ok, meta} <- Jason.decode(raw),
         {:ok, reader} <-
           File.read(Path.join(release, "share/reader.json")),
         {:ok, installed} <- Jason.decode(reader),
         {:ok, {_, 0}} <-
           Cmd.run_leaf(
             "openssl",
             [
               "dgst",
               "-sha256",
               "-verify",
               key,
               "-signature",
               Path.join(root, "update/update.sig"),
               manifest
             ],
             timeout: 5000
           ),
         {:ok, ^raw} <- File.read(manifest),
         :ok <- verify_archive(Path.join(root, "update/release.tar.gz"), meta["sha256"]) do
      candidate(meta, installed)
    else
      false -> {:error, :no_bundle}
      _ -> {:error, :manifest}
    end
  end

  defp verify_archive(file, expected) do
    digest =
      file
      |> File.stream!(1_048_576)
      |> Enum.reduce(:crypto.hash_init(:sha256), fn chunk, hash ->
        :crypto.hash_update(hash, chunk)
      end)
      |> :crypto.hash_final()
      |> Base.encode16(case: :lower)

    if digest == expected, do: :ok, else: {:error, :manifest}
  rescue
    File.Error -> {:error, :manifest}
  end

  def candidate(
        %{"reader" => next, "platform" => platform, "sha256" => digest} = meta,
        %{"reader" => installed, "platform" => platform}
      )
      when is_integer(next) and is_integer(installed) do
    if next > installed do
      notes = for note when is_binary(note) <- List.wrap(meta["notes"]), do: note
      %{id: digest, reader: next, label: meta["version"] || "Build #{next}", notes: notes}
    end
  end

  def candidate(_, _), do: {:error, :manifest}

  def start(%{id: digest, reader: reader}) do
    file = Path.join(root(), "update-request")

    with :ok <-
           File.write(
             file <> ".tmp",
             Jason.encode!(%{pid: System.pid(), sha256: digest, reader: reader})
           ),
         :ok <- File.rename(file <> ".tmp", file) do
      {:ok, {:starter, digest}}
    else
      _ -> {:error, :handoff}
    end
  end

  def recover do
    with {:ok, digest, _} <- receipt(), do: {:starter, digest}
  end

  def progress(expected \\ nil) do
    if File.exists?(Path.join(root(), "update-request")) do
      :building
    else
      case receipt() do
        {:ok, digest, phase} when is_nil(expected) or digest == expected -> phase
        _ -> {:error, :receipt}
      end
    end
  end

  defp receipt do
    with root when is_binary(root) <- root(),
         {:ok, raw} <- File.read(Path.join(root, "update-result")),
         {:ok, result} <- Jason.decode(raw),
         {:ok, reader} <-
           File.read(Path.join(System.fetch_env!("RELEASE_ROOT"), "share/reader.json")),
         {:ok, %{"reader" => installed}} <- Jason.decode(reader) do
      match_receipt(result, installed)
    else
      _ -> nil
    end
  end

  @doc false
  def match_receipt(
        %{
          "status" => status,
          "target_reader" => target,
          "previous_reader" => previous,
          "target_sha256" => digest
        } = receipt,
        installed
      )
      when is_integer(target) and is_integer(previous) and target > previous and is_binary(digest) do
    case {status, installed} do
      {"updated", ^target} ->
        {:ok, digest, :updated}

      {"failed", ^previous} ->
        {:ok, digest, {:error, :rolled_back}}

      {"refused", ^previous} ->
        {:ok, digest, {:error, :handoff}}

      {"interrupted", reader} when reader in [target, previous] ->
        {:ok, digest, {:error, :interrupted}}

      {"restarting", reader} when reader in [target, previous] ->
        started = receipt["started_at"]

        if is_integer(started) and (System.os_time(:second) - started) in 0..299,
          do: {:ok, digest, :restarting},
          else: {:ok, digest, {:error, :interrupted}}

      _ ->
        nil
    end
  end

  def match_receipt(_, _), do: nil
end
