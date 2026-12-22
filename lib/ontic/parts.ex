defmodule Ontic.Parts do
  @moduledoc """
  Validation and layout estimates for the parts an agent can show in a
  reply: a chart (`Ontic.Parts.Chart`) or an HTML widget
  (`Ontic.Parts.Html`). A widget's call may also ask for `screenshot`s at
  some `viewports` and `themes`, and a `draft` shows nothing in the thread.
  """

  alias Ontic.Parts.{Chart, Html}

  @viewports %{"desktop" => 768, "phone" => 390}

  def validate(input, opts \\ [])

  def validate(%{"kind" => "chart"} = input, opts) do
    case Map.keys(input) -- ["kind", "spec"] do
      [] -> Chart.validate(input["spec"], opts)
      [field | _] -> Chart.error("unknown_field", "/#{field}", "Remove this field.")
    end
  end

  def validate(%{"kind" => "html"} = input, opts) do
    with :ok <- fields(input),
         {:ok, draft?} <- flag(input, "draft"),
         {:ok, screenshot?} <- flag(input, "screenshot"),
         {:ok, viewports} <- choices(input, "viewports", Map.keys(@viewports)),
         {:ok, themes} <- choices(input, "themes", ["light", "dark"]),
         {:ok, part} <- Html.validate(input["spec"], opts) do
      {:ok,
       Map.put(part, :shots, shots(screenshot? or draft?, viewports, themes))
       |> Map.put(:draft?, draft?)}
    end
  end

  def validate(_input, _opts),
    do: Chart.error("unsupported_kind", "/kind", "Choose chart or html.")

  def height(%{kind: :chart} = part), do: Chart.height(part)
  def height(%{kind: :html} = part), do: Html.height(part)

  @doc "The capture width of a viewport: 768 for desktop, 390 for phone."
  def width(viewport), do: Map.get(@viewports, viewport, 768)

  defp fields(input) do
    case Enum.sort(Map.keys(input) -- ~w(kind spec screenshot draft viewports themes)) do
      [] -> :ok
      [field | _] -> Chart.error("unknown_field", "/#{field}", "Remove this field.")
    end
  end

  defp flag(input, key) do
    case Map.get(input, key, false) do
      value when is_boolean(value) -> {:ok, value}
      _ -> Chart.error("wrong_type", "/#{key}", "Give true or false.")
    end
  end

  defp choices(input, key, allowed) do
    case Map.get(input, key) do
      nil ->
        {:ok, nil}

      [_ | _] = list when length(list) <= 2 ->
        if Enum.all?(list, &(&1 in allowed)),
          do: {:ok, Enum.uniq(list)},
          else:
            Chart.error(
              "unsupported_value",
              "/#{key}",
              "Choose from #{Enum.join(allowed, " and ")}."
            )

      _ ->
        Chart.error("wrong_type", "/#{key}", "Give a list from #{Enum.join(allowed, " and ")}.")
    end
  end

  # Without a choice, two shots cover both axes: the desktop width in light
  # and the phone width in dark.
  defp shots(false, _viewports, _themes), do: []
  defp shots(true, nil, nil), do: [{"desktop", "light"}, {"phone", "dark"}]

  defp shots(true, viewports, themes) do
    for viewport <- viewports || ["desktop", "phone"],
        theme <- themes || ["light", "dark"],
        do: {viewport, theme}
  end
end
