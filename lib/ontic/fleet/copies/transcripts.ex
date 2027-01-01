defmodule Ontic.Fleet.Copies.Transcripts do
  @moduledoc """
  The transcripts of this temporary machine, for the one that keeps its copies
  (ontic.platform.copy_transcripts). A transcript goes by its key, `claude:ID` or `codex:ID`
  with the program's own id of the conversation, and never by a path. Only a file that a
  session here names is found, and nothing here writes to it.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.Copies.{Pieces, Receipt}
  alias Ontic.Fleet.Served
  alias Ontic.Harness.History
  alias Ontic.Repo
  alias Ontic.Sessions.Session

  @kind "transcript"
  @key ~r/\A(claude|codex):([A-Za-z0-9][A-Za-z0-9_-]*)\z/
  # 1 GiB is hashed in a few seconds, and a reader waits 45.
  @most 256

  @type found :: %{path: Path.t(), harness: String.t(), domain: Served.domain()}

  @doc "The kind under which its receipts and copies stand."
  @spec kind() :: String.t()
  def kind, do: @kind

  @doc "The program and its id that `key` names, or `:error`."
  @spec parse(term()) :: {:ok, String.t(), String.t()} | :error
  def parse(key) when is_binary(key) do
    case Regex.run(@key, key) do
      [_all, harness, id] -> {:ok, harness, id}
      nil -> :error
    end
  end

  def parse(_key), do: :error

  @doc """
  The file of `key`. One conversation can have several sessions here, and when one of them is of
  a domain outside `domains`, the file is not found.
  """
  @spec find(term(), [Served.domain()]) :: {:ok, found()} | {:error, :gone}
  def find(key, domains) do
    with {:ok, harness, id} <- parse(key),
         [_ | _] = sessions <- sessions(harness, id),
         of = Enum.uniq(Enum.map(sessions, & &1.domain)),
         true <- of -- domains == [],
         path when is_binary(path) <- Enum.find_value(sessions, &path/1) do
      domain = if :personal in of, do: :personal, else: :work
      {:ok, %{path: path, harness: harness, domain: domain}}
    else
      _unknown_closed_or_gone -> {:error, :gone}
    end
  end

  @doc """
  What the file is now: its size, its name and folder, and the sha256 of up to #{@most} pieces
  from piece `from` on. With `size` it says so of the file's first `size` bytes.
  """
  @spec look(found(), non_neg_integer(), non_neg_integer() | nil) ::
          {:ok, map()} | {:error, :short | File.posix()}
  def look(%{path: path} = found, from, size \\ nil) do
    with {:ok, %File.Stat{type: :regular, size: now}} <- File.stat(path),
         size = size || now,
         true <- size <= now || {:error, :short},
         {:ok, hashes} <- Pieces.hashes(path, from, size, @most) do
      {:ok,
       %{
         harness: found.harness,
         domain: found.domain,
         name: Path.basename(path),
         folder: path |> Path.dirname() |> Path.basename(),
         size: size,
         pieces: hashes
       }}
    else
      {:error, why} -> {:error, why}
      _no_file -> {:error, :enoent}
    end
  end

  @doc "Keeps the receipt of `keeper` for the first `size` bytes of `key`."
  @spec confirm(String.t(), String.t(), non_neg_integer(), String.t()) :: :ok
  def confirm(keeper, key, size, sha) do
    receipt = %Receipt{
      keeper: keeper,
      kind: @kind,
      key: key,
      version: to_string(size),
      sha256: sha,
      at: DateTime.utc_now()
    }

    Repo.insert!(receipt,
      on_conflict: {:replace, [:version, :sha256, :at]},
      conflict_target: [:keeper, :kind, :key]
    )

    :ok
  end

  defp sessions(harness, id) do
    harness = String.to_existing_atom(harness)

    Repo.all(
      from s in Session,
        where: s.harness == ^harness and s.harness_session_id == ^id,
        order_by: [desc: s.inserted_at]
    )
  end

  defp path(session) do
    reader = if session.harness == :claude, do: History.Claude, else: History.Codex
    with {:ok, path} <- reader.locate(session), do: path, else: (_gone -> nil)
  end
end
