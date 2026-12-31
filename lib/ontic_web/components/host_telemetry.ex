defmodule OnticWeb.Components.HostTelemetry do
  @moduledoc """
  How full a machine is and who works on it, drawn the same in a machine's sheet and on
  /instances (ontic.web.shell.req.host_telemetry). `OnticWeb.HostMeters` keeps it current.

  CPU, memory, swap and disk are quiet at rest, ink when raised and stuck-ink only when work
  waits (`Ontic.Ops.HostTelemetry.tone/3`), never orange. The figures stand beside each bar.
  """
  use OnticWeb, :html

  alias Ontic.Fleet.Remote
  alias Ontic.Harness.Models
  alias Ontic.Ops.HostTelemetry

  @named 5
  @gib 2 ** 30
  @gb 1_000_000_000

  attr :id, :string, required: true
  attr :machine, :string, required: true
  attr :here?, :boolean, required: true, doc: "whether it is the machine this page comes from"
  attr :reading, :map, required: true, doc: "Ontic.Ops.HostTelemetry's"
  attr :load, :map, default: nil, doc: "Ontic.Ops.HostLoad's, for what the CPU's pressure means"
  attr :away?, :boolean, default: false, doc: "its last figures, so none of them alarms"

  def telemetry(assigns) do
    working = assigns.reading.working || []
    {named, rest} = Enum.split(working, @named)

    assigns =
      assign(assigns,
        parts: parts(assigns.reading, assigns.load, assigns.away?),
        named: named,
        more: length(rest) + assigns.reading.more,
        count: length(working) + assigns.reading.more
      )

    ~H"""
    <div class="grid gap-2.5" data-meters>
      <div :for={part <- @parts} class="grid gap-1" data-part={part.key}>
        <div class="flex items-center gap-3 text-meta">
          <span class="w-16 shrink-0 text-ink-2">{part.label}</span>
          <.meter
            :if={part.share}
            id={"#{@id}-#{part.key}"}
            label={"#{part.label} used on #{@machine}"}
            value={part.share * 100}
            tone={part.tone}
            class="min-w-0 flex-1"
          />
          <span
            :if={part.share == nil}
            aria-hidden="true"
            class="h-1.5 min-w-0 flex-1 rounded-full bg-well"
          >
          </span>
          <span class={[
            "min-w-28 shrink-0 text-end tabular-nums",
            if(@away?, do: "text-graphite", else: figure_tone(part.tone))
          ]}>
            {part.figure}
          </span>
        </div>
        <div
          :if={part.left || part.right}
          class={[
            "flex flex-wrap justify-between gap-x-3 text-caption tabular-nums",
            if(part.tone == :stuck, do: "text-stuck-ink", else: "text-graphite")
          ]}
        >
          <span>{part.left}</span>
          <span>{part.right}</span>
        </div>
      </div>
    </div>
    <details
      :if={@count > 0}
      id={@id <> "-working"}
      open
      phx-mounted={JS.ignore_attributes("open")}
      class="group/working min-w-0"
    >
      <summary class="flex min-h-(--o-hit) cursor-pointer list-none items-center justify-between gap-2 text-meta font-semibold text-ink-2 desk:min-h-(--o-control-sm) [&::-webkit-details-marker]:hidden">
        <span class="min-w-0 wrap-anywhere">
          Working on <span class="font-mono">{@machine}</span>
          <span class="tabular-nums">({@count})</span>
        </span>
        <.icon
          name="hero-chevron-down-mini"
          class="size-4 shrink-0 -rotate-90 text-icon transition-transform duration-(--o-dur-quick) group-open/working:rotate-0"
        />
      </summary>
      <ul class="grid">
        <li :for={agent <- @named}>
          <.link
            :if={agent.slug}
            navigate={open_path(@here?, @machine, agent.slug)}
            class="-mx-2 flex min-h-(--o-hit) items-center rounded-md px-2 py-1 hover:bg-hover"
          >
            <.agent agent={agent} />
          </.link>
          <div :if={agent.slug == nil} class="flex min-h-(--o-hit) items-center py-1">
            <.agent agent={agent} />
          </div>
        </li>
      </ul>
      <p :if={@more > 0} class="text-caption text-graphite tabular-nums">{@more} more</p>
    </details>
    """
  end

  attr :id, :string, required: true
  attr :machine, :string, required: true
  attr :reading, :map, required: true
  attr :load, :map, default: nil
  attr :away?, :boolean, default: false
  attr :compact?, :boolean, required: true
  attr :target, :any, required: true

  @doc """
  The head of a thread's Machine section: the machine, how it is in a word, and Compact, which
  folds the meters into one line of figures. Nobody knows how a machine out of reach is, so its
  word is left out.
  """
  def section_head(assigns) do
    tone = HostTelemetry.pressure(assigns.reading, assigns.load[:band] || :unknown)
    parts = parts(assigns.reading, assigns.load, assigns.away?)
    assigns = assign(assigns, tone: tone, parts: parts)

    ~H"""
    <div class="flex min-h-(--o-hit) min-w-0 items-center gap-2 desk:min-h-(--o-row)">
      <%!-- In a narrow workbench the word goes under the name, so neither is cut. --%>
      <div class="flex min-w-0 flex-1 flex-wrap items-center gap-x-2">
        <h3 class="shrink-0 text-meta font-semibold text-ink-2">Machine</h3>
        <.instance_tag name={@machine} variant={:pill} />
        <span
          :if={!@away?}
          class={["shrink-0 text-meta", state_tone(@tone)]}
          data-pressure={@tone}
        >
          {state_word(@tone)}
        </span>
      </div>
      <.button
        id={@id <> "-compact"}
        type="button"
        intent={:tertiary}
        size="xs"
        phx-click="compact"
        phx-value-on={to_string(!@compact?)}
        phx-target={@target}
        class="-mr-2 shrink-0"
      >
        {if @compact?, do: "Expand", else: "Compact"}
      </.button>
    </div>
    <p
      :if={@compact?}
      id={@id <> "-line"}
      class={[
        "flex flex-wrap gap-x-3 gap-y-1 pb-2 text-meta tabular-nums",
        if(@away?, do: "text-graphite", else: "text-ink-2")
      ]}
    >
      <span :for={part <- @parts} class={part.tone == :stuck && "font-semibold text-stuck-ink"}>
        {part.label} {part.figure}
      </span>
    </p>
    """
  end

  defp state_word(:quiet), do: "Calm"
  defp state_word(:ink), do: "Busy"
  defp state_word(:stuck), do: "High pressure"

  defp state_tone(:quiet), do: "text-graphite"
  defp state_tone(:ink), do: "text-ink"
  defp state_tone(:stuck), do: "font-semibold text-stuck-ink"

  attr :agent, :map, required: true

  defp agent(assigns) do
    ~H"""
    <span class="flex min-w-0 flex-1 items-center gap-3">
      <span class="grid min-w-0 flex-1">
        <span class="truncate text-meta font-semibold text-ink" title={@agent.name}>
          {@agent.name}
        </span>
        <span class="flex min-w-0 items-center gap-1.5 text-caption text-graphite">
          <.harness_mark harness={@agent.harness} class="size-3 shrink-0" />
          <span class="shrink-0">
            {if @agent.model, do: Models.short(@agent.model), else: Models.name(@agent.harness)}
          </span>
          <span :if={@agent.doing} aria-hidden="true">·</span>
          <span
            :if={@agent.doing}
            class={["min-w-0 truncate", @agent.command? && "font-mono"]}
            title={@agent.doing}
          >
            {@agent.doing}
          </span>
        </span>
      </span>
      <span class="grid shrink-0 text-end text-caption text-graphite tabular-nums">
        <span class="text-ink-2">{percent(@agent.cpu)}<span class="sr-only"> of the CPU</span></span>
        <span>{memory(@agent.rss)}</span>
      </span>
    </span>
    """
  end

  defp open_path(true, _machine, slug), do: "/chat/" <> URI.encode(slug)
  defp open_path(false, machine, slug), do: Remote.thread_path(machine, slug)

  defp figure_tone(:stuck), do: "font-semibold text-stuck-ink"
  defp figure_tone(:ink), do: "font-semibold text-ink"
  defp figure_tone(:quiet), do: "text-ink"

  ## The rows

  defp parts(reading, load, away?) do
    tone = if away?, do: fn _key -> :quiet end, else: &tone(reading, load, &1)

    for part <- [
          cpu(reading, load, tone.(:cpu)),
          memory_part(reading, tone.(:memory)),
          swap(reading, tone.(:swap)),
          disk(reading, tone.(:disk))
        ],
        part,
        do: Map.merge(%{left: nil, right: nil}, part)
  end

  defp tone(reading, load, :cpu),
    do: HostTelemetry.tone(reading, :cpu, load[:band] || :unknown)

  defp tone(reading, _load, key), do: HostTelemetry.tone(reading, key)

  defp cpu(reading, load, tone) do
    %{
      key: :cpu,
      label: "CPU",
      share: reading.cpu,
      tone: tone,
      figure: percent(reading.cpu),
      left: words([reading.cores && cores(reading.cores), times(load)]),
      right: if(tone == :stuck, do: "Work waits for the CPU", else: kinds(reading))
    }
  end

  defp memory_part(%{memory_total: total, memory_free: free} = reading, tone) do
    used = total && free && total - free

    %{
      key: :memory,
      label: "Memory",
      share: used && used / total,
      tone: tone,
      figure: of(used, total, @gib),
      left:
        if(tone == :stuck,
          do: "Work waits for memory",
          else:
            words([
              named(reading.memory_app, "apps"),
              named(reading.memory_wired, "wired"),
              named(reading.memory_compressed, "compressed"),
              named(reading.memory_cached, "cached")
            ])
        ),
      right: free && "#{size(free, @gib)} GB free"
    }
  end

  # A machine without swap has no row for it.
  defp swap(%{swap_total: total, swap_used: used}, tone)
       when is_integer(total) and total > 0 and is_integer(used) do
    %{
      key: :swap,
      label: "Swap",
      share: used / total,
      tone: tone,
      figure: of(used, total, @gib)
    }
  end

  defp swap(_none, _tone), do: nil

  defp disk(%{disk_total: total, disk_free: free}, tone) do
    used = total && free && total - free

    %{
      key: :disk,
      label: "Disk",
      share: used && used / total,
      tone: tone,
      figure: of(used && round(used / @gb), total && round(total / @gb), 1),
      left: if(tone == :stuck, do: "Almost full"),
      right: if(tone != :quiet, do: "#{size(free, @gb)} GB free")
    }
  end

  defp cores(1), do: "1 core"
  defp cores(n), do: "#{n} cores"

  defp kinds(%{fast_cores: fast, slow_cores: slow})
       when is_integer(fast) and is_integer(slow) and slow > 0,
       do: "#{fast} fast · #{slow} slow"

  defp kinds(_alike), do: nil

  # Cut, not rounded, as the gauge has it.
  defp times(%{ratio: ratio}) when is_number(ratio) do
    cut = trunc(Float.round(ratio * 100, 6)) / 100
    :erlang.float_to_binary(cut, decimals: 2) <> "× load"
  end

  defp times(_unknown), do: nil

  defp named(nil, _word), do: nil
  defp named(bytes, word), do: "#{size(bytes, @gib)} #{word}"

  defp words(parts) do
    case Enum.filter(parts, & &1) do
      [] -> nil
      parts -> Enum.join(parts, " · ")
    end
  end

  defp of(nil, _total, _unit), do: "–"
  defp of(used, total, unit), do: "#{size(used, unit)} / #{size(total, unit)} GB"

  defp percent(nil), do: "–"
  defp percent(share), do: "#{round(share * 100)}%"

  defp memory(bytes) when bytes >= @gib, do: "#{size(bytes, @gib)} GB"
  defp memory(bytes), do: "#{round(bytes / 2 ** 20)} MB"

  # A whole number says no ".0".
  defp size(n, unit) do
    tenths = round(n * 10 / unit)

    if rem(tenths, 10) == 0,
      do: "#{div(tenths, 10)}",
      else: "#{div(tenths, 10)}.#{rem(tenths, 10)}"
  end
end
