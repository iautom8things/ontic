defmodule Ontic.Evals.Layers.Text do
  @moduledoc "The text of a layer, saved once by its digest (`Ontic.Evals.Layers.Sent`)."
  use Ecto.Schema

  @primary_key {:digest, :string, autogenerate: false}
  schema "layer_texts" do
    field :text, :string
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
