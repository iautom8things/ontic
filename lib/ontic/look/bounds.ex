defmodule Ontic.Look.Bounds do
  @moduledoc """
  The minimum and maximum of every dimension and number token. A value outside
  them still commits; `Ontic.Look.set/4` returns a warning naming the token,
  the value and the bound it crossed, so a 2px body size or a 400px space step
  shows on the change card instead of breaking the layout unseen.

  Lengths compare in px (rem and em at 16px, ch at 8px, and
  `calc(var(--o-spacing) * N)` at N times the spacing token). Percentages
  compare with percentages and plain numbers with plain numbers; a value in
  another unit than its bounds is not compared.
  """

  @num ~r/\A(-?(?:\d+(?:\.\d*)?|\.\d+))(px|rem|em|ch|%)?\z/
  @calc ~r/\Acalc\(var\(--o-spacing\)\s*\*\s*(-?(?:\d+(?:\.\d*)?|\.\d+))\)\z/
  @px_per %{"px" => 1, "rem" => 16, "em" => 16, "ch" => 8}

  @type warning :: %{
          token: String.t(),
          value: String.t(),
          bound: :min | :max,
          limit: String.t(),
          message: String.t()
        }

  @doc "The `{min, max}` of a token, or `{nil, nil}` for a type without bounds."
  @spec for_token(String.t(), atom()) :: {String.t() | nil, String.t() | nil}
  def for_token(name, :dimension), do: dimension(name)
  def for_token(name, :number), do: number(name)
  def for_token(_name, _type), do: {nil, nil}

  defp dimension("fs-code"), do: {"0.6em", "1.6em"}
  defp dimension("fs-" <> _), do: {"9px", "48px"}
  defp dimension("lh-" <> _), do: {"10px", "64px"}
  defp dimension("tracking-" <> _), do: {"-0.1em", "0.1em"}
  defp dimension("spacing"), do: {"1px", "12px"}
  defp dimension("sp-" <> _), do: {"0px", "160px"}
  defp dimension("gap-" <> _), do: {"0px", "160px"}

  defp dimension(name)
       when name in ["control", "control-xs", "control-sm", "hit", "row", "row-lg"],
       do: {"16px", "96px"}

  defp dimension("av-" <> _), do: {"12px", "96px"}
  defp dimension("radius-round"), do: {"0%", "50%"}
  defp dimension("radius-" <> _), do: {"0px", "999px"}
  defp dimension("layout-" <> _), do: {"160px", "1600px"}
  defp dimension("measure"), do: {"20em", "60em"}

  defp number("mix-" <> _), do: {"0%", "100%"}
  defp number("weight-" <> _), do: {"100", "1000"}
  defp number("lh-" <> _), do: {"0.8", "3"}

  @doc """
  The warnings for `value` of a token with bounds `min` and `max`, given
  the spacing token's value for calc lengths.
  """
  @spec check(String.t(), String.t(), String.t() | nil, String.t() | nil, String.t()) :: [
          warning()
        ]
  def check(_name, _value, nil, nil, _spacing), do: []

  def check(name, value, min, max, spacing) do
    spacing_px = with {:px, px} <- measure(spacing, nil), do: px, else: (_ -> nil)
    measured = measure(value, spacing_px)

    [{:min, min, &Kernel.</2, "below its minimum"}, {:max, max, &Kernel.>/2, "above its maximum"}]
    |> Enum.flat_map(fn {bound, limit, crosses?, words} ->
      with {unit, n} <- measured,
           {limit_unit, l} <- measure(limit, spacing_px),
           true <- unit in [limit_unit, :zero] and crosses?.(n, l) do
        [
          %{
            token: name,
            value: value,
            bound: bound,
            limit: limit,
            message: "#{name} is #{value}, #{words} of #{limit}."
          }
        ]
      else
        _ -> []
      end
    end)
  end

  @doc false
  def measure("0", _spacing), do: {:zero, 0}

  def measure(value, spacing) when is_binary(value) do
    case {Regex.run(@num, value), spacing && Regex.run(@calc, value)} do
      {[_ | _] = match, _calc} -> unit(match)
      {nil, [_, n]} -> {:px, to_float(n) * spacing}
      _other -> :unknown
    end
  end

  def measure(_value, _spacing), do: :unknown

  defp unit([_, n]), do: {:number, to_float(n)}
  defp unit([_, n, "%"]), do: {:percent, to_float(n)}
  defp unit([_, n, u]), do: {:px, to_float(n) * Map.fetch!(@px_per, u)}

  defp to_float(n) do
    {f, ""} =
      n
      |> String.replace(~r/\A(-?)\./, "\\g{1}0.")
      |> String.replace(~r/\.\z/, ".0")
      |> Float.parse()

    f
  end
end
