defmodule Ontic.Ontology.JSON do
  @moduledoc """
  An Ecto type for a jsonb column that holds any JSON value: a string, a
  number, a boolean, a list or a map. A fact's value is one of these.

  A string is dumped as the JSON it is stored as, quotes included. Postgres
  stores the same bytes either way. An adapter that keeps JSON in a text column
  writes a bare string as it is, and the text `123` would come back a number.
  """
  use Ecto.Type

  @impl Ecto.Type
  def type, do: :map

  @impl Ecto.Type
  def cast(value), do: if(json?(value), do: {:ok, value}, else: :error)

  @impl Ecto.Type
  def load(value), do: {:ok, value}

  @impl Ecto.Type
  def dump(value) when is_binary(value), do: {:ok, Jason.Fragment.new(Jason.encode!(value))}
  def dump(value), do: if(json?(value), do: {:ok, value}, else: :error)

  defp json?(value) when is_binary(value) or is_number(value) or is_boolean(value), do: true
  defp json?(nil), do: true
  defp json?(list) when is_list(list), do: Enum.all?(list, &json?/1)

  defp json?(map) when is_map(map) and not is_struct(map),
    do: Enum.all?(map, fn {k, v} -> (is_binary(k) or is_atom(k)) and json?(v) end)

  defp json?(_other), do: false
end
