defmodule Ontic.Fleet.Copies.AntigravityStores do
  @moduledoc """
  The databases of Antigravity on this temporary machine, for the one that keeps its copies
  (ontic.platform.copy_antigravity_stores). Antigravity has one SQLite file for each conversation
  and writes to it all the time, so only while the machine is prepared for its end
  (`Ontic.Fleet.Copies.Preparing`) is there something to copy: a clean copy that SQLite's own
  backup makes here, in a folder of its own. What is copied is that one. The key is `store:ID`.

  `Ontic.Fleet.Copies.Check` makes them, one at a time (`make/1`), once nothing wrote to the
  database for half a minute and no turn of the conversation runs. One that was written to
  later is made again. Its time of change is that of the database it was made from.

  Antigravity's own files are only read.
  """
  @behaviour Ontic.Fleet.Copies.Files

  import Ecto.Query, only: [from: 2]

  alias Ontic.ExternalSessions
  alias Ontic.Fleet.Copies.{Files, Inventory, OutsideDomain, Preparing, Receipt, Room}
  alias Ontic.Harness.ACP.AgyStore
  alias Ontic.Harness.Antigravity
  alias Ontic.Ops.Cmd
  alias Ontic.{Paths, Repo}
  alias Ontic.Sessions.Session

  @kind "antigravity_store"
  @id "[A-Za-z0-9][A-Za-z0-9-]*"
  @key Regex.compile!("\\Astore:(#{@id})\\z")
  @file_name Regex.compile!("\\A(#{@id})\\.db\\z")
  @quiet_s 30
  @make_ms to_timeout(minute: 10)
  @spare 1_000_000_000

  @impl true
  def kind, do: @kind

  @impl true
  def key?(key), do: Regex.match?(@key, key)

  @doc "The clean copy of `key`. It is `gone` while there is none of the database as it is now."
  @impl true
  def find("store:" <> id, domains) do
    with {db, login} <-
           Enum.find_value(listed(), fn {of, db, login} -> of == id && {db, login} end),
         {_place, {:ok, _domain} = told} <-
           domain(id, db, login, sessions(), OutsideDomain.facts()) do
      found(id, db, told, domains)
    else
      nil -> {:error, :gone}
      {_place, {:unknown, _why}} -> {:error, :unknown}
    end
  end

  defp found(id, db, {:ok, domain}, domains) do
    cond do
      domain not in domains -> {:error, :closed}
      made?(id, db) -> {:ok, %{path: made(id), domain: domain}}
      true -> {:error, :gone}
    end
  end

  @doc "The one that is ready and has no receipt."
  @impl true
  def next(%{keeper: keeper} = ask) do
    known =
      from(r in Receipt, where: r.keeper == ^keeper and r.kind == @kind, select: r.key)
      |> Repo.all()
      |> MapSet.new()

    waiting =
      for {id, db, login} <- listed(),
          ("store:" <> id) not in known and ("store:" <> id) not in ask.skip,
          made?(id, db),
          do: {id, db, login}

    if waiting != [] do
      sessions = sessions()
      facts = OutsideDomain.facts()

      Enum.find_value(waiting, fn {id, db, login} ->
        with false <- Files.late?(ask),
             {_place, {:ok, domain}} <- domain(id, db, login, sessions, facts) do
          if domain in ask.domains, do: "store:" <> id
        else
          true -> :late
          {_place, {:unknown, _why}} -> nil
        end
      end)
    end
  end

  @doc "Every database there is here, as it is now. None while the machine is not prepared."
  @spec all() :: [Inventory.item()]
  def all do
    case listed() do
      [] ->
        []

      listed ->
        sessions = sessions()
        facts = OutsideDomain.facts()

        for {id, db, login} <- listed do
          case domain(id, db, login, sessions, facts) do
            {_place, {:ok, domain}} -> item("store:" <> id, db, domain)
            {place, {:unknown, _why}} -> Inventory.missed("store:" <> id, db, :unknown, place)
          end
        end
    end
  end

  @doc "The item of `key` for the database `db`. Its stamp changes with each write."
  @spec item(String.t(), Path.t(), :work | :personal) :: Inventory.item()
  def item(key, db, domain) do
    case stamp(db) do
      {size, _changed, _inode} = stamp ->
        %{key: key, path: db, domain: domain, size: size, stamp: stamp}

      nil ->
        Inventory.missed(key, db, :gone)
    end
  end

  @doc """
  The clean copy of `item`, made when there is none of it as it is now. `:busy` while the
  conversation goes on, `:gone` when Antigravity deleted it, and words when it cannot be made.
  """
  @spec make(Inventory.item()) :: {:ok, Path.t()} | {:error, :busy | :gone | String.t()}
  def make(%{key: "store:" <> id, path: db}) do
    was = stamp(db)

    cond do
      # Antigravity deleted it after it was listed.
      was == nil ->
        {:error, :gone}

      made?(id, db) ->
        {:ok, made(id)}

      writes?(id, was) ->
        {:error, :busy}

      not room?(was) ->
        {:error, "This machine has too little free disk space to copy its database."}

      true ->
        backup(id, db, was)
    end
  end

  @doc "Puts away all clean copies."
  @spec clear() :: :ok
  def clear do
    File.rm_rf!(dir())
    :ok
  end

  defp backup(id, db, {_size, changed, _inode} = was) do
    made = made(id)
    # A backup from before a restart can still run.
    new = "#{made}.#{System.unique_integer([:positive])}-#{System.pid()}.new"
    File.mkdir_p!(dir())
    File.chmod!(dir(), 0o700)
    sqlite = Antigravity |> Ontic.Env.get([]) |> Keyword.get(:sqlite3, "sqlite3")
    args = ["-batch", "-cmd", ".timeout 5000", uri(db), ".backup '#{new}'"]

    with {:ok, {"", 0}} <- Cmd.run_leaf(sqlite, args, timeout: @make_ms, stderr_to_stdout: true),
         ^was <- stamp(db),
         :ok <- File.chmod(new, 0o600),
         :ok <- File.touch(new, changed),
         :ok <- File.rename(new, made) do
      {:ok, made}
    else
      _failed ->
        File.rm(new)
        # It was written to or deleted meanwhile, so the next look decides.
        if stamp(db) == was,
          do: {:error, "SQLite could not copy its database."},
          else: {:error, :busy}
    end
  end

  # It writes nothing to the database. With no log beside it, it would leave one there.
  defp uri(db) do
    path = URI.encode(db, &(URI.char_unreserved?(&1) or &1 == ?/))
    "file:#{path}?mode=ro" <> if(File.exists?(db <> "-wal"), do: "", else: "&immutable=1")
  end

  defp writes?(id, {_size, changed, _inode}) do
    System.os_time(:second) - changed < quiet_s() or
      Repo.exists?(
        from s in Session,
          where: s.harness == :antigravity and s.harness_session_id == ^id,
          where: s.status in [:starting, :running, :waiting]
      )
  end

  defp quiet_s, do: Keyword.get(Ontic.Env.get(__MODULE__, []), :quiet_s, @quiet_s)

  defp room?({size, _changed, _inode}) do
    free = Room.free()
    free == nil or free > size + @spare
  end

  defp made?(id, db) do
    with {_size, changed, _inode} <- stamp(db),
         {:ok, %File.Stat{mtime: ^changed}} <- File.stat(made(id), time: :posix),
         do: true,
         else: (_none_or_older -> false)
  end

  # Of the database and of its log, which has what was written last.
  defp stamp(db) do
    with {:ok, %File.Stat{type: :regular} = main} <- File.lstat(db, time: :posix) do
      case File.stat(db <> "-wal", time: :posix) do
        {:ok, %File.Stat{size: size} = log} when size > 0 ->
          {main.size + size, max(main.mtime, log.mtime), main.inode}

        _none ->
          {main.size, main.mtime, main.inode}
      end
    else
      _gone -> nil
    end
  end

  defp made(id), do: Path.join(dir(), id <> ".db")
  defp dir, do: Path.join(Paths.state_dir(), "antigravity-stores")

  defp listed do
    for true <- [Preparing.on?()],
        %{home: home, domain: login} <- ExternalSessions.homes(:antigravity),
        {:ok, names} <- [home |> AgyStore.path("any") |> Path.dirname() |> File.ls()],
        name <- Enum.sort(names),
        [_all, id] <- [Regex.run(@file_name, name)],
        do: {id, AgyStore.path(home, id), login}
  end

  defp sessions do
    from(s in Session,
      where: s.harness == :antigravity and not is_nil(s.harness_session_id),
      distinct: true,
      select: {s.harness_session_id, s.domain}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  # As that of its transcript, also when it has none.
  defp domain(id, db, login, sessions, facts) do
    case sessions[id] do
      nil ->
        home = db |> Path.dirname() |> Path.dirname() |> Path.dirname()
        transcript = AgyStore.transcript_jsonl_path(home, id) || ""
        OutsideDomain.of("antigravity", transcript, login, facts)

      domains ->
        {nil, {:ok, if(:personal in domains, do: :personal, else: :work)}}
    end
  end
end
