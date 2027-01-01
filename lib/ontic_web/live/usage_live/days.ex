defmodule OnticWeb.UsageLive.Days do
  @moduledoc """
  The chart over the tables of Spend (ontic.web.shell.req.usage_spend): the API price of each day,
  or of each month in a longer time, in parts by what the table below shows. The five dearest rows
  have a color of their own, in the table too, and the others together are Other.

  The browser has all numbers of the chart, so a look at one day asks nothing. The names under the
  chart then say that day's.
  """
  use OnticWeb, :html

  alias Ontic.Usage.{Breakdown, Spend}

  # In this order two neighbors differ for everyone, color-blind people too.
  @colors ~w(bg-chart-series-1 bg-chart-series-5 bg-chart-series-4 bg-chart-series-3
             bg-chart-series-2)
  @other "bg-edge"

  @doc "The color of each of the dearest keys of `sums`. What has none is drawn as `other/0`."
  @spec colors([Breakdown.sum()]) :: %{term() => String.t()}
  def colors(sums) do
    sums
    |> Enum.filter(&(&1.usd > 0))
    |> Enum.sort_by(&(-&1.usd))
    |> Enum.zip(@colors)
    |> Map.new(fn {sum, color} -> {sum.key, color} end)
  end

  @doc "The color of all that has none of its own."
  @spec other() :: String.t()
  def other, do: @other

  @doc """
  The days that a chart of `rows` shows for `period`, or its months, each the first day of it. None
  for a time of hours.
  """
  @spec slots(String.t(), {DateTime.t() | nil, DateTime.t() | nil}, [map()]) ::
          {:day | :month, [Date.t()]} | nil
  def slots(period, _range, _rows) when period in ["1h", "24h"], do: nil

  def slots("7d", {from, _to}, _rows),
    do: {:day, from |> DateTime.to_date() |> Date.range(Date.utc_today()) |> Enum.to_list()}

  def slots(period, {from, _to}, rows) when period in ["ytd", "all"] do
    last = Date.beginning_of_month(Date.utc_today())

    first =
      if from,
        do: DateTime.to_date(from),
        else: rows |> Enum.map(& &1.day) |> Enum.min(Date, fn -> last end)

    {:month,
     first
     |> Date.beginning_of_month()
     |> Stream.iterate(&Date.shift(&1, month: 1))
     |> Enum.take_while(&(not Date.after?(&1, last)))}
  end

  def slots(_month, {from, _to}, _rows) do
    first = DateTime.to_date(from)
    {:day, first |> Date.range(Date.end_of_month(first)) |> Enum.to_list()}
  end

  @doc "The first day of the slot that `day` is in."
  @spec start_of(Date.t(), :day | :month) :: Date.t()
  def start_of(day, :day), do: day
  def start_of(day, :month), do: Date.beginning_of_month(day)

  attr :rows, :list, required: true
  attr :field, :atom, required: true
  attr :slots, :any, required: true, doc: "what `slots/3` gave"
  attr :colors, :map, required: true, doc: "what `colors/1` gave"
  attr :names, :map, required: true, doc: "the name of each key with a color"

  def chart(assigns) do
    {unit, slots} = assigns.slots

    spent =
      for row <- assigns.rows, reduce: %{} do
        spent ->
          key = Map.fetch!(row, assigns.field)
          part = if is_map_key(assigns.colors, key), do: {:key, key}, else: :other
          Map.update(spent, {start_of(row.day, unit), part}, row.usd, &(&1 + row.usd))
      end

    sum = fn part -> slots |> Enum.map(&(spent[{&1, part}] || 0.0)) |> Enum.sum() end

    parts =
      for {key, color} <- Enum.sort_by(assigns.colors, fn {_k, c} -> index(c) end),
          do: %{part: {:key, key}, name: assigns.names[key], color: color}

    parts =
      (parts ++ [%{part: :other, name: "Other", color: @other}])
      |> Enum.map(&Map.put(&1, :usd, sum.(&1.part)))
      |> Enum.filter(&(&1.usd > 0))

    columns =
      for slot <- slots do
        usd = for %{part: part} <- parts, do: spent[{slot, part}] || 0.0
        %{slot: slot, usd: usd, total: Enum.sum(usd)}
      end

    top = columns |> Enum.map(& &1.total) |> Enum.max() |> ceiling()

    assigns =
      assign(assigns,
        unit: unit,
        parts: parts,
        columns: columns,
        top: top,
        said: Enum.map(columns, &said(&1, unit)),
        total: Enum.sum_by(parts, & &1.usd)
      )

    ~H"""
    <figure
      :if={@parts != []}
      id="spend-days"
      phx-hook=".SpendDays"
      data-days={Jason.encode!(@said)}
      class="grid min-w-0 grid-cols-1 gap-3 rounded-xl border border-line bg-raised p-4"
    >
      <figcaption class="flex flex-wrap items-baseline justify-between gap-x-4">
        <span class="text-body-sm font-semibold text-ink">
          API price per {if @unit == :day, do: "day", else: "month"}
        </span>
        <span class="text-meta text-graphite tabular-nums" aria-live="polite">
          <span data-when>In all</span>
          <span data-total class="font-semibold text-ink">{Spend.dollars(@total)}</span>
        </span>
      </figcaption>
      <div class="flex gap-2">
        <div
          aria-hidden="true"
          class="flex h-40 shrink-0 flex-col justify-between text-right text-caption leading-flat text-graphite tabular-nums"
        >
          <span>{tick(@top)}</span><span>{tick(@top / 2)}</span><span>$0</span>
        </div>
        <div class="grid min-w-0 flex-1 gap-1">
          <div
            id="spend-days-plot"
            data-plot
            tabindex="0"
            role="group"
            aria-label={"API price per #{@unit}. The arrow keys go from one to the next."}
            class="relative h-40 touch-pan-y border-y border-line"
          >
            <i class="absolute inset-x-0 top-1/2 border-t border-line" aria-hidden="true"></i>
            <ol class="absolute inset-0 flex" aria-hidden="true">
              <li
                :for={column <- @columns}
                data-column
                class="flex h-full min-w-0 flex-1 flex-col-reverse items-center gap-px rounded-sm px-px data-on:bg-hover"
              >
                <i
                  :for={{usd, color} <- drawn(column, @parts)}
                  class={["w-full max-w-8 shrink-0 last:rounded-t-sm", color]}
                  style={"height:#{share(usd, @top)}%"}
                >
                </i>
              </li>
            </ol>
          </div>
          <ol aria-hidden="true" class="flex h-4 text-caption text-graphite tabular-nums">
            <li
              :for={{column, n} <- Enum.with_index(@columns)}
              class="flex min-w-0 flex-1 justify-center"
            >
              <span :if={label?(n, length(@columns), @unit)} class="w-0 overflow-visible">
                <span class="inline-block -translate-x-1/2 whitespace-nowrap">
                  {short(column.slot, @unit)}
                </span>
              </span>
            </li>
          </ol>
        </div>
      </div>
      <ul class="flex flex-wrap gap-x-4 gap-y-1.5 text-meta">
        <li :for={part <- @parts} class="flex min-w-0 max-w-full items-center gap-1.5">
          <i class={["size-2.5 shrink-0 rounded-2xs", part.color]} aria-hidden="true"></i>
          <span class="min-w-0 truncate text-ink-2">{part.name}</span>
          <span data-part class="shrink-0 font-semibold text-ink tabular-nums">
            {Spend.dollars(part.usd)}
          </span>
        </li>
      </ul>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".SpendDays">
        // Says what one column holds while somebody points at it, taps it or goes there with the
        // arrow keys. The server sent all numbers with the chart.
        export default {
          mounted() {
            this.at = null
            this.keep()
            this.plot = this.el.querySelector("[data-plot]")
            this.plot.addEventListener("pointermove", e => this.show(this.under(e)))
            this.plot.addEventListener("click", e => this.show(this.under(e)))
            this.plot.addEventListener("pointerleave", e => { if (e.pointerType === "mouse") this.show(null) })
            this.plot.addEventListener("blur", () => this.show(null))
            this.plot.addEventListener("keydown", e => {
              const step = {ArrowLeft: -1, ArrowRight: 1}[e.key]
              if (!step) return
              e.preventDefault()
              const last = this.days.length - 1
              this.show(this.at == null ? (step > 0 ? 0 : last) : Math.min(last, Math.max(0, this.at + step)))
            })
          },
          updated() {
            this.at = null
            this.keep()
          },
          keep() {
            this.days = JSON.parse(this.el.dataset.days)
            this.texts = [...this.el.querySelectorAll("[data-when], [data-total], [data-part]")]
            this.all = this.texts.map(el => el.textContent)
          },
          under(e) {
            const box = this.plot.getBoundingClientRect()
            const n = Math.floor((e.clientX - box.left) / box.width * this.days.length)
            return Math.min(this.days.length - 1, Math.max(0, n))
          },
          show(at) {
            if (at === this.at) return
            this.at = at
            const words = at == null ? this.all : this.days[at]
            this.texts.forEach((el, n) => { el.textContent = words[n] })
            this.el.querySelectorAll("[data-column]").forEach((el, n) => el.toggleAttribute("data-on", n === at))
          }
        }
      </script>
    </figure>
    """
  end

  defp index(color), do: Enum.find_index(@colors, &(&1 == color))

  # What the browser says of a column: when it was, its sum and each part.
  defp said(%{slot: slot, usd: usd, total: total}, unit) do
    format = if unit == :day, do: "%a, %b %-d", else: "%B %Y"

    [
      Calendar.strftime(slot, format),
      Spend.dollars(total) | Enum.map(usd, &if(&1 > 0, do: Spend.dollars(&1), else: "–"))
    ]
  end

  # The next 1, 2 or 5 with zeros over `most`, for an axis with even numbers.
  defp ceiling(most) do
    unit = 10 ** floor(:math.log10(max(most, 0.01)))
    Enum.find([1, 2, 5, 10], 10, &(&1 * unit >= most)) * unit
  end

  defp tick(usd) when usd >= 1 and usd < 10 and trunc(usd) == usd, do: "$#{trunc(usd)}"
  defp tick(usd), do: Spend.dollars(usd)

  defp drawn(%{usd: usd}, parts),
    do: for({usd, %{color: color}} <- Enum.zip(usd, parts), usd > 0, do: {usd, color})

  defp share(usd, top), do: Float.round(usd * 100 / top, 2)

  # Each week of a month, and each month until they stand too close.
  defp label?(n, _count, :day), do: rem(n, 7) == 0
  defp label?(n, count, :month), do: rem(n, div(count, 12) + 1) == 0

  defp short(day, :day), do: Calendar.strftime(day, "%b %-d")
  defp short(day, :month), do: Calendar.strftime(day, "%b")
end
