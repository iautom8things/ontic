defmodule Ontic do
  @moduledoc """
  Ontic keeps the contexts that define the domain and business logic.

  `use Ontic, :schema` sets the repo defaults on an Ecto schema: a UUIDv7
  primary key generated in Elixir, UUID foreign keys and utc_datetime_usec
  timestamps. Enum columns are text with a check constraint in the migration.
  """

  @doc false
  def schema do
    quote do
      use Ecto.Schema

      @primary_key {:id, Ecto.UUID, autogenerate: [version: 7]}
      @foreign_key_type Ecto.UUID
      @timestamps_opts [type: :utc_datetime_usec]
    end
  end

  defmacro __using__(which) when is_atom(which) do
    apply(__MODULE__, which, [])
  end
end
