defmodule Ontic.Fleet.Copies.Transcripts do
  @moduledoc """
  The transcripts of this temporary machine, for the one that keeps its copies
  (ontic.platform.copy_transcripts). A transcript goes by its key, `claude:ID` or `codex:ID`
  with the program's own id of the conversation, and never by a path. Only a file that a
  session here names is found, and nothing here writes to it.

  `next/1` says which one waits. A conversation waits when one of its sessions changed since
  the receipt and its file is not as long as the receipt says. One whose file is gone gets the
  receipt `gone`, unless it has one of a copy, so that it is not looked up each time.
  """
  import Ecto.Query, only: [from: 2, where: 3]

  alias Ontic.Fleet.Copies.{Files, Receipt, Receipts}
  alias Ontic.Fleet.Served
  alias Ontic.Harness.History
  alias Ontic.Repo
  alias Ontic.Sessions.Session

  @behaviour Files

  @kind "transcript"
  @key ~r/\A(claude|codex):([A-Za-z0-9][A-Za-z0-9_-]*)\z/
  # A conversation whose turn runs changes all the time, and its end makes it wait anyway.
  @running_s 3_600
  @rows 200

  @doc "The kind under which its receipts and copies stand."
  @impl true
  def kind, do: @kind

  @impl true
  def key?(key), do: Regex.match?(@key, key)

  @doc "The program whose transcript `key` names."
  @spec harness(String.t()) :: String.t()
  def harness(key), do: key |> String.split(":") |> hd()

  @doc """
  The file of `key`. One conversation can have several sessions here, and when one of them is of
  a domain outside `domains`, the file is closed.
  """
  @impl true
  @spec find(String.t(), [Served.domain()]) :: {:ok, Files.found()} | {:error, :gone | :closed}
  def find(key, domains) do
    with [harness, id] <- String.split(key, ":"),
         [_ | _] = sessions <- sessions(harness, id),
         of = Enum.uniq(Enum.map(sessions, & &1.domain)),
         {:open, true} <- {:open, of -- domains == []},
         path when is_binary(path) <- Enum.find_value(sessions, &path/1) do
      domain = if :personal in of, do: :personal, else: :work
      {:ok, %{path: path, domain: domain}}
    else
      {:open, false} -> {:error, :closed}
      _unknown_or_gone -> {:error, :gone}
    end
  end

  @doc "The transcript that waits, the one used last first."
  @impl true
  def next(ask), do: search(ask, nil)

  defp search(ask, after_row) do
    rows = changed(ask, after_row)

    found =
      Enum.find_value(rows, fn row ->
        cond do
          row.key in ask.skip -> nil
          Files.late?(ask) -> :late
          waits?(ask, row) -> row.key
          true -> nil
        end
      end)

    if found || length(rows) < @rows, do: found, else: search(ask, List.last(rows))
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
    at = Receipts.looked_at()

    with {:ok, %{path: path}} <- find(key, domains),
         {:ok, %File.Stat{type: :regular, size: now}} <- File.stat(path) do
      if to_string(now) == size, do: Receipts.looked(keeper, @kind, key, size, at)
      to_string(now) != size
    else
      {:error, :closed} ->
        false

      _gone ->
        Receipts.looked(keeper, @kind, key, "gone", at)
        false
    end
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
