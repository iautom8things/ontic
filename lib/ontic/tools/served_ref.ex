defmodule Ontic.Tools.ServedRef do
  @moduledoc """
  One fact ref a tool handed a session in one turn. `Ontic.Tools` records
  it before the result goes back, once per session, turn and ref. Stage C3
  reads these to mark a turn uncited, and the grader reads them too.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema,
    audited: false,
    agent_writable: [],
    system_only: [:ref]

  import Ecto.Query, only: [from: 2]

  @type t :: %__MODULE__{}

  schema "served_refs" do
    field :session_id, Ecto.UUID
    field :turn_seq, :integer
    field :ref, :string
    timestamps(updated_at: false)
  end

  @doc "The refs served to a session in a turn, in the order first served."
  @spec for_turn(String.t(), pos_integer()) :: Ecto.Query.t()
  def for_turn(session_id, turn) do
    from r in __MODULE__,
      where: r.session_id == ^session_id and r.turn_seq == ^turn,
      order_by: [asc: r.inserted_at, asc: r.ref],
      select: r.ref
  end

  @doc "insert_all entries recording `refs` against a session's turn."
  @spec entries(String.t(), pos_integer(), [String.t()], DateTime.t()) :: [map()]
  def entries(session_id, turn, refs, now) do
    for ref <- Enum.sort(refs) do
      %{
        id: Ecto.UUID.generate(version: 7),
        session_id: session_id,
        turn_seq: turn,
        ref: ref,
        inserted_at: now
      }
    end
  end

  # Five bind parameters a row. SQLite takes 32,766 a statement.
  @chunk 6_000

  @doc "Records `entries/4`, skipping a ref the turn already has."
  @spec insert!([map()]) :: :ok
  def insert!(entries) do
    entries
    |> Enum.chunk_every(@chunk)
    |> Enum.each(
      &Ontic.Repo.insert_all(__MODULE__, &1,
        on_conflict: :nothing,
        conflict_target: [:session_id, :turn_seq, :ref]
      )
    )
  end
end
