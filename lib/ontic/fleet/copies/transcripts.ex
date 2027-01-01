defmodule Ontic.Fleet.Copies.Transcripts do
  @moduledoc """
  The transcripts of this temporary machine, for the one that keeps its copies
  (ontic.platform.copy_transcripts). A transcript goes by its key, `claude:ID` or `codex:ID`
  with the program's own id of the conversation, and never by a path. Only a file that a
  session here names is found, and nothing here writes to it.

  `next/3` says which one waits. A conversation waits when one of its sessions changed since
  the receipt and its file is not as long as the receipt says. One whose file is gone gets the
  receipt `gone`, unless it has one of a copy, so that it is not looked up each time.
  """
  import Ecto.Query, only: [from: 2, where: 3]

  alias Ontic.Fleet.Copies.{Pieces, Receipt}
  alias Ontic.Fleet.Served
  alias Ontic.Harness.History
  alias Ontic.Repo
  alias Ontic.Sessions.Session

  @kind "transcript"
  @key ~r/\A(claude|codex):([A-Za-z0-9][A-Za-z0-9_-]*)\z/
  # 1 GiB is hashed in a few seconds, and a reader waits 45.
  @most 256
  # A program can write a little more after its turn ended.
  @late_s 60
  # A conversation whose turn runs changes all the time, and its end makes it wait anyway.
  @running_s 3_600
  @rows 200
  # A reader waits 45 seconds for an answer.
  @search_ms 10_000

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
  a domain outside `domains`, the file is closed.
  """
  @spec find(term(), [Served.domain()]) :: {:ok, found()} | {:error, :gone | :closed}
  def find(key, domains) do
    with {:ok, harness, id} <- parse(key),
         [_ | _] = sessions <- sessions(harness, id),
         of = Enum.uniq(Enum.map(sessions, & &1.domain)),
         {:open, true} <- {:open, of -- domains == []},
         path when is_binary(path) <- Enum.find_value(sessions, &path/1) do
      domain = if :personal in of, do: :personal, else: :work
      {:ok, %{path: path, harness: harness, domain: domain}}
    else
      {:open, false} -> {:error, :closed}
      _unknown_or_gone -> {:error, :gone}
    end
  end

  @doc """
  The transcript of `domains` that waits for `keeper`, the one used last first, without those
  in `skip`. With `more` and no key the search took too long and goes on with the next call.
  """
  @spec next(String.t(), [Served.domain()], [String.t()]) ::
          %{key: String.t() | nil, more: boolean()}
  def next(keeper, domains, skip) do
    until = System.monotonic_time(:millisecond) + @search_ms
    search(%{keeper: keeper, domains: domains, skip: MapSet.new(skip), until: until}, nil)
  end

  defp search(ask, after_row) do
    rows = changed(ask, after_row)

    found =
      Enum.find_value(rows, fn row ->
        cond do
          row.key in ask.skip -> nil
          System.monotonic_time(:millisecond) > ask.until -> %{key: nil, more: true}
          waits?(ask, row) -> %{key: row.key, more: true}
          true -> nil
        end
      end)

    cond do
      found -> found
      length(rows) < @rows -> %{key: nil, more: false}
      true -> search(ask, List.last(rows))
    end
  end

  # The sessions that changed since the receipt of their conversation.
  defp changed(%{keeper: keeper, domains: domains}, after_row) do
    hour_ago = DateTime.add(DateTime.utc_now(), -@running_s)

    from(s in Session,
      left_join: r in Receipt,
      on:
        r.keeper == ^keeper and r.kind == @kind and
          r.key == fragment("CAST(? AS TEXT) || ':' || ?", s.harness, s.harness_session_id),
      where: s.harness in [:claude, :codex] and not is_nil(s.harness_session_id),
      where: s.domain in ^domains,
      where: is_nil(r.at) or s.updated_at > r.at,
      where: is_nil(r.at) or s.status != :running or r.at < ^hour_ago,
      order_by: [desc: s.updated_at, desc: s.harness_session_id],
      limit: @rows,
      select: %{
        id: s.harness_session_id,
        updated_at: s.updated_at,
        key:
          type(
            fragment("CAST(? AS TEXT) || ':' || ?", s.harness, s.harness_session_id),
            :string
          ),
        size: r.version
      }
    )
    |> past(after_row)
    |> Repo.all()
  end

  defp past(query, nil), do: query

  defp past(query, %{id: id, updated_at: at}),
    do:
      where(
        query,
        [s],
        s.updated_at < ^at or (s.updated_at == ^at and s.harness_session_id < ^id)
      )

  defp waits?(%{keeper: keeper, domains: domains}, %{key: key, size: size}) do
    at = looked_at()

    with {:ok, %{path: path}} <- find(key, domains),
         {:ok, %File.Stat{type: :regular, size: now}} <- File.stat(path) do
      if to_string(now) == size, do: seen(keeper, key, size, at)
      to_string(now) != size
    else
      {:error, :closed} ->
        false

      _gone ->
        seen(keeper, key, "gone", at)
        false
    end
  end

  # A receipt that is there keeps what it says.
  defp seen(keeper, key, version, at) do
    %Receipt{keeper: keeper, kind: @kind, key: key, version: version, sha256: "", at: at}
    |> Repo.insert!(
      on_conflict: {:replace, [:at]},
      conflict_target: [:keeper, :kind, :key]
    )
  end

  defp looked_at, do: DateTime.add(DateTime.utc_now(), -@late_s)

  @doc """
  What the file is now: its size, its name and folder, and the sha256 of up to #{@most} pieces
  from piece `from` on. With `size` it says so of the file's first `size` bytes. `at` goes back
  with the receipt: what the conversation got after it makes it wait again.
  """
  @spec look(found(), non_neg_integer(), non_neg_integer() | nil) ::
          {:ok, map()} | {:error, :short | File.posix()}
  def look(%{path: path} = found, from, size \\ nil) do
    at = looked_at()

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
         pieces: hashes,
         at: at
       }}
    else
      {:error, why} -> {:error, why}
      _no_file -> {:error, :enoent}
    end
  end

  @doc "Keeps the receipt of `keeper` for the first `size` bytes of `key`, as it was at `at`."
  @spec confirm(String.t(), String.t(), non_neg_integer(), String.t(), DateTime.t()) :: :ok
  def confirm(keeper, key, size, sha, at) do
    receipt = %Receipt{
      keeper: keeper,
      kind: @kind,
      key: key,
      version: to_string(size),
      sha256: sha,
      at: at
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
