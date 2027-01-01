defmodule Ontic.Fleet.Copies.Transcripts do
  @moduledoc """
  The transcripts of this temporary machine, for the one that keeps its copies
  (ontic.platform.copy_transcripts). A transcript goes by its key, `HARNESS:ID` with the
  program's own id of the conversation, and never by a path. Only a file that a session here
  names is found, and nothing here writes to it. Of Antigravity it is `transcript_full.jsonl`,
  not the database, and of Grok `updates.jsonl`.

  A conversation waits when one of its sessions changed since the receipt and its file is not
  as long as the receipt says. One whose file is gone gets the receipt `gone`, unless it has
  one of a copy, so that it is not looked up each time.
  """
  @behaviour Ontic.Fleet.Copies.Files

  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.Copies.{Conversations, Files, Inventory, Outside, OutsideDomain, Receipts}
  alias Ontic.Fleet.Served
  alias Ontic.Harness.ACP.AgyStore
  alias Ontic.Harness.Grok
  alias Ontic.Harness.History
  alias Ontic.Repo
  alias Ontic.Sessions.Session

  @kind "transcript"
  @harnesses [:claude, :codex, :antigravity, :grok]
  @key ~r/\A(claude|codex|antigravity|grok):([A-Za-z0-9][A-Za-z0-9_-]*)\z/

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
  @spec find(String.t(), [Served.domain()]) ::
          {:ok, Files.found()} | {:error, :gone | :closed | :unknown}
  def find(key, domains) do
    with [_ | _] = sessions <- sessions(key),
         of = Enum.uniq(Enum.map(sessions, & &1.domain)),
         {:open, true} <- {:open, of -- domains == []},
         path when is_binary(path) <- Enum.find_value(sessions, &path/1) do
      domain = if :personal in of, do: :personal, else: :work
      {:ok, %{path: path, domain: domain}}
    else
      [] -> Outside.find(key, domains)
      {:open, false} -> {:error, :closed}
      nil -> {:error, :gone}
    end
  end

  @doc "The transcript that waits, the one used last first, and then those no session names."
  @impl true
  def next(ask) do
    look = fn row -> if row.key not in ask.skip and waits?(ask, row), do: row.key end

    Conversations.first(ask, @kind, @harnesses, look) ||
      Outside.first(ask, @kind, @harnesses, &(&1.version == &1.size), look)
  end

  @doc """
  Every conversation there is here with its file, and why one has no copy: `gone`, or
  `unknown` when nothing tells its domain. The folders of the programs are listed once, so a
  session's file is not searched for.
  """
  @spec all() :: [Inventory.item()]
  def all do
    files =
      for {key, path, login} <- Outside.listing(@harnesses), into: %{}, do: {key, {path, login}}

    sessions =
      from(s in Session,
        where: s.harness in @harnesses and not is_nil(s.harness_session_id),
        select: struct(s, [:harness, :harness_session_id, :domain, :pointer, :external_path])
      )
      |> Repo.all()
      |> Enum.group_by(&"#{&1.harness}:#{&1.harness_session_id}")

    named =
      for {key, sessions} <- sessions, key?(key) do
        path = with {path, _login} <- files[key], do: path, else: (nil -> stored(sessions))
        domain = if Enum.any?(sessions, &(&1.domain == :personal)), do: :personal, else: :work
        if path, do: Inventory.file(key, path, domain), else: Inventory.missed(key, nil, :gone)
      end

    facts = OutsideDomain.facts()

    outside =
      for {key, {path, login}} <- files, not is_map_key(sessions, key) do
        case OutsideDomain.of(harness(key), path, login, facts) do
          {_place, {:ok, domain}} -> Inventory.file(key, path, domain)
          {place, {:unknown, _why}} -> Inventory.missed(key, path, :unknown, place)
        end
      end

    named ++ outside
  end

  # Of a login that is no more, or brought from elsewhere. It does not search.
  defp stored(sessions) do
    Enum.find_value(sessions, fn session ->
      pointer = session.pointer || %{}

      Enum.find([pointer["store"], session.external_path], fn path ->
        is_binary(path) and Path.extname(path) == ".jsonl" and File.regular?(path)
      end)
    end)
  end

  defp waits?(%{keeper: keeper, domains: domains}, %{key: key, version: version} = row) do
    at = Receipts.looked_at()

    found = if row[:outside?], do: Outside.found(row, domains), else: find(key, domains)

    with {:ok, %{path: path}} <- found,
         {:ok, %File.Stat{type: :regular, size: size}} <- File.stat(path) do
      if to_string(size) == version, do: Receipts.looked(keeper, @kind, key, version, at)
      to_string(size) != version
    else
      # Of a session's conversation nothing would say when the link gets its domain.
      {:error, why} when why in [:closed, :unknown] ->
        if row[:outside?], do: Receipts.looked(keeper, @kind, key, to_string(why), at)
        false

      _gone ->
        Receipts.looked(keeper, @kind, key, "gone", at)
        false
    end
  end

  defp sessions(key) do
    [harness, id] = String.split(key, ":")
    harness = String.to_existing_atom(harness)

    Repo.all(
      from s in Session,
        where: s.harness == ^harness and s.harness_session_id == ^id,
        order_by: [desc: s.inserted_at]
    )
  end

  defp path(%{harness: :antigravity, pointer: pointer} = session) do
    with nil <- AgyStore.transcript_jsonl_path(pointer["home"], pointer["id"]),
         {:ok, path} <- AgyStore.locate(session),
         ".jsonl" <- Path.extname(path) do
      path
    else
      "/" <> _ = path -> path
      _database_or_gone -> nil
    end
  end

  defp path(session) do
    with {:ok, path} <- reader(session.harness).locate(session), do: path, else: (_gone -> nil)
  end

  defp reader(:claude), do: History.Claude
  defp reader(:codex), do: History.Codex
  defp reader(:grok), do: Grok.Store
end
