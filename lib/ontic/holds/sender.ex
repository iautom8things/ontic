defmodule Ontic.Holds.Sender do
  @moduledoc """
  Submits Ontic's holds to mcpd as cards and turns mcpd's answers into hold
  states (ontic.decision.drafts_in_ontic). The module names the
  Task.Supervisor its calls run under; `Ontic.Application` starts it with
  the `Ontic.Holds.Sender.Calls` registry, which knows which holds have a
  call in flight.

    * `run/2`, the queue run: draft holds that wait for a card, and ask and
      tool holds `Ontic.Holds.Relay` finds due, oldest first, take the free
      slots of 4 live cards (drafts and relays together). Each claimed hold
      reads `card_state: live` and gets one task, which makes the blocking
      `tools/call` as client ontic with `_meta.ontic` (`Ontic.Mcpd.Client.submit/5`).
      A draft that finds no slot reads `queued`. Only holds that never had a
      card, or were put back after a drain or cap refusal, are taken: Ontic
      never resubmits on its own.
    * When the call returns, the task settles the hold: an approved result
      sends the draft (`Ontic.Holds.Draft.sent!/2`, with where they approved
      from mcpd's outcome) or approves the relayed hold; a failed write fails
      it; a rejection denies it, with their note when it was their Deny in Ontic;
      an expiry, or a drain, cap or duplicate refusal, only moves
      `card_state`. A call that broke after its `tools/call` went out may
      have left a card, or a write mcpd ran, so mcpd's recorded outcome
      settles it, and the hold stays live for `reconcile/1` while mcpd
      cannot say.
    * A drain or cap refusal, or an mcpd the submit could not reach, makes
      the poller back off before the queue runs again
      (`Ontic.Mcpd.Poller.back_off/0`), so a refused hold is never
      resubmitted on a loop.
    * `reconcile/1` asks mcpd's recorded outcome for every live hold with no
      call in flight, and settles each the same way. `Ontic.Mcpd.Poller`
      runs it first at boot, and no submit or decide goes out before it
      succeeds once.
    * `end_cards/2` decides the cards of holds that are no longer pending (a
      withdrawn draft, a relayed hold answered on the page), so the next
      poll lists none for them.
    * `approve/3` and `deny/4` are the owner's taps on a draft's sign-off object
      (D2): a live card is decided by hold ref with the digest of the
      rendering they saw; an expired, withdrawn or queued draft gets one fresh
      card, decided at once. The short name of a high-risk rendering goes
      along by itself, so a draft takes one tap.
    * `take_back/3` withdraws a draft's card so its text can change
      (`Ontic.Holds.Draft.revise/5`). A draft whose text changed goes out only
      when mcpd's fresh card shows that text (ontic.outbox.draft_revised).

  The profile `ontic-work` rides only on holds of work-domain projects.
  """
  import Ecto.Query, only: [from: 2]
  import Ontic.Repo.Dialect, only: [json_drop: 2]

  require Logger

  alias Ontic.{Holds, Ledger, Presence, Repo}
  alias Ontic.Holds.{Draft, Hold, Relay}
  alias Ontic.Mcpd.{Cards, Client, Poller}

  @cap 25
  @calls Ontic.Holds.Sender.Calls
  # How long a tap waits for mcpd's card of a changed draft, and a change for the end of the
  # old card's call.
  @card_wait 10_000
  @end_wait 5_000

  @doc false
  def child_spec(_arg),
    do: %{Task.Supervisor.child_spec(name: __MODULE__) | id: __MODULE__}

  @doc "The most of Ontic's cards live in mcpd at once: 25."
  @spec cap() :: pos_integer()
  def cap, do: @cap

  @doc "How many of Ontic's cards are live: holds with `card_state: live`."
  @spec live_count() :: non_neg_integer()
  def live_count, do: Repo.aggregate(from(h in Hold, where: h.card_state == :live), :count)

  ## The queue

  @doc """
  Immediately dispatches an auto-approved draft hold, passing Tier A
  `_meta.ontic.auto` to `mcpd` (or approving directly on a local backend).
  Returns `{:ok, sent_hold}`, `{:queued, hold}` when `mcpd` is temporarily
  unreachable/draining, or `{:error, message}` if delivery failed.
  """
  @spec dispatch_auto(Hold.t(), keyword()) ::
          {:ok, Hold.t()} | {:queued, Hold.t()} | {:error, String.t()}
  def dispatch_auto(hold, opts \\ [])

  def dispatch_auto(%Hold{kind: :draft, backend: backend} = hold, _opts)
      when backend != "mcpd" do
    case Ontic.Holds.Delivery.approve(hold, {:system, :autonomy}) do
      {:ok, _} ->
        {:ok, Repo.get!(Hold, hold.id)}

      {:error, reason} when is_binary(reason) ->
        {:error, reason}

      {:error, reason} ->
        {:error, "It was not sent. " <> Ontic.Reason.words(reason, "Sending #{hold.ref}")}
    end
  end

  def dispatch_auto(%Hold{kind: :draft, backend: "mcpd"} = hold, opts) do
    with {:ok, live_hold} <- take_for_tap(hold) do
      {mount, tool, arguments} = Draft.mcpd_call(live_hold)
      profile = if Draft.work?(live_hold), do: [profile: Client.work_profile()], else: []
      submit_opts = Keyword.put_new(client(opts) ++ profile, :receive_timeout, 30_000)

      answer =
        mount
        |> Client.submit(tool, arguments, Draft.meta(live_hold), submit_opts)
        |> classify()

      case answer do
        {:approved, text} ->
          {final, edited?} = Draft.final_text(live_hold, text)

          case Draft.sent!(
                 live_hold,
                 %{
                   final: final,
                   via: nil,
                   autonomy?: true,
                   at: DateTime.utc_now(),
                   modified?: edited?
                 },
                 notify: false
               ) do
            {:ok, sent_hold} -> {:ok, sent_hold}
            :decided -> {:ok, Repo.get!(Hold, live_hold.id)}
          end

        {:failed, error} ->
          text = failed_text({:error, error})
          _ = Draft.failed!(live_hold, text)
          {:error, text}

        retry when retry in [:unreachable, {:refused, "drain"}, {:refused, "cap"}] ->
          Draft.card_state!(live_hold, :queued)
          Poller.kick()
          {:queued, Repo.get!(Hold, live_hold.id)}

        {:error, message} ->
          Draft.card_state!(live_hold, :gone, error: message)
          {:error, message}

        other ->
          Draft.card_state!(live_hold, :queued)
          Poller.kick()

          Logger.warning(
            "Ontic.Holds.Sender: auto-dispatch #{live_hold.ref} returned #{inspect(other)}"
          )

          {:queued, Repo.get!(Hold, live_hold.id)}
      end
    else
      {:error, reason} ->
        {:error,
         "#{hold.ref} was not sent. " <> Ontic.Reason.words(reason, "Sending #{hold.ref}")}
    end
  end

  @doc """
  The queue run at `now`. Options: `:client` (passed to `Ontic.Mcpd.Client`),
  `:ready?` and `:draining?` (default: the poller's), `:connected?`
  (default: `Ontic.Presence.connected?/0`). Returns the holds it claimed, or
  `{:error, :not_ready}` before boot reconcile.
  """
  @spec run(DateTime.t(), keyword()) :: {:ok, [Hold.t()]} | {:error, :not_ready}
  def run(%DateTime{} = now \\ DateTime.utc_now(), opts \\ []) do
    cond do
      not ready?(opts) -> {:error, :not_ready}
      Keyword.get_lazy(opts, :draining?, &Poller.draining?/0) -> {:ok, []}
      true -> {:ok, now |> claim(opts) |> Enum.map(&start(&1, opts))}
    end
  end

  defp ready?(opts), do: Keyword.get_lazy(opts, :ready?, &Poller.ready?/0)

  # A read first, so a run with nothing to change writes no ledger change.
  defp claim(now, opts) do
    connected? = Keyword.get_lazy(opts, :connected?, &Presence.connected?/0)

    case plan(now, connected?, live_count()) do
      {[], []} ->
        []

      _plan ->
        {:ok, {_change, claimed}} =
          Ledger.transact({:system, :outbox}, "Submitted cards to mcpd", fn _change ->
            lock!()
            {take, queue} = plan(now, connected?, live_count())
            set!(queue, :queued)
            {:ok, set!(take, :live)}
          end)

        claimed
    end
  end

  # The holds that take the free slots, and the drafts that newly queue.
  defp plan(now, connected?, live) do
    drafts =
      Repo.all(
        from h in Hold,
          where:
            h.backend == "mcpd" and h.kind == :draft and h.status == :pending and
              h.card_state in [:none, :queued] and
              fragment("coalesce(?->>'refusal', '') <> 'duplicate'", h.payload)
      )

    waiting =
      Enum.sort_by(
        drafts ++ Relay.due(now, connected?),
        &{DateTime.to_unix(&1.inserted_at, :microsecond), &1.n}
      )

    {take, rest} = Enum.split(waiting, max(@cap - live, 0))
    {take, Enum.filter(rest, &(&1.kind == :draft and &1.card_state == :none))}
  end

  defp set!([], _state), do: []

  defp set!(holds, state) do
    ids = Enum.map(holds, & &1.id)

    {_, updated} =
      Repo.update_all(
        from(h in Hold, where: h.id in ^ids and h.status == :pending, select: h),
        set: [card_state: state, updated_at: DateTime.utc_now()]
      )

    Enum.sort_by(updated, &{DateTime.to_unix(&1.inserted_at, :microsecond), &1.n})
  end

  defp start(hold, opts) do
    {:ok, _pid} = Task.Supervisor.start_child(__MODULE__, fn -> call(hold, opts) end)
    hold
  end

  # The queue's lock: a claim for live takes it, so no two claims race.
  defp lock!,
    do: Repo.advisory_lock!("outbox_sender")

  ## A card's call

  # Runs in the task: registers the hold as in flight, makes the blocking
  # tools/call and settles the hold from its answer. A hold another call
  # still holds sends nothing, and so does a claim that a change of the text
  # took back before this ran. The claim is read after the hold is registered,
  # and `take_back/3` ends it before it looks for a call, so one of the two
  # always sees the other.
  defp call(hold, opts) do
    case Registry.register(@calls, hold.id, nil) do
      {:ok, _owner} -> if claimed?(hold), do: submit(hold, opts)
      {:error, {:already_registered, _pid}} -> :ok
    end
  end

  defp claimed?(hold) do
    Repo.exists?(
      from h in Hold,
        where: h.id == ^hold.id and h.revision == ^hold.revision,
        where: h.status == :pending and h.card_state == :live
    )
  end

  defp submit(hold, opts) do
    {mount, tool, arguments} = card(hold)
    profile = if Draft.work?(hold), do: [profile: Client.work_profile()], else: []

    answer =
      mount
      |> Client.submit(tool, arguments, Draft.meta(hold), client(opts) ++ profile)
      |> classify()

    # Told before the settle writes, so the settle's own change runs no
    # queue: the hold waits out the backoff.
    if retry?(answer), do: Poller.back_off()

    try do
      settle(hold, answer, opts)
    rescue
      error ->
        # The kind only: a database error can quote the row, and a draft's
        # payload is theirs to read, not the log's. The hold stays live, so
        # reconcile settles it from mcpd's recorded outcome.
        Logger.warning(
          "Ontic.Holds.Sender: settling #{hold.ref} raised #{inspect(error.__struct__)}"
        )
    end

    unless retry?(answer), do: Poller.card_ended()
  end

  defp retry?(answer), do: answer in [:unreachable, {:refused, "drain"}, {:refused, "cap"}]

  defp card(%Hold{kind: :draft} = hold), do: Draft.mcpd_call(hold)
  defp card(hold), do: Relay.mcpd_call(hold)

  defp client(opts), do: Keyword.get_lazy(opts, :client, &Poller.client/0)

  ## Settling

  @drain "mcpd is restarting for an upgrade"
  @duplicate "Not submitted: an identical request"
  @capped "Not submitted:"
  @expired ["Approval expired"]
  @dropped [
    "The client went away",
    "The mcpd inbox stopped",
    "The connection changed",
    "Withdrawn"
  ]

  @doc false
  # How mcpd's answer to a submit reads (mcpd's Approvals and Inbox texts).
  @spec classify({:ok, map()} | {:error, term()}) :: term()
  def classify({:ok, %{} = result}) do
    text = text(result)

    cond do
      result["isError"] != true and String.starts_with?(text, "(Approved)") -> {:approved, text}
      result["isError"] != true -> :rejected
      String.starts_with?(text, "(Approved but failed)") -> {:failed, failure(text)}
      String.starts_with?(text, @drain) -> {:refused, "drain"}
      String.starts_with?(text, @duplicate) -> {:refused, "duplicate"}
      String.starts_with?(text, @capped) -> {:refused, "cap"}
      Enum.any?(@expired, &String.starts_with?(text, &1)) -> :expired
      Enum.any?(@dropped, &String.starts_with?(text, &1)) -> :dropped
      true -> {:error, text}
    end
  end

  def classify({:error, {:unreachable, _message}}), do: :unreachable
  def classify({:error, {:broken, _message}}), do: :dropped
  def classify({:error, {_kind, message}}), do: {:error, message}

  defp text(%{"content" => content}) when is_list(content),
    do: Enum.map_join(content, "\n", &(&1["text"] || ""))

  defp text(_result), do: ""

  defp failure("(Approved but failed)" <> rest) do
    rest
    |> String.split("\n\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> List.last() || "the write failed"
  end

  defp settle(%Hold{revision: carried} = hold, answer, opts) do
    hold = Repo.get!(Hold, hold.id)

    cond do
      # The answer to a card with an older text says nothing about this one.
      hold.revision != carried -> :ok
      hold.status == :pending -> settle_pending(hold, answer, opts)
      denied_draft?(hold) and match?({:approved, _}, answer) -> settle_pending(hold, answer, opts)
      denied_draft?(hold) and answer == :dropped -> :ok
      true -> Draft.card_state!(hold, :gone)
    end
  end

  # Their No without mcpd can come after an approve that Ontic had not heard of.
  defp denied_draft?(hold),
    do: hold.kind == :draft and hold.status == :denied and hold.card_state == :live

  defp settle_pending(hold, {:approved, text}, opts) do
    outcome = lookup(hold, opts)

    case hold.kind do
      :draft ->
        {final, edited?} = Draft.final_text(hold, text)

        Draft.sent!(hold, %{
          final: final,
          via: outcome.via,
          autonomy?: outcome.autonomy? or hold.payload["auto_approved"] == true,
          at: outcome.at,
          modified?: outcome.modified? or edited?
        })

      _relayed ->
        settle_relayed(hold, Holds.approve(:owner, hold, via: outcome.via))
    end
  end

  defp settle_pending(%Hold{kind: :draft} = hold, {:failed, error}, _opts),
    do: Draft.failed!(hold, failed_text({:error, error}))

  defp settle_pending(hold, :rejected, opts) do
    outcome = lookup(hold, opts)

    case hold.kind do
      :draft ->
        Draft.denied!(hold, outcome.via, deny_note(hold))

      _relayed ->
        settle_relayed(hold, Holds.deny(:owner, hold, nil, via: outcome.via))
    end
  end

  defp settle_pending(hold, {:refused, refusal}, _opts) when refusal in ["drain", "cap"],
    do: Draft.card_state!(hold, back(hold), refusal: refusal)

  defp settle_pending(%Hold{kind: :draft} = hold, {:refused, "duplicate"}, _opts),
    do: Draft.card_state!(hold, :none, refusal: "duplicate")

  defp settle_pending(hold, :expired, _opts), do: Draft.card_state!(hold, :expired)

  # The call broke after tools/call went out: mcpd may still hold the card,
  # or have run the write they approved in the Slack DM. Its recorded outcome
  # settles the hold; while mcpd cannot say, the hold stays live and
  # reconcile asks again, so their next Approve never sends it twice.
  defp settle_pending(hold, :dropped, opts) do
    case Client.outcome(hold.ref, client(opts)) do
      {:ok, outcome} -> settle_outcome(hold, outcome)
      {:error, _not_known} -> :ok
    end
  end

  defp settle_pending(hold, :unreachable, _opts), do: Draft.card_state!(hold, back(hold))

  defp settle_pending(hold, other, _opts) do
    error =
      case other do
        {:error, message} -> message
        {_kind, detail} -> to_string(detail)
      end

    Draft.card_state!(hold, :gone, error: error)
  end

  # A draft goes back in the queue; a relayed hold waits to be due again.
  defp back(%Hold{kind: :draft}), do: :queued
  defp back(_relayed), do: :none

  # Where they decided, whether the approved values differ from the card's,
  # and when, from mcpd's outcome. A lookup that fails knows none of it.
  defp lookup(hold, opts) do
    case Client.outcome(hold.ref, client(opts)) do
      {:ok, %{} = outcome} -> outcome(outcome)
      {:error, _} -> %{via: nil, autonomy?: false, modified?: false, at: nil}
    end
  end

  defp outcome(outcome) do
    %{
      via: via(outcome["via"]),
      autonomy?: outcome["via"] == "ontic_autonomy",
      modified?: outcome["modified"] == true,
      at: at(outcome["at"])
    }
  end

  defp via("ontic"), do: :ontic
  defp via("mcpd_inbox"), do: :mcpd_inbox
  defp via("slack"), do: :slack
  defp via(_other), do: nil

  defp at(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _ -> nil
    end
  end

  defp at(_other), do: nil

  ## Reconcile

  @doc """
  Settles every live hold with no call in flight from mcpd's recorded
  outcome: a write that ran sends the draft (or approves the relayed hold),
  a failed one fails it, a rejection denies it, an expired card reads
  `expired`, and a card mcpd withdrew reads `withdrawn` with the hold
  still pending. A card still pending in mcpd stays live. Returns `:ok`
  once mcpd answered for every one, or the first failure.

  `:settle_after` (seconds, default 0) leaves alone a hold that went live
  more recently, so the pass the poller runs after boot never races a call
  that is starting.
  """
  @spec reconcile(keyword()) :: :ok | {:error, String.t()}
  def reconcile(opts \\ []) do
    cutoff = DateTime.add(DateTime.utc_now(), -Keyword.get(opts, :settle_after, 0), :second)

    from(h in Hold,
      where: h.card_state == :live and h.updated_at <= ^cutoff,
      order_by: [asc: h.n]
    )
    |> Repo.all()
    |> Enum.reject(&in_flight?/1)
    |> Enum.reduce_while(:ok, fn hold, :ok ->
      case Client.outcome(hold.ref, client(opts)) do
        {:ok, outcome} ->
          settle_outcome(Repo.get!(Hold, hold.id), outcome)
          {:cont, :ok}

        {:error, {:failing, message}} ->
          {:halt, {:error, message}}

        {:error, {:refused, _code, message}} ->
          {:halt, {:error, message}}
      end
    end)
  end

  defp in_flight?(hold), do: Registry.lookup(@calls, hold.id) != []

  # Denied while mcpd did not answer: a write that ran before is told, and a card that
  # still waits or runs is asked about again.
  defp settle_outcome(
         %Hold{kind: :draft, status: :denied} = hold,
         %{"state" => "closed", "decision" => decision, "outcome" => "ok"} = outcome
       )
       when decision in ["approved", "auto_approved"],
       do: Draft.sent!(hold, outcome |> outcome() |> Map.put(:final, nil))

  defp settle_outcome(%Hold{kind: :draft, status: :denied}, %{"state" => state})
       when state in ["pending", "approved"],
       do: :ok

  defp settle_outcome(%Hold{status: status} = hold, _outcome) when status != :pending,
    do: Draft.card_state!(hold, :gone)

  defp settle_outcome(hold, %{"state" => "closed", "decision" => decision} = outcome)
       when decision in ["approved", "auto_approved"] do
    case {hold.kind, outcome["outcome"]} do
      {:draft, "ok"} ->
        Draft.sent!(
          hold,
          outcome(outcome)
          |> Map.put(:final, nil)
          |> Map.update!(:autonomy?, &(&1 or decision == "auto_approved"))
        )

      {:draft, failed} when failed in ["error", "crashed"] ->
        Draft.failed!(hold, failed_text(failed))

      {_relayed, "ok"} ->
        settle_relayed(hold, Holds.approve(:owner, hold, via: via(outcome["via"])))

      _not_run ->
        Draft.card_state!(hold, :withdrawn)
    end
  end

  defp settle_outcome(hold, %{"state" => "closed", "decision" => "rejected"} = outcome) do
    if hold.kind == :draft do
      Draft.denied!(hold, via(outcome["via"]), deny_note(hold))
    else
      settle_relayed(hold, Holds.deny(:owner, hold, nil, via: via(outcome["via"])))
    end
  end

  defp settle_outcome(hold, %{"state" => "closed", "decision" => "expired"}),
    do: Draft.card_state!(hold, :expired)

  defp settle_outcome(hold, %{"state" => "closed"}), do: Draft.card_state!(hold, :withdrawn)
  defp settle_outcome(_hold, %{"state" => state}) when state in ["pending", "approved"], do: :ok
  defp settle_outcome(hold, _unknown), do: Draft.card_state!(hold, :gone)

  defp settle_relayed(hold, {:ok, _}), do: Draft.card_state!(hold, :gone)

  defp settle_relayed(hold, {:error, reason})
       when reason in [:decided, :not_found, :not_offered, :owner_only],
       do: Draft.card_state!(hold, :gone)

  defp settle_relayed(hold, {:error, reason}) do
    Logger.warning(
      "Ontic.Holds.Sender kept #{hold.ref} card_state :live after transient decision error: #{inspect(reason)}"
    )

    :ok
  end

  ## Ending cards

  @doc """
  Decides the listed cards of Ontic's holds that are no longer pending, so
  mcpd drops them: approve for a relayed hold they approved on the page,
  reject for anything else. Takes the cards as the poll listed them.
  """
  @spec end_cards([map()], keyword()) :: :ok
  def end_cards(cards, opts \\ []) do
    refs = for %{"client" => "ontic", "hold" => ref} <- cards, is_binary(ref), do: ref

    settled =
      if refs == [],
        do: %{},
        else:
          Map.new(
            Repo.all(from h in Hold, where: h.ref in ^refs and h.status != :pending),
            &{&1.ref, &1}
          )

    for %{"hold" => ref} = card <- cards, hold = settled[ref] do
      decision = if hold.status == :approved, do: :approve, else: :reject
      Cards.decide(card, decision, "ontic", opts)
    end

    :ok
  end

  ## Their taps on a draft

  @doc """
  The owner's Approve on a draft's sign-off object. `actor` is their user
  session as mcpd records it. Options: `:card`, the rendering they saw (the
  poll's, or for an expired card what `rendering/1` kept).

  A high-risk rendering's short name goes to mcpd with the tap. A live card
  is decided by hold ref with the rendering's digest; the hold reads sent only when mcpd's result says the write ran.
  A draft whose card expired, was withdrawn or never went out gets one
  fresh card, decided at once with that digest; with no digest to send,
  the card goes out and waits for their tap on it. The fresh card is claimed
  under the queue's lock and only while the hold is pending with no live
  card, so a withdraw, a deny or another tap that got there first sends
  nothing. A hold that is not pending sends nothing.

  `:revision` is the version of the text on their screen, 0 when it is left out. Another one
  answers `{:error, :changed}` and sends nothing. A draft whose text changed is approved only
  on a card that shows that text byte for byte. Its fresh card gets 10 seconds to appear
  (`:card_wait`), and then waits for a tap of its own.
  """
  @spec approve(String.t(), String.t(), keyword()) ::
          {:ok, :decided | :submitted} | {:error, term()}
  def approve(ref, actor, opts \\ []) do
    # Read before the hold, so it is never a card newer than the version checked here.
    listed = opts[:card] || Poller.card_for(ref)

    with {:ok, hold} <- pending_draft(ref),
         true <- hold.revision == (opts[:revision] || 0) || {:error, :changed},
         true <- (hold.backend != "mcpd" or ready?(opts)) || {:error, :not_ready} do
      cond do
        hold.backend != "mcpd" ->
          Ontic.Holds.Delivery.approve(hold, ledger_actor(actor))

        hold.revision > 0 ->
          approve_revised(hold, listed, actor, opts)

        hold.card_state == :live ->
          decide_shown(hold, listed || rendering(hold) || %{}, actor, opts)

        true ->
          resubmit(hold, listed || rendering(hold), actor, opts)
      end
    end
  end

  @doc false
  def ledger_actor("ontic-peer-" <> peer), do: {:owner, "peer:" <> peer}
  def ledger_actor(_session), do: :owner

  defp decide_shown(hold, card, actor, opts),
    do: decided(Cards.decide(card, :approve, actor, Keyword.put(opts, :hold, hold.ref)))

  # The owner read Ontic's text, not mcpd's rendering of it, so the card is compared with it.
  defp approve_revised(%Hold{card_state: :live} = hold, seen, actor, opts) do
    with {:card, card} <- await_card(hold, opts) do
      if (seen || %{})["digest"] in [nil, card["digest"]],
        do: approve_same(hold, card, actor, opts),
        else: {:error, :changed}
    end
  end

  defp approve_revised(hold, _ended, actor, opts) do
    with {:ok, hold} <- take_for_tap(hold) do
      start(hold, opts)
      with {:card, card} <- await_card(hold, opts), do: approve_same(hold, card, actor, opts)
    end
  end

  # By card id, so the tap never reaches another card of the hold.
  defp approve_same(hold, card, actor, opts) do
    if Draft.shown?(hold, card) do
      decided(Cards.decide(card, :approve, actor, Keyword.put(opts, :card_id, card["id"])))
    else
      Cards.decide(card, :withdraw, actor, Keyword.put(opts, :card_id, card["id"]))
      {:error, :card_differs}
    end
  end

  # Read from mcpd itself, since the poll is up to 5 seconds behind. A card that does not appear
  # in time stays live and waits for their tap on it.
  defp await_card(hold, opts) do
    poll_until(Keyword.get(opts, :card_wait, @card_wait), {:ok, :submitted}, fn ->
      with nil <- fresh_card(hold.ref, opts), do: lost_card(hold)
    end)
  end

  defp fresh_card(ref, opts) do
    with {:ok, %{"cards" => cards}} when is_list(cards) <- Client.list_cards(client(opts)),
         %{} = card <- Enum.find(cards, &(&1["client"] == "ontic" and &1["hold"] == ref)) do
      {:card, card}
    else
      _not_yet -> nil
    end
  end

  # mcpd refused the card, or the owner decided it elsewhere.
  defp lost_card(hold) do
    case Repo.get!(Hold, hold.id) do
      %Hold{status: :pending, revision: n} when n != hold.revision ->
        {:error, :changed}

      %Hold{status: :pending, card_state: :live} ->
        nil

      %Hold{status: :pending, payload: payload} ->
        {:error,
         {:refused,
          Draft.refusal_line(payload["refusal"]) || payload["card_error"] ||
            "mcpd took no card for it. Try again."}}

      %Hold{status: status} ->
        {:error, {:decided, status}}
    end
  end

  # What `fun` answers once it is not nil, or `late` after `left` ms.
  defp poll_until(left, late, fun) do
    with nil <- fun.() do
      if left > 0 do
        Process.sleep(100)
        poll_until(left - 100, late, fun)
      else
        late
      end
    end
  end

  @doc """
  Whether mcpd can withdraw a card, so whether a draft with one can change. An older mcpd
  cannot, and a local draft needs none. Option `:withdraws?` (default: the poller's).
  """
  @spec takes_back?(Hold.t(), keyword()) :: boolean()
  def takes_back?(hold, opts \\ [])

  def takes_back?(%Hold{backend: "mcpd"}, opts),
    do: Keyword.get_lazy(opts, :withdraws?, &Poller.withdraws?/0)

  def takes_back?(_local, _opts), do: true

  @doc """
  Withdraws the live card of a draft so its text can change, and waits until the card's call has
  ended. Answers `:ok` when no card is left, with nothing sent. An approval that got there first
  wins: `{:error, :already_approved}`. Any other answer leaves the draft and its text as they are.
  """
  @spec take_back(Hold.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def take_back(hold, actor, opts \\ []) do
    cond do
      not takes_back?(hold, opts) ->
        {:error, :no_withdraw}

      hold.card_state != :live ->
        ended(hold)

      true ->
        card = opts[:card] || Poller.card_for(hold.ref) || rendering(hold) || %{}

        case Cards.decide(card, :withdraw, actor, Keyword.put(opts, :hold, hold.ref)) do
          {:ok, _withdrawn} -> taken_back(hold, opts)
          {:error, {:refused, "not_found", _}} -> taken_back(hold, opts)
          error -> error
        end
    end
  end

  # mcpd's word on the card, since "not found" can also mean that they approved it a moment ago.
  defp taken_back(hold, opts) do
    with {:ok, outcome} <- Client.outcome(hold.ref, client(opts)) do
      settle_outcome(Repo.get!(Hold, hold.id), outcome)

      case {outcome["state"], Repo.get!(Hold, hold.id)} do
        {"pending", _hold} ->
          {:error, :in_flight}

        {_closed, %Hold{status: :pending, card_state: state}} when state != :live ->
          ended(hold)

        {_closed, %Hold{status: status}} when status in [:denied, :withdrawn] ->
          {:error, {:decided, status}}

        _approved ->
          {:error, :already_approved}
      end
    end
  end

  # A call that has not ended could still settle the hold with the old text's answer.
  defp ended(hold) do
    poll_until(@end_wait, {:error, :in_flight}, fn -> if not in_flight?(hold), do: :ok end)
  end

  @doc """
  mcpd's last rendering of a draft's card, as the poller kept it on the hold, or
  nil when there is none to decide with. An older Ontic kept no short name, and
  mcpd refuses a high-risk approve without one.
  """
  @spec rendering(Hold.t()) :: map() | nil
  def rendering(%Hold{digest: nil}), do: nil

  def rendering(%Hold{payload: %{"card_risk" => "high"} = payload})
      when not is_map_key(payload, "card_short_name"),
      do: nil

  def rendering(hold) do
    %{
      "hold" => hold.ref,
      "client" => "ontic",
      "digest" => hold.digest,
      "risk" => hold.payload["card_risk"],
      "short_name" => hold.payload["card_short_name"]
    }
  end

  defp resubmit(hold, card, actor, opts) do
    with {:ok, hold} <- take_for_tap(hold) do
      start(hold, opts)

      case card do
        %{"digest" => digest} when is_binary(digest) ->
          decided(Cards.decide(card, :approve, actor, Keyword.put(opts, :hold, hold.ref)))

        _no_rendering ->
          {:ok, :submitted}
      end
    end
  end

  # Their tap takes the hold to live, clearing the refusal and error its last
  # card left, under the queue's lock and only while it is pending with no
  # live card.
  defp take_for_tap(hold) do
    now = DateTime.utc_now()

    query =
      from h in Hold,
        where: h.id == ^hold.id and h.status == :pending and h.card_state != :live,
        where: h.revision == ^hold.revision,
        select: h,
        update: [
          set: [
            card_state: :live,
            updated_at: ^now,
            payload: json_drop(json_drop(h.payload, "refusal"), "card_error")
          ]
        ]

    Ledger.transact({:system, :outbox}, "Card of #{hold.ref}: live", fn _change ->
      lock!()

      case Repo.update_all(query, []) do
        {1, [taken]} -> {:ok, taken}
        {0, []} -> {:error, :taken}
      end
    end)
    |> case do
      {:ok, {_change, taken}} ->
        {:ok, taken}

      {:error, :taken} ->
        case Repo.get!(Hold, hold.id) do
          %Hold{status: :pending, revision: n} when n != hold.revision -> {:error, :changed}
          %Hold{status: :pending} -> {:error, :live}
          %Hold{status: status} -> {:error, {:decided, status}}
        end
    end
  end

  defp decided({:ok, _answer}), do: {:ok, :decided}
  defp decided(error), do: error

  @doc """
  The owner's Deny on a draft's sign-off object, with the note the agent
  reads. A live card is rejected in mcpd first (by hold ref, with the
  digest of the rendering they saw); then the hold reads denied, decided in
  Ontic, and the drafting session gets "h-<n> denied: <note>". The note
  waits in the Sender's registry while mcpd rejects the card, so when the
  card's call settles the rejection first, it denies with their note.

  When mcpd has no card waiting, they may have decided it elsewhere a moment
  before, so mcpd's recorded outcome decides: a write that ran sends the
  draft (`{:error, {:decided, :sent}}`), a write still running answers
  mcpd's refusal and denies nothing, and a card that expired, was
  withdrawn or never existed ran nothing, so the hold reads denied.

  When mcpd does not answer, the hold reads denied at once and its card
  stays `live`: the first poll that reaches mcpd again rejects the card
  (`end_cards/2`). Should mcpd say then that the write ran before their
  No, the draft reads sent and the agent is told.
  """
  @spec deny(String.t(), String.t(), String.t() | nil, keyword()) ::
          {:ok, Hold.t()} | {:error, term()}
  def deny(ref, actor, note, opts \\ []) do
    with {:ok, hold} <- pending_draft(ref) do
      cond do
        hold.card_state != :live ->
          denied(hold, note, ledger_actor(actor))

        card = Keyword.get_lazy(opts, :card, fn -> Poller.card_for(ref) end) ->
          case reject(hold, card, actor, note, opts) do
            {:error, reason} when reason == :not_ready or elem(reason, 0) == :failing ->
              denied(hold, note, ledger_actor(actor), card: :live)

            answer ->
              answer
          end

        Poller.status() != :ok ->
          denied(hold, note, ledger_actor(actor), card: :live)

        true ->
          {:error, :not_listed}
      end
    end
  end

  defp reject(hold, card, actor, note, opts) do
    case Registry.register(@calls, {:deny, hold.id}, note) do
      {:ok, _owner} ->
        try do
          case Cards.decide(card, :reject, actor, Keyword.put(opts, :hold, hold.ref)) do
            {:ok, _answer} ->
              denied(hold, note)

            {:error, {:refused, "not_found", _}} = refused ->
              not_waiting(hold, note, refused, opts)

            error ->
              error
          end
        after
          Registry.unregister(@calls, {:deny, hold.id})
        end

      {:error, {:already_registered, _pid}} ->
        {:error, :in_flight}
    end
  end

  defp not_waiting(hold, note, refused, opts) do
    case Client.outcome(hold.ref, client(opts)) do
      {:ok, %{"state" => state} = outcome} when state in ["closed", "unknown"] ->
        settle_outcome(Repo.get!(Hold, hold.id), outcome)

        case Repo.get!(Hold, hold.id) do
          %Hold{status: :pending} = hold -> denied(hold, note)
          %Hold{status: :denied} = hold -> {:ok, hold}
          %Hold{status: status} -> {:error, {:decided, status}}
        end

      {:ok, _waiting_or_running} ->
        refused

      {:error, _failing} = error ->
        error
    end
  end

  # Their note from a Deny in Ontic that is rejecting the hold's card now.
  defp deny_note(hold) do
    case Registry.lookup(@calls, {:deny, hold.id}) do
      [{_pid, note}] -> note
      [] -> nil
    end
  end

  defp denied(hold, note, actor \\ :owner, opts \\ []) do
    with :decided <- Draft.denied!(hold, :ontic, note, actor, opts) do
      case Repo.get!(Hold, hold.id) do
        %Hold{status: :denied} = hold -> {:ok, hold}
        %Hold{status: status} -> {:error, {:decided, status}}
      end
    end
  end

  @doc false
  def pending_draft(ref) do
    case Holds.get(ref) do
      %Hold{kind: :draft, status: :pending} = hold -> {:ok, hold}
      %Hold{kind: :draft, status: status} -> {:error, {:decided, status}}
      %Hold{} -> {:error, :not_a_draft}
      nil -> {:error, :not_found}
    end
  end

  # One sentence on what failed after their approval, for the hold and its
  # item; the receipt puts the approval's time in it.
  defp failed_text("crashed"), do: "You approved it, but mcpd crashed while sending it."

  defp failed_text({:error, error}) when is_binary(error) and error != "",
    do: "You approved it, but mcpd could not send it: #{String.trim_trailing(error, ".")}."

  defp failed_text(_error), do: "You approved it, but mcpd could not send it."
end
