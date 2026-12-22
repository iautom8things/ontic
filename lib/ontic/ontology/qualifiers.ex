defmodule Ontic.Ontology.Qualifiers do
  @moduledoc """
  A statement's qualifiers in the Wikidata sense: flat strings that say how
  a fact holds (`role: "reviewer"`, `via: "#triage"`) without changing what
  it states.

  The keys come from one closed list, at most 8 per fact, each value at
  most 200 characters. There is no `confidence`: review state and sources
  already say how sure Ontic is. Qualifiers stay out of a fact's
  `object_key`, so one statement keeps one standing fact whatever its
  qualifiers say.
  """

  @keys ~w(role scope via applies_to location as_of method note)
  @max_keys 8
  @max_length 200

  @type t :: %{optional(String.t()) => String.t()}

  @doc "The qualifier keys a fact may carry."
  @spec keys() :: [String.t()]
  def keys, do: @keys

  @doc "The longest a qualifier value may be."
  @spec max_length() :: pos_integer()
  def max_length, do: @max_length

  @doc """
  Checks qualifiers given as a map of key to text. Keys may be atoms or
  strings; blank values are left out. Returns `{:ok, map}` with string keys
  and trimmed values, or `{:error, reason}`: `{:unknown_qualifier, key}`,
  `{:qualifier_not_text, key}`, `{:qualifier_too_long, key}` or
  `:too_many_qualifiers`.
  """
  @spec cast(term()) :: {:ok, t()} | {:error, term()}
  def cast(nil), do: {:ok, %{}}

  def cast(qualifiers) when is_map(qualifiers) and not is_struct(qualifiers) do
    qualifiers
    |> Enum.reduce_while({:ok, %{}}, fn {key, value}, {:ok, acc} ->
      case entry(to_string(key), value) do
        {:ok, nil} -> {:cont, {:ok, acc}}
        {:ok, {key, value}} -> {:cont, {:ok, Map.put(acc, key, value)}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, map} when map_size(map) > @max_keys -> {:error, :too_many_qualifiers}
      result -> result
    end
  end

  def cast(_qualifiers), do: {:error, :qualifiers_not_map}

  defp entry(key, _value) when key not in @keys, do: {:error, {:unknown_qualifier, key}}

  defp entry(key, value) when is_binary(value) do
    value = String.trim(value)

    cond do
      value == "" -> {:ok, nil}
      String.length(value) > @max_length -> {:error, {:qualifier_too_long, key}}
      true -> {:ok, {key, value}}
    end
  end

  defp entry(_key, nil), do: {:ok, nil}
  defp entry(key, _value), do: {:error, {:qualifier_not_text, key}}

  @doc """
  The qualifiers two facts agree on: each key both hold with the same
  value. A combined fact keeps these, never a union of both sides.
  """
  @spec shared(t(), t()) :: t()
  def shared(a, b),
    do: Map.filter(a || %{}, fn {key, value} -> Map.get(b || %{}, key) == value end)

  @doc "A qualifier key as it reads: `applies_to` reads `applies to`."
  @spec label(String.t()) :: String.t()
  def label("as_of"), do: "as of"
  def label(key), do: String.replace(key, "_", " ")
end
