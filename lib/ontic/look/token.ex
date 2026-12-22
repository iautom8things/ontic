defmodule Ontic.Look.Token do
  @moduledoc """
  One row of `look_tokens`: a `--o-` token with its type, either a light and
  a dark value or one shared value, and for dimension and number tokens a
  minimum and a maximum. Only `Ontic.Look` writes it, through the ledger.
  """
  use Ecto.Schema

  use Ontic.Ledger.Schema,
    agent_writable: [:light, :dark, :value],
    system_only: [:name, :group, :sub, :type, :use, :min, :max],
    topics: ["look"]

  @types [:color, :dimension, :number, :duration, :cubic_bezier, :font_family, :shadow]

  @primary_key {:name, :string, autogenerate: false}

  schema "look_tokens" do
    field :group, :string
    field :sub, :string
    field :type, Ecto.Enum, values: @types
    field :use, :string
    field :light, :string
    field :dark, :string
    field :value, :string
    field :min, :string
    field :max, :string
  end

  @doc "The token types, each with its own grammar (`Ontic.Look.Grammar`)."
  def types, do: @types

  @doc """
  A token's type, from its group and name: shadows, glows and mix ratios in
  the color group, font stacks, weights and unitless line heights in the type
  group, durations and easings in motion; everything else in a group takes
  the group's type.
  """
  @spec type_of(String.t(), String.t()) :: atom()
  def type_of("color", "shadow-" <> _), do: :shadow
  def type_of("color", "glow-" <> _), do: :shadow
  def type_of("color", "mix-" <> _), do: :number
  def type_of("color", _name), do: :color
  def type_of("type", "font-" <> _), do: :font_family
  def type_of("type", "weight-" <> _), do: :number
  def type_of("type", name) when name in ["lh-flat", "lh-text"], do: :number
  def type_of("type", _name), do: :dimension
  def type_of("space", _name), do: :dimension
  def type_of("motion", "dur-" <> _), do: :duration
  def type_of("motion", "ease-" <> _), do: :cubic_bezier
  def type_of(group, _name) when group in ["kinds", "agents"], do: :color
end
