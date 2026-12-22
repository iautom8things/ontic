defmodule Ontic.ThreadGroups.Group do
  @moduledoc """
  A thread group (ontic.thread_groups): a name the owner or an agent gave
  related threads, and whether its rows are folded under its heading.
  """
  use Ontic, :schema

  import Ecto.Changeset

  @type t :: %__MODULE__{}

  @name_max 80

  schema "thread_groups" do
    field :name, :string
    field :collapsed, :boolean, default: false
    timestamps()
  end

  @doc "The longest name a group keeps."
  def name_max, do: @name_max

  @doc """
  A name cut to what a group keeps: trimmed and at most `name_max/0`
  characters, counted as the database counts them. A worker's ticket
  title can run longer.
  """
  @spec fit_name(String.t()) :: String.t()
  def fit_name(name) do
    name
    |> String.trim()
    |> String.codepoints()
    |> Enum.take(@name_max)
    |> Enum.join()
    |> String.trim_trailing()
  end

  @doc false
  def changeset(group, attrs) do
    group
    |> cast(attrs, [:name])
    |> update_change(:name, &(&1 && String.trim(&1)))
    |> validate_required([:name])
    |> validate_length(:name, max: @name_max)
    |> check_constraint(:name, name: :thread_groups_name_length)
  end
end
