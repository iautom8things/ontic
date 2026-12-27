defmodule Ontic.Fleet.RemoteNotify do
  @moduledoc """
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

  import Ecto.Query, only: [from: 2]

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
    if :ets.whereis(@hint_table) != :undefined do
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
    timestamps()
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
              w.starter_session_id == ^session.id and w.status == :active,
          limit: 1
      )

    result =
      case existing do
        %__MODULE__{} = watch ->
          watch
          |> Ecto.Changeset.change(last_state: initial_state || watch.last_state)
          |> Repo.update()

        nil ->
          %__MODULE__{
            peer: peer,
            ticket_ref: ticket_ref,
            starter_session_id: session.id,
            starter_agent_id: session.agent_id,
            starter_thread_id: session.thread_id,
            project_id: session.project_id,
            domain: session.domain || :work,
            last_state: initial_state,
            status: :active
          }
          |> Repo.insert()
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
    watches =
      Repo.all(from w in __MODULE__, where: w.peer == ^peer and w.status == :active)

    if watches != [] do
      by_ref =
        for %{"ref" => ref} = w <- List.wrap(snapshot["workers"]),
            is_binary(ref),
            into: %{},
            do: {ref, w}

      # The list can be filtered or shortened, so a missing worker proves nothing.
      # It does prove that the machine is back, so its next outage is told again.
      for watch <- watches do
        case by_ref[watch.ticket_ref] do
          nil -> if watch.last_state == @unreachable, do: keep_state(watch, "running")
          worker -> check_watch(watch, worker)
        end
      end
    end

    :ok
  rescue
    error ->
      Logger.warning("RemoteNotify.on_snapshot failed for #{peer}: #{Exception.message(error)}")
      :ok
  end

  def on_snapshot(_peer, _snapshot), do: :ok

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
      case list_active() do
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
        refs = for %{"ref" => ref} <- List.wrap(snapshot["workers"]), do: ref
        {_listed, missing} = Enum.split_with(peer_watches, &(&1.ticket_ref in refs))
        ask(peer, missing)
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
        from(w in __MODULE__,
          where: w.id == ^watch.id and w.status == :active,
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
      Enum.reduce_while(watches, :ok, fn watch, :ok ->
        domain =
          if watch.domain in peer.allowed_domains,
            do: watch.domain,
            else: hd(peer.allowed_domains)

        from = %{agent: agent_slug(watch.starter_agent_id), session_id: watch.starter_session_id}
        params = %{"ticket_ref" => watch.ticket_ref}

        case AgentRpc.request(peer, domain, :get, "/workers/status", params, from) do
          {:ok, %{"workers" => [%{"state" => state} | _]}} ->
            answered(watch, state)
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

  defp agent_slug(id) do
    agent = id && Ontic.Agents.by_ids([id])[id]
    (agent && agent.slug) || "agent"
  end

  defp answered(watch, "waiting" <> _), do: keep_state(watch, "waiting")

  defp answered(watch, state) when state in ~w(queued starting running),
    do: keep_state(watch, state)

  # Only words Ontic knows go into the notice, never the peer's own.
  defp answered(watch, state) when state in ["crashed", "failed to start" | @terminal_states],
    do: notify_once(watch, state, nil)

  defp answered(watch, _state), do: notify_once(watch, "ended", nil)

  @doc "Cancels any active remote worker watch for `{peer, ticket_ref}`."
  @spec cancel(String.t(), String.t()) :: non_neg_integer()
  def cancel(peer, ticket_ref) when is_binary(peer) and is_binary(ticket_ref) do
    now = DateTime.utc_now()

    {count, _} =
      Repo.update_all(
        from(w in __MODULE__,
          where: w.peer == ^peer and w.ticket_ref == ^ticket_ref and w.status == :active
        ),
        set: [status: :cancelled, updated_at: now]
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

  defp keep_state(%{last_state: state}, state), do: :ok

  defp keep_state(watch, state) do
    Repo.update_all(
      from(w in __MODULE__, where: w.id == ^watch.id and w.status == :active),
      set: [last_state: state, updated_at: DateTime.utc_now()]
    )

    :ok
  end

  defp normalize_state(_state, "merged"), do: "merged"
  defp normalize_state(state, _stage) when is_binary(state), do: state
  defp normalize_state(_, _), do: "running"

  defp notify_once(%__MODULE__{} = watch, state, worker) do
    now = DateTime.utc_now()

    case Repo.update_all(
           from(w in __MODULE__, where: w.id == ^watch.id and w.status == :active),
           set: [status: :notified, last_state: state, notified_at: now, updated_at: now]
         ) do
      {1, _} ->
        text = notice_text(watch, state, worker)
        id = message_id(watch)
        Notify.deliver_or_enqueue(watch.starter_session_id, text, "workers.notify", id)

      _ ->
        :ok
    end
  end

  # The last action is the peer's own text and this notice wakes an agent, so
  # a peer that may not call here gets none of its words in.
  defp notice_text(watch, "unlinked", _worker),
    do:
      "The link to #{watch.peer} was removed, so Ontic no longer follows the remote worker #{watch.ticket_ref} there."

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
      "Check it with workers_status(ticket_ref: \"#{watch.ticket_ref}\", instance: \"#{watch.peer}\")."
  end
end
