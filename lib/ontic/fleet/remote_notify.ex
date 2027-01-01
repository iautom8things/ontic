defmodule Ontic.Fleet.RemoteNotify do
  @moduledoc """
  Keeps each start on a remote peer (`instance`) by an id of its own
  (`open/4`, ontic.workers.start_once), written before the request leaves. When no
  answer comes, the sweep asks the machine what became of that id, and nothing
  starts in its place. The row is a memory. It never blocks a start.

  Tracks `notify: true` workers started on a remote peer (`instance`) and
  delivers one durable completion notice back to the local starter session when
  the remote worker goes idle, finishes, merges, stops, or fails.

  The end of a round is not the end of the worker. The row stays as `notified`
  and counts as nothing that runs, and when its worker runs again it is `active`
  again. `told` holds the session and turn the starter last heard of, so each
  round is told once.

  A stop that its machine could not take waits on the row (`keep_stop/3`) and goes
  out as soon as that machine is back, by the start's id, so it never stops a
  later run.

  A machine that stays silent for 6 hours is told once for that outage, and the
  watch stays active, so the finish still comes when it is back. A link that is
  removed ends the watch.

  Driven by `Ontic.Fleet.Peer` snapshots (`on_snapshot/2`), so it works even
  against peers that have not yet been upgraded to push worker completion
  callbacks back over the wire.
  """
  use Ontic, :schema

  import Ecto.Query, only: [dynamic: 2, from: 2]

  require Logger

  alias Ontic.Fleet.{AgentRpc, Outbox}
  alias Ontic.Holds.Notify
  alias Ontic.Repo
  alias Ontic.Sessions.Session

  @type t :: %__MODULE__{}

  @hint_table :ontic_remote_notify_hint
  @ref ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,99}\z/
  @terminal_states ~w(idle failed ended_early ended stopped dequeued) ++
                     ["crashed", "failed to start"]
  # A worker in one of these can still get another round.
  @round_ends ~w(idle ended)
  @messaged "messaged"
  # It has a question or a decision open on Home.
  @asks "waiting"
  @unreachable "unreachable"

  @doc false
  @spec init() :: :ok
  def init do
    if :ets.whereis(@hint_table) == :undefined do
      :ets.new(@hint_table, [:named_table, :public, :set, read_concurrency: true])
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Fast hint indicating whether this scope may have active remote worker watches.
  Starts true in prod/dev until an empty scan clears it, and starts false per
  async test owner until `register/4` inserts a watch.
  """
  @spec maybe_active?() :: boolean()
  def maybe_active? do
    case :ets.whereis(@hint_table) do
      :undefined ->
        true

      _ ->
        case :ets.lookup(@hint_table, hint_scope()) do
          [{_, flag}] -> flag
          [] -> hint_scope() == :global
        end
    end
  end

  @doc false
  @spec note_empty() :: :ok
  def note_empty do
    if :ets.whereis(@hint_table) != :undefined and not Repo.exists?(open_rows()) do
      :ets.insert(@hint_table, {hint_scope(), false})
    end

    :ok
  end

  defp mark_active do
    if :ets.whereis(@hint_table) != :undefined do
      :ets.insert(@hint_table, {hint_scope(), true})
    end

    :ok
  end

  defp hint_scope, do: Ontic.Env.async_owner() || :global

  schema "remote_worker_watches" do
    field :peer, :string
    field :ticket_ref, :string
    field :starter_session_id, Ecto.UUID
    field :starter_agent_id, Ecto.UUID
    field :starter_thread_id, Ecto.UUID
    field :project_id, Ecto.UUID
    field :domain, Ecto.Enum, values: [:work, :personal], default: :work
    field :last_state, :string
    field :status, Ecto.Enum, values: [:active, :notified, :cancelled], default: :active
    field :notified_at, :utc_datetime_usec
    field :start_id, Ecto.UUID
    field :request, :string
    field :answered_at, :utc_datetime_usec
    field :told, :string
    field :stop_asked_at, :utc_datetime_usec
    timestamps()
  end

  # How long a start may take before a machine that does not know it never got it.
  @lost_after 300
  # The agent may repeat a call before it reads what became of it.
  @repeat_for 3_600
  # What tells the agent that nobody follows a run of its start any more.
  @start_again ["lost", "cannot say", "unlinked", "no longer listed there"]
  @unanswered "unanswered"
  # After these nothing of the start's run is left to follow.
  @over ~w(stopped dequeued replaced) ++ @start_again
  # How long a worker whose round is over is still looked for in the snapshots.
  @follow_days 14
  # How long a message may take to start a turn there. An older machine names no
  # turn, so its idle is believed sooner.
  @round_starts 300
  @round_starts_unnamed 30

  @doc """
  Writes the row for the start `params` on `peer` before it is sent, and answers
  `{:new, watch}`. The watch's `start_id` goes with the request. When the same
  session sent the same params before, that request is over and its caller got no
  answer, its row and id serve again (`{:again, watch}`), so the machine finds the
  worker it may have. That holds while the row waits for something and for an hour
  after, also when the sweep heard from the machine first. Two equal starts at one
  time stay two starts.

  Without `:new` only such an earlier row is answered, else nil: an older machine
  is sent no id. Without `:notify` the row wakes nobody, except to say what became
  of a start with no answer. A brief goes by a stand-in ref until the machine names
  its worker. The calling process holds the request until it ends (`in_flight?/1`).
  """
  @spec open(String.t(), map(), Session.t(), keyword()) :: {:new | :again, t()} | nil
  def open(peer, params, %Session{} = session, opts) do
    request = request(params)
    ref = params["ticket_ref"] || "adhoc-" <> binary_part(request, 0, 8)

    # Who starts it there again no longer wants the stop that waits.
    Repo.update_all(
      from(w in __MODULE__,
        where: w.peer == ^peer and w.ticket_ref == ^ref and not is_nil(w.stop_asked_at),
        where: ^own(session)
      ),
      set: [stop_asked_at: nil]
    )

    before = Enum.find(earlier(peer, request, session), &(opts[:new] || waits?(&1)))

    opened =
      cond do
        before ->
          {:again, before}

        opts[:new] and Regex.match?(@ref, ref) ->
          status = if opts[:notify], do: :active, else: :cancelled
          fields = [start_id: Ecto.UUID.generate(version: 7), request: request, status: status]
          {:new, peer |> new(ref, session) |> struct!(fields) |> insert!()}

        true ->
          nil
      end

    with {_, watch} <- opened, do: Registry.register(Ontic.Runtime.Registry, key(watch), :start)
    opened
  end

  @doc """
  Whether `open/4` would let an earlier row serve again for the start `params` on
  `peer`, so a repeat has to go there and nowhere else. A read: no row changes.
  """
  @spec sent?(String.t(), map(), Session.t()) :: boolean()
  def sent?(peer, params, %Session{} = session),
    do: earlier(peer, request(params), session) != []

  defp request(params) do
    hash = :crypto.hash(:sha256, :erlang.term_to_binary(Enum.sort(params)))
    Base.encode16(hash, case: :lower)
  end

  defp earlier(peer, request, session) do
    since = DateTime.add(DateTime.utc_now(), -@repeat_for, :second)

    Repo.all(
      from w in __MODULE__,
        where: w.peer == ^peer and w.request == ^request,
        where: w.starter_session_id == ^session.id,
        # A later round is no repeat, so it does not make the row serve again.
        where:
          ^dynamic(
            [w],
            (^open() and is_nil(w.notified_at)) or w.answered_at > ^since or
              w.notified_at > ^since
          ),
        order_by: [desc: w.inserted_at]
    )
    |> Enum.reject(&in_flight?/1)
  end

  defp waits?(watch), do: watch.answered_at == nil and watch.status != :notified

  # The registry forgets it when the call ends or its process dies.
  defp in_flight?(%{start_id: id, answered_at: nil} = watch) when id != nil,
    do: Registry.lookup(Ontic.Runtime.Registry, key(watch)) != []

  defp in_flight?(_watch), do: false

  defp key(watch), do: Ontic.Runtime.registry_key({__MODULE__, watch.start_id})
  defp landed(watch), do: Registry.unregister(Ontic.Runtime.Registry, key(watch))

  @doc "No answer came to the start of `watch`, so the sweep asks for it."
  @spec unanswered(t()) :: :ok
  def unanswered(watch) do
    landed(watch)
    update_open(watch, last_state: @unanswered)
  end

  @doc "The start of `watch` was refused, so nothing runs for it."
  @spec refused(t()) :: :ok
  def refused(watch) do
    landed(watch)
    Repo.delete_all(from w in __MODULE__, where: w.id == ^watch.id)
    :ok
  end

  @doc """
  The machine answered the start of `watch` with `body`. Answers whether the
  watch now follows a worker. A body without the start's id comes from an older
  release, whose worker is known by its ref alone.
  """
  @spec started(t(), map()) :: boolean()
  def started(watch, body) do
    landed(watch)
    Repo.update_all(from(w in __MODULE__, where: w.id == ^watch.id), set: [request: nil])
    ref = body["ticket"] || watch.ticket_ref

    # The ticket runs on a third machine, or in a later run that is not this start's.
    if not Regex.match?(@ref, ref) or is_binary(body["instance"]) or
         body["start"] == "replaced" do
      refused(watch)
      false
    else
      now = DateTime.utc_now()
      known? = body["start_id"] == watch.start_id

      # One worker tells one session once, however often that session started it.
      if watch.status == :active and body["state"] != nil do
        Repo.delete_all(
          from w in __MODULE__,
            where: w.peer == ^watch.peer and w.ticket_ref == ^ref and w.id != ^watch.id,
            where: w.starter_session_id == ^watch.starter_session_id,
            where: w.status == :active and (is_nil(w.start_id) or not is_nil(w.answered_at))
        )

        Repo.update_all(
          from(w in __MODULE__,
            where: w.peer == ^watch.peer and w.ticket_ref == ^ref and w.id != ^watch.id,
            where: w.starter_session_id == ^watch.starter_session_id and w.status == :notified
          ),
          set: [status: :cancelled]
        )
      end

      update_open(watch,
        ticket_ref: ref,
        last_state: body["status"] || body["state"] || "starting",
        answered_at: now,
        start_id: if(known?, do: watch.start_id)
      )

      watch.status == :active
    end
  end

  # What still waits for something: a worker's end, the answer to a start, or a stop.
  defp open_rows, do: from(w in __MODULE__, where: ^open())

  defp open do
    dynamic(
      [w],
      w.status == :active or not is_nil(w.stop_asked_at) or
        (w.status == :cancelled and not is_nil(w.start_id) and is_nil(w.answered_at))
    )
  end

  @doc """
  The rows that wait for nothing and did not change since `before`. The last one of a
  conversation for a worker stays: it says on which machine that worker is, and what the
  conversation used is asked there (`Ontic.Threads.Lineage.family/2`). A later start that never
  ran there says neither, so it takes the place of none.
  """
  @spec over_before(DateTime.t()) :: Ecto.Query.t()
  def over_before(before) do
    later =
      from l in __MODULE__,
        where: l.peer == parent_as(:watch).peer and l.ticket_ref == parent_as(:watch).ticket_ref,
        where:
          l.starter_session_id == parent_as(:watch).starter_session_id or
            l.starter_thread_id == parent_as(:watch).starter_thread_id,
        where: l.inserted_at > parent_as(:watch).inserted_at,
        where: is_nil(l.last_state) or l.last_state not in ["lost", "replaced"]

    from w in __MODULE__,
      as: :watch,
      where: w.updated_at < ^before and w.id not in subquery(from o in open_rows(), select: o.id),
      where: exists(later)
  end

  defp update_open(watch, set) do
    Repo.update_all(from(w in open_rows(), where: w.id == ^watch.id),
      set: [{:updated_at, DateTime.utc_now()} | set]
    )

    :ok
  end

  defp new(peer, ref, session) do
    %__MODULE__{
      peer: peer,
      ticket_ref: ref,
      starter_session_id: session.id,
      starter_agent_id: session.agent_id,
      starter_thread_id: session.thread_id,
      project_id: session.project_id,
      domain: session.domain || :work
    }
  end

  defp insert!(watch) do
    watch = Repo.insert!(watch)
    mark_active()
    watch
  end

  @doc """
  Registers (or refreshes) a remote worker completion watch for `session` on
  `{peer, ticket_ref}`. The ref can be the peer's own answer and goes into the
  notice, so one that is not a ref is refused.
  """
  @spec register(String.t(), String.t(), Session.t(), String.t() | nil) ::
          {:ok, t()} | {:error, term()}
  def register(peer, ticket_ref, %Session{} = session, initial_state \\ nil)
      when is_binary(peer) and is_binary(ticket_ref) do
    if Regex.match?(@ref, ticket_ref),
      do: watch(peer, ticket_ref, session, initial_state),
      else: {:error, :invalid_ref}
  end

  defp watch(peer, ticket_ref, session, initial_state) do
    existing =
      Repo.one(
        from w in __MODULE__,
          where:
            w.peer == ^peer and w.ticket_ref == ^ticket_ref and
              w.starter_session_id == ^session.id and w.status == :active and
              is_nil(w.start_id),
          limit: 1
      )

    result =
      case existing do
        %__MODULE__{} = watch ->
          watch
          |> Ecto.Changeset.change(last_state: initial_state || watch.last_state)
          |> Repo.update()

        nil ->
          peer |> new(ticket_ref, session) |> struct!(last_state: initial_state) |> Repo.insert()
      end

    if match?({:ok, _}, result), do: mark_active()
    result
  end

  @doc """
  Evaluates active remote worker watches for `peer` against a freshly fetched
  `snapshot`. Any worker that transitioned to an idle/terminal state wakes its
  local starter once via `Ontic.Holds.Notify.deliver_or_enqueue/4`.
  """
  @spec on_snapshot(String.t(), map()) :: :ok
  def on_snapshot(peer, %{} = snapshot) when is_binary(peer) do
    since = DateTime.add(DateTime.utc_now(), -@follow_days, :day)

    followed =
      dynamic(
        [w],
        w.status == :notified and not is_nil(w.start_id) and w.updated_at > ^since and
          w.last_state not in @over
      )

    watches =
      Repo.all(
        from w in __MODULE__, where: w.peer == ^peer, where: ^dynamic([w], ^open() or ^followed)
      )

    {stops, watches} = Enum.split_with(watches, & &1.stop_asked_at)
    send_stops(peer, stops)

    asking =
      for %{"session_id" => id} <- List.wrap(snapshot["waiting"]), id, into: MapSet.new(), do: id

    # The list can be filtered or shortened, so a missing worker proves nothing.
    # It does prove that the machine is back, so its next outage is told again.
    for watch <- watches, not in_flight?(watch) do
      case listed(watch, snapshot) do
        nil -> if watch.last_state == @unreachable, do: keep_state(watch, back_to(watch))
        worker -> watch |> found(worker["ref"]) |> check_watch(asks_now(worker, asking))
      end
    end

    :ok
  rescue
    error ->
      Logger.warning("RemoteNotify.on_snapshot failed for #{peer}: #{Exception.message(error)}")
      :ok
  end

  def on_snapshot(_peer, _snapshot), do: :ok

  # A start with an id is only ever its own run. The ticket's row there can be a run
  # from last week, or a later one. A machine that went back to an older release
  # knows its worker by name only.
  defp listed(watch, snapshot) do
    by_id? = by_id?(watch, snapshot)

    Enum.find(List.wrap(snapshot["workers"]), fn
      %{"ref" => ref} = worker when is_binary(ref) ->
        if by_id?,
          do: watch.start_id in List.wrap(worker["start_ids"]),
          else: ref == watch.ticket_ref

      _other ->
        false
    end)
  end

  defp by_id?(%{start_id: nil}, _snapshot), do: false
  defp by_id?(%{answered_at: nil}, _snapshot), do: true
  # Its round was told, and a run by that name may be anybody's.
  defp by_id?(%{status: :notified}, _snapshot), do: true
  defp by_id?(_watch, snapshot), do: knows_ids?(snapshot)

  # A tool reaches this module, so it asks the snapshot itself and not the store of machines.
  defp knows_ids?(snapshot), do: is_integer(snapshot["protocol_version"])

  # The machine turned out to run an older release, so nobody can ask it for the start.
  defp cannot_say(%{start_id: id, answered_at: nil} = watch) when id != nil,
    do: unless(in_flight?(watch), do: notify_once(watch, "cannot say", nil))

  defp cannot_say(_watch), do: :ok

  defp age(watch), do: DateTime.diff(DateTime.utc_now(), watch.inserted_at, :second)

  defp back_to(%{start_id: id, answered_at: nil}) when id != nil, do: @unanswered
  defp back_to(_watch), do: "running"

  # The machine names the worker of a start it never answered.
  defp found(%{start_id: id, answered_at: nil} = watch, ref) when id != nil do
    ref = if is_binary(ref) and Regex.match?(@ref, ref), do: ref, else: watch.ticket_ref
    %{watch | ticket_ref: ref}
  end

  defp found(watch, _ref), do: watch

  @doc "All active remote worker watches, oldest first."
  @spec list_active() :: [t()]
  def list_active do
    Repo.all(from w in __MODULE__, where: w.status == :active, order_by: [asc: w.inserted_at])
  end

  @default_offline_seconds 21_600

  @doc """
  Reconciles active remote worker watches that may have been stranded by missed
  SSE snapshots, workers rolling out of snapshot windows, or long-disconnected
  peers (called by `Ontic.Jobs.ReliabilitySweep`). It asks an online machine
  about each worker its list lacks. An outage counts from the moment the
  machine went silent (`failed_at`), not from the worker's last change.

  Pass `peer_lookup: (String.t() -> map() | nil)` (for example
  `&Ontic.Fleet.Store.get/1` from a non-tool caller) so this module never
  references the fleet store directly. Returns reconciled watch ids.
  """
  @spec reconcile_stale(DateTime.t(), keyword()) :: [String.t()]
  def reconcile_stale(now \\ DateTime.utc_now(), opts \\ []) do
    if not maybe_active?() do
      []
    else
      case Repo.all(from w in open_rows(), order_by: [asc: w.inserted_at]) do
        [] ->
          note_empty()
          []

        watches ->
          offline_seconds = Keyword.get(opts, :offline_seconds, @default_offline_seconds)
          peer_lookup = Keyword.get(opts, :peer_lookup, fn _ -> nil end)

          watches
          |> Enum.group_by(& &1.peer)
          |> Enum.flat_map(fn {peer, peer_watches} ->
            reconcile_peer_watches(
              peer,
              peer_watches,
              now,
              offline_seconds,
              peer_lookup
            )
          end)
      end
    end
  end

  defp reconcile_peer_watches(
         peer,
         peer_watches,
         now,
         offline_seconds,
         peer_lookup
       ) do
    case peer_lookup.(peer) do
      %{status: :online, snapshot: %{} = snapshot} ->
        on_snapshot(peer, snapshot)
        unless knows_ids?(snapshot), do: Enum.each(peer_watches, &cannot_say/1)

        peer_watches
        |> Enum.reject(&(&1.stop_asked_at || in_flight?(&1) || listed(&1, snapshot)))
        |> Enum.map(&{&1, by_id?(&1, snapshot)})
        |> then(&ask(peer, &1))

        ids = Enum.map(peer_watches, & &1.id)

        Repo.all(
          from w in __MODULE__,
            where: w.id in ^ids and w.status == :notified,
            order_by: [asc: w.inserted_at],
            select: w.id
        )

      nil ->
        if unlinked?(peer) do
          Enum.each(peer_watches, &notify_once(&1, "unlinked", nil))
          Enum.map(peer_watches, & &1.id)
        else
          []
        end

      offline ->
        since = silent_since(offline)

        if since != nil and DateTime.diff(now, since, :second) >= offline_seconds,
          do:
            for(
              %{stop_asked_at: nil} = watch <- peer_watches,
              tell_unreachable(watch, since),
              do: watch.id
            ),
          else: []
    end
  end

  # A peers.json that cannot be read, or a broken entry, is no removed link.
  defp unlinked?(name) do
    case Ontic.Instances.read_peers() do
      {:ok, %{peers: peers, refused: refused}} ->
        not Enum.any?(peers, &(&1.name == name)) and not List.keymember?(refused, name, 0)

      {:error, _why} ->
        false
    end
  end

  # After a start here `last_seen_at` can be old while nothing has failed yet,
  # so it counts only for a link that is turned off and never tried.
  defp silent_since(%{failed_at: %DateTime{} = at}), do: at
  defp silent_since(%{enabled: false} = peer), do: peer[:last_seen_at]
  defp silent_since(_peer), do: nil

  # The watch stays active and `last_state` keeps that this outage was told.
  # The finish has its own message id, so the inbox does not drop it.
  defp tell_unreachable(watch, since) do
    now = DateTime.utc_now()

    {count, _} =
      Repo.update_all(
        from(w in open_rows(),
          where: w.id == ^watch.id,
          where: is_nil(w.last_state) or w.last_state != @unreachable
        ),
        set: [last_state: @unreachable, updated_at: now]
      )

    if count == 1 do
      id = message_id(watch) <> ":silent:#{DateTime.to_unix(since)}"
      text = notice_text(watch, @unreachable, nil)
      Notify.deliver_or_enqueue(watch.starter_session_id, text, "workers.notify", id)
    end

    count == 1
  end

  defp message_id(watch), do: "remote-worker:#{watch.peer}:#{watch.ticket_ref}:#{watch.id}"

  # Asks the machine itself about each worker its list lacks. When it does not
  # answer, nothing is known, and the next sweep asks again.
  defp ask(_name, []), do: :ok

  defp ask(name, watches) do
    with {:ok, peer} <- AgentRpc.peer(name) do
      Enum.reduce_while(watches, :ok, fn {watch, by_id?}, :ok ->
        domain =
          if watch.domain in peer.allowed_domains,
            do: watch.domain,
            else: hd(peer.allowed_domains)

        from = %{agent: agent_slug(watch.starter_agent_id), session_id: watch.starter_session_id}

        params =
          if by_id?,
            do: %{"start_id" => watch.start_id},
            else: %{"ticket_ref" => watch.ticket_ref}

        case status(peer, domain, params, from) do
          {:ok, %{"start" => _} = body} when by_id? ->
            start_answered(watch, body)
            {:cont, :ok}

          # A machine that went back to an older release lists every worker instead.
          _other when by_id? ->
            {:cont, :ok}

          {:ok, %{"workers" => [%{"state" => state} = worker | _]}} ->
            answered(watch, state, run(worker))
            {:cont, :ok}

          {:ok, %{"workers" => []}} ->
            notify_once(watch, "no longer listed there", nil)
            {:cont, :ok}

          _unknown ->
            {:halt, :ok}
        end
      end)
    end

    :ok
  end

  # A start may have gone under the other key, and only that one sees its worker.
  defp status(peer, domain, params, from), do: elem(find(peer, domain, params, from), 1)

  # The answer with the domain whose key got it.
  defp find(peer, domain, params, from) do
    ask = &AgentRpc.request(peer, &1, :get, "/workers/status", params, from)

    case ask.(domain) do
      {:cross_domain, other} when other != domain ->
        if other in peer.allowed_domains, do: {other, ask.(other)}, else: {domain, :unknown}

      answer ->
        {domain, answer}
    end
  end

  # What a notice needs of the worker that machine answered with.
  defp run(%{"stopped_answering" => true} = worker),
    do:
      Map.take(
        worker,
        ~w(session_id turn stopped_answering last_action changed_protected)
      )

  defp run(worker), do: Map.take(worker, ~w(session_id turn no_answer changed_protected))

  defp start_answered(watch, %{"start_id" => id}) when id != watch.start_id, do: :ok

  defp start_answered(
         watch,
         %{"start" => "current", "workers" => [%{"state" => state} = w | _]} = body
       ),
       do:
         watch
         |> found(w["ticket"])
         |> answered(
           state,
           w |> run() |> Map.put("start_ids", body["start_ids"])
         )

  defp start_answered(watch, %{"start" => "replaced", "workers" => [worker | _]}),
    do: watch |> found(worker["ticket"]) |> notify_once("replaced", nil)

  defp start_answered(%{answered_at: nil} = watch, %{"start" => "unknown"}),
    do: if(age(watch) >= @lost_after, do: notify_once(watch, "lost", nil))

  defp start_answered(watch, %{"start" => "unknown"}),
    do: notify_once(watch, "no longer listed there", nil)

  defp start_answered(_watch, _body), do: :ok

  defp agent_slug(id) do
    agent = id && Ontic.Agents.by_ids([id])[id]
    (agent && agent.slug) || "agent"
  end

  defp answered(watch, "waiting" <> _, _run), do: keep_state(watch, "waiting")

  defp answered(watch, state, _run) when state in ~w(queued starting running),
    do: keep_state(watch, state)

  # Only words Ontic knows go into the notice, never the peer's own.
  defp answered(watch, state, run)
       when state in @terminal_states,
       do: over(watch, state, run)

  defp answered(watch, _state, run), do: over(watch, "ended", run)

  @doc "Cancels any active remote worker watch for `{peer, ticket_ref}`."
  @spec cancel(String.t(), String.t()) :: non_neg_integer()
  def cancel(peer, ticket_ref) when is_binary(peer) and is_binary(ticket_ref) do
    now = DateTime.utc_now()

    {count, _} =
      Repo.update_all(
        from(w in __MODULE__,
          where: w.peer == ^peer and w.ticket_ref == ^ticket_ref and w.status == :active
        ),
        set: [status: :cancelled, answered_at: now, updated_at: now]
      )

    count
  end

  ## The rows of one starter

  # A chat goes on in a later session of its thread, or of its agent when it has none.
  defp own(%Session{thread_id: id} = session) when is_binary(id),
    do: dynamic([w], w.starter_session_id == ^session.id or w.starter_thread_id == ^id)

  defp own(%Session{kind: :chat} = session) do
    dynamic(
      [w],
      w.starter_session_id == ^session.id or
        (w.starter_agent_id == ^session.agent_id and is_nil(w.starter_thread_id))
    )
  end

  defp own(session), do: dynamic([w], w.starter_session_id == ^session.id)

  defp newest(query, session),
    do: Repo.one(from w in query, where: ^own(session), order_by: [desc: w.inserted_at], limit: 1)

  @doc """
  The linked machine `session` last started `ref` on, or nil. With `since`, the
  time of a run here, only a later start counts.
  """
  @spec machine(String.t(), Session.t(), DateTime.t() | nil) :: String.t() | nil
  def machine(ref, session, since) do
    with %{peer: peer, inserted_at: at} <-
           newest(from(w in __MODULE__, where: w.ticket_ref == ^ref), session),
         true <- since == nil or DateTime.after?(at, since),
         {:ok, _linked} <- AgentRpc.peer(peer) do
      peer
    else
      _here -> nil
    end
  end

  @doc """
  The linked machines other than `peer` where a start of `ref` has not ended yet,
  as far as this machine knows. A work session hears only of work.
  """
  @spec running_elsewhere(String.t(), String.t() | nil, Session.t()) :: [String.t()]
  def running_elsewhere(ref, peer, session) do
    if maybe_active?() do
      seen = if session.domain == :personal, do: [:work, :personal], else: [:work]

      Repo.all(
        from w in __MODULE__,
          where: w.ticket_ref == ^ref and w.status == :active and w.domain in ^seen,
          select: w.peer,
          distinct: true
      ) -- [peer]
    else
      []
    end
  end

  @doc "`session` wrote to `ref` on `peer`, so the round that this starts is told too."
  @spec expect_round(String.t(), String.t(), Session.t()) :: :ok
  def expect_round(peer, ref, session) do
    told =
      from w in __MODULE__,
        where: w.peer == ^peer and w.ticket_ref == ^ref and w.status == :notified,
        where: not is_nil(w.start_id) and w.last_state not in @over

    with %{} = watch <- newest(told, session), do: reopen(watch, @messaged)
    :ok
  end

  @doc "`session` stopped `ref` on `peer` itself, so it is told nothing more of it."
  @spec stopped(String.t(), String.t(), Session.t()) :: :ok
  def stopped(peer, ref, session) do
    now = DateTime.utc_now()

    Repo.update_all(
      from(w in __MODULE__,
        where: w.peer == ^peer and w.ticket_ref == ^ref and w.status in [:active, :notified],
        where: ^own(session)
      ),
      set: [
        status: :cancelled,
        request: nil,
        answered_at: now,
        stop_asked_at: nil,
        updated_at: now
      ]
    )

    :ok
  end

  @doc "Whether `Ontic.Fleet.AgentRpc.ask/6` got no answer, so the machine may be asleep."
  @spec no_answer?(term()) :: boolean()
  def no_answer?({:unsure, _why}), do: true
  def no_answer?({:error, "Ontic could not reach " <> _}), do: true
  def no_answer?(_answer), do: false

  @doc """
  Keeps `session`'s stop of `ref` until `peer` is back. Answers false for a
  worker whose start has no id: a run by that name may be another one by then. With `run`,
  the ids of the starts of one run, only a start of that run counts.
  """
  @spec keep_stop(String.t(), String.t(), Session.t(), [String.t()] | nil) :: boolean()
  def keep_stop(peer, ref, session, run \\ nil) do
    known =
      from w in __MODULE__,
        where: w.peer == ^peer and w.ticket_ref == ^ref and not is_nil(w.start_id)

    known = if run, do: from(w in known, where: w.start_id in ^run), else: known

    case newest(known, session) do
      nil ->
        false

      watch ->
        Repo.update_all(from(w in __MODULE__, where: w.id == ^watch.id),
          set: [stop_asked_at: DateTime.utc_now()]
        )

        # What this chat wrote before would start the worker again after the stop.
        from(o in Outbox,
          where: o.target_instance == ^peer and o.target_ref == ^ref and o.status == :queued,
          where: o.sender_session_id == ^session.id
        )
        |> Repo.all()
        |> Enum.each(&Outbox.failed!(&1, "You stopped #{ref} before this went."))

        mark_active()
        true
    end
  end

  # The peer's own process reads the snapshot, so the calls run beside it. A stop
  # sent twice is one stop.
  defp send_stops(_name, []), do: :ok

  defp send_stops(name, watches) do
    callers = Ontic.Env.test_callers()

    send = fn ->
      Ontic.Env.adopt_callers(callers)

      with {:ok, peer} <- AgentRpc.peer(name),
           do: Enum.each(watches, &unless(in_flight?(&1), do: send_stop(peer, &1)))
    end

    if Process.whereis(Ontic.Workers.Tasks),
      do: Task.Supervisor.start_child(Ontic.Workers.Tasks, send),
      else: Task.start(send)

    :ok
  end

  defp send_stop(peer, watch) do
    from = %{agent: agent_slug(watch.starter_agent_id), session_id: watch.starter_session_id}

    domain =
      if watch.domain in peer.allowed_domains, do: watch.domain, else: hd(peer.allowed_domains)

    case find(peer, domain, %{"start_id" => watch.start_id}, from) do
      {domain, {:ok, %{"start" => "current", "workers" => [worker | _]}}} ->
        watch = found(watch, worker["ticket"])
        params = %{"ticket_ref" => watch.ticket_ref}

        # A new start may have taken it back while that machine answered.
        if Repo.exists?(
             from w in __MODULE__, where: w.id == ^watch.id and not is_nil(w.stop_asked_at)
           ) do
          case AgentRpc.ask(peer, domain, :post, "/workers/stop", params, from) do
            {:ok, _body} -> stop_over(watch, :sent)
            answer -> unless no_answer?(answer), do: stop_over(watch, :refused)
          end
        end

      {_domain, {:ok, %{"start" => "replaced"}}} ->
        stop_over(watch, :replaced)

      {_domain, {:ok, %{"start" => "unknown"}}} ->
        if watch.answered_at || age(watch) >= @lost_after, do: stop_over(watch, :unknown)

      _nothing_known ->
        :ok
    end
  end

  defp stop_over(watch, became) do
    now = DateTime.utc_now()
    # A worker that was not stopped goes on, and so does its watch. Else the same
    # words are a new start from now on.
    ended = if became == :refused, do: [], else: [status: :cancelled, request: nil]

    {count, _} =
      Repo.update_all(
        from(w in __MODULE__, where: w.id == ^watch.id and not is_nil(w.stop_asked_at)),
        set:
          ended ++
            [
              stop_asked_at: nil,
              ticket_ref: watch.ticket_ref,
              answered_at: watch.answered_at || now,
              updated_at: now
            ]
      )

    if count == 1 do
      id = message_id(watch) <> ":stop:#{DateTime.to_unix(watch.stop_asked_at, :microsecond)}"
      text = stop_text(watch, became)
      Notify.deliver_or_enqueue(watch.starter_session_id, text, "workers.notify", id)
    end

    :ok
  end

  defp stop_text(watch, :sent),
    do: "#{watch.peer} is back and took your stop of #{watch.ticket_ref}. " <> check(watch)

  defp stop_text(watch, :replaced),
    do:
      "Your stop of #{watch.ticket_ref} was not sent: a later start runs it on #{watch.peer} now. " <>
        check(watch)

  defp stop_text(watch, :unknown),
    do:
      "Your stop of #{watch.ticket_ref} was not needed: #{watch.peer} has no worker from your start."

  defp stop_text(watch, :refused),
    do: "#{watch.peer} did not take your stop of #{watch.ticket_ref}. " <> check(watch)

  ## One look at a worker

  # A worker that ended its turn with a question open reads as running there.
  defp asks_now(%{"state" => "running", "session_id" => id} = worker, asking),
    do: if(id in asking, do: %{worker | "state" => @asks}, else: worker)

  defp asks_now(worker, _asking), do: worker

  defp check_watch(%__MODULE__{} = watch, %{} = worker) do
    # A merge is no end (ontic.workers.over_by_owner), so its stage says nothing here.
    state = with state when not is_binary(state) <- worker["state"], do: "running"

    cond do
      state in @terminal_states ->
        over(watch, state, worker)

      watch.status == :notified ->
        if reopen(watch, state) == 1 and state == @asks, do: asks(watch, worker)

      true ->
        keep_state(watch, state)

        if state == @asks and watch.last_state != @asks and watch.status == :active,
          do: asks(watch, worker)
    end
  end

  # Only the owner can answer, and until then the round does not end. Once for each turn.
  defp asks(watch, worker) do
    id = message_id(watch) <> ":asks:" <> (mark(worker) || "")
    text = notice_text(watch, @asks, worker)
    Notify.deliver_or_enqueue(watch.starter_session_id, text, "workers.notify", id)
  end

  # The worker's round, or the worker itself, is over in `state`.
  defp over(%{status: :notified} = watch, state, worker) do
    mark = mark(worker)

    cond do
      # An earlier release followed it only up to its merge. What came since is no news.
      watch.last_state == "merged" -> settle(watch, state, mark)
      mark != nil and watch.told == nil -> settle(watch, state, mark)
      mark != nil and mark != watch.told -> tell_again(watch, state, worker)
      state in @round_ends or state == watch.last_state -> :ok
      true -> tell_again(watch, state, worker)
    end
  end

  defp over(watch, state, worker) do
    mark = mark(worker)
    heard? = mark != nil and mark == watch.told

    cond do
      state not in @round_ends -> notify_once(watch, state, worker)
      watch.last_state == @messaged and round_may_start?(watch, mark) -> :ok
      heard? -> settle(watch, state, mark)
      true -> notify_once(watch, state, worker)
    end
  end

  defp round_may_start?(watch, mark) do
    waited = DateTime.diff(DateTime.utc_now(), watch.updated_at, :second)

    cond do
      mark == nil -> waited < @round_starts_unnamed
      mark == watch.told -> waited < @round_starts
      true -> false
    end
  end

  # The session and the turn it ended last. An older machine names no turn.
  defp mark(%{"session_id" => id, "turn" => turn}) when is_binary(id) and is_integer(turn) do
    with {:ok, id} <- Ecto.UUID.cast(id), do: "#{id}:#{turn}", else: (_ -> nil)
  end

  defp mark(_worker), do: nil

  # Nothing new to tell.
  defp settle(watch, state, mark) do
    Repo.update_all(
      from(w in __MODULE__, where: w.id == ^watch.id and w.status in [:active, :notified]),
      set: [
        status: :notified,
        last_state: state,
        told: mark || watch.told,
        updated_at: DateTime.utc_now()
      ]
    )

    :ok
  end

  defp tell_again(watch, state, worker) do
    if reopen(watch, state) == 1, do: notify_once(watch, state, worker)
    :ok
  end

  # Another start of the same run can have told this turn a moment ago.
  defp reopen(watch, state) do
    told = if watch.told, do: dynamic([w], w.told == ^watch.told), else: true

    {count, _} =
      Repo.update_all(
        from(w in __MODULE__, where: w.id == ^watch.id and w.status == :notified, where: ^told),
        set: [status: :active, last_state: state, updated_at: DateTime.utc_now()]
      )

    if count == 1, do: mark_active()
    count
  end

  # The start had no answer, and now its worker is there. The agent hears its name.
  defp keep_state(%{start_id: id, answered_at: nil} = watch, state)
       when id != nil and state != @unanswered do
    now = DateTime.utc_now()

    {count, _} =
      Repo.update_all(from(w in open_rows(), where: w.id == ^watch.id and is_nil(w.answered_at)),
        set: [ticket_ref: watch.ticket_ref, last_state: state, answered_at: now, updated_at: now]
      )

    if count == 1 do
      text = notice_text(watch, "arrived", nil)
      id = message_id(watch) <> ":arrived"
      Notify.deliver_or_enqueue(watch.starter_session_id, text, "workers.notify", id)
    end

    :ok
  end

  defp keep_state(%{last_state: state}, state), do: :ok
  defp keep_state(watch, state), do: update_open(watch, last_state: state)

  defp notify_once(%__MODULE__{} = watch, state, worker) do
    now = DateTime.utc_now()
    mark = mark(worker)
    # Without `notify` only this is told. No link can carry a stop that waits.
    status = if watch.status == :cancelled, do: :cancelled, else: :notified
    stop = if state == "unlinked", do: [stop_asked_at: nil], else: []

    case Repo.update_all(
           from(w in open_rows(), where: w.id == ^watch.id),
           set:
             stop ++
               [
                 status: status,
                 answered_at: watch.answered_at || now,
                 ticket_ref: watch.ticket_ref,
                 last_state: state,
                 told: mark || watch.told,
                 notified_at: watch.notified_at || now,
                 updated_at: now
               ]
         ) do
      {1, _} ->
        if state in @start_again,
          do:
            Repo.update_all(from(w in __MODULE__, where: w.id == ^watch.id), set: [request: nil])

        join_ended(watch, state, List.wrap(worker["start_ids"]), mark, now)
        text = notice_text(watch, state, worker) <> warning(worker)
        id = notice_id(watch, state, mark, now)
        Notify.deliver_or_enqueue(watch.starter_session_id, text, "workers.notify", id)

      _ ->
        :ok
    end
  end

  # The inbox takes an id once, so each round after the first has its own.
  defp notice_id(%{notified_at: nil} = watch, _state, _mark, _now), do: message_id(watch)

  defp notice_id(watch, state, mark, _now) when mark != nil and state in @round_ends,
    do: message_id(watch) <> ":" <> mark

  defp notice_id(watch, state, _mark, now),
    do: message_id(watch) <> ":#{state}:#{DateTime.to_unix(now, :microsecond)}"

  # Two starts of one session can have found the same run. It ends once.
  defp join_ended(watch, state, run, mark, now) do
    ids = for id <- run, {:ok, id} <- [Ecto.UUID.cast(id)], do: id

    Repo.update_all(
      from(w in open_rows(),
        where: w.peer == ^watch.peer and w.starter_session_id == ^watch.starter_session_id,
        where: w.start_id in ^ids and w.id != ^watch.id,
        update: [set: [notified_at: coalesce(w.notified_at, ^now)]]
      ),
      set: [status: :notified, last_state: state, updated_at: now]
    )

    if mark do
      Repo.update_all(
        from(w in __MODULE__,
          where: w.peer == ^watch.peer and w.starter_session_id == ^watch.starter_session_id,
          where: w.start_id in ^ids and w.id != ^watch.id
        ),
        set: [told: mark]
      )
    end
  end

  # The last action is the peer's own text and this notice wakes an agent, so
  # a peer that may not write here gets none of its words in.
  defp notice_text(watch, "unlinked", _worker) do
    stop = if watch.stop_asked_at, do: " Your stop never reached it.", else: ""

    "The link to #{watch.peer} was removed, so Ontic no longer follows the remote worker #{watch.ticket_ref} there." <>
      stop
  end

  defp notice_text(watch, "arrived", _worker) do
    ends = if watch.status == :active, do: " You hear how it ends.", else: ""

    "#{watch.peer} did get your start. Its worker there is #{watch.ticket_ref}.#{ends} " <>
      check(watch)
  end

  defp notice_text(watch, "lost", _worker),
    do:
      "#{watch.peer} never got your start of #{watch.ticket_ref}, so nothing runs there for it. Start it again if you still want it."

  defp notice_text(watch, "cannot say", _worker),
    do:
      "#{watch.peer} runs an older Ontic, which cannot say whether your start of #{watch.ticket_ref} arrived. Look with workers_status(instance: \"#{watch.peer}\") before you start it again."

  defp notice_text(watch, "replaced", _worker),
    do:
      "Your start of #{watch.ticket_ref} on #{watch.peer} is over: a later start runs it there now. " <>
        check(watch)

  defp notice_text(watch, @unreachable, _worker),
    do:
      "#{watch.peer} has not answered for hours, so Ontic cannot see the remote worker #{watch.ticket_ref} there. You hear how it ends once #{watch.peer} is back."

  defp notice_text(watch, @asks, _worker) do
    owner = Ontic.Identity.display_name()

    "Remote worker #{watch.ticket_ref} on #{watch.peer} waits for #{owner}: it asked something that only #{owner} can answer. " <>
      "You hear how it ends. " <> check(watch)
  end

  # Its row keeps the state, which decides whether a round can follow.
  defp notice_text(watch, "ended", %{"crashed" => true} = worker) do
    error =
      with "" <> line when line != "" <- worker["last_error"],
           true <- Ontic.Instances.may_write_here?(watch.peer) do
        " Its last error: #{String.slice(line, 0, 200)}"
      else
        _ -> ""
      end

    notice_text(watch, "crashed", nil) <> error
  end

  # Its last turn is over because Ontic there stopped it.
  defp notice_text(watch, "idle", %{"stopped_answering" => true} = worker) do
    action =
      with "" <> action when action != "" <- worker["last_action"],
           true <- Ontic.Instances.may_write_here?(watch.peer) do
        " Last action: #{String.slice(action, 0, 200)}."
      else
        _ -> ""
      end

    "Remote worker #{watch.ticket_ref} on #{watch.peer} stopped answering, so Ontic there stopped its turn.#{action} It is idle now. " <>
      check(watch) <> " It names its branch and commit, and whether they are pushed."
  end

  defp notice_text(watch, "idle", %{"no_answer" => true}) do
    "Remote worker #{watch.ticket_ref} on #{watch.peer} ended its turn without an answer, and Ontic there does not know why. It is idle now. " <>
      check(watch) <> " It names its branch and commit, and whether they are pushed."
  end

  defp notice_text(watch, state, worker) do
    detail =
      with %{"last_action" => action} when is_binary(action) and action != "" <- worker,
           true <- Ontic.Instances.may_write_here?(watch.peer) do
        " Last action: #{action}."
      else
        _ -> ""
      end

    "Remote worker #{watch.ticket_ref} on #{watch.peer} is now #{state}.#{detail} " <>
      check(watch) <> " It names its branch and commit, and whether they are pushed."
  end

  # The worker read it with its patch. Who started it from here has to hear it too.
  defp warning(%{"changed_protected" => true}),
    do: " It changed files that a project rule there protects. The rule only warns."

  defp warning(_worker), do: ""

  defp check(watch),
    do:
      "Check it with workers_status(ticket_ref: \"#{watch.ticket_ref}\", instance: \"#{watch.peer}\")."
end
