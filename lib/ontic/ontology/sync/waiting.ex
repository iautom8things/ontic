defmodule Ontic.Ontology.Sync.Waiting do
  @moduledoc """
  A link of a fact to one that did not come from the linked machine yet, or never will. An
  import turns it into the real link when the other fact comes. `link` is `replaced_by`,
  which counts only while the fact's `life_rev` is the one written here, `corrected_from`,
  `premise` or `beside`.
  """
  use Ontic, :schema

  schema "fact_sync_waiting" do
    field :fact_id, Ecto.UUID
    field :link, :string
    field :target_id, Ecto.UUID
    field :life_rev, :integer
    field :settled_at, :utc_datetime_usec
    field :retired_at, :utc_datetime_usec
  end
end
