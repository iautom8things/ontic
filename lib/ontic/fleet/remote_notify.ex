defmodule Ontic.Fleet.RemoteNotify do
  @moduledoc """
  Keeps each start on a remote peer (`instance`) by an id of its own
  (`open/4`, ontic.workers.start_once), written before the request leaves. When no
  answer comes, the sweep asks the machine what became of that id, and nothing
  starts in its place. The row is a memory. It never blocks a start.

  Tracks `notify: true` workers started on a remote peer (`instance`) and
  delivers one durable completion notice back to the local starter session when
  the remote worker goes idle, finishes, merges, stops, or fails.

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

  alias Ontic.Fleet.AgentRpc
  alias Ontic.Holds.Notify
  alias Ontic.Repo
  alias Ontic.Sessions.Session

  @type t :: %__MODULE__{}

  @hint_table :ontic_remote_notify_hint
  @ref ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,99}\z/
  @terminal_states ~w(idle failed ended_early ended merged stopped dequeued)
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
    timestamps()
  end

  # How long a start may take before a machine that does not know it never got it.
  @lost_after 300
  # The agent may repeat a call before it reads what became of it.
  @repeat_for 3_600
  # What tells the agent that nobody follows a run of its start any more.
  @start_again ["lost", "cannot say", "unlinked", "no longer listed there"]
  @unanswered "unanswered"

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
    hash = :crypto.hash(:sha256, :erlang.term_to_binary(Enum.sort(params)))
    request = Base.encode16(hash, case: :lower)
    ref = params["ticket_ref"] || "adhoc-" <> binary_part(request, 0, 8)

    since = DateTime.add(DateTime.utc_now(), -@repeat_for, :second)

    before =
      Repo.all(
        from w in __MODULE__,
          where: w.peer == ^peer and w.request == ^request,
          where: w.starter_session_id == ^session.id,
          where: ^dynamic([w], ^open() or w.answered_at > ^since or w.notified_at > ^since),
          order_by: [desc: w.inserted_at]
      )
      |> Enum.find(&(not in_flight?(&1) and (opts[:new] || waits?(&1))))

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

  # What still waits for something: a worker's end, or the answer to a start.
  defp open_rows, do: from(w in __MODULE__, where: ^open())

  defp open do
    dynamic(
      [w],
      w.status == :active or
        (w.status == :cancelled and not is_nil(w.start_id) and is_nil(w.answered_at))
    )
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
    watches = Repo.all(from w in open_rows(), where: w.peer == ^peer)

    # The list can be filtered or shortened, so a missing worker proves nothing.
    # It does prove that the machine is back, so its next outage is told again.
    for watch <- watches, not in_flight?(watch) do
      case listed(watch, snapshot) do
        nil -> if watch.last_state == @unreachable, do: keep_state(watch, back_to(watch))
        worker -> watch |> found(worker["ref"]) |> check_watch(worker)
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
  defp by_id?(_watch, snapshot), do: knows_ids?(snapshot)

  defp knows_ids?(snapshot), do: get_in(snapshot, ["capabilities", "start_ids"]) == true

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
        |> Enum.reject(&(in_flight?(&1) or listed(&1, snapshot)))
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
          do: for(watch <- peer_watches, tell_unreachable(watch, since), do: watch.id),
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

          {:ok, %{"workers" => [%{"state" => state} | _]}} ->
            answered(watch, state, nil)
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
  defp status(peer, domain, params, from) do
    ask = &AgentRpc.request(peer, &1, :get, "/workers/status", params, from)

    case ask.(domain) do
      {:cross_domain, other} when other != domain ->
        if other in peer.allowed_domains, do: ask.(other), else: :unknown

      answer ->
        answer
    end
  end

  defp start_answered(watch, %{"start_id" => id}) when id != watch.start_id, do: :ok

  defp start_answered(
         watch,
         %{"start" => "current", "workers" => [%{"state" => state} = w | _]} = body
       ),
       do: watch |> found(w["ticket"]) |> answered(state, %{"start_ids" => body["start_ids"]})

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
       when state in ["crashed", "failed to start" | @terminal_states],
       do: notify_once(watch, state, run)

  defp answered(watch, _state, run), do: notify_once(watch, "ended", run)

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

  defp check_watch(%__MODULE__{} = watch, %{} = worker) do
    state = normalize_state(worker["state"], worker["stage"])

    cond do
      state in @terminal_states ->
        notify_once(watch, state, worker)

      true ->
        keep_state(watch, state)
    end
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

  defp normalize_state(_state, "merged"), do: "merged"
  defp normalize_state(state, _stage) when is_binary(state), do: state
  defp normalize_state(_, _), do: "running"

  defp notify_once(%__MODULE__{} = watch, state, worker) do
    now = DateTime.utc_now()

    case Repo.update_all(
           from(w in open_rows(), where: w.id == ^watch.id),
           set: [
             status: :notified,
             ticket_ref: watch.ticket_ref,
             last_state: state,
             notified_at: now,
             updated_at: now
           ]
         ) do
      {1, _} ->
        if state in @start_again,
          do:
            Repo.update_all(from(w in __MODULE__, where: w.id == ^watch.id), set: [request: nil])

        join_ended(watch, state, List.wrap(worker["start_ids"]), now)
        text = notice_text(watch, state, worker)
        id = message_id(watch)
        Notify.deliver_or_enqueue(watch.starter_session_id, text, "workers.notify", id)

      _ ->
        :ok
    end
  end

  # Two starts of one session can have found the same run. It ends once.
  defp join_ended(watch, state, run, now) do
    ids = for id <- run, {:ok, id} <- [Ecto.UUID.cast(id)], do: id

    Repo.update_all(
      from(w in open_rows(),
        where: w.peer == ^watch.peer and w.starter_session_id == ^watch.starter_session_id,
        where: w.start_id in ^ids and w.id != ^watch.id
      ),
      set: [status: :notified, last_state: state, notified_at: now, updated_at: now]
    )
  end

  # The last action is the peer's own text and this notice wakes an agent, so
  # a peer that may not call here gets none of its words in.
  defp notice_text(watch, "unlinked", _worker),
    do:
      "The link to #{watch.peer} was removed, so Ontic no longer follows the remote worker #{watch.ticket_ref} there."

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

  defp notice_text(watch, state, worker) do
    detail =
      with %{"last_action" => action} when is_binary(action) and action != "" <- worker,
           true <- Ontic.Instances.may_call_here?(watch.peer) do
        " Last action: #{action}."
      else
        _ -> ""
      end

    "Remote worker #{watch.ticket_ref} on #{watch.peer} is now #{state}.#{detail} " <>
      check(watch)
  end

  defp check(watch),
    do:
      "Check it with workers_status(ticket_ref: \"#{watch.ticket_ref}\", instance: \"#{watch.peer}\")."
end
