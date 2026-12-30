defmodule Ontic.Mcpd.Poller do
  @moduledoc """
  Reads mcpd's pending cards every 5 seconds while reachable and runs
  Ontic's side of the card loop after each read (ontic.outbox.poller_full_resync,
  ontic.outbox.boot_reconcile_first). The supervision tree starts it with
  the other background children.

  Each tick, in order:

    1. Read `GET /ontic/cards`. Reconcile live session launches on boot,
       when mcpd's boot id changes, or after Recovery or a failed close.
    2. Until it has succeeded once, reconcile holds at boot
       (`Ontic.Holds.Sender.reconcile/1`): mcpd's recorded outcome for every
       live hold, settled before any submit or decide. If mcpd cannot
       answer, the poller reports the failure on attention and ends the tick.
    3. A successful read replaces the card set whole: the cards
       Ontic offers are exactly that response's, so a card mcpd decided,
       expired or lost in a restart stops showing. A draft's last rendered
       digest, card id, risk, short name and listed facts are kept on its hold: the
       first three for an Approve after its card expired, the facts for the
       drafting check (`Ontic.Evals.drafting_check/2`). A failed read keeps
       the last set and reports the mcpd source failing, with a message that
       names no key.
       A change of the set, or of the source's state, broadcasts once on
       `attention` as `{:mcpd_cards, %{cards:, status:, draining:}}`; an
       equal poll broadcasts nothing.
    4. After a successful read only: live holds with no call in flight are
       reconciled again, cards of settled holds are ended
       (`Ontic.Holds.Sender.end_cards/2`) and the queue runs
       (`Ontic.Holds.Sender.run/2`), relays included.

  Changes to `holds` on `attention` share one queue run per 100 ms burst.
  `kick/0` (outbox.draft) and `card_ended/0` (a card's call that mcpd
  answered) run the queue at once. Failed reads back off up to 30 seconds.
  A kick while failing retries now, with the backoff reset.
  The queue runs only while the last read succeeded, mcpd is not draining
  and no backoff holds: `back_off/0`, from a submit mcpd refused for a
  drain or its cap or could not be reached for, holds every queue run off
  for 5 seconds, doubling while refusals repeat up to 5 minutes, and a
  card's call that mcpd answered resets it. So a refused hold goes back to
  mcpd at most once per backoff, never on a loop.

  Reads (`cards/0`, `card_for/1`, `status/0`, `ready?/0`, `draining?/0`)
  come from the poller's ETS table, so any process, the Sender's tasks
  included, reads them without a call. With no poller running they read
  as empty and not ready.

  Options: `:interval` (5 s), `:client` (passed to `Ontic.Mcpd.Client`),
  `:now` (a clock function) and `:schedule` (how the next tick is set: by
  default an Erlang timer; tests pass a function and tick with
  `poll/1`).
  """
  use GenServer

  import Ecto.Query, only: [from: 2]
  import Ontic.Repo.Dialect, only: [json_merge: 2]

  alias Ontic.Holds.{Hold, Sender}
  alias Ontic.{Ledger, Repo}
  alias Ontic.Mcpd.{Client, Sync}

  @table __MODULE__
  @interval to_timeout(second: 5)
  @poll_backoff_max to_timeout(second: 30)
  @holds_window to_timeout(millisecond: 100)
  @backoff_first 5
  @backoff_most 300

  @doc false
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  ## Reads

  @doc "The cards mcpd listed at the last successful poll, as it rendered them."
  @spec cards() :: [map()]
  def cards, do: read(:cards, [])

  @doc "The listed card of an Ontic hold, or nil."
  @spec card_for(String.t()) :: map() | nil
  def card_for(ref), do: Enum.find(cards(), &(&1["client"] == "ontic" and &1["hold"] == ref))

  @doc "The mcpd source: `:starting`, `:ok` or `{:failing, message}`."
  @spec status() :: :starting | :ok | {:failing, String.t()}
  def status, do: read(:status, :starting)

  @doc "When the last successful card check finished, or nil before it answers."
  @spec checked_at() :: DateTime.t() | nil
  def checked_at, do: read(:checked_at, nil)

  @doc "When the next card check is scheduled after a failure."
  @spec next_retry_at() :: DateTime.t() | nil
  def next_retry_at, do: read(:next_retry_at, nil)

  @doc "Whether boot reconcile has succeeded, so submits and decides may go out."
  @spec ready?() :: boolean()
  def ready?, do: read(:ready, false)

  @doc """
  The client options the poller was started with, which the Sender's calls
  and decides use too unless given their own. Empty in production, where
  `Ontic.Mcpd.HTTP` reads `config :ontic, Ontic.Mcpd`.
  """
  @spec client() :: keyword()
  def client, do: read(:client, [])

  @doc "Whether mcpd said it is draining at the last poll."
  @spec draining?() :: boolean()
  def draining?, do: read(:draining, false)

  @doc "Whether mcpd says it can withdraw a card. An older one lists no decisions."
  @spec withdraws?() :: boolean()
  def withdraws?, do: "withdraw" in read(:decisions, [])

  defp read(key, default) do
    case :ets.whereis(@table) do
      :undefined ->
        default

      table ->
        table
        |> :ets.lookup(key)
        |> then(fn
          [{^key, value}] -> value
          [] -> default
        end)
    end
  end

  ## Driving it

  @doc "Runs one tick now with the retry interval reset, and waits for it."
  @spec poll(GenServer.server()) :: :ok
  def poll(server \\ __MODULE__), do: GenServer.call(server, :tick, to_timeout(minute: 1))

  @doc "Runs the queue soon, if the poller runs and may submit. Never blocks the caller."
  @spec kick() :: :ok
  def kick, do: GenServer.cast(__MODULE__, :queue)

  @doc false
  def before_recovery do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> GenServer.call(pid, :before_recovery, :infinity)
    end
  catch
    :exit, _reason -> :ok
  end

  @doc "Reconciles live sessions on the next successful card read."
  @spec mark_sessions_dirty() :: :ok
  def mark_sessions_dirty, do: GenServer.cast(__MODULE__, :sessions_dirty)

  @doc """
  Marks live sessions dirty and immediately pushes updated session autonomy
  grants to mcpd when the poller is healthy. Never blocks the caller.
  """
  @spec sync_sessions() :: :ok
  def sync_sessions, do: GenServer.cast(__MODULE__, :sync_sessions)

  @doc """
  A card's call ended with mcpd's answer, so a slot may have freed: the
  backoff resets and the queue runs soon. Never blocks the caller.
  """
  @spec card_ended() :: :ok
  def card_ended, do: GenServer.cast(__MODULE__, :card_ended)

  @doc """
  A submit mcpd refused for a drain or its cap, or could not be reached
  for: no queue run until the backoff passes. A call to it while a backoff
  holds changes nothing, so the calls of one queue run back off once.
  Never blocks the caller.
  """
  @spec back_off() :: :ok
  def back_off, do: GenServer.cast(__MODULE__, :back_off)

  ## Server

  @impl GenServer
  def init(opts) do
    @table = :ets.new(@table, [:named_table, :protected, read_concurrency: true])
    client = Keyword.get(opts, :client, [])

    :ets.insert(@table, [
      {:cards, []},
      {:status, :starting},
      {:ready, false},
      {:draining, false},
      {:client, client}
    ])

    :ok = Phoenix.PubSub.subscribe(Ontic.PubSub, "attention")

    state = %{
      interval: Keyword.get(opts, :interval, @interval),
      client: client,
      now: Keyword.get(opts, :now, &DateTime.utc_now/0),
      schedule: Keyword.get(opts, :schedule, &:erlang.start_timer(&1, self(), :tick)),
      timer: nil,
      poll_failures: 0,
      holds_pending?: false,
      boot_attempted?: false,
      mcpd_boot_id: nil,
      sessions_dirty?: true,
      backoff: %{step: 0, until: nil}
    }

    {:ok, schedule(state, 0)}
  end

  @impl GenServer
  def handle_info({:timeout, timer, :tick}, %{timer: timer} = state),
    do: {:noreply, tick(%{state | timer: nil})}

  def handle_info({:ledger_changed, %{tables: tables}}, state) do
    if "holds" in tables and not state.holds_pending? do
      Process.send_after(self(), :holds_changed, @holds_window)
      {:noreply, %{state | holds_pending?: true}}
    else
      {:noreply, state}
    end
  end

  def handle_info(:holds_changed, state) do
    queue(state)
    {:noreply, %{state | holds_pending?: false}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def handle_call(:tick, _from, state), do: {:reply, :ok, retry_now(state)}

  def handle_call(:before_recovery, _from, %{boot_attempted?: true} = state),
    do: {:reply, :ok, state}

  def handle_call(:before_recovery, _from, state) do
    {_result, state} = read_cards(state)
    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_cast(:queue, state) do
    case status() do
      {:failing, _} ->
        {:noreply, retry_now(state)}

      _status ->
        queue(state)
        {:noreply, state}
    end
  end

  def handle_cast(:sessions_dirty, state), do: {:noreply, %{state | sessions_dirty?: true}}

  def handle_cast(:sync_sessions, state) do
    state = %{state | sessions_dirty?: true}

    state =
      if status() == :ok do
        reconcile_sessions(state, state.mcpd_boot_id)
      else
        state
      end

    {:noreply, state}
  end

  def handle_cast(:card_ended, state) do
    state = %{state | backoff: %{step: 0, until: nil}}
    queue(state)
    {:noreply, state}
  end

  def handle_cast(:back_off, state) do
    now = state.now.()

    if held_off?(state, now) do
      {:noreply, state}
    else
      %{step: step} = state.backoff
      wait = min(@backoff_first * Integer.pow(2, step), @backoff_most)
      until = DateTime.add(now, wait, :second)
      {:noreply, %{state | backoff: %{step: min(step + 1, 6), until: until}}}
    end
  end

  defp retry_now(state), do: tick(%{state | poll_failures: 0})

  defp tick(state) do
    if is_reference(state.timer), do: Process.cancel_timer(state.timer)

    {result, state} = read_cards(state)
    result = reconcile_holds(result, state)
    {snapshot, delay, state} = next_poll(result, state)
    publish_cards(snapshot)

    if elem(snapshot, 1) == :ok do
      _ = Sender.reconcile(client: state.client, settle_after: 30)
      Sender.end_cards(cards(), client: state.client)
      queue(state)
    end

    schedule(state, delay)
  end

  defp schedule(state, delay), do: %{state | timer: state.schedule.(delay)}

  defp reconcile_holds(result, state) do
    if ready?() do
      result
    else
      case Sender.reconcile(client: state.client) do
        :ok ->
          :ets.insert(@table, {:ready, true})
          result

        {:error, message} ->
          case result do
            {:ok, _, _} -> {:error, {:failing, message}}
            {:error, _} -> result
          end
      end
    end
  end

  defp next_poll({:ok, cards, draining}, state) do
    remember!(cards)
    :ets.insert(@table, [{:checked_at, state.now.()}, {:next_retry_at, nil}])
    {{cards, :ok, draining}, state.interval, %{state | poll_failures: 0}}
  end

  defp next_poll({:error, error}, state) do
    {message, delay, failures} =
      case error do
        {:unreachable, message} ->
          delay = min(state.interval * Integer.pow(2, state.poll_failures), @poll_backoff_max)
          {message, delay, min(state.poll_failures + 1, 3)}

        {:failing, message} ->
          {message, state.interval, 0}

        {:refused, _code, message} ->
          {message, state.interval, 0}
      end

    :ets.insert(@table, {:next_retry_at, DateTime.add(state.now.(), delay, :millisecond)})
    {{cards(), {:failing, message}, draining?()}, delay, %{state | poll_failures: failures}}
  end

  # Submits go out only after a read that succeeded and found mcpd taking
  # them, and never inside a backoff.
  defp queue(state) do
    now = state.now.()

    if ready?() and status() == :ok and not draining?() and not held_off?(state, now) do
      Sender.run(now, client: state.client, ready?: true, draining?: false)
    end
  end

  defp held_off?(%{backoff: %{until: nil}}, _now), do: false
  defp held_off?(%{backoff: %{until: until}}, now), do: DateTime.before?(now, until)

  defp read_cards(state) do
    state = %{state | boot_attempted?: true}

    case Client.list_cards(state.client) do
      {:ok, %{"cards" => cards} = listed} when is_list(cards) ->
        :ets.insert(@table, {:decisions, List.wrap(listed["decisions"])})
        boot_id = Map.get(listed, "mcpd_boot_id", state.mcpd_boot_id)
        {{:ok, cards, listed["draining"] == true}, reconcile_sessions(state, boot_id)}

      {:ok, _other} ->
        {{:error, {:refused, "cards", "mcpd answered without a card list."}}, state}

      {:error, _reason} = error ->
        {error, state}
    end
  end

  defp reconcile_sessions(state, boot_id) do
    if state.sessions_dirty? or state.mcpd_boot_id != boot_id do
      snapshot_at = System.system_time(:second)
      active = Sync.active_entries()

      body = %{
        "instance" => "local",
        "boot_id" => Ontic.Application.boot_id(),
        "snapshot_at" => snapshot_at,
        "active" => active
      }

      case Client.reconcile_sessions(body, state.client) do
        {:ok, %{"ok" => true}} -> %{state | mcpd_boot_id: boot_id, sessions_dirty?: false}
        _failure -> %{state | sessions_dirty?: true}
      end
    else
      state
    end
  end

  defp publish_cards(now) do
    if now != {cards(), status(), draining?()} do
      {cards, status, draining} = now
      :ets.insert(@table, [{:cards, cards}, {:status, status}, {:draining, draining}])

      Phoenix.PubSub.broadcast(
        Ontic.PubSub,
        "attention",
        {:mcpd_cards, %{cards: cards, status: status, draining: draining}}
      )
    end
  end

  # A draft keeps the digest, card id, risk, short name and listed facts of its
  # card's latest rendering, so their Approve after the card expired decides
  # the fresh card with that digest and name, and the drafting check reads what
  # the card listed after the card ended.
  defp remember!(cards) do
    seen =
      for %{"client" => "ontic", "hold" => ref} = card <- cards,
          is_binary(ref),
          into: %{},
          do: {ref, card}

    if seen != %{} do
      refs = Map.keys(seen)

      changed =
        for hold <- Repo.all(from h in Hold, where: h.kind == :draft and h.ref in ^refs),
            card = seen[hold.ref],
            {hold.digest, hold.mcpd_card_id, hold.payload["card_risk"],
             hold.payload["card_short_name"], hold.payload["card_facts"]} !=
              {card["digest"], card["id"], card["risk"], card["short_name"], listed_facts(card)},
            do: {hold, card}

      if changed != [] do
        {:ok, _} =
          Ledger.transact({:system, :outbox}, "Recorded mcpd's renderings", fn _change ->
            for {hold, card} <- changed do
              {digest, id, now} = {card["digest"], card["id"], DateTime.utc_now()}

              marks = %{
                "card_risk" => card["risk"],
                "card_short_name" => card["short_name"],
                "card_facts" => listed_facts(card)
              }

              Repo.update_all(
                from(h in Hold,
                  where: h.id == ^hold.id,
                  update: [
                    set: [
                      digest: ^digest,
                      mcpd_card_id: ^id,
                      updated_at: ^now,
                      payload: json_merge(h.payload, type(^marks, :map))
                    ]
                  ]
                ),
                []
              )
            end

            {:ok, :ok}
          end)
      end
    end

    :ok
  end

  # The fact refs a card lists: the `_meta.ontic` facts mcpd renders in its
  # context. A card with no such list lists none.
  defp listed_facts(%{"context" => %{"ontic" => %{"facts" => facts}}}) when is_list(facts),
    do: facts

  defp listed_facts(_card), do: []
end
