defmodule Ontic.Parts.Chart do
  @moduledoc "The bar and line chart subset accepted by thread.show_part."

  alias Ontic.Parts.Source

  @max_bytes 64_000
  @max_series 4
  @bar_rows 12
  @line_points 200
  @table_rows 20

  def schema do
    axis = fn types ->
      object(
        %{
          "field" => %{"type" => "string"},
          "type" => %{"type" => "string", "enum" => types}
        },
        ["field", "type"]
      )
    end

    object(
      %{
        "mark" => %{"type" => "string", "enum" => ["bar", "line"]},
        "title" => %{"type" => "string"},
        "data" =>
          object(
            %{
              "values" => %{
                "type" => "array",
                "items" => %{"type" => "object"}
              },
              "path" => %{
                "type" => "string",
                "description" =>
                  "A JSON file containing an array of rows. Give either path or values."
              }
            },
            []
          ),
        "encoding" =>
          object(
            %{
              "x" => axis.(["nominal", "ordinal"]),
              "y" => axis.(["quantitative"]),
              "color" => object(%{"field" => %{"type" => "string"}}, ["field"])
            },
            ["x", "y"]
          )
      },
      ["mark", "title", "data", "encoding"]
    )
  end

  defp object(properties, required) do
    %{
      "type" => "object",
      "properties" => properties,
      "required" => required,
      "additionalProperties" => false
    }
  end

  def validate(spec, opts \\ []) do
    with :ok <- fields(spec, ~w(mark title data encoding), "/spec"),
         :ok <- size(spec, "/spec"),
         {:ok, mark} <- one_of(spec["mark"], ~w(bar line), "/spec/mark"),
         {:ok, title} <- string(spec["title"], "/spec/title"),
         {:ok, encoding} <- encoding(spec["encoding"]),
         {:ok, values, source} <- data(spec["data"], opts) do
      with {:ok, rows} <- rows(values),
           {:ok, points} <- points(rows, encoding),
           {:ok, series} <- series(points) do
        {:ok,
         %{
           kind: :chart,
           mark: mark,
           title: title,
           encoding: encoding,
           points: points,
           series: series,
           source: source
         }}
      else
        {:error, error} ->
          if source && opts[:sha256] && source.sha256 != opts[:sha256],
            do: {:error, Map.put(error, :changed?, true)},
            else: {:error, error}
      end
    end
  end

  defp encoding(value) do
    with :ok <- fields(value, ~w(x y color), "/spec/encoding"),
         {:ok, x} <- axis(value["x"], "x", ~w(nominal ordinal)),
         {:ok, y} <- axis(value["y"], "y", ~w(quantitative)),
         {:ok, color} <- color(Map.fetch(value, "color")) do
      {:ok, %{x: x, y: y, color: color}}
    end
  end

  defp axis(axis, name, types) do
    path = "/spec/encoding/#{name}"

    with :ok <- fields(axis, ~w(field type), path),
         {:ok, _type} <- one_of(axis["type"], types, path <> "/type") do
      string(axis["field"], path <> "/field")
    end
  end

  defp color(:error), do: {:ok, nil}

  defp color({:ok, color}) do
    path = "/spec/encoding/color"
    with :ok <- fields(color, ["field"], path), do: string(color["field"], path <> "/field")
  end

  defp data(data, opts) do
    with :ok <- fields(data, ~w(values path), "/spec/data") do
      case data do
        %{"values" => rows} when map_size(data) == 1 -> {:ok, rows, nil}
        %{"path" => path} when map_size(data) == 1 -> file(path, opts)
        _ -> error("invalid_data", "/spec/data", "Give either values or a path.")
      end
    end
  end

  defp file(given, opts) do
    with {:ok, bytes, source} <-
           Source.read(given, opts,
             exts: [".json"],
             kind: "a .json file",
             max: @max_bytes,
             field: "/spec/data/path",
             too_large: "Keep the chart within 64 KB."
           ),
         do: {:ok, {:json, bytes}, source}
  end

  defp rows({:json, bytes}) do
    case Jason.decode(bytes) do
      {:ok, rows} -> {:ok, rows}
      {:error, _} -> error("invalid_json", "/spec/data/path", "Give a JSON array of rows.")
    end
  end

  defp rows(values), do: {:ok, values}

  defp points(rows, encoding) when is_list(rows) and rows != [] do
    rows
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {row, index}, {:ok, points} ->
      case point(row, encoding, index) do
        {:ok, point} -> {:cont, {:ok, [point | points]}}
        failure -> {:halt, failure}
      end
    end)
    |> case do
      {:ok, points} -> {:ok, Enum.reverse(points)}
      failure -> failure
    end
  end

  defp points(_rows, _encoding),
    do: error("invalid_rows", "/spec/data", "Give a nonempty array of rows.")

  defp point(row, %{x: x, y: y, color: color}, index) when is_map(row) do
    with {:ok, label} <- row[x] |> category() |> named(index, x),
         {:ok, value} <- row[y] |> number() |> named(index, y),
         {:ok, series} <- row |> series_name(color) |> named(index, color) do
      {:ok, %{x: label, y: value, series: series}}
    end
  end

  defp point(_row, _encoding, index),
    do: error("wrong_type", "/spec/data/#{index}", "Give a row with named fields.")

  # A chart can have thousands of rows, so only a failure gets its field's path.
  defp named({:error, error}, index, field),
    do: {:error, %{error | path: pointer("/spec/data/#{index}", field)}}

  defp named(ok, _index, _field), do: ok

  defp series_name(_row, nil), do: {:ok, nil}
  defp series_name(row, field), do: category(row[field])

  defp category(value) when is_number(value) or is_boolean(value), do: {:ok, value}
  defp category(value), do: string(value, nil)

  defp number(value) when is_number(value) do
    _ = value / 1
    {:ok, value}
  rescue
    ArithmeticError -> error("wrong_type", nil, "Give a number within range.")
  end

  defp number(_value), do: error("wrong_type", nil, "Give a number.")

  defp series(points) do
    names = Enum.uniq_by(points, & &1.series) |> Enum.map(& &1.series)

    if length(names) <= @max_series,
      do: {:ok, names},
      else: error("too_many_series", "/spec/encoding/color", "Use at most four series.")
  end

  defp fields(value, allowed, path) when is_map(value) do
    case Enum.sort(Map.keys(value) -- allowed) do
      [] -> :ok
      [field | _] -> error("unknown_field", pointer(path, field), "Remove this field.")
    end
  end

  defp fields(_value, _allowed, path), do: error("wrong_type", path, "Give an object.")

  defp pointer(path, field),
    do:
      path <> "/" <> (to_string(field) |> String.replace("~", "~0") |> String.replace("/", "~1"))

  defp one_of(value, allowed, path) do
    if value in allowed,
      do: {:ok, value},
      else: error("unsupported_value", path, "Choose #{Enum.join(allowed, " or ")}.")
  end

  defp string(value, path) when is_binary(value) do
    if String.valid?(value) and String.trim(value) != "",
      do: {:ok, value},
      else: error("wrong_type", path, "Give a nonempty string.")
  end

  defp string(_value, path), do: error("wrong_type", path, "Give a nonempty string.")

  defp size(value, path) do
    case Jason.encode_to_iodata(value) do
      {:ok, bytes} -> byte_limit(IO.iodata_length(bytes), path)
      {:error, _} -> error("wrong_type", path, "Give a JSON object.")
    end
  end

  defp byte_limit(bytes, _path) when bytes <= @max_bytes, do: :ok
  defp byte_limit(_bytes, path), do: error("too_large", path, "Keep the chart within 64 KB.")

  def error(code, path, message), do: {:error, %{code: code, path: path, message: message}}

  def table_rows(chart, all? \\ false),
    do: if(all?, do: chart.points, else: Enum.take(chart.points, @table_rows))

  def bars(chart, all? \\ false) do
    scale = scale(chart.points)
    {low, high} = bounds(chart.points, scale, true)
    series = indices(chart.series)
    origin = percent(0, low, high)

    points = if all?, do: chart.points, else: Enum.take(chart.points, @bar_rows)

    for point <- points do
      end_at = percent(point.y / scale, low, high)

      Map.merge(point, %{
        index: Map.fetch!(series, point.series),
        start: min(origin, end_at),
        width: abs(end_at - origin)
      })
    end
  end

  def lines(chart) do
    scale = scale(chart.points)
    {low, high} = bounds(chart.points, scale, false)
    xs = Enum.uniq_by(chart.points, & &1.x) |> Enum.map(& &1.x)
    slots = indices(xs)
    last = max(length(xs) - 1, 1)
    grouped = Enum.group_by(chart.points, & &1.series)

    lines =
      for {series, index} <- Enum.with_index(chart.series) do
        points = grouped |> Map.fetch!(series) |> Enum.sort_by(&Map.fetch!(slots, &1.x)) |> thin()

        coordinates =
          Enum.map(points, fn point ->
            x = round(Map.fetch!(slots, point.x) * 600 / last)
            y = 190 - round(percent(point.y / scale, low, high) * 1.9)
            {x, y}
          end)

        %{
          index: index,
          name: if(is_nil(series), do: chart.encoding.y, else: series),
          coordinates: coordinates,
          path: Enum.map_join(coordinates, " ", fn {x, y} -> "#{x},#{y}" end)
        }
      end

    {min_y, max_y} = chart.points |> Enum.map(& &1.y) |> Enum.min_max()
    %{series: lines, first: hd(xs), last: List.last(xs), min: min_y, max: max_y}
  end

  defp thin(points) when length(points) <= @line_points, do: points

  defp thin(points) do
    last = length(points) - 1
    points = List.to_tuple(points)
    for i <- 0..(@line_points - 1), do: elem(points, div(i * last, @line_points - 1))
  end

  defp indices(list), do: list |> Enum.with_index() |> Map.new()
  defp scale(points), do: Enum.reduce(points, 1, &max(abs(&1.y), &2))

  defp bounds(points, scale, zero?) do
    {low, high} = points |> Enum.map(&(&1.y / scale)) |> Enum.min_max()
    if zero?, do: {min(low, 0), max(high, 0)}, else: {low, high}
  end

  defp percent(_n, same, same), do: 50
  defp percent(n, low, high), do: round((n - low) / (high - low) * 100)
end
