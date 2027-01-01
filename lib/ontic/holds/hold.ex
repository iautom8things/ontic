defmodule Ontic.Holds.Hold do
  @moduledoc """
  A durable request that waits for the owner and never expires: a draft, a
  gated tool call, an ask, a `question` an agent put to the owner, or a
  `field_change` an agent asked for that would widen the domain rule. `payload` holds the draft's fields or the change
  asked for, and `change_rows` leaves it out of a hold's old values.

  A tool hold (C3) names its `class` and keeps the exact command in
  `payload`; an approved one carries a one-time allowance keyed by
  `digest`, spent when `used_at` is set. `Ontic.Holds` opens and decides
  them.

  The owner's answer to a `decision_ask` waits in `answer` until `answer_at`, when
  it goes out. Until then the hold is pending and can be opened again. One taken
  back leaves its note in `answer`, for the next try. `change_rows` leaves it out too.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema,
    agent_writable: [:target, :payload],
    system_only: [
      :ref,
      :kind,
      :tool,
      :digest,
      :backend,
      :mcpd_card_id,
      :card_state,
      :status,
      :decided_via,
      :result,
      :class,
      :used_at,
      :snoozed_until,
      :answer,
      :answer_at
    ],
    topics: [:project, "attention"]

  @type t :: %__MODULE__{}

  schema "holds" do
    field :n, :integer
    field :ref, :string

    field :kind, Ecto.Enum,
      values: [
        :draft,
        :tool,
        :ask,
        :field_change,
        :cross_domain,
        :question,
        :decision_ask,
        :routine_proposal
      ]

    field :agent_id, Ecto.UUID
    field :session_id, Ecto.UUID
    field :project_id, Ecto.UUID
    field :target, :string
    field :tool, :string
    field :payload, :map, default: %{}
    field :digest, :string
    field :cites, {:array, Ecto.UUID}, default: []
    field :backend, :string, default: "mcpd"
    field :mcpd_card_id, :string

    field :card_state, Ecto.Enum,
      values: [:none, :queued, :live, :expired, :withdrawn, :gone],
      default: :none

    field :status, Ecto.Enum,
      values: [:pending, :approved, :denied, :sent, :failed, :withdrawn],
      default: :pending

    field :decided_via, Ecto.Enum, values: [:ontic, :mcpd_inbox, :slack]
    field :result, :string

    field :class, Ecto.Enum,
      values: [
        :delete,
        :external_message,
        :remote_delete,
        :sql_delete,
        :spending,
        :unreadable,
        :outside_agent
      ]

    field :used_at, :utc_datetime_usec
    field :snoozed_until, :utc_datetime_usec
    field :answer, :map
    field :answer_at, :utc_datetime_usec
    # The version of a draft's text that `payload` holds, 0 as the agent wrote it.
    field :revision, :integer, default: 0
    # Its chief of staff rests and reads the answer later (`Ontic.Agents.Rest.mark/1`).
    field :resting, :boolean, virtual: true, default: false
    # The linked machine that asked, whose agent wrote its words. Nil for a hold of this one.
    field :instance, :string, virtual: true
    timestamps()
  end

  @by_ontic " Ontic settled this by itself."

  @doc "The result of a decision that Ontic settled, and nobody answered."
  def by_ontic(words), do: words <> @by_ontic

  @doc "Whether Ontic settled it (`Ontic.Holds.settle_done/0`). A linked machine's result says it too."
  def by_ontic?(%{status: :withdrawn, result: result}) when is_binary(result),
    do: String.ends_with?(result, @by_ontic)

  def by_ontic?(_hold), do: false

  # N-1 submits every pending draft on a tap. A local draft waits as withdrawn
  # without a result until approval. A real withdrawal always writes a receipt.
  def initial_status("mcpd"), do: :pending
  def initial_status(_local), do: :withdrawn

  def current(%__MODULE__{kind: :draft, backend: backend, status: :withdrawn, result: nil} = hold)
      when backend != "mcpd", do: %{hold | status: :pending}

  def current(hold), do: hold

  def waiting do
    import Ecto.Query

    dynamic(
      [h],
      h.status == :pending or
        (h.kind == :draft and h.backend != "mcpd" and h.status == :withdrawn and is_nil(h.result))
    )
  end

  @doc """
  Those of `waiting/0` that ask for the owner at `now`: the ones they did not
  snooze, and the ones whose snooze is over, but none they just answered. Every list and every count of what
  waits on the owner reads this.
  """
  @spec asking(DateTime.t()) :: Ecto.Query.dynamic_expr()
  def asking(now \\ DateTime.utc_now()) do
    import Ecto.Query

    dynamic(
      [h],
      ^waiting() and is_nil(h.answer_at) and
        (is_nil(h.snoozed_until) or h.snoozed_until <= ^now)
    )
  end

  @doc "Whether the hold is open and the owner snoozed it past `now`."
  @spec snoozed?(t(), DateTime.t()) :: boolean()
  def snoozed?(hold, now \\ DateTime.utc_now())

  def snoozed?(%__MODULE__{snoozed_until: %DateTime{} = until} = hold, now),
    do: current(hold).status == :pending and DateTime.compare(until, now) == :gt

  def snoozed?(%__MODULE__{}, _now), do: false

  @doc "Whether the hold is open and asks for the owner at `now`."
  @spec asking?(t(), DateTime.t()) :: boolean()
  def asking?(%__MODULE__{} = hold, now \\ DateTime.utc_now()),
    do:
      current(hold).status == :pending and not answered?(hold) and
        not snoozed?(hold, now)

  @doc "Whether the owner's answer waits to go out, so they can still take it back."
  @spec answered?(t()) :: boolean()
  def answered?(%__MODULE__{status: :pending, answer_at: %DateTime{}}), do: true
  def answered?(%__MODULE__{}), do: false

  @doc "The ref of hold number `n`, as the owner and agents read it: h-<n>."
  @spec ref(pos_integer()) :: String.t()
  def ref(n), do: "h-#{n}"
end
