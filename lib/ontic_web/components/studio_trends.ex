defmodule OnticWeb.StudioTrends do
  @moduledoc """
  An agent's results on one task over time (ontic.studio.trends): a line of pass rates, with
  the model and the version of the instructions under it, so a change stands where it happened.

  A test with too few runs shows hollow with its count, and no line goes through it.
  """
  use OnticWeb, :html

  alias Ontic.Evals.Count
  alias Ontic.Stamp
  alias OnticWeb.Studio

  # The first look of the counting rule.
  @enough elem(Count.looks(), 0)
  # As many as a phone has room for. The table has them all.
  @shown 5

  attr :id, :string, required: true
  attr :trend, :map, required: true, doc: "`t:OnticWeb.Studio.Trends.trend/0`"
  attr :base, :string, default: "/evals", doc: "the address its experiments stand under"

  def trend(assigns) do
    all = points(assigns.trend.points)
    shown = Enum.take(all, -@shown)
    width = 100 / length(shown)
    shown = for {point, i} <- Enum.with_index(shown), do: Map.put(point, :x, width * (i + 0.5))

    lines =
      shown
      |> Enum.filter(& &1.enough?)
      |> Enum.chunk_by(& &1.set)
      |> Enum.filter(&match?([_, _ | _], &1))

    assigns =
      assign(assigns,
        all: all,
        points: shown,
        columns: "grid-template-columns:repeat(#{length(shown)},minmax(0,1fr))",
        lines: lines,
        marks: marks(shown, width),
        moved?: Enum.any?(shown, &(&1.moved in [:up, :down])),
        earlier: length(all) - length(shown),
        ready: Enum.count(all, &(&1.enough? and &1.set == List.last(all).set))
      )

    ~H"""
    <section
      id={@id}
      aria-labelledby={"#{@id}-title"}
      class="grid min-w-0 content-start gap-4 rounded-obj border border-line bg-raised p-4"
    >
      <div>
        <h3 id={"#{@id}-title"} class="text-body font-semibold wrap-anywhere text-ink">
          {@trend.title}
        </h3>
        <p class="text-meta text-graphite">{@trend.about}</p>
      </div>
      <div class="flex gap-2">
        <div
          aria-hidden="true"
          class="flex h-48 w-9 shrink-0 flex-col justify-between text-right text-caption leading-flat text-graphite tabular-nums"
        >
          <span>100%</span><span>50%</span><span>0%</span>
        </div>
        <div class="grid min-w-0 flex-1 gap-2">
          <div class="relative h-48 border-y border-line">
            <i class="absolute inset-x-0 top-1/2 border-t border-line" aria-hidden="true"></i>
            <i
              :for={mark <- @marks}
              data-change={mark.what}
              class="absolute inset-y-0 border-l border-line-strong"
              style={"left:#{mark.x}%"}
              aria-hidden="true"
            >
            </i>
            <svg
              viewBox="0 0 100 100"
              preserveAspectRatio="none"
              aria-hidden="true"
              class="absolute inset-0 size-full overflow-visible"
            >
              <polyline
                :for={line <- @lines}
                points={Enum.map_join(line, " ", &"#{&1.x},#{100 - &1.rate}")}
                class="fill-none stroke-chart-series-1 stroke-2"
                stroke-linejoin="round"
                vector-effect="non-scaling-stroke"
              />
            </svg>
            <ol class="absolute inset-0 grid" style={@columns}>
              <li :for={point <- @points} class="relative rounded-sm hover:bg-hover">
                <.point point={point} left?={point.x < 50} base={@base} />
              </li>
            </ol>
          </div>
          <ol
            aria-hidden="true"
            class="grid text-center text-caption text-graphite tabular-nums"
            style={@columns}
          >
            <li :for={point <- @points} class="grid min-w-0 content-start justify-items-center">
              <b class="flex items-center text-meta font-semibold text-ink">
                {if point.enough?, do: "#{point.rate}%", else: of(point.count)}
                <.icon :if={point.moved == :up} name="hero-arrow-up-micro" class="size-3" />
                <.icon :if={point.moved == :down} name="hero-arrow-down-micro" class="size-3" />
              </b>
              <span>{if point.enough?, do: "#{elem(point.count, 1)} runs", else: "passed"}</span>
              <span>{point.day}</span>
            </li>
          </ol>
          <.lane name="Model" points={@points} by={& &1.model} />
          <.lane name="Instructions" points={@points} by={&"Version #{&1.version}"} />
          <.lane
            :if={Enum.any?(@marks, &(&1.what == "task"))}
            name="Task"
            points={@points}
            by={& &1.task}
          />
        </div>
      </div>
      <p :if={@lines == []} id={"#{@id}-few"} class="text-meta text-ink-2">
        {no_line(@ready)}
      </p>
      <p :if={@lines != []} class="text-meta text-graphite">
        The upright bars show where each rate likely lies.
        <span :if={@moved?}>An arrow marks a move beyond chance.</span>
        A move can also come from the program or its provider.
      </p>
      <details id={"#{@id}-table"} phx-mounted={JS.ignore_attributes("open")} class="text-meta">
        <summary class="cursor-pointer text-ink-2 hover:text-ink">
          Show as a table{if @earlier > 0, do: ", with #{@earlier} earlier"}
        </summary>
        <.numbers points={@all} base={@base} />
      </details>
    </section>
    """
  end

  attr :point, :map, required: true
  attr :base, :string, required: true

  attr :left?, :boolean,
    required: true,
    doc: "it stands in the left half, so its card opens right"

  # The whole column is the target, for a pointer, a finger and the keyboard.
  defp point(assigns) do
    ~H"""
    <.link
      navigate={"#{@base}/#{@point.id}"}
      aria-label={"#{@point.day}, #{said(@point)}, #{@point.model}, version #{@point.version}"}
      class="group absolute inset-0 rounded-sm"
    >
      <i
        :if={@point.enough?}
        class="absolute left-1/2 w-0.5 -translate-x-1/2 rounded-full bg-edge"
        style={"bottom:#{@point.low}%;height:#{@point.high - @point.low}%"}
      >
      </i>
      <i
        data-hollow={!@point.enough?}
        class={[
          "absolute left-1/2 size-2.5 -translate-x-1/2 translate-y-1/2 rounded-round ring-2 ring-raised",
          if(@point.enough?,
            do: "bg-chart-series-1",
            else: "border-2 border-chart-series-1 bg-raised"
          )
        ]}
        style={"bottom:#{@point.rate}%"}
      >
      </i>
      <span
        aria-hidden="true"
        class={[
          "pointer-events-none absolute top-2 hidden w-48 gap-0.5 rounded-lg border border-edge bg-raised p-3 text-left text-meta text-ink-2 layer-menu group-hover:grid group-focus-visible:grid",
          if(@left?, do: "left-full", else: "right-full")
        ]}
      >
        <b class="font-semibold text-ink">{said(@point)}</b>
        <span :if={@point.enough?}>Likely {@point.low}% to {@point.high}%</span>
        <span>{@point.model}</span>
        <span>Version {@point.version}</span>
        <span class="text-graphite">{Stamp.stamp(@point.at)}</span>
      </span>
    </.link>
    """
  end

  attr :name, :string, required: true
  attr :points, :list, required: true
  attr :by, :any, required: true, doc: "what a point says in this lane"

  # What stayed the same from point to point, as one bar with its name.
  defp lane(assigns) do
    ~H"""
    <div aria-hidden="true" class="text-caption">
      <p class="text-graphite">{@name}</p>
      <div class="flex">
        <span
          :for={same <- Enum.chunk_by(@points, @by)}
          class="min-w-0 basis-0 px-px"
          style={"flex-grow:#{length(same)}"}
        >
          <span class="block border-t-2 border-edge pt-0.5 text-center wrap-anywhere text-ink">
            {@by.(hd(same))}
          </span>
        </span>
      </div>
    </div>
    """
  end

  attr :points, :list, required: true
  attr :base, :string, required: true

  defp numbers(assigns) do
    # A task that never changed needs no column.
    tasks? = match?([_, _ | _], Enum.uniq_by(assigns.points, & &1.set))

    heads =
      ["Date", "Passed", "Likely", "Model", "Instructions"] ++ if(tasks?, do: ["Task"], else: [])

    assigns = assign(assigns, tasks?: tasks?, heads: heads)

    ~H"""
    <div class="overflow-x-auto">
      <table class="mt-2 w-full text-left tabular-nums">
        <thead class="text-graphite">
          <tr>
            <th
              :for={name <- @heads}
              scope="col"
              class="border-b border-line py-1.5 pr-3 font-semibold whitespace-nowrap"
            >
              {name}
            </th>
          </tr>
        </thead>
        <tbody>
          <tr :for={point <- Enum.reverse(@points)} class="border-b border-line align-top text-ink-2">
            <td class="py-1.5 pr-3 whitespace-nowrap">
              <.link navigate={"#{@base}/#{point.id}"} class="font-semibold text-ink underline">
                {point.day}
              </.link>
            </td>
            <td class="py-1.5 pr-3 whitespace-nowrap">{of(point.count)}</td>
            <td class="py-1.5 pr-3 whitespace-nowrap">{point.low}% to {point.high}%</td>
            <td class="py-1.5 pr-3 whitespace-nowrap">{point.model}</td>
            <td class="py-1.5 pr-3 whitespace-nowrap">Version {point.version}</td>
            <td :if={@tasks?} class="py-1.5 whitespace-nowrap">{point.task}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp points(points) do
    tasks = points |> Enum.map(& &1.set) |> Enum.uniq() |> Enum.with_index(1) |> Map.new()

    points =
      for %{count: {passed, all}} = point <- points do
        {low, high} = Studio.rate(point.count)

        Map.merge(point, %{
          day: point.at |> Stamp.local_date() |> Stamp.date(),
          enough?: all >= @enough,
          rate: round(100 * passed / all),
          low: low,
          high: high,
          task: "Wording #{tasks[point.set]}"
        })
      end

    moved = points |> Enum.filter(& &1.enough?) |> Studio.moves() |> Map.new(&{&1.id, &1.moved})
    Enum.map(points, &Map.put(&1, :moved, moved[&1.id]))
  end

  # Where the model, the instructions or the task changed, halfway between two points.
  defp marks(points, width) do
    for {[before, now], i} <- points |> Enum.chunk_every(2, 1, :discard) |> Enum.with_index(1),
        what = changed(before, now),
        do: %{x: width * i, what: what}
  end

  defp changed(%{task: task}, %{task: other}) when task != other, do: "task"
  defp changed(%{model: model}, %{model: other}) when model != other, do: "model"
  defp changed(%{version: n}, %{version: other}) when n != other, do: "instructions"
  defp changed(_before, _now), do: nil

  defp said(point) do
    moved = %{up: ", up beyond chance", down: ", down beyond chance"}
    "#{of(point.count)} passed#{moved[point.moved]}"
  end

  defp no_line(ready) do
    there = if ready == 1, do: "there is 1", else: "there are none"
    "No line yet. It takes two tests of the same task with #{@enough} runs or more, and #{there}."
  end

  defp of({passed, all}), do: "#{passed} of #{all}"
end
