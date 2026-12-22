defmodule Ontic.Look.Presets do
  @moduledoc """
  The one-click night looks (ontic.look.req.presets), read from
  priv/look/presets.json when this module compiles. Each preset sets the
  dark value of the same color tokens, so switching from one to another
  leaves nothing of the first behind, and none sets a day value: light
  stays the seed's. `ontic` holds the seed's own dark values.

  `Ontic.Look.apply_preset/3` writes a preset as one ordinary look
  version, so Undo, History, Restore and the live delivery work as they do
  for any change, and no page carries extra CSS for the presets it is not
  showing.
  """
  alias Ontic.Look.Seed

  @path Path.expand("../../../priv/look/presets.json", __DIR__)
  @external_resource @path

  @data @path |> File.read!() |> Jason.decode!()
  @day_accent get_in(@data, ["day", "accent"])
  @presets Enum.map(@data["presets"], fn preset ->
             accent = Map.fetch!(preset, "accent")

             %{
               key: preset["key"],
               name: preset["name"],
               accent: accent,
               dark: Map.merge(preset["dark"], accent)
             }
           end)

  @keys Enum.map(@presets, & &1.key)
  @tokens @presets |> hd() |> Map.fetch!(:dark) |> Map.keys() |> Enum.sort_by(&Seed.index/1)

  for %{key: key, dark: dark} <- @presets,
      Enum.sort(Map.keys(dark)) != Enum.sort(@tokens) do
    raise CompileError, description: "look preset #{key} sets a different set of tokens"
  end

  @type t :: %{
          key: String.t(),
          name: String.t(),
          accent: map(),
          dark: %{String.t() => String.t()}
        }

  @doc "Every preset, Ontic first."
  @spec all() :: [t()]
  def all, do: @presets

  @doc "The starting day look's accent colors."
  @spec day_accent() :: map()
  def day_accent, do: @day_accent

  @doc "The preset keys, in order."
  @spec keys() :: [String.t()]
  def keys, do: @keys

  @doc "The color tokens every preset sets, in seed order."
  @spec tokens() :: [String.t()]
  def tokens, do: @tokens

  @doc "The preset named `key`, or nil."
  @spec get(String.t()) :: t() | nil
  def get(key), do: Enum.find(@presets, &(&1.key == key))

  @doc """
  The preset whose dark values the look holds exactly, or nil when any of
  them differs (a custom look). `tokens` are token rows or seed tokens.
  """
  @spec active([map()]) :: String.t() | nil
  def active(tokens) do
    dark = for t <- tokens, t.name in @tokens, into: %{}, do: {t.name, t.dark}
    Enum.find_value(@presets, fn preset -> if preset.dark == dark, do: preset.key end)
  end

  @doc """
  The colors a picker draws for a preset: canvas, shelf, raised, ink,
  graphite, the accent (focus) and switch fill, and the turn, live and stuck signals.
  """
  @spec swatch(t()) :: %{atom() => String.t()}
  def swatch(%{dark: dark}) do
    %{
      canvas: dark["canvas"],
      shelf: dark["shelf"],
      raised: dark["raised"],
      edge: dark["edge"],
      ink: dark["ink"],
      graphite: dark["graphite"],
      accent: dark["focus"],
      switch: dark["switch-on"],
      knob: dark["knob"],
      turn: dark["turn-ink"],
      live: dark["live"],
      stuck: dark["stuck"]
    }
  end

  @doc "The changes `Ontic.Look.set/4` takes to apply `preset`."
  @spec changes(t()) :: [%{token: String.t(), dark: String.t()}]
  def changes(%{dark: dark}), do: for(name <- @tokens, do: %{token: name, dark: dark[name]})
end
