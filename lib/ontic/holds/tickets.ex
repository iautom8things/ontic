defmodule Ontic.Holds.Tickets do
  @moduledoc """
  The bw ticket a decision is about (ontic.attention.card_with_ticket).

  `decisions.ask` keeps the ticket in the hold's payload as
  `%{"id", "board"}`, with its `"link"` when it has one, and the board as the path on
  this machine. The card and the ticket are one item on Home. Once the owner answers or
  dismisses the card, `Ontic.Jobs.TicketAnswer` writes that on the ticket and takes
  their label off it.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Holds.Hold
  alias Ontic.Repo

  @type card :: %{id: String.t(), ticket: map(), status: atom(), decided_at: DateTime.t() | nil}

  @doc "The ticket `hold` is about, or nil."
  @spec of(Hold.t()) :: map() | nil
  def of(%Hold{kind: :decision_ask, payload: %{"ticket" => %{"id" => id, "board" => board} = t}})
      when is_binary(id) and is_binary(board),
      do: t

  def of(_hold), do: nil

  @doc """
  The decisions about a ticket that wait, or that the owner answered or dismissed.
  One that its agent took back asked them nothing, so it is not among them.
  """
  @spec cards() :: [card()]
  def cards do
    asked =
      from h in Hold,
        where: h.kind == :decision_ask and h.status in [:pending, :approved, :denied],
        where: not is_nil(json_extract_path(h.payload, ["ticket"])),
        select: struct(h, [:id, :kind, :payload, :status, :updated_at])

    for hold <- Repo.all(asked), ticket = of(hold) do
      at = if hold.status != :pending, do: hold.updated_at
      %{id: hold.id, ticket: ticket, status: hold.status, decided_at: at}
    end
  end

  @doc "Whether a card other than `hold` still asks about its ticket."
  @spec asked_elsewhere?(Hold.t()) :: boolean()
  def asked_elsewhere?(%Hold{id: id} = hold) do
    %{"id" => ticket, "board" => board} = of(hold)

    Enum.any?(
      cards(),
      &(&1.id != id and &1.status == :pending and
          match?(%{"id" => ^ticket, "board" => ^board}, &1.ticket))
    )
  end

  @doc """
  Inserts the job that tells the ticket, in the transaction that decides `hold`.
  `note` holds the words of a dismissal, which the hold keeps only in its receipt.
  """
  @spec decided!(Hold.t(), String.t() | nil) :: :ok
  def decided!(%Hold{} = hold, note \\ nil) do
    if of(hold) do
      args = %{"hold_id" => hold.id, "note" => note}
      {:ok, _job} = Oban.insert(Ontic.Jobs.TicketAnswer.new(args))
    end

    :ok
  end
end
