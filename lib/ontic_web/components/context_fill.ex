defmodule OnticWeb.Components.ContextFill do
  @moduledoc """
  How full a session's context window is (ontic.web.threads.req.context_fill): the section in the
  workbench, the one in Logs under Context, and the line in Session info and on the session's
  page. Each takes what `Ontic.Sessions.Fill.read/1` gives, for a thread here and for one on a
  linked machine.

  A number that the program does not give is said to be missing and never guessed.
  """
  use OnticWeb, :html

  import OnticWeb.StudioComponents, only: [thousands: 1]

  alias Ontic.{Stamp, Tokens}
  alias OnticWeb.Components.Compactions
  alias OnticWeb.SessionComponents

  attr :fill, :map, required: true
  attr :harness, :atom, default: nil
  attr :open, :boolean, default: false
  attr :first, :boolean, default: false, doc: "whether nothing stands above it"
  attr :compactions, :map, default: nil, doc: "how many there were and when last, where known"
  attr :target, :any, required: true

  def workbench(assigns) do
    ~H"""
    <section
      id="workbench-context"
      class={["grid min-w-0 grid-cols-1", !@first && "mt-2 border-t border-line pt-1"]}
    >
      <h3
        :if={@fill.used == nil}
        id="workbench-context-still"
        class="flex min-h-(--o-row) items-center justify-between gap-3 text-meta font-semibold text-ink-2"
      >
        Context <span class="font-normal text-graphite">{waiting(@fill)}</span>
      </h3>
      <h3 :if={@fill.used} class="-mx-2">
        <button
          id="workbench-context-toggle"
          type="button"
          data-control
          aria-expanded={to_string(@open)}
          aria-controls="workbench-context-parts"
          title={sentence(@fill)}
          phx-click="context"
          phx-target={@target}
          class="flex min-h-(--o-row) w-full cursor-pointer items-center gap-3 rounded-md px-2 text-left text-meta font-semibold text-ink-2 hover:bg-hover"
        >
          <span>Context</span>
          <span class="min-w-12 flex-1">
            <.meter
              :if={@fill.percent}
              id="workbench-context-meter"
              label="Context used"
              size={:line}
              value={@fill.percent}
              mark={mark(@fill)}
              tone={@fill.tone}
            />
          </span>
          <span class={[
            "whitespace-nowrap tabular-nums",
            if(@fill.tone == :stuck, do: "text-stuck-ink", else: "font-normal")
          ]}>
            {short(@fill)}
          </span>
          <.icon
            name="hero-chevron-down-micro"
            class={["size-4 shrink-0 text-icon", @open && "rotate-180"]}
          />
        </button>
      </h3>
      <div :if={@fill.used && @open} id="workbench-context-parts" class="min-w-0 pb-2">
        <.parts fill={@fill} harness={@harness} />
        <Compactions.chip
          :if={@compactions && @compactions.count > 0}
          compactions={@compactions}
          now={DateTime.utc_now()}
        />
      </div>
    </section>
    """
  end

  attr :fill, :map, required: true
  attr :harness, :atom, default: nil
  attr :now, :any, required: true

  def window(assigns) do
    ~H"""
    <section
      id="context-window"
      class="grid min-w-0 grid-cols-1 gap-2 border-t border-line pt-4"
    >
      <div class="flex min-w-0 items-center justify-between gap-2">
        <h3 class="text-meta font-semibold text-graphite">Context window</h3>
        <span :if={@fill.used == nil} class="text-meta text-graphite">{waiting(@fill)}</span>
        <span
          :if={@fill.used && @fill.at}
          id="context-window-at"
          class="shrink-0 text-caption text-graphite tabular-nums"
        >
          {Stamp.stamp(@fill.at, @now)}
        </span>
      </div>
      <p :if={@fill.used} class="flex min-w-0 flex-wrap items-baseline gap-x-2 tabular-nums">
        <span class={[
          "text-lead font-bold",
          if(@fill.tone == :stuck, do: "text-stuck-ink", else: "text-ink")
        ]}>
          {if @fill.percent, do: "#{@fill.percent}% full", else: "#{thousands(@fill.used)} tokens"}
        </span>
        <span class="text-meta text-graphite">
          {if @fill.percent,
            do: "#{thousands(@fill.used)} of #{thousands(@fill.window)} tokens",
            else: "Window not reported"}
        </span>
      </p>
      <.meter
        :if={@fill.percent}
        id="context-window-meter"
        label="Context used"
        size={:md}
        value={@fill.percent}
        mark={mark(@fill)}
        tone={@fill.tone}
      />
      <div :if={@fill.used} class="mt-1 min-w-0"><.parts fill={@fill} harness={@harness} /></div>
    </section>
    """
  end

  attr :usage, :any, required: true, doc: "a session or its usage"

  def total(assigns) do
    ~H"""
    <section id="context-total" class="grid min-w-0 grid-cols-1 gap-1 border-t border-line pt-4">
      <div class="flex min-w-0 flex-wrap items-center justify-between gap-x-2">
        <h3 class="text-meta font-semibold text-graphite">Session total</h3>
        <span class="text-meta whitespace-nowrap text-ink tabular-nums">
          {SessionComponents.usage(@usage)}
        </span>
      </div>
      <p class="text-caption text-graphite">
        Every request since it began, added up. Not what the window holds.
      </p>
    </section>
    """
  end

  attr :fill, :map, required: true
  attr :harness, :atom, default: nil

  defp parts(assigns) do
    ~H"""
    <dl class="grid min-w-0 grid-cols-1 gap-y-1 text-meta tabular-nums">
      <div :for={{label, value} <- rows(@fill)} class="flex min-w-0 justify-between gap-4">
        <dt class="text-graphite">{label}</dt>
        <dd class="text-right text-ink">{value}</dd>
      </div>
    </dl>
    <p :if={!parts?(@fill)} class="mt-1 text-caption text-graphite">
      {if @harness, do: harness_text(@harness), else: "The program"} reports the total only.
    </p>
    """
  end

  defp rows(fill) do
    used =
      if parts?(fill),
        do: [
          {"Input", thousands(fill.input)},
          {"Cached", thousands(fill.cached)},
          {"Output", thousands(fill.output)}
        ],
        else: [{"Used", thousands(fill.used)}]

    room = if fill.headroom, do: thousands(fill.headroom), else: "Window not reported"
    used ++ [{"Headroom", room}, auto(fill)]
  end

  # Only a threshold that the program names is one. What it did before is history.
  defp auto(%{auto_compact_at: at}) when at != nil, do: {"Auto-compacts at", thousands(at)}
  defp auto(%{last_auto: at}) when at != nil, do: {"Last auto-compacted at", thousands(at)}
  defp auto(_fill), do: {"Auto-compact", "Not reported"}

  defp parts?(fill), do: fill.input != nil and fill.cached != nil and fill.output != nil

  defp mark(%{auto_compact_at: at, window: window}) when at != nil and window != nil,
    do: at * 100 / window

  defp mark(_fill), do: nil

  # After a compaction there was a reply, and how much is left shows with the next one.
  defp waiting(%{at: nil}), do: "After the first reply"
  defp waiting(_fill), do: "After the next reply"

  defp short(%{percent: nil, used: used}), do: "#{Tokens.short(used)} used"
  defp short(%{used: used, window: window}), do: "#{Tokens.short(used)} / #{Tokens.short(window)}"

  defp sentence(%{percent: nil, used: used}),
    do: "#{thousands(used)} tokens. Window not reported"

  defp sentence(fill),
    do: "#{fill.percent}% full. #{thousands(fill.used)} of #{thousands(fill.window)} tokens"

  @doc ~s(The fill in one line: "108,400 of 200,000, 54%".)
  @spec line(Ontic.Sessions.Fill.t()) :: String.t()
  def line(%{used: nil} = fill), do: waiting(fill)
  def line(%{percent: nil, used: used}), do: "#{thousands(used)}, window not reported"

  def line(fill),
    do: "#{thousands(fill.used)} of #{thousands(fill.window)}, #{fill.percent}%"
end
