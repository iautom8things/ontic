defmodule Ontic.Look.Seed do
  @moduledoc """
  The seed look, read from priv/look/tokens.json when this module compiles.
  The file is j-ontic's tokens.json at version 5 with these changes: Ontic
  writes every token as `--o-<name>`, so the space steps read
  `var(--o-spacing)` where the prototype read `var(--spacing)`; the
  shared switch's switch-on and switch-edge sit after knob; edge, the
  control boundary B2 and B4 move controls to, sits after line-strong;
  the four harness colors sit after the signals; and safe-turn and
  safe-on-turn, an irreversible call's locked fill and text, sit after the
  safe washes. Migrations add each of these to a store made before it
  joined. A change that breaks a pair's floor warns and commits.

  Each token's type comes from `Ontic.Look.Token.type_of/2` and its bounds
  from `Ontic.Look.Bounds.for_token/2`, not from the file. The look
  migration writes these values as version 1 of the store. The six safe
  tokens are seed only.
  """
  alias Ontic.Look.{Bounds, Token}

  @path Path.expand("../../../priv/look/tokens.json", __DIR__)
  @external_resource @path
  @file_doc @path |> File.read!() |> Jason.decode!()

  @tokens @file_doc["tokens"]
          |> Enum.with_index()
          |> Enum.map(fn {token, index} ->
            type = Token.type_of(token["group"], token["name"])
            {min, max} = Bounds.for_token(token["name"], type)

            %{
              name: token["name"],
              group: token["group"],
              sub: token["sub"],
              type: type,
              use: token["use"],
              light: token["light"],
              dark: token["dark"],
              value: token["value"],
              min: min,
              max: max,
              safe?: token["locked"] == true,
              index: index
            }
          end)

  for %{type: type, name: name, min: min, max: max} <- @tokens,
      type in [:dimension, :number] and (is_nil(min) or is_nil(max)) do
    raise CompileError, description: "look token #{name} (#{type}) has no bounds"
  end

  @by_name Map.new(@tokens, &{&1.name, &1})

  @doc "The tokens.json version the seed was copied from."
  def source_version, do: @file_doc["version"]

  @doc "Every seed token, in the file's order."
  def tokens, do: @tokens

  @doc "The seed token named `name`, or nil."
  def get(name), do: Map.get(@by_name, name)

  @doc "The token names, in the file's order."
  def names, do: Enum.map(@tokens, & &1.name)

  @doc "A token's position in the file, for ordering; a name the seed lacks sorts last."
  def index(name) do
    case Map.fetch(@by_name, name) do
      {:ok, %{index: index}} -> index
      :error -> length(@tokens)
    end
  end

  @doc "Whether `name` is one of the seed-only safe tokens."
  def safe?(name), do: match?(%{safe?: true}, get(name))

  @doc "The seed-only safe tokens."
  def safe_tokens, do: Enum.filter(@tokens, & &1.safe?)
end
