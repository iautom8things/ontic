defmodule Ontic.Cards.Ask do
  @moduledoc """
  One question of the owner about a waiting card, and its answer (ontic.attention.card_asks).
  `card` is the id of its row (`Ontic.Attention.Row`). It decides nothing, so it is not audited.
  """
  use Ontic, :schema

  import Ecto.Query

  alias Ontic.Holds.Hold

  @type t :: %__MODULE__{}

  schema "card_asks" do
    field :card, :string
    field :n, :integer
    field :hold_id, Ecto.UUID
    field :domain, Ecto.Enum, values: [:work, :personal]
    # What the card said when they asked (`Ontic.Fleet.Remote.digest/1`).
    field :digest, :string
    field :question, :string
    field :reply, :string
    # What Ontic read for the answer, in words: "lib/shop.ex, lines 1 to 40".
    field :reads, {:array, :string}, default: []
    field :status, Ecto.Enum, values: [:thinking, :done, :failed, :stopped]
    field :error, :string
    field :harness, Ecto.Enum, values: [:claude, :codex]
    field :profile, :string
    field :model, :string
    # The new text of a draft's fields by name, and the version it made. Without a version it was
    # not saved, since the draft had changed after the question.
    field :changes, :map
    field :revision, :integer
    field :asked_by, :string
    timestamps()
  end

  @doc "The questions asked before `at` on cards that no longer wait, for `Ontic.Retention`."
  @spec over_before(DateTime.t()) :: Ecto.Query.t()
  def over_before(at) do
    waiting = from h in Hold, where: ^Hold.waiting(), select: h.id

    from a in __MODULE__,
      where: a.inserted_at < ^at,
      where: is_nil(a.hold_id) or a.hold_id not in subquery(waiting)
  end
end
