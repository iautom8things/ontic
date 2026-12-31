defmodule OnticWeb.Skyline do
  @moduledoc """
  Who does a lot of work, as a small picture on the second line of a thread row
  (ontic.web.shell.req.skyline): eight bars of three hours each for what was finished below the
  row in the last 24 hours, now at the right. The heights say when, the color how much.

  In the sidebar and on /threads all rows share one scale, the busiest three hours among them.
  `hold/3` keeps it for ten minutes, so one row's work never moves the bars of the others. A row
  with no scale, as on a project's page, is drawn on its own.
  """
  use OnticWeb, :html

  @height 13
  @bar 4
  @step @bar + 1
  @width 8 * @step - 1
  @least 3
  @oldest 0.68
  @hold_minutes 10

  @typedoc "The busiest three hours of a list, kept until then."
  @type scale :: %{peak: pos_integer(), until: DateTime.t()}

  @doc "The scale for rows whose work is `done`: the `held` one while its time runs."
  @spec hold(scale() | nil, [map() | nil], DateTime.t()) :: scale() | nil
  def hold(held, done, now \\ DateTime.utc_now()) do
    if held && DateTime.before?(now, held.until) do
      held
    else
      case peak(done) do
        0 -> nil
        peak -> %{peak: peak, until: DateTime.add(now, @hold_minutes, :minute)}
      end
    end
  end

  @doc "The most that was finished in one part of any of `done`, 0 for nothing."
  @spec peak([map() | nil]) :: non_neg_integer()
  def peak(done) do
    for(%{parts: [_ | _] = parts} <- done, do: Enum.max(parts)) |> Enum.max(fn -> 0 end)
  end

  @doc "`row` with the scale its bars are drawn on."
  @spec put_peak(map(), scale() | nil) :: map()
  def put_peak(row, %{peak: peak}), do: Map.put(row, :peak, peak)
  def put_peak(row, nil), do: row

  @doc "Whether a row has something to draw. Its link says so as `data-sky`, which lays it out."
  @spec any?(map()) :: boolean()
  def any?(row), do: match?(%{done: %{day: day}} when day > 0, row)

  attr :row, :map, required: true
  attr :class, :string, default: "text-meta", doc: "the size of the line's words"
  slot :inner_block, required: true, doc: "the row's second line"

  @doc "A row's second line with the picture at its right end, or the line alone."
  def beside(assigns) do
    ~H"""
    <span :if={any?(@row)} class={["o-sky-line", @class]}>
      <span class="flex min-w-0 flex-1 flex-col">{render_slot(@inner_block)}</span>
      <.skyline row={@row} />
    </span>
    {if !any?(@row), do: render_slot(@inner_block)}
    """
  end

  attr :row, :map, required: true

  # An older Ontic sends no parts, so its rows draw one flat bar in the color of the level.
  defp skyline(%{row: %{done: %{day: day} = done} = row} = assigns) do
    {level, word} = level(day)
    parts = done[:parts]

    assigns =
      assign(assigns,
        level: level,
        words: "#{day} finished in the last 24 hours. #{word}.",
        bars: if(parts, do: bars(parts, row[:peak] || Enum.max(parts))),
        size: %{width: @width, height: @height, bar: @bar, least: @least}
      )

    ~H"""
    <span
      class="o-skyline"
      role="img"
      aria-label={@words}
      data-tip={@words}
      data-skyline={@level}
    >
      <svg
        width={@size.width}
        height={@size.height}
        viewBox={"0 0 #{@size.width} #{@size.height}"}
        fill="currentColor"
        shape-rendering="crispEdges"
        aria-hidden="true"
      >
        <rect
          :if={@bars}
          y={@size.height - 1}
          width={@size.width}
          height="1"
          opacity="0.35"
        />
        <rect
          :for={bar <- @bars || []}
          x={bar.x}
          y={@size.height - bar.height}
          width={@size.bar}
          height={bar.height}
          opacity={bar.opacity}
        />
        <rect
          :if={!@bars}
          y={@size.height - @size.least}
          width={@size.width}
          height={@size.least}
        />
      </svg>
    </span>
    """
  end

  defp bars(parts, peak) do
    for {n, nth} <- Enum.with_index(parts), n > 0 do
      %{
        x: nth * @step,
        height: max(@least, round(:math.sqrt(min(n, peak) / peak) * @height)),
        opacity: Float.round(@oldest + (1 - @oldest) * nth / 7, 2)
      }
    end
  end

  defp level(n) when n >= 40, do: {4, "Very busy"}
  defp level(n) when n >= 15, do: {3, "Busy"}
  defp level(n) when n >= 6, do: {2, "Steady"}
  defp level(_n), do: {1, "A little"}
end
