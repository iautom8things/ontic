defmodule Ontic.OwnServers.Allowances do
  @moduledoc """
  What the owner allowed with Allow in this thread (ontic.runtime.own_servers.thread_allow),
  kept in own_server_allowances over the end of a session and a restart of Ontic.

  One belongs to one thread, agent's own chat, worker or helper (`holder/1`). It counts
  while the server is set up as it was when the owner allowed it
  (ontic.runtime.own_servers.same_setup). Ontic compares that when a session opens and each
  time its program reports its servers.

  The gate reads `Ontic.Runtime.Gate.Rows` alone. `load/1` writes there what counts for a
  live session, and it runs after every change here.
  """
  import Ecto.Query

  alias Ontic.{Holds, Ledger, OwnServers, Repo, Runtime}
  alias Ontic.OwnServers.{Allowance, Antigravity, Claude, Codex}
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Runtime.Launch
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread
  alias Ontic.Workers.Worker

  @type holder :: {:agent | :thread | :worker | :helper, String.t()}
  @type digests :: %{{server :: String.t(), source :: String.t()} => String.t()}

  @doc "What an allowance of `session` belongs to, or nil for one that takes none."
  @spec holder(map()) :: holder() | nil
  def holder(session) do
    case OwnServers.chain(session) do
      # A worker with no row of its own falls back on its template, which all workers share.
      [{:agent, _id} | _] when session.kind != :chat -> nil
      [{_kind, _id} = own | _] -> own
      _none -> nil
    end
  end

  ## What counts in a live session

  @doc """
  Fills the gate row of `session` before its program starts. The setup of each server is
  read now, so what the program starts is what a later yes is for.
  """
  @spec opened(Session.t(), Launch.t()) :: :ok
  def opened(session, launch) do
    digests = digests(launch)
    own = %{own_holder: holder(session), own_digests: digests, own_same: digests}
    Rows.update(session.id, &Map.merge(&1, own))
    load(session.id)
  end

  @doc """
  Looks again at how each server is set up, when the program reported them or before a turn.
  One that changed since the session opened counts for nothing until a new session opens.
  """
  @spec checked(String.t(), Launch.t()) :: :ok
  def checked(session_id, launch) do
    now = digests(launch)

    Rows.update(session_id, fn row ->
      same = Map.filter(row[:own_digests] || %{}, fn {key, digest} -> now[key] == digest end)
      Map.put(row, :own_same, same)
    end)

    load(session_id)
  end

  @doc "Puts what counts now for the live session `session_id` where the gate reads it."
  @spec load(String.t()) :: :ok
  def load(session_id) do
    counts = counting(session_id)

    # A change here between the two reads would leave the gate with the older answer.
    if Rows.allow_servers(session_id, counts) == :ok and counting(session_id) != counts,
      do: load(session_id),
      else: :ok
  end

  defp counting(session_id) do
    with %{own_holder: {_kind, _id} = holder} = row <- Rows.get(session_id) do
      for %{server: server, digest: digest} <- stored(holder),
          digest in setups(row, server),
          do: server
    else
      _none -> []
    end
  end

  # Before the first report nobody knows which source a name has. The gate lets no call to a
  # server run until its program reported it.
  defp setups(row, server) do
    source = Map.fetch(row[:own_sources] || %{}, server)

    for {{^server, from}, digest} <- row[:own_same] || %{},
        source in [:error, {:ok, from}],
        do: digest
  end

  defp digests(%Launch{own_servers: %{on?: true}, harness: :claude} = launch),
    do: Claude.digests(launch.profile_home, launch.cwd)

  defp digests(%Launch{own_servers: %{on?: true}, harness: :codex} = launch),
    do: Codex.digests(launch)

  defp digests(%Launch{own_servers: %{on?: true}, harness: :antigravity} = launch),
    do: Antigravity.digests(launch)

  defp digests(_launch), do: %{}

  ## What the owner decides

  @doc """
  Whether the live session `session_id` runs `server` as it is set up now, so the owner can
  allow it in the thread.
  """
  @spec allowable?(String.t(), String.t()) :: boolean()
  def allowable?(session_id, server), do: setup(session_id, server) != nil

  defp setup(session_id, server) do
    with %{own_holder: {_kind, _id}, own_sources: %{^server => _source}} = row <-
           Rows.get(session_id),
         [digest] <- setups(row, server),
         do: digest,
         else: (_unknown -> nil)
  end

  @doc """
  Lets `server` run without asking in what the live session `session_id` belongs to. Only
  `Ontic.Holds.approve/3` calls it, for the owner's Allow in this thread.
  """
  @spec allow(Ledger.actor(), String.t(), String.t()) :: :ok | {:error, term()}
  def allow(actor, session_id, server) do
    with true <- OwnServers.owner?(actor) || {:error, :owner_only},
         digest when is_binary(digest) <- setup(session_id, server) || {:error, :not_live},
         %{own_holder: holder} <- Rows.get(session_id) || {:error, :not_live},
         {:ok, _} <-
           Ledger.transact(actor, "Allowed #{server} in this thread", fn _change ->
             save(holder, server, digest)
           end) do
      load(session_id)
      tell(session_id)
    end
  end

  defp save({kind, id}, server, digest) do
    Repo.insert(%Allowance{kind: kind, thing_id: id, server: server, digest: digest},
      on_conflict: {:replace, [:digest, :updated_at]},
      conflict_target: [:kind, :thing_id, :server]
    )
  end

  @doc """
  The owner takes back Allow in this thread for `server`, also with no session live. Its next
  call asks again, also one they allowed once that did not run yet.
  """
  @spec ask_again(Ledger.actor(), OwnServers.thing(), String.t()) :: :ok | {:error, term()}
  def ask_again(actor, holder, server) do
    with true <- OwnServers.owner?(actor) || {:error, :owner_only},
         {:ok, _} <-
           Ledger.transact(actor, "Took back Allow in this thread for #{server}", fn _change ->
             {:ok, holder |> of() |> where([a], a.server == ^server) |> Repo.delete_all()}
           end) do
      ids = sessions(holder)
      reload(ids)
      Holds.end_allowances(ids, server)
    end
  end

  @doc "The servers the owner allowed in `holder`, by name, with a session live or not."
  @spec allowed(OwnServers.thing()) :: [String.t()]
  def allowed(holder), do: holder |> stored() |> Enum.map(& &1.server)

  ## What ends them

  @doc "Drops all of `holder`, as when its thread is archived or its worker stopped."
  @spec forget(holder()) :: :ok
  def forget(holder) do
    case Repo.delete_all(of(holder)) do
      {0, _} -> :ok
      _some -> holder |> sessions() |> reload()
    end
  end

  @doc """
  Drops those of everything whose own servers are off after a pick for `thing`, in the
  transaction of that pick. Answers whose they were, for `dropped/1` once it committed.
  """
  @spec drop_off(OwnServers.thing()) :: [holder()]
  def drop_off(thing) do
    holders = Repo.all(from a in Allowance, distinct: true, select: {a.kind, a.thing_id})

    for holder <- holders,
        chain = chain(holder),
        thing in chain,
        not OwnServers.state(chain).on? do
      Repo.delete_all(of(holder))
      holder
    end
  end

  @doc "Tells the live sessions of `holders` that nothing is allowed in them any more."
  @spec dropped([holder()]) :: :ok
  def dropped(holders), do: Enum.each(holders, &(&1 |> sessions() |> reload()))

  defp chain({:thread, id} = holder) do
    case Repo.get(Thread, id) do
      %{agent_id: agent} -> OwnServers.chain(%{kind: :chat, thread_id: id, agent_id: agent})
      nil -> [holder, :all]
    end
  end

  defp chain({:agent, id}), do: OwnServers.chain(%{kind: :chat, agent_id: id})

  defp chain(holder) do
    newest = from s in in_holder(holder), order_by: [desc: s.inserted_at], limit: 1

    case Repo.one(newest) do
      %Session{} = session -> OwnServers.chain(session)
      nil -> [holder, :all]
    end
  end

  ## Reading

  defp of({kind, id}), do: from(a in Allowance, where: a.kind == ^kind and a.thing_id == ^id)

  defp stored(:all), do: []
  defp stored(holder), do: Repo.all(from a in of(holder), order_by: a.server)

  defp sessions(holder), do: Repo.all(from s in in_holder(holder), select: s.id)

  defp in_holder({:thread, id}), do: from(s in Session, where: s.thread_id == ^id)
  defp in_holder({:helper, id}), do: from(s in Session, where: s.id == ^id)

  defp in_holder({:agent, id}),
    do: from(s in Session, where: s.kind == :chat and s.agent_id == ^id and is_nil(s.thread_id))

  defp in_holder({:worker, id}) do
    from s in Session,
      join: w in Worker,
      on: w.ticket_ref == s.ticket_ref,
      where: s.kind == :worker and w.id == ^id
  end

  defp reload(session_ids) do
    for id <- session_ids, Rows.get(id) != nil do
      load(id)
      tell(id)
    end

    :ok
  end

  # The thread's page draws the servers from the status, a linked machine from the thread.
  defp tell(session_id) do
    for message <- [{:mcp_status, Rows.mcp_status(session_id)}, :own_servers],
        message != {:mcp_status, nil},
        do:
          Phoenix.PubSub.broadcast(
            Ontic.PubSub,
            Runtime.topic(session_id),
            {:session, session_id, message}
          )

    :ok
  end
end
