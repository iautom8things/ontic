defmodule Ontic.Bw.Board do
  @moduledoc """
  A board the owner added to the configured list with Add this board. The
  configured list is `config :ontic, Ontic.Bw, boards:` plus these rows
  whose path is still a bw board (`Ontic.Bw.board?/1`).
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema,
    agent_writable: [],
    system_only: [:path, :domain, :watch_on_home],
    topics: ["bw"]

  import Ecto.Query, only: [from: 2]

  @type t :: %__MODULE__{}

  schema "bw_boards" do
    field :path, :string
    field :domain, Ecto.Enum, values: [:work, :personal]
    field :watch_on_home, :boolean, default: true
    timestamps()
  end

  @doc "The added boards' paths, oldest first."
  @spec paths() :: Ecto.Query.t()
  def paths, do: from(b in __MODULE__, order_by: [asc: b.inserted_at], select: b.path)
end
