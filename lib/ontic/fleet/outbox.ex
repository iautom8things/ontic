defmodule Ontic.Fleet.Outbox do
  @moduledoc """
  Messages an agent here sent to an agent on another of the owner's machines,
  waiting until that machine takes them (ontic.tools.remote_messages). A
  row is `queued` until the other machine answers, then `delivered`,
  `failed` with the reason, or `expired` 24 hours after it was sent. Its
  body and its list of files are cleared on delivery, failure and expiry, so the
  table never keeps a copy of a message the other machine has. Only the answer of a helper that
  did not arrive stays for a week, for the machine that asked it.

  By default, at most 100 messages wait for one machine, and a body holds at most
  64 KiB. A queued row with no `next_attempt_at` is parked: it waits for
  the owner's answer to its cross-domain notice.

  `Ontic.Fleet.Peer` is the one drainer. When this machine runs a peer
  process for the target, that process pushes the row to the target's
  `POST /peer/v1/agent/messages/deliver` (`push/1`); otherwise the
  target's own peer process for this machine pulls it through
  `GET /peer/v1/outbox/pending` and answers through `POST
  /peer/v1/outbox/ack` (`pull/2`). A queued row announces itself on
  `topic/0` as `{:outbox_queued, target_instance}`, which the local peer
  process and the event stream a remote peer listens to both follow.
  Expiry wakes nobody.
  """
  use Ontic, :schema

  import Ecto.Query, only: [from: 2]
  import Ontic.Repo.Dialect, only: [contains: 2, json_text: 2, starts_with: 2]

  require Logger

  alias Ontic.{Messages, Repo}
  alias Ontic.Fleet.{AgentRpc, Answer, Served}
  alias Ontic.Helpers.Guest
  alias Ontic.Holds.Notify
  alias Ontic.Jobs.PeerOutboxDrain
  alias Ontic.Messages.{Chief, Files, OneDomain, Relay, ToOperator}
  alias Ontic.Runtime.Inbox
  alias Ontic.Sessions.Session

  @type t :: %__MODULE__{}

  @ttl_hours 24
  @own_days 7
  @max_body 64 * 1024
  @batch 20
  @topic "peer_outbox"
  # An agent wrote these and hears when one fails. Every other row is a wake of Ontic's own
  # for a thread that moved (`Ontic.Threads.Onward`).
  @agent_vias ~w(messages.send messages.reply)
  # The receipt of a machine that fetched a message and could not take it.
  @not_taken "It could not take the message."
  @not_queued "That message is no longer queued."

  schema "peer_outbox" do
    field :status, Ecto.Enum, values: [:queued, :delivered, :expired, :failed], default: :queued
    field :message_id, :string
    field :sender_session_id, Ecto.UUID
    field :sender_agent_id, Ecto.UUID
    field :sender_name, :string
    field :sender_domain, Ecto.Enum, values: [:work, :personal]
    field :target_instance, :string
    field :target_ref, :string
    field :target_session_id, Ecto.UUID
    field :target_name, :string
    field :via, :string
    field :body, :string
    field :attempts, :integer, default: 0
    field :next_attempt_at, :utc_datetime_usec
    field :expires_at, :utc_datetime_usec
    field :delivered_at, :utc_datetime_usec
    field :last_error, :string
    # Set on a message this machine passes on between two others (Ontic.Messages.Relay).
    field :origin_instance, :string
    field :origin_ref, :string
    # Kept copies that go with the message (Ontic.Messages.Files). It waits until the other
    # machine has them.
    field :files, {:array, :map}
    field :files_wait, :boolean, default: false
    timestamps()
  end

  @doc "The topic a queued row announces itself on: `{:outbox_queued, target_instance}`."
  @spec topic() :: String.t()
  def topic, do: Ontic.Env.test_topic(@topic)

  @doc "The most messages that may wait for one machine."
  def max_queued, do: Ontic.Settings.limit(:outbox_max_queued)

  @doc "The largest body a message may carry, in bytes."
  def max_body, do: @max_body

  @doc "The reason a row fails with when the owner denied its cross-domain notice."
  def denied, do: "#{Ontic.Identity.display_name()} denied it."

  # Historical rows include the display name in use at the time of the denial.
  def denied?(text) when is_binary(text), do: Regex.match?(~r/\A.+ denied it\.\z/u, text)
  def denied?(_), do: false

  @doc """
  Queues one message: `attrs` names the message id, the sender session,
  agent, name and domain, the target machine and ref, the tool and the
  body. It expires 24 hours from `now`. Refused with words when the body
  is over 64 KiB or the queue for that machine is full.
  With `parked: true`, wait for approval before announcing or delivering it.
  """
  @spec enqueue(map(), DateTime.t(), keyword()) :: {:ok, t()} | {:error, String.t()}
  def enqueue(attrs, now \\ DateTime.utc_now(), opts \\ []) do
    instance = attrs.target_instance
    expire_and_notify!(now)
    parked? = Keyword.get(opts, :parked, false)

    if byte_size(attrs.body) > @max_body do
      {:error, "That message is over 64 KiB. Push your branch and send its name and commit."}
    else
      {:ok, result} =
        Repo.transaction(fn ->
          Repo.advisory_lock!("peer_outbox:" <> instance)
          limit = max_queued()

          if queued_count(instance) >= limit do
            {:error,
             "#{limit} messages already wait for #{instance}. Send this once it takes them."}
          else
            waits =
              if parked?,
                do: %{next_attempt_at: nil},
                else: behind(attrs) || %{next_attempt_at: now}

            waits = Map.put(waits, :files_wait, attrs[:files] not in [nil, []])

            row =
              %{status: :queued, expires_at: DateTime.add(now, @ttl_hours, :hour)}
              |> Map.merge(attrs)
              |> Map.merge(waits)

            {:ok, Repo.insert!(struct!(__MODULE__, row))}
          end
        end)

      if not parked? and match?({:ok, _}, result) do
        announce(instance)
        _ = PeerOutboxDrain.schedule(instance, now)
      end

      result
    end
  end

  # A later message of one sender to one recipient waits for the earlier one that failed.
  defp behind(attrs) do
    now = DateTime.utc_now()

    Repo.one(
      from o in same_pair(attrs),
        where: o.next_attempt_at > ^now and o.attempts > 0,
        order_by: [desc: o.next_attempt_at],
        limit: 1,
        select: %{next_attempt_at: o.next_attempt_at, last_error: o.last_error}
    )
  end

  @doc """
  Takes back what still waits for `instance` with an id that begins with `prefix`: a later
  run of the same watch takes its place.
  """
  @spec replace!(String.t(), String.t()) :: :ok
  def replace!(instance, prefix) do
    Repo.update_all(
      from(o in __MODULE__,
        where: o.target_instance == ^instance and o.status == :queued,
        where: contains(o.message_id, ^prefix)
      ),
      set: [
        status: :failed,
        body: nil,
        files: nil,
        last_error: "A later run took its place.",
        updated_at: DateTime.utc_now()
      ]
    )

    :ok
  end

  defp same_pair(%{target_instance: instance, target_ref: ref, sender_session_id: sender}) do
    from o in __MODULE__,
      where:
        o.status == :queued and o.target_instance == ^instance and o.target_ref == ^ref and
          o.sender_session_id == ^sender and not is_nil(o.next_attempt_at) and not o.files_wait
  end

  defp queued_count(instance),
    do:
      Repo.aggregate(
        from(o in __MODULE__, where: o.target_instance == ^instance and o.status == :queued),
        :count
      )

  @doc "Tells the drainers that `instance` has a message to take."
  @spec announce(String.t()) :: :ok
  def announce(instance),
    do: Phoenix.PubSub.broadcast(Ontic.PubSub, topic(), {:outbox_queued, instance})

  @doc "The queued rows for `instance` due by `now`, oldest first, at most 20."
  @spec due(String.t(), DateTime.t()) :: [t()]
  def due(instance, now \\ DateTime.utc_now()) do
    Repo.all(from row in due_query(instance, now), limit: @batch)
  end

  defp due_query(instance, now),
    do:
      from(o in waiting_query(instance, now),
        where: o.next_attempt_at <= ^now and not o.files_wait
      )

  defp waiting_query(instance, now) do
    from o in __MODULE__,
      where:
        o.target_instance == ^instance and o.status == :queued and
          not is_nil(o.next_attempt_at) and o.expires_at > ^now,
      order_by: [asc: o.inserted_at, asc: o.message_id]
  end

  @doc "The rows for `instance` whose files are to be pushed now, oldest first."
  @spec waiting_for_files(String.t(), DateTime.t()) :: [t()]
  def waiting_for_files(instance, now \\ DateTime.utc_now()) do
    Repo.all(
      from o in waiting_query(instance, now), where: o.next_attempt_at <= ^now and o.files_wait
    )
  end

  @doc "The other machine has the files of `row`, so the message goes."
  @spec files_there!(t()) :: :ok
  def files_there!(%__MODULE__{id: id, target_instance: instance}) do
    now = DateTime.utc_now()

    queued_update(id,
      files_wait: false,
      attempts: 0,
      next_attempt_at: now,
      last_error: nil,
      updated_at: now
    )

    announce(instance)
    _ = PeerOutboxDrain.schedule(instance, now)
    :ok
  end

  @doc "The files of `row` could not go now. A later try goes on where this one stopped."
  @spec files_later!(t(), String.t()) :: :ok
  def files_later!(%__MODULE__{id: id, target_instance: instance, attempts: attempts}, why) do
    now = DateTime.utc_now()
    next_at = DateTime.add(now, pause(attempts), :second)

    queued_update(id,
      attempts: attempts + 1,
      next_attempt_at: next_at,
      last_error: why,
      updated_at: now
    )

    Phoenix.PubSub.broadcast(Ontic.PubSub, topic(), {:outbox_retry, instance, next_at})
    _ = PeerOutboxDrain.schedule(instance, next_at)
    :ok
  end

  defp pause(attempts), do: min(30 * Integer.pow(2, min(attempts, 5)), 600)

  @doc "When the next queued row for `instance` is due, or nil."
  @spec next_attempt_at(String.t()) :: DateTime.t() | nil
  def next_attempt_at(instance) do
    Repo.one(
      from o in __MODULE__,
        where: o.target_instance == ^instance and o.status == :queued and not o.files_wait,
        select: min(o.next_attempt_at)
    )
  end

  @doc "Makes every queued, unparked row for `instance` due now: it is back online."
  @spec wake!(String.t(), DateTime.t()) :: :ok
  def wake!(instance, now \\ DateTime.utc_now()) do
    Repo.update_all(
      from(o in __MODULE__,
        where:
          o.target_instance == ^instance and o.status == :queued and
            not is_nil(o.next_attempt_at) and o.next_attempt_at > ^now
      ),
      set: [next_attempt_at: now, updated_at: now]
    )

    _ = PeerOutboxDrain.schedule(instance, now)
    :ok
  end

  @doc """
  Marks every queued row past its 24 hours expired and clears its body.
  Pass `notify: true` (or call `expire_and_notify!/1`) to wake sending
  sessions via `Ontic.Holds.Notify` so expired cross-machine messages never
  die silently.
  """
  @spec expire!(DateTime.t(), keyword()) :: non_neg_integer()
  def expire!(now \\ DateTime.utc_now(), opts \\ []) do
    keep_own_wakes(now)

    {count, expired_rows} =
      Repo.update_all(
        from(o in __MODULE__, where: o.status == :queued and o.expires_at <= ^now, select: o),
        set: [status: :expired, files: nil, updated_at: now]
      )

    clear(expired_rows)

    if Keyword.get(opts, :notify, false) do
      Enum.each(expired_rows, &notify_sender_failure(&1, :expired, nil))
    end

    count
  end

  # The answer of a helper that did not arrive is still wanted (`Ontic.Helpers.Guest.how/2`).
  defp clear([]), do: :ok

  defp clear(rows) do
    ids = Enum.map(rows, & &1.id)

    Repo.update_all(
      from(o in __MODULE__, where: o.id in ^ids and not starts_with(o.message_id, "msg-helper-")),
      set: [body: nil]
    )

    :ok
  end

  @doc "Clears the answers of helpers that did not arrive before `time`."
  @spec forget_answers(DateTime.t()) :: :ok
  def forget_answers(time) do
    Repo.update_all(
      from(o in __MODULE__,
        where: o.status in [:failed, :expired] and not is_nil(o.body) and o.updated_at < ^time
      ),
      set: [body: nil]
    )

    :ok
  end

  # A wake of Ontic's own waits a week, unless the link is gone. What it says is old by then.
  defp keep_own_wakes(now) do
    oldest = DateTime.add(now, -@own_days, :day)

    due =
      from o in __MODULE__,
        where: o.status == :queued and o.expires_at <= ^now and o.via not in @agent_vias,
        where: o.inserted_at > ^oldest

    for instance <- Repo.all(from o in due, distinct: true, select: o.target_instance),
        Messages.linked?(instance) do
      Repo.update_all(from(o in due, where: o.target_instance == ^instance),
        set: [expires_at: DateTime.add(now, @ttl_hours, :hour)]
      )
    end

    :ok
  end

  @doc """
  Expires every overdue queued row, clears its body, and wakes each sending
  session via `Ontic.Holds.Notify` so cross-machine messages never die silently.
  """
  @spec expire_and_notify!(DateTime.t()) :: non_neg_integer()
  def expire_and_notify!(now \\ DateTime.utc_now()), do: expire!(now, notify: true)

  @doc """
  The wakes of Ontic's own for a thread that moved (`Ontic.Threads.Onward`) that ended before
  `before`. A swarm's messages are not among them: they say how its members there started.
  """
  @spec own_wakes_before(DateTime.t()) :: Ecto.Query.t()
  def own_wakes_before(before) do
    from o in __MODULE__,
      where: o.status != :queued and o.updated_at < ^before,
      where: contains(o.message_id, "msg-wake-") and o.via not in @agent_vias
  end

  @doc "The newest 50 messages that did not arrive, for the owner's page."
  @spec unsent() :: [t()]
  def unsent do
    Repo.all(
      from o in __MODULE__,
        where: o.status in [:queued, :failed, :expired],
        order_by: [desc: o.inserted_at, asc: o.message_id],
        limit: 50
    )
  end

  @doc "The owner's Retry: tries the queued message `id` now. Answers its machine, or why not."
  @spec retry_now(Ecto.UUID.t()) :: {:ok, String.t()} | {:error, String.t()}
  def retry_now(id) do
    case Repo.get(__MODULE__, id) do
      %__MODULE__{status: :queued, next_attempt_at: nil} ->
        {:error, "This message needs approval on Home before sending."}

      %__MODULE__{status: :queued, target_instance: instance} ->
        wake!(instance)
        announce(instance)
        {:ok, instance}

      _other ->
        {:error, @not_queued}
    end
  end

  @doc "The owner's Cancel of the queued message `id`. Answers its machine, or why not."
  @spec cancel(Ecto.UUID.t()) :: {:ok, String.t()} | {:error, String.t()}
  def cancel(id) do
    case Repo.get(__MODULE__, id) do
      %__MODULE__{status: :queued, target_instance: instance} = row ->
        failed!(row, "Cancelled by owner.")
        {:ok, instance}

      _other ->
        {:error, @not_queued}
    end
  end

  @doc "The row `instance` knows as `message_id`, or nil."
  @spec get(String.t(), String.t()) :: t() | nil
  def get(instance, message_id),
    do: Repo.get_by(__MODULE__, target_instance: instance, message_id: message_id)

  @doc """
  Marks a queued row delivered to `session_id`, named `target_name` there,
  and clears its body. A row no longer queued stays as it was, and answers false.
  """
  @spec delivered!(t(), String.t() | nil, String.t() | nil) :: boolean()
  def delivered!(%__MODULE__{id: id}, session_id, target_name) do
    now = DateTime.utc_now()

    set =
      [status: :delivered, body: nil, files: nil, delivered_at: now] ++
        [last_error: nil, updated_at: now] ++
        if(uuid(session_id), do: [target_session_id: uuid(session_id)], else: []) ++
        if(is_binary(target_name), do: [target_name: String.slice(target_name, 0, 200)], else: [])

    {count, _} =
      Repo.update_all(from(o in __MODULE__, where: o.id == ^id and o.status == :queued), set: set)

    count == 1
  end

  @doc """
  Marks a queued row failed with the reason and clears its body.
  Pass `notify: true` to wake the sending session via `Ontic.Holds.Notify`
  with that reason, or `notify: text` to wake it with other words.
  """
  @spec failed!(t(), String.t(), keyword()) :: :ok
  def failed!(%__MODULE__{id: id}, why, opts \\ []) do
    now = DateTime.utc_now()

    case Repo.update_all(
           from(o in __MODULE__, where: o.id == ^id and o.status == :queued, select: o),
           set: [status: :failed, files: nil, last_error: why, updated_at: now]
         ) do
      {1, [failed_row]} ->
        clear([failed_row])

        case Keyword.get(opts, :notify, false) do
          false -> :ok
          true -> unless denied?(why), do: notify_sender_failure(failed_row, :failed, why)
          text -> notify_sender_failure(failed_row, :failed, text)
        end

        :ok

      _ ->
        :ok
    end
  end

  defp notify_sender_failure(%__MODULE__{origin_instance: "" <> _, via: via} = row, kind, why)
       when via in @agent_vias,
       do: Relay.refused(row, if(kind == :expired, do: "nobody took it within a day.", else: why))

  # Nobody asked for it, and the notice would follow the thread to the same machine.
  defp notify_sender_failure(%__MODULE__{via: via} = row, kind, why)
       when via not in @agent_vias do
    why = if kind == :expired, do: "it waited since #{row.inserted_at}", else: inspect(why)

    Logger.warning(
      "A #{via} wake for #{row.target_ref} on #{row.target_instance} #{kind}: #{why}"
    )
  end

  defp notify_sender_failure(%__MODULE__{sender_session_id: sid} = row, kind, why)
       when is_binary(sid) do
    # Its helper has ended, and the machine that asked it finds out by itself.
    if Guest.answer?(sid, row.message_id),
      do: Logger.warning("The answer of helper #{sid} did not arrive: #{inspect(why || kind)}"),
      else: tell_sender(row, kind, why)
  end

  defp notify_sender_failure(_row, _kind, _why), do: :ok

  defp tell_sender(%__MODULE__{sender_session_id: sid} = row, kind, why) do
    target = row.target_name || row.target_ref

    text =
      case kind do
        :expired ->
          "Your cross-machine message to #{target} on #{row.target_instance} expired after #{@ttl_hours} hours without being delivered." <>
            if(row.files_wait,
              do: " Its files did not get there. An older Ontic there cannot take files.",
              else: ""
            )

        :failed ->
          "Your cross-machine message to #{target} on #{row.target_instance} could not be delivered: #{why}"
      end

    Notify.deliver_or_enqueue(sid, text, "peer.outbox", "outbox-#{kind}:#{row.id}")
  end

  @doc "Tries a queued row again later: 30 s, then doubling up to 10 minutes."
  @spec retry!(t(), String.t()) :: :ok
  def retry!(%__MODULE__{next_attempt_at: nil}, _why), do: :ok

  def retry!(
        %__MODULE__{
          id: id,
          target_instance: instance,
          attempts: attempts,
          sender_domain: domain,
          next_attempt_at: due
        } = row,
        why
      ) do
    now = DateTime.utc_now()
    next_at = DateTime.add(now, pause(attempts), :second)

    # Approval can change both the key and the delivery time during a request.
    {count, _} =
      Repo.update_all(
        from(o in __MODULE__,
          where:
            o.id == ^id and o.status == :queued and o.sender_domain == ^domain and
              o.next_attempt_at == ^due
        ),
        set: [
          attempts: attempts + 1,
          next_attempt_at: next_at,
          last_error: why,
          updated_at: now
        ]
      )

    if count > 0 do
      Repo.update_all(
        from(o in same_pair(row),
          where: o.inserted_at > ^row.inserted_at and o.next_attempt_at < ^next_at
        ),
        set: [next_attempt_at: next_at, last_error: why, updated_at: now]
      )

      Phoenix.PubSub.broadcast(Ontic.PubSub, topic(), {:outbox_retry, instance, next_at})
      _ = PeerOutboxDrain.schedule(instance, next_at)
    end

    :ok
  end

  @doc """
  The earliest retry timestamp among queued, non-expired rows for `instance`,
  or nil when none is waiting.
  """
  @spec next_retry_at(String.t(), DateTime.t()) :: DateTime.t() | nil
  def next_retry_at(instance, now \\ DateTime.utc_now()) do
    Repo.one(
      from o in __MODULE__,
        where:
          o.target_instance == ^instance and o.status == :queued and
            not is_nil(o.next_attempt_at) and o.expires_at > ^now,
        select: min(o.next_attempt_at)
    )
  end

  @doc """
  Parks a queued row with the screened text the owner sees until they answer its notice.
  """
  @spec park!(t(), String.t(), String.t()) :: :ok
  def park!(%__MODULE__{id: id, target_ref: ref}, screened_body, why) do
    queued_update(id,
      body: screened_body,
      target_name: String.slice(ref, 0, 200),
      next_attempt_at: nil,
      last_error: why,
      updated_at: DateTime.utc_now()
    )
  end

  @doc """
  Sends a queued row again now under `domain`, the domain the owner allowed
  it into, and tells the drainers.
  """
  @spec switch!(t(), :work | :personal) :: :ok
  def switch!(%__MODULE__{id: id, target_instance: instance} = row, domain) do
    now = DateTime.utc_now()

    queued_update(id,
      sender_domain: domain,
      sender_name: agent_name(row.sender_agent_id),
      next_attempt_at: now,
      last_error: nil,
      updated_at: now
    )

    announce(instance)
    _ = PeerOutboxDrain.schedule(instance, now)
    :ok
  end

  @doc """
  Finds the parked message for a hold. Only older holds identify it by body.
  """
  @spec parked(String.t(), String.t(), String.t(), map()) :: t() | nil
  def parked(sender_session_id, instance, ref, payload) do
    identity =
      case Map.fetch(payload, "message_id") do
        {:ok, id} when is_binary(id) -> Ecto.Query.dynamic([row], row.message_id == ^id)
        :error -> legacy_identity(payload["text"])
        _ -> false
      end

    Repo.one(
      from o in __MODULE__,
        as: :parked,
        where:
          o.sender_session_id == ^sender_session_id and o.target_instance == ^instance and
            o.target_ref == ^ref and o.status == :queued and is_nil(o.next_attempt_at),
        where: ^identity,
        order_by: [desc: o.inserted_at],
        limit: 1
    )
  end

  defp legacy_identity(body) do
    linked =
      from hold in Ontic.Holds.Hold,
        where:
          hold.kind == :cross_domain and
            fragment("?->>'message_id'", hold.payload) == parent_as(:parked).message_id

    Ecto.Query.dynamic([row], row.body == ^body and not exists(linked))
  end

  defp queued_update(id, set) do
    Repo.update_all(from(o in __MODULE__, where: o.id == ^id and o.status == :queued), set: set)
    :ok
  end

  defp uuid(id) do
    case is_binary(id) && Ecto.UUID.cast(id) do
      {:ok, uuid} -> uuid
      _ -> nil
    end
  end

  ## On the wire

  # A rollback keeps queued rows. Older releases send sender_name verbatim.
  defp agent_name(id) do
    agent = Ontic.Agents.get(id)
    Inbox.shown_name(agent && agent.name)
  end

  # Only a receiver on an older release still asks for the owner's approval.
  defp approved?(row) do
    Repo.exists?(
      from h in Ontic.Holds.Hold,
        where:
          h.kind == :cross_domain and h.status == :approved and
            h.session_id == ^row.sender_session_id,
        where: fragment("?->>'message_id'", h.payload) == ^row.message_id,
        where: fragment("?->>'target_domain'", h.payload) == "personal",
        where: json_text(h.payload, "crosses_project") == "true"
    )
  end

  @doc "What the target machine reads of a row."
  @spec wire(t()) :: map()
  def wire(%__MODULE__{} = row) do
    case way(row) do
      :chief -> Chief.wire(row, agent_name(row.sender_agent_id))
      :operator -> ToOperator.wire(row, agent_name(row.sender_agent_id))
      nil -> row |> plain_wire() |> Chief.mark(row)
    end
  end

  defp way(row) do
    {_mode, allowed} = pull_policy(row.target_instance)
    OneDomain.way(row, allowed)
  end

  defp plain_wire(row) do
    message = %{
      "message_id" => row.message_id,
      "to" => row.target_ref,
      "text" => row.body,
      "via" => row.via,
      "sender_session_id" => row.sender_session_id,
      "sender_domain" => to_string(row.sender_domain)
    }

    message = if ref = sender_ref(row), do: Map.put(message, "sender_ref", ref), else: message
    message = if row.files, do: Map.put(message, "files", Files.wire(row.files)), else: message

    case row.sender_domain do
      # Its sender has no session here, only the name the row holds.
      domain when row.origin_instance != nil ->
        message
        |> Map.put("sender_name", row.sender_name)
        |> then(
          &if(domain == :personal,
            do: Map.put(&1, "personal_sender_name", row.sender_name),
            else: &1
          )
        )

      :personal ->
        # Older peers dispatch sender_name unchanged after a profile change.
        message
        |> Map.put("sender_name", agent_name(row.sender_agent_id))
        |> Map.put("project_approved", approved?(row))
        |> Map.put("personal_sender_name", Inbox.name_of(row.sender_session_id, :personal))

      :work ->
        Map.put(message, "sender_name", Inbox.name_of(row.sender_session_id, :work))
    end
  end

  # The worker's name, by which a machine in the middle knows who started it. A personal
  # worker's stays out of what goes under a work key.
  defp sender_ref(%__MODULE__{origin_instance: nil} = row) do
    with %Session{kind: :worker, ticket_ref: "" <> ref} = session <-
           Repo.get(Session, row.sender_session_id),
         true <- row.sender_domain == :personal or work?(session) do
      ref
    else
      _none -> nil
    end
  end

  defp sender_ref(_passed_on), do: nil

  defp work?(session),
    do:
      Messages.session_domain(session) == :work and Messages.personal_project(session) == nil and
        not Messages.personal_worker?(session)

  @doc """
  Pushes the rows due for the peer `name` with the agent key of each
  row's domain (`AgentRpc.deliver_message/4`). That peer's `Ontic.Fleet.Peer` calls it, and
  `Ontic.Jobs.PeerOutboxDrain` for a peer that is not online. Answers when the next row is due,
  or nil. Nil also when this machine cannot push to `name`, which then pulls its rows.

  One push to a peer runs at a time, so no row goes out twice. A second one answers `:busy`
  and has to come again, since the first may have read its rows before the newest one came.
  """
  @spec push(String.t()) :: DateTime.t() | :busy | nil
  def push(name) do
    # In a test the name counts for that test alone.
    lock = {{__MODULE__, :push, Ontic.Env.test_topic(name)}, self()}

    with :aborted <- :global.trans(lock, fn -> push_due(name) end, [node()], 0), do: :busy
  end

  defp push_due(name) do
    expire_and_notify!()

    case AgentRpc.peer(name) do
      # It fetches its messages. A push could only fail and leave its error on the row.
      {:ok, %{enabled: false}} ->
        nil

      {:ok, peer} ->
        for row <- due(name), still_due?(row), do: push_one(peer, row)
        # A big file does not hold up what is said after it.
        if waiting_for_files(name) != [], do: Files.push_later(peer)
        next_attempt_at(name)

      {:error, _why} ->
        nil
    end
  end

  # The one before it to the same recipient may have failed just now.
  defp still_due?(row) do
    case Repo.reload(row) do
      %{status: :queued, next_attempt_at: %DateTime{} = at} ->
        DateTime.compare(at, DateTime.utc_now()) != :gt

      _settled ->
        false
    end
  end

  defp push_one(peer, row) do
    if row = leaving(row, peer.allowed_domains), do: deliver_one(peer, row, true)
  end

  @doc """
  The row as it may go over a link for `allowed` now, or nil when it fails. The owner can have
  narrowed the link or closed the project to it since the row was written.
  """
  @spec leaving(t(), [atom()]) :: t() | nil
  def leaving(row, allowed) do
    case OneDomain.leave(row, allowed) do
      {:ok, domain} when domain == row.sender_domain ->
        row

      {:ok, domain} ->
        switch!(row, domain)

        with %{status: :queued, next_attempt_at: %DateTime{}} = switched <- Repo.reload(row),
             do: switched,
             else: (_settled -> nil)

      {:error, why} ->
        failed!(row, why, notify: true)
        nil
    end
  end

  defp deliver_one(peer, row, again?) do
    from = %{agent: agent_label(row), session_id: row.sender_session_id}

    case AgentRpc.deliver_message(peer, row.sender_domain, wire(row), from) do
      {:ok, answer} ->
        Messages.remote_delivered(row, answer["session_id"], answer["target_name"])

      {:cross_domain, domain, _name} when domain != row.sender_domain and not again? ->
        failed!(row, "#{peer.name} refused it under both keys.", notify: true)

      {:cross_domain, domain, target_name} ->
        cross_domain(peer, row, domain, target_name, again?)

      {:refused, why} ->
        # Its own words for an older Ontic there are no peer's.
        outdated? = why in [Chief.outdated(peer.name), ToOperator.outdated(peer.name)]
        failed!(row, why, notify: outdated? or refusal(peer))

      {:error, why} ->
        retry!(row, why)
    end
  end

  # The words that wake the sender. A peer that may not write here writes none
  # of them, and the Machines page keeps its reason for the owner.
  defp refusal(%{name: name}), do: refusal(name)

  defp refusal(name),
    do: Ontic.Instances.may_write_here?(name) or "#{name} refused it."

  defp cross_domain(peer, row, domain, target_name, again?) do
    if Messages.remote_cross_domain(row, domain, target_name, peer.allowed_domains) == :again and
         again? do
      case Repo.reload(row) do
        %{status: :queued, sender_domain: ^domain, next_attempt_at: due} = switched
        when not is_nil(due) ->
          deliver_one(peer, switched, false)

        _ ->
          :ok
      end
    end
  end

  defp agent_label(row) do
    case row.sender_agent_id && Ontic.Agents.get(row.sender_agent_id) do
      %{slug: slug} when is_binary(slug) -> slug
      _ -> "agent"
    end
  end

  @doc """
  Pulls what the peer `name` holds for this machine through `req`, the
  peer process's own channel with its operator key, delivers each here
  (`Ontic.Messages.receive_remote/1`) and acknowledges the results. Pulls
  again while a full batch came back. Asks nothing of a peer whose agents may
  not write here (`Ontic.Instances.may_write_here?/1`).
  """
  @spec pull(String.t(), Req.Request.t()) :: :ok | {:error, String.t()}
  def pull(name, req) do
    cond do
      not Ontic.Instances.may_write_here?(name) -> :ok
      # A session that a message wakes now would not live (`Recovery.running?/0`).
      Ontic.Runtime.Recovery.running?() -> {:error, "Ontic still starts here."}
      true -> pull_all(name, req)
    end
  end

  defp pull_all(name, req) do
    with {:ok, %{"messages" => messages} = held} <- pending(req) do
      allowed =
        case AgentRpc.peer(name) do
          {:ok, peer} -> peer.allowed_domains
          {:error, _why} -> []
        end

      Files.fetch_later(name, req, List.wrap(held["files"]), allowed)
      results = receive_all(name, allowed, messages)

      with :ok <- ack(req, results) do
        if length(messages) >= @batch, do: pull(name, req), else: :ok
      end
    end
  end

  # What follows a message that could not be taken now, from one sender to one recipient,
  # waits for it: it gets no receipt, so that machine hands it out again.
  defp receive_all(name, allowed, messages) do
    {results, _waits} =
      Enum.flat_map_reduce(messages, MapSet.new(), fn message, waits ->
        pair = {message["sender_session_id"], message["to"]}

        if MapSet.member?(waits, pair) do
          {[], waits}
        else
          case receive_one(name, allowed, message) do
            nil -> {[], waits}
            %{"status" => "retry"} = result -> {[result], MapSet.put(waits, pair)}
            result -> {[result], waits}
          end
        end
      end)

    results
  end

  @doc "What the other machine holds for this one: its `messages`, and `files` it has to have first."
  @spec pending(Req.Request.t()) :: {:ok, map()} | {:error, String.t()}
  def pending(req) do
    case Req.get(req, url: "/peer/v1/outbox/pending") do
      {:ok, %Req.Response{status: 200, body: body}} ->
        case decode(body) do
          {:ok, %{"messages" => messages} = held} when is_list(messages) -> {:ok, held}
          _other -> {:error, "It sent waiting messages Ontic could not read."}
        end

      {:ok, response} ->
        {:error, Answer.words(response)}

      {:error, exception} ->
        {:error, Exception.message(exception)}
    end
  end

  @doc "Sends the receipts `results` for what `pending/1` answered."
  @spec ack(Req.Request.t(), [map()]) :: :ok | {:error, String.t()}
  def ack(_req, []), do: :ok

  def ack(req, results) do
    case Req.post(req, url: "/peer/v1/outbox/ack", json: %{"results" => results}) do
      {:ok, %Req.Response{status: 200}} -> :ok
      {:ok, response} -> {:error, Answer.words(response)}
      {:error, exception} -> {:error, Exception.message(exception)}
    end
  end

  @doc "The body of a peer's answer, which its own channel hands over as it came."
  @spec decode(term()) :: {:ok, term()} | {:error, Jason.DecodeError.t()}
  def decode(body) when is_binary(body), do: Jason.decode(body)
  def decode(body) when is_map(body), do: {:ok, body}

  @doc """
  Why a personal message that the machine `name` pushes here is refused, or nil:
  peers.json lists that machine without personal. One that is not listed passes.
  """
  @spec refuses_personal(String.t()) :: String.t() | nil
  def refuses_personal(name) do
    with {:ok, %{peers: peers}} <- Ontic.Instances.read_peers(),
         %{allowed_domains: allowed} <- Enum.find(peers, &(&1.name == name)),
         false <- :personal in Served.both(name, allowed) do
      takes_none(name, :personal)
    else
      _ -> nil
    end
  end

  defp takes_none(name, domain),
    do: "This machine takes no #{domain || "unnamed"} messages from #{name}."

  # What the peer's message did here, as the receipt it reads back.
  defp receive_one(name, allowed, %{"message_id" => id} = message) when is_binary(id) do
    domain =
      case message["sender_domain"] do
        "work" -> :work
        "personal" -> :personal
        _other -> nil
      end

    result =
      if message["from_chief"] == true or message["to_operator"] == true or domain in allowed do
        Messages.receive_remote(%{
          from_chief: message["from_chief"] == true,
          to_operator: message["to_operator"] == true,
          by_chief: message["by_chief"] == true,
          instance: name,
          domain: domain,
          message_id: id,
          to: message["to"],
          text: message["text"],
          via: message["via"],
          sender_session_id: message["sender_session_id"],
          sender_name: message["sender_name"],
          personal_sender_name: message["personal_sender_name"],
          sender_ref: message["sender_ref"],
          files: message["files"]
        })
      else
        {:error, takes_none(name, domain)}
      end

    case result do
      {:ok, answer} ->
        %{
          "message_id" => id,
          "status" => "delivered",
          "session_id" => answer.session_id,
          "target_name" => answer.target_name
        }

      {:cross_domain, other, target_name} ->
        %{
          "message_id" => id,
          "status" => "cross_domain",
          "sender_domain" => message["sender_domain"],
          "domain" => to_string(other),
          "target_name" => target_name
        }

      {:error, :moving} ->
        %{"message_id" => id, "status" => "retry", "error" => @not_taken}

      {:error, why} ->
        %{"message_id" => id, "status" => "failed", "error" => why}
    end
  rescue
    error ->
      Logger.warning("Could not take a message from #{name}: #{Exception.message(error)}")
      %{"message_id" => id, "status" => "retry", "error" => @not_taken}
  end

  defp receive_one(_name, _allowed, _message), do: nil

  ## The other side of a pull

  @doc """
  The queued rows waiting for `instance`, as `GET /peer/v1/outbox/pending`
  hands them to its peer process: at most 20, oldest first. The wait after a
  failed push counts for the next push only, so such a row is handed out. A row
  that `instance` fetched and could not take waits until its next attempt, or
  its peer process would fetch it again without a pause.
  """
  @spec pending_for(String.t()) :: [map()]
  def pending_for(instance) do
    expire_and_notify!()
    {_mode, allowed} = pull_policy(instance)
    if match?([_only], allowed), do: check_leaving(instance, allowed)

    from(o in fetchable_query(instance, DateTime.utc_now()),
      where: o.sender_domain in ^allowed,
      limit: @batch
    )
    |> Repo.all()
    |> Enum.map(&wire/1)
  end

  defp fetchable_query(instance, now) do
    from o in waiting_query(instance, now),
      where: not o.files_wait,
      where: o.next_attempt_at <= ^now or is_nil(o.last_error) or o.last_error != @not_taken
  end

  @doc "The rows whose files `instance` has to fetch before it gets the message, at most 20."
  @spec files_for(String.t()) :: [map()]
  def files_for(instance) do
    {_mode, allowed} = pull_policy(instance)
    if match?([_only], allowed), do: check_leaving(instance, allowed)

    from(o in waiting_query(instance, DateTime.utc_now()),
      where: o.files_wait and o.sender_domain in ^allowed,
      limit: @batch
    )
    |> Repo.all()
    |> Enum.map(
      &%{
        "message_id" => &1.message_id,
        "sender_domain" => to_string(&1.sender_domain),
        "files" => Files.wire(&1.files)
      }
    )
  end

  @doc "A piece of a file that `instance` fetches, for a message that still waits for it."
  @spec file_piece(String.t(), String.t(), String.t(), non_neg_integer()) ::
          {:ok, binary()} | {:error, String.t()}
  def file_piece(instance, message_id, sha256, offset) do
    {_mode, allowed} = pull_policy(instance)

    with %__MODULE__{status: :queued, files_wait: true} = row <- get(instance, message_id),
         %{sender_domain: domain} = row <- leaving(row, allowed) do
      if domain in allowed,
        do: Files.piece(row, sha256, offset),
        else: {:error, takes_none(instance, domain)}
    else
      _none ->
        {:error, "No message waits for that file."}
    end
  end

  # What waits for a machine with one domain is asked again, one pull at a time.
  defp check_leaving(instance, allowed) do
    :global.trans(
      {{__MODULE__, instance}, self()},
      fn ->
        instance
        |> waiting_query(DateTime.utc_now())
        |> Repo.all()
        |> Enum.each(&leaving(&1, allowed))
      end,
      [node()]
    )
  end

  # A one-way peer may have only an operator key. Personal delivery always
  # requires a grant in peers.json, even when the operator key is valid.
  @doc false
  def pull_policy(instance) do
    case Ontic.Instances.read_peers() do
      {:ok, %{peers: peers, refused: refused}} ->
        case Enum.find(peers, &(&1.name == instance)) do
          %{allowed_domains: domains} = peer ->
            domains = Served.both(instance, domains)

            if peer.enabled or Ontic.Instances.connects?(peer),
              do: {:configured, domains},
              else: {:disabled, []}

          nil ->
            if List.keymember?(refused, instance, 0),
              do: {:disabled, []},
              else: {:operator_only, [:work]}
        end

      {:error, _} ->
        {:unavailable, []}
    end
  end

  @doc """
  Applies the receipts `instance` sent for the rows it pulled
  (`POST /peer/v1/outbox/ack`). Each names a message id and a status:
  delivered (with the session and name there), cross_domain (with the
  target's domain), failed (with the reason) or retry. A receipt for a
  row that is not queued, or not for `instance`, changes nothing.
  """
  @spec ack!(String.t(), [map()]) :: :ok
  def ack!(instance, results) when is_list(results) do
    Enum.each(results, fn
      %{"message_id" => id} = result when is_binary(id) ->
        case get(instance, id) do
          %__MODULE__{status: :queued, next_attempt_at: due} = row when not is_nil(due) ->
            if not late?(row, result), do: apply_receipt(row, result)

          _gone ->
            :ok
        end

      _other ->
        :ok
    end)
  end

  # A refusal of the message as it was before a push sent it again under the other
  # domain. An older release does not name the domain it refused.
  defp late?(row, %{"status" => "cross_domain", "sender_domain" => domain}),
    do: domain != to_string(row.sender_domain)

  defp late?(_row, _result), do: false

  defp apply_receipt(%{files_wait: true} = row, %{"status" => "files"}), do: files_there!(row)

  defp apply_receipt(%{files_wait: true} = row, %{"status" => "files_failed", "error" => why})
       when is_binary(why),
       do: refused_there!(row, why)

  # A push brought the files meanwhile, so the message goes on its way.
  defp apply_receipt(_row, %{"status" => "files" <> _}), do: :ok

  defp apply_receipt(row, %{"status" => "delivered"} = r),
    do: Messages.remote_delivered(row, r["session_id"], r["target_name"])

  defp apply_receipt(row, %{"status" => "cross_domain", "domain" => d} = r)
       when d in ["work", "personal"] do
    {_mode, allowed} = pull_policy(row.target_instance)

    _ = Messages.remote_cross_domain(row, String.to_existing_atom(d), r["target_name"], allowed)

    :ok
  end

  defp apply_receipt(row, %{"status" => "failed", "error" => why}) when is_binary(why),
    do: refused_there!(row, why)

  defp apply_receipt(row, %{"error" => why}) when is_binary(why), do: retry!(row, @not_taken)

  defp apply_receipt(_row, _result), do: :ok

  # An older Ontic refuses these as any personal message.
  defp refused_there!(%{target_instance: name} = row, why) do
    outdated =
      if why == takes_none(Ontic.Instances.name(), :personal) do
        case way(row) do
          :chief -> Chief.outdated(name)
          :operator -> ToOperator.outdated(name)
          nil -> nil
        end
      end

    why = outdated || Answer.named(why, name)
    failed!(row, String.slice(why, 0, 500), notify: outdated != nil or refusal(name))
  end
end
