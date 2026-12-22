defmodule Ontic.Look.Day do
  @moduledoc "Day palettes and independent text and paper choices. Night values stay untouched."
  alias Ontic.Look.{Pairs, Seed}

  @groups %{
    "paper" => ~w(canvas shelf raised tray well),
    "text" => ~w(ink ink-2 graphite icon edge switch-edge focus)
  }
  @starting Map.new(List.flatten(Map.values(@groups)), &{&1, Seed.get(&1).light})
  @path Path.expand("../../../priv/look/presets.json", __DIR__)
  @external_resource @path
  @day File.read!(@path) |> Jason.decode!() |> Map.fetch!("day")
  @palettes [
    {"ontic", "Ontic", @starting},
    {"paper", "Paper", Map.merge(@starting, @day["paper"])},
    {"contrast", "High Contrast", Map.merge(@starting, @day["contrast"])}
  ]

  def options(tokens) do
    values = Pairs.values(tokens)

    for {group, names} <- [{"day", Map.keys(@starting)} | Enum.sort(@groups)] do
      {group,
       for {key, label, palette} <- @palettes do
         %{key: key, label: label, active: active?(values, names, palette)}
       end}
    end
  end

  defp active?(values, names, palette), do: Enum.all?(names, &(values[&1].light == palette[&1]))

  def apply_choice(tokens, group, key, version) do
    with names when is_list(names) <- Map.get(Map.put(@groups, "day", Map.keys(@starting)), group),
         {_, label, palette} <- List.keyfind(@palettes, key, 0),
         current = Pairs.values(tokens),
         false <- active?(current, names, palette) do
      values =
        Enum.reduce(names, current, fn name, acc ->
          put_in(acc, [name, :light], palette[name])
        end)

      if Enum.any?(Pairs.check(values, names), &(&1.theme == "day")) do
        {:error, :contrast}
      else
        changes = for name <- names, do: %{token: name, light: palette[name]}

        Ontic.Look.set(
          :owner,
          changes,
          %{via: "look", what: "Changed #{group} colors to #{label}"},
          version
        )
      end
    else
      _ -> {:error, :no_change}
    end
  end
end
