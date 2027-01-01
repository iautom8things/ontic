defmodule Ontic.Usage.Entry do
  @moduledoc """
  What one session used of one model in a quarter of an hour (`Ontic.Usage.Entries`).

  `tier` and `band` (`short` or `long`, by the prompt's length) are there because they
  change the price, and are nil where nobody said. `assumed` is true when the program did
  not name the model itself. `reported_usd` is what the program said the tokens cost, and
  nil when it said nothing. `filled` marks a row made from turns that ended before Ontic
  kept this table: those keep the faults their turns were counted with. `machine` is the id of the
  linked install that counted it, whose session is then in `linked_session_id`, and nil on an own row.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key {:id, :string, autogenerate: false}
  @foreign_key_type Ecto.UUID
  @timestamps_opts [type: :utc_datetime_usec]

  schema "usage_entries" do
    field :bucket_at, :utc_datetime_usec
    field :session_id, Ecto.UUID
    field :machine, Ecto.UUID
    field :linked_session_id, Ecto.UUID
    field :harness, :string
    field :source_session_id, :string
    field :profile, :string
    field :domain, :string
    field :account_key, :string
    field :model, :string
    field :tier, :string
    field :band, :string
    field :assumed, :boolean, default: false
    field :filled, :boolean, default: false
    field :turns, :integer, default: 0
    field :input, :integer, default: 0
    field :output, :integer, default: 0
    field :cache_read, :integer, default: 0
    field :cache_write, :integer, default: 0
    field :cache_write_5m, :integer, default: 0
    field :cache_write_1h, :integer, default: 0
    field :thinking, :integer, default: 0
    field :reported_usd, :float
    timestamps()
  end
end
