defmodule Ontic.Parts.Source do
  @moduledoc """
  Reads the file a part names: the one path guard charts and widgets share
  (ontic.tools.show_part, ontic.tools.show_part_html).

  The path must carry one of `exts` and no NUL byte. It resolves against
  the session's working folder, or `opts[:path]` when the part is read
  again from its stored reference. A path that can hold credentials
  (`Ontic.Tools.Thread.secret?/1`) is refused as given and again after
  `Ontic.Files.realpath/1`, so a link into a secret folder is refused too.
  The file must be a regular file of at most `max` bytes. The result
  carries its resolved path and SHA-256, which drives the part's
  "changed since this reply" lamp.
  """

  alias Ontic.{Files, Tools.Thread}
  alias Ontic.Ops.Disk

  @type source :: %{path: String.t(), sha256: String.t()}

  @doc """
  The bytes at `given` and where they came from. `spec` holds `:exts`,
  `:max`, `:field` (the error's JSON pointer), `:kind` (the message's
  noun: a .json file) and `:too_large` (the message past `max`).
  """
  @spec read(term(), keyword(), keyword()) :: {:ok, binary(), source()} | {:error, map()}
  def read(given, opts, spec) do
    field = Keyword.fetch!(spec, :field)
    max = Keyword.fetch!(spec, :max)

    with {:ok, given} <- string(given, field),
         :ok <- extension(given, spec),
         {:ok, path} <- absolute_path(given, opts, field),
         :ok <- public_path(path, field),
         {:ok, real} <- Files.realpath(path),
         :ok <- public_path(real, field),
         {:ok, %File.Stat{type: :regular, size: size}} <- Disk.stat(real),
         :ok <- byte_limit(size, max, field, spec),
         {:ok, bytes} <- read_bounded(real, max, field, spec),
         :ok <- byte_limit(byte_size(bytes), max, field, spec) do
      {:ok, bytes,
       %{path: path, sha256: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)}}
    else
      {:error, %{code: _}} = failure -> failure
      _ -> error("unreadable_path", field, "Could not read this file.")
    end
  end

  defp string(value, field) when is_binary(value) do
    if String.valid?(value) and String.trim(value) != "",
      do: {:ok, value},
      else: error("wrong_type", field, "Give a nonempty string.")
  end

  defp string(_value, field), do: error("wrong_type", field, "Give a nonempty string.")

  defp extension(path, spec) do
    if String.downcase(Path.extname(path)) in Keyword.fetch!(spec, :exts) and
         not String.contains?(path, <<0>>),
       do: :ok,
       else: error("invalid_path", spec[:field], "Choose #{Keyword.fetch!(spec, :kind)}.")
  end

  defp absolute_path(given, opts, field) do
    case opts[:path] || Thread.resolve(given, opts[:workdir]) do
      nil -> error("invalid_path", field, "Give an absolute path.")
      path -> {:ok, path}
    end
  end

  defp public_path(path, field) do
    if Thread.secret?(path),
      do: error("secret_path", field, "Choose a file without credentials."),
      else: :ok
  end

  defp read_bounded(path, max, field, spec) do
    case Disk.read_bounded(path, max) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, :too_large} -> error("too_large", field, Keyword.fetch!(spec, :too_large))
      other -> other
    end
  end

  defp byte_limit(bytes, max, _field, _spec) when bytes <= max, do: :ok

  defp byte_limit(_bytes, _max, field, spec),
    do: error("too_large", field, Keyword.fetch!(spec, :too_large))

  defp error(code, path, message), do: {:error, %{code: code, path: path, message: message}}
end
