defmodule Ontic.Usage.LinkedWork do
  @moduledoc """
  What a session of another machine did to a pull request, and how that one ended
  (ontic.usage.linked): a row of `Ontic.Usage.WorkLinks` there, with the install's id as
  `machine`. An end names the session that worked on it.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  @primary_key {:id, Ecto.UUID, autogenerate: false}
  schema "usage_linked_work" do
    field :machine, Ecto.UUID
    field :session_id, Ecto.UUID
    field :repo_slug, :string
    field :pr_number, :integer
    field :event, Ecto.Enum, values: [:opened, :touched, :merged, :closed]
    field :title, :string
    field :at, :utc_datetime_usec
  end
end
