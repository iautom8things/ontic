defmodule Ontic.Tools.Schema do
  @moduledoc """
  Builds the JSON Schemas tools publish and reads the arguments agents send.
  Schemas stay flat (strings, integers, booleans, lists and lists of
  objects, no oneOf), so every harness's model API takes them as they are.
  Arguments arrive as decoded JSON, with string keys.
  """

  @doc "A tool spec with an object input schema."
  @spec tool(String.t(), String.t(), map(), [String.t()]) :: map()
  def tool(name, description, properties, required \\ []) do
    schema = %{"type" => "object", "properties" => properties}
    schema = if required == [], do: schema, else: Map.put(schema, "required", required)
    %{name: name, description: description, input_schema: schema}
  end

  @doc "A string property."
  def str(description), do: %{"type" => "string", "description" => description}

  @doc "A string property limited to `values`."
  def enum(values, description),
    do: %{"type" => "string", "enum" => values, "description" => description}

  @doc "An integer property."
  def int(description), do: %{"type" => "integer", "description" => description}

  @doc "A boolean property."
  def bool(description), do: %{"type" => "boolean", "description" => description}

  @doc "A list of strings."
  def strs(description),
    do: %{"type" => "array", "items" => %{"type" => "string"}, "description" => description}

  @doc "A list of objects with `properties`."
  def objects(properties, description, required \\ []) do
    item = %{"type" => "object", "properties" => properties}
    item = if required == [], do: item, else: Map.put(item, "required", required)
    %{"type" => "array", "items" => item, "description" => description}
  end

  @doc "A required string argument, trimmed: `{:ok, value}` or an error naming it."
  @spec required(map(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def required(args, key) do
    case args[key] do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> {:error, "#{key} is required."}
          trimmed -> {:ok, trimmed}
        end

      nil ->
        {:error, "#{key} is required."}

      _other ->
        {:error, "#{key} must be a string."}
    end
  end

  @doc "An optional string argument, trimmed, or nil."
  @spec optional(map(), String.t()) :: String.t() | nil
  def optional(args, key) do
    case args[key] do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> nil
          trimmed -> trimmed
        end

      _other ->
        nil
    end
  end

  @doc "An optional integer argument; a numeric string counts. nil otherwise."
  @spec integer(map(), String.t()) :: integer() | nil
  def integer(args, key) do
    case args[key] do
      n when is_integer(n) ->
        n

      s when is_binary(s) ->
        case Integer.parse(String.trim(s)) do
          {n, ""} -> n
          _ -> nil
        end

      _other ->
        nil
    end
  end

  @doc """
  An optional list of strings; a single string counts as one. Blank
  strings are left out, and a blank or null argument is nil.
  """
  @spec strings(map(), String.t()) :: [String.t()] | nil
  def strings(args, key) do
    case args[key] do
      list when is_list(list) -> Enum.filter(list, &(is_binary(&1) and not blank?(&1)))
      s when is_binary(s) -> if blank?(s), do: nil, else: [s]
      _other -> nil
    end
  end

  @doc "An optional ISO 8601 time, or nil for a blank or null argument."
  @spec time(map(), String.t()) :: {:ok, DateTime.t() | nil} | {:error, String.t()}
  def time(args, key) do
    case args[key] do
      nil ->
        {:ok, nil}

      value when is_binary(value) ->
        parse_time(String.trim(value), key)

      _other ->
        {:error, "#{key} must be an ISO 8601 time, such as 2026-12-04T09:00:00Z."}
    end
  end

  defp parse_time("", _key), do: {:ok, nil}

  defp parse_time(value, key) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} ->
        {:ok, at}

      {:error, _} ->
        case Date.from_iso8601(value) do
          {:ok, date} ->
            {:ok, DateTime.new!(date, ~T[00:00:00], "Etc/UTC")}

          {:error, _} ->
            {:error, "#{key} must be an ISO 8601 time, such as 2026-12-04T09:00:00Z."}
        end
    end
  end

  @doc """
  The given keys of `args` that hold a value, as atoms, for a context
  function's attrs. Only the listed names become atoms.

  An explicit JSON null or a blank string counts as absent, since Ecto
  casts both to nil and most columns are NOT NULL. For a key in
  `clearable`, a nullable column such as a project's workdir, either one
  is kept as nil and clears the field.
  """
  @spec take(map(), [atom()], [atom()]) :: map()
  def take(args, keys, clearable \\ []) do
    Enum.reduce(keys, %{}, fn key, attrs ->
      case Map.fetch(args, Atom.to_string(key)) do
        :error ->
          attrs

        {:ok, value} ->
          if blank?(value), do: clear(attrs, key, clearable), else: Map.put(attrs, key, value)
      end
    end)
  end

  defp blank?(nil), do: true
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(_value), do: false

  defp clear(attrs, key, clearable),
    do: if(key in clearable, do: Map.put(attrs, key, nil), else: attrs)
end
