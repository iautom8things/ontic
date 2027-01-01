defmodule Ontic.Usage.LinkedSession do
  @moduledoc """
  A session of another machine, as far as a sum by project or ticket needs it
  (ontic.usage.linked). `machine` is the install's id. `domain` is nil when its project and its
  login are of two.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  @primary_key {:id, Ecto.UUID, autogenerate: false}
  schema "usage_sessions" do
    field :machine, Ecto.UUID
    field :domain, :string
    field :kind, :string
    field :project_slug, :string
    field :project_name, :string
    field :repo_key, :string
    field :ticket_ref, :string
    field :parent_session_id, Ecto.UUID
    timestamps()
  end
end
