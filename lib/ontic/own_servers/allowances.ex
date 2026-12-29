defmodule Ontic.OwnServers.Allowances do
  @moduledoc """
  What the owner allowed with Allow in this thread (ontic.runtime.own_servers.thread_allow),
  kept in own_server_allowances over the end of a session and a restart of Ontic.

  One belongs to one thread, agent's own chat, worker or helper (`holder/1`). It counts
  while the server is set up as it was when the owner allowed it
  (ontic.runtime.own_servers.same_setup).

  The gate reads `Ontic.Runtime.Gate.Rows` alone and compares the two there at each call.
  `opened/2` and `checked/3` write how each server is set up, when a session opens, before
  each turn and each time its program reports. `load/1` writes what was allowed, after
  every change here.
  """
  import Ecto.Query

  alias Ontic.{Holds, Ledger, OwnServers, Repo, Runtime}
  alias Ontic.Holds.Hold
  alias Ontic.OwnServers.{Allowance, Antigravity, Claude, Codex}
  alias Ontic.Runtime.Gate.Call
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
  A local one that changed since the session opened, or that Ontic cannot read, has no source
  until it is as it was or a new session opens. So it asks in Run free too. `reported` goes
  into the gate's row in the same write, so no call meets a new source with what was allowed
  for the old one.

  Answers the servers that changed since the last look, for the owner to read why they ask.
  """
  @spec checked(String.t(), Launch.t(), map()) :: [String.t()]
  def checked(session_id, launch, reported \\ %{}) do
    now = digests(launch)
    before = told(session_id)

    Rows.update(session_id, fn row ->
      same =
        Map.filter(row[:own_digests] || %{}, fn {key, digest} ->
          digest != nil and now[key] == digest
        end)

      row |> Map.merge(reported) |> Map.put(:own_same, same) |> placed(reported[:own_sources])
    end)

    for {name, _source} = server <- told(session_id), server not in before, do: name
  end

  # The row keeps what the program last said beside what counts, so a server that is as it was
  # gets its source back.
  defp placed(%{own_same: same} = row, reported) do
    said = reported || row[:own_reported] || %{}

    lost = for {_name, source} = one <- said, OwnServers.local?(source), same[one] == nil, do: one

    # One that a report leaves out for a while is still one the owner read of.
    out =
      for {name, _source} = one <- row[:own_told] || [],
          not is_map_key(said, name) and same[one] == nil,
          do: one

    Map.merge(row, %{
      own_reported: said,
      own_sources: Map.merge(said, Map.new(lost, fn {name, _source} -> {name, nil} end)),
      own_told: lost ++ out
    })
  end

  defp told(session_id), do: (Rows.get(session_id) || %{})[:own_told] || []

  @doc "Puts what the owner allowed for the live session `session_id` where the gate reads it."
  @spec load(String.t()) :: :ok
  def load(session_id) do
    grants = grants(session_id)

    # A change here between the two reads would leave the gate with the older answer.
    if Rows.allow_servers(session_id, grants) == :ok and grants(session_id) != grants,
      do: load(session_id),
      else: :ok
  end

  defp grants(session_id) do
    case Rows.get(session_id) do
      %{own_holder: {_kind, _id} = holder} -> Map.new(stored(holder), &{&1.server, &1.digest})
      _none -> %{}
    end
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
  What a hold of `call` keeps of its server, for a later Allow in this thread: where it is
  from and how it is set up, as the gate's `row` knew both when it held the call.
  """
  @spec bound(map(), Call.t()) :: map()
  def bound(row, %Call{server: server, source: source}),
    do: %{"own_source" => source, "own_setup" => (row[:own_same] || %{})[{server, source}]}

  @doc """
  Lets the server of `hold` run without asking in what its session belongs to. Only
  `Ontic.Holds.approve/3` calls it, in the transaction of the owner's Allow in this thread.
  It refuses one whose source or setup is not the one the hold was opened for, and one whose
  switch is off by now.
  """
  @spec grant(Hold.t()) :: :ok | {:error, {:refused, String.t()}}
  def grant(%Hold{payload: %{"own_server" => server} = payload} = hold) do
    lock!()
    row = Rows.get(hold.session_id) || %{}
    source = payload["own_source"]
    now = {(row[:own_sources] || %{})[server], (row[:own_same] || %{})[{server, source}]}

    cond do
      payload["own_setup"] == nil or now != {source, payload["own_setup"]} ->
        {:error, {:refused, changed_text(server)}}

      not on?(row[:own_holder]) ->
        {:error, {:refused, "Your MCP servers are off here now. Choose Allow once instead."}}

      true ->
        save(row.own_holder, server, payload["own_setup"])
    end
  end

  defp on?({_kind, _id} = holder), do: OwnServers.state(chain(holder)).on?
  defp on?(nil), do: false

  defp changed_text(server),
    do:
      "Ontic could not read how #{server} is set up, or that changed since it asked. " <>
        "Choose Allow once, or start the session again."

  defp save({kind, id}, server, digest) do
    Repo.insert!(%Allowance{kind: kind, thing_id: id, server: server, digest: digest},
      on_conflict: {:replace, [:digest, :updated_at]},
      conflict_target: [:kind, :thing_id, :server]
    )

    :ok
  end

  @doc "Tells the gate and the pages of `grant/1`, once its transaction stands."
  @spec granted(Hold.t()) :: :ok
  def granted(%Hold{session_id: id}), do: reload([id])

  @doc """
  Holds the picks and what is allowed still until the transaction ends. `grant/1` and
  `Ontic.OwnServers.set/3` take it, so a switch turned off never misses a grant, and a grant
  never misses the switch.
  """
  @spec lock!() :: term()
  def lock!, do: Repo.advisory_lock!("own_servers")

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
    {:ok, {dropped, _}} =
      Repo.transaction(fn ->
        lock!()
        Repo.delete_all(of(holder))
      end)

    if dropped > 0, do: holder |> sessions() |> reload(), else: :ok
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
