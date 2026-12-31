defmodule OnticWeb.Components.HostTelemetry do
  @moduledoc """
  The last 10 minutes of a machine and who works on it, drawn the same in a thread's workbench,
  a machine's sheet and on /instances (ontic.web.shell.req.machine_section).
  `OnticWeb.HostMeters` keeps it current and `OnticWeb.MachineView` has the words.

  The server writes how it is now. The page draws the columns, and what stands in `data-then`
  while somebody looks back, from what it already holds. A figure is ink when raised and
  stuck-ink only when work waits, never orange.
  """
  use OnticWeb, :html

  alias Ontic.Fleet.Remote
  alias Ontic.Harness.Models
  alias OnticWeb.MachineView

  @named 3

  @doc "How many agents stand there before Show more."
  def named, do: @named

  attr :id, :string, required: true
  attr :machine, :string, required: true
  attr :view, :map, required: true
  attr :compact?, :boolean, required: true
  attr :target, :any, required: true

  @doc "The head of a thread's Machine section: the machine, and Compact or its verdict and Expand."
  def section_head(assigns) do
    ~H"""
    <div class="flex min-h-(--o-hit) min-w-0 items-center gap-2 desk:min-h-(--o-row)">
      <%!-- In a narrow workbench the verdict goes under the name, so neither is cut. --%>
      <div class="flex min-w-0 flex-1 flex-wrap items-center gap-x-2">
        <h3 class="shrink-0 text-meta font-semibold text-ink-2">Machine</h3>
        <.instance_tag name={@machine} variant={:pill} />
        <.word :if={@compact?} said={MachineView.brief(@view)} tone={@view.tone} small />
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
    """
  end

  attr :id, :string, required: true
  attr :machine, :string, required: true
  attr :here?, :boolean, required: true
  attr :view, :map, required: true

  @doc "The section in one line of figures beside the chart of what limits the machine."
  def brief(assigns) do
    assigns =
      assign(assigns,
        said: MachineView.brief(assigns.view),
        figures: figures(assigns.view),
        tones: hd(assigns.view.columns).tones
      )

    ~H"""
    <div id={@id <> "-line"} class="flex items-center justify-between gap-4 pb-2">
      <div class="grid min-w-0 grid-cols-1 gap-0.5 text-meta">
        <.says said={@said} view={@view} here?={@here?} machine={@machine} class="text-ink-2" />
        <p class="flex flex-wrap gap-x-3 text-graphite tabular-nums">
          <span
            :for={{key, label} <- [cpu: "CPU", memory: "Memory", disk: "Disk"]}
            class={!@view.away? && brief_tone(@tones[key])}
            data-part={key}
          >
            {label} {MachineView.percent(@figures[key].share)}
          </span>
        </p>
      </div>
      <.columns id={@id <> "-mini"} part={@view.by} mini />
    </div>
    """
  end

  attr :id, :string, required: true
  attr :machine, :string, required: true
  attr :here?, :boolean, required: true, doc: "whether it is the machine this page comes from"
  attr :view, :map, required: true, doc: "OnticWeb.MachineView's"
  attr :all?, :boolean, default: false, doc: "whether every agent has its row"
  attr :load?, :boolean, default: true, doc: "false where the load now stands beside it already"
  attr :target, :any, default: nil

  def telemetry(assigns) do
    assigns =
      assign(assigns,
        figures: figures(assigns.view),
        tones: hd(assigns.view.columns).tones,
        said: MachineView.verdict(assigns.view)
      )

    ~H"""
    <div class="grid min-w-0 grid-cols-1" data-meters>
      <div class="o-load-now o-load-verdict grid grid-cols-1 content-start">
        <.word said={@said} tone={@view.tone} />
        <.says said={@said} view={@view} here?={@here?} machine={@machine} class="text-ink-2" />
      </div>
      <div
        id={@id <> "-then"}
        phx-update="ignore"
        class="o-load-then o-load-verdict"
        data-then="verdict"
      >
      </div>
      <div
        id={@id <> "-lanes"}
        role="slider"
        tabindex="0"
        aria-label={"The last 10 minutes of #{@machine}"}
        aria-valuemin="0"
        aria-valuemax="39"
        aria-valuenow="39"
        aria-valuetext={spoken(@figures)}
        phx-mounted={JS.ignore_attributes(["aria-valuenow", "aria-valuetext"])}
        class="mt-3 grid min-w-0 cursor-crosshair touch-pan-y grid-cols-1 rounded-xs"
        data-lanes
      >
        <.lane
          :for={{key, label} <- [cpu: "CPU", memory: "Memory"]}
          id={"#{@id}-#{key}"}
          key={key}
          label={label}
          figure={@figures[key]}
          words?={@load? or key != :cpu}
          tone={if @view.away?, do: :quiet, else: @tones[key]}
          away?={@view.away?}
        />
        <div
          id={@id <> "-axis"}
          phx-update="ignore"
          aria-hidden="true"
          class="o-load-axis tabular-nums"
          data-axis
        >
        </div>
      </div>
      <div
        :if={@figures.disk.share}
        class="mt-1 flex min-h-(--o-control-sm) items-center gap-2 text-caption whitespace-nowrap text-graphite tabular-nums"
        data-part="disk"
      >
        <span class="text-meta font-semibold text-ink-2">Disk</span>
        <.now_and_then id={@id <> "-disk-of"} key="disk">{@figures.disk.words}</.now_and_then>
        <.meter
          id={@id <> "-disk"}
          label={"Disk used on #{@machine}"}
          value={@figures.disk.share * 100}
          tone={if @view.away?, do: :quiet, else: @tones.disk}
          class="mx-1 min-w-6 flex-1"
        />
        <span class={["text-meta", figure_tone(@tones.disk, @view.away?)]}>
          <.now_and_then id={@id <> "-disk-free"} key="free">{@figures.disk.free}</.now_and_then>
        </span>
      </div>
      <.key id={@id} view={@view} />
      <.agents id={@id} machine={@machine} here?={@here?} view={@view} all?={@all?} target={@target} />
    </div>
    """
  end

  attr :said, :map, required: true
  attr :tone, :atom, required: true
  attr :small, :boolean, default: false

  defp word(assigns) do
    ~H"""
    <strong
      class={[
        "flex min-w-0 items-center",
        if(@small, do: "gap-1 text-meta font-semibold", else: "gap-2 text-lead font-bold"),
        if(@tone == :stuck, do: "text-stuck-ink", else: "text-ink")
      ]}
      data-pressure={@tone}
    >
      <.icon
        :if={@said.mark}
        name={mark(@said.mark)}
        class={if(@small, do: "size-3.5 shrink-0", else: "size-4.5 shrink-0")}
      />
      <span class={["min-w-0", !@small && "truncate"]}>
        {@said.word}
        <span :if={@said.for} class="font-regular text-graphite">{@said.for}</span>
      </span>
    </strong>
    """
  end

  defp mark(:gone), do: "hero-signal-slash-mini"
  defp mark(:waits), do: "hero-exclamation-triangle-mini"
  defp mark(:unknown), do: "hero-question-mark-circle-mini"

  attr :said, :map, required: true
  attr :view, :map, required: true
  attr :here?, :boolean, required: true
  attr :machine, :string, required: true
  attr :class, :any, default: nil

  # The name keeps some 20 letters: with less room than that the words behind it take a line of
  # their own, for which `.o-load-verdict` holds the place.
  defp says(assigns) do
    ~H"""
    <p class={["o-load-says flex min-w-0 flex-wrap gap-x-1 text-meta", @class]}>
      <%= for part <- @said.says do %>
        <.link
          :if={part == :lead and @view.lead.slug != nil}
          navigate={open_path(@here?, @machine, @view.lead.slug)}
          class="o-load-name truncate font-semibold text-ink underline decoration-line-strong underline-offset-3 hover:decoration-current"
          title={@view.lead.name}
          phx-no-format
        >{@view.lead.name}</.link>
        <span
          :if={part == :lead and @view.lead.slug == nil}
          class="o-load-name truncate font-semibold text-ink"
          title={@view.lead.name}
          phx-no-format
        >{@view.lead.name}</span>
        <span :if={part != :lead} phx-no-format>{String.trim(part)}</span>
      <% end %>
    </p>
    """
  end

  attr :id, :string, required: true
  attr :key, :atom, required: true
  attr :label, :string, required: true
  attr :figure, :map, required: true
  attr :words?, :boolean, required: true
  attr :tone, :atom, required: true
  attr :away?, :boolean, required: true

  defp lane(assigns) do
    ~H"""
    <div class="min-w-0 not-first:mt-1.5" data-part={@key} data-tone={@tone}>
      <div class="flex items-baseline gap-2 whitespace-nowrap tabular-nums">
        <span class="text-meta font-semibold text-ink-2">{@label}</span>
        <span class={[
          "min-w-0 flex-1 truncate text-caption",
          if(@tone == :stuck, do: "text-stuck-ink", else: "text-graphite")
        ]}>
          <.now_and_then id={@id <> "-words"} key={"#{@key}-words"}>
            {if @words?, do: @figure.words}
          </.now_and_then>
        </span>
        <span class={["shrink-0 text-lead", figure_tone(@tone, @away?)]} data-figure>
          <.now_and_then id={@id <> "-share"} key={"#{@key}-share"}>
            {MachineView.percent(@figure.share)}
          </.now_and_then>
        </span>
      </div>
      <.columns id={@id <> "-columns"} part={@key} />
    </div>
    """
  end

  attr :id, :string, required: true
  attr :part, :atom, required: true
  attr :mini, :boolean, default: false

  defp columns(assigns) do
    ~H"""
    <div
      id={"#{@id}-#{@part}"}
      phx-update="ignore"
      aria-hidden="true"
      class={["o-load-columns", @mini && "o-load-mini"]}
      data-columns={@part}
    >
    </div>
    """
  end

  attr :id, :string, required: true
  attr :key, :string, required: true
  slot :inner_block, required: true

  # What it is now, and room for what it was in the column that is picked.
  defp now_and_then(assigns) do
    ~H"""
    <span class="o-load-now">{render_slot(@inner_block)}</span>
    <span id={@id} phx-update="ignore" class="o-load-then" data-then={@key}></span>
    """
  end

  attr :id, :string, required: true
  attr :view, :map, required: true

  defp key(assigns) do
    ~H"""
    <div
      :if={@view.rows}
      class="mt-2 flex min-h-(--o-control-sm) items-center border-t border-line pt-1 text-caption text-graphite tabular-nums"
    >
      <p class="o-load-key o-load-key-now">
        <span :if={@view.lead}>
          <i data-of="lead"></i>
          <span class="truncate">{@view.lead.name}</span>
          <b>{took_words(@view.lead.took, @view.by)}</b>
        </span>
        <span :if={@view.others.took > 0 or (@view.whole? and @view.others.count > 0)}>
          <i data-of="others"></i>{others(@view)}
          <b>{amount(@view.others.took, @view.by)}</b>
        </span>
        <span :if={@view.rest}>
          <i data-of="rest"></i>the rest <b>{amount(@view.rest, @view.by)}</b>
        </span>
        <span :if={@view.total?}><i data-of="total"></i>total</span>
      </p>
      <p id={@id <> "-key"} phx-update="ignore" class="o-load-key o-load-key-then" data-then="key">
      </p>
    </div>
    """
  end

  defp others(%{whole?: true, others: %{count: 1}}), do: "1 other"
  defp others(%{whole?: true, others: %{count: n}}), do: "#{n} others"
  defp others(_some_have_no_name), do: "others"

  attr :id, :string, required: true
  attr :machine, :string, required: true
  attr :here?, :boolean, required: true
  attr :view, :map, required: true
  attr :all?, :boolean, required: true
  attr :target, :any, required: true

  defp agents(assigns) do
    {named, more} = Enum.split(assigns.view.rows || [], @named)
    shown = if assigns.all?, do: named ++ more, else: named
    assigns = assign(assigns, shown: shown, more: more)

    ~H"""
    <p :if={@view.rows == [] and @view.more == 0} class="py-1 text-meta text-graphite">
      {if @view.whole?, do: "No agent works here.", else: "No agent to show."}
    </p>
    <ul :if={@shown != []} id={@id <> "-working"} class="grid grid-cols-1" data-agents-list>
      <li :for={agent <- @shown} :key={agent.session_id} class="min-w-0">
        <.link
          :if={agent.slug}
          navigate={open_path(@here?, @machine, agent.slug)}
          class="o-load-row -mx-2 rounded-md px-2 hover:bg-hover"
          data-agent={agent.session_id}
        >
          <.agent id={"#{@id}-#{agent.session_id}"} agent={agent} view={@view} />
          <.icon name="hero-chevron-right-mini" class="size-4 text-icon" />
        </.link>
        <div :if={agent.slug == nil} class="o-load-row" data-agent={agent.session_id}>
          <.agent id={"#{@id}-#{agent.session_id}"} agent={agent} view={@view} />
          <span></span>
        </div>
      </li>
    </ul>
    <button
      :if={@more != []}
      id={@id <> "-more"}
      type="button"
      phx-click="more"
      phx-value-on={to_string(!@all?)}
      phx-target={@target}
      aria-expanded={to_string(@all?)}
      class="-mx-2 flex min-h-(--o-hit) items-center justify-between rounded-md px-2 text-meta font-medium text-ink-2 hover:bg-hover desk:min-h-(--o-control-sm)"
    >
      {if @all?, do: "Show #{length(@shown) - length(@more)}", else: "Show #{length(@more)} more"}
      <span :if={!@all?} class="pr-5 text-caption font-regular text-graphite tabular-nums">
        <.now_and_then id={@id <> "-more-sum"} key="more">
          {amount(@more |> Enum.map(&amount_of(&1, @view.by)) |> Enum.sum(), @view.by)}
        </.now_and_then>
      </span>
    </button>
    <p :if={@view.more > 0} class="text-caption text-graphite tabular-nums">
      {@view.more} more on {@machine}
    </p>
    """
  end

  attr :id, :string, required: true
  attr :agent, :map, required: true
  attr :view, :map, required: true

  defp agent(assigns) do
    ~H"""
    <span class="grid min-w-0 grid-cols-1">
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
    <span id={@id <> "-line"} phx-update="ignore" aria-hidden="true" data-line></span>
    <span class="text-end text-caption text-graphite tabular-nums">
      <span class="o-load-now">
        <.took
          cpu={MachineView.percent(@agent.cpu)}
          rss={MachineView.memory(@agent.rss)}
          by={@view.by}
        />
      </span>
      <span id={@id <> "-took"} phx-update="ignore" class="o-load-then" data-then="agent"></span>
    </span>
    """
  end

  attr :cpu, :string, required: true
  attr :rss, :string, required: true
  attr :by, :atom, required: true

  defp took(%{by: :cpu} = assigns) do
    ~H"""
    <b>{@cpu}<span class="sr-only"> of the CPU</span></b><span>{@rss}</span>
    """
  end

  defp took(assigns) do
    ~H"""
    <b>{@rss}</b><span>{@cpu}<span class="sr-only"> of the CPU</span></span>
    """
  end

  defp took_words(took, by), do: took |> amount_of(by) |> amount(by)

  defp amount_of(took, :cpu), do: took.cpu || 0.0
  defp amount_of(took, :memory), do: took.rss

  defp amount(share, :cpu), do: MachineView.percent(share)
  defp amount(bytes, :memory), do: MachineView.memory(bytes)

  defp figures(%{columns: [column | _older]}), do: MachineView.figures(column)

  defp spoken(figures) do
    said = &MachineView.percent(figures[&1].share)
    "Now: CPU #{said.(:cpu)}, memory #{said.(:memory)}, disk #{said.(:disk)}"
  end

  defp open_path(true, _machine, slug), do: "/chat/" <> URI.encode(slug)
  defp open_path(false, machine, slug), do: Remote.thread_path(machine, slug)

  defp brief_tone(:stuck), do: "font-bold text-stuck-ink"
  defp brief_tone(:ink), do: "font-bold text-ink"
  defp brief_tone(:quiet), do: nil

  defp figure_tone(_tone, true), do: "text-graphite"
  defp figure_tone(:stuck, _here), do: "font-bold text-stuck-ink"
  defp figure_tone(:ink, _here), do: "font-bold text-ink"
  defp figure_tone(:quiet, _here), do: "text-ink-2"
end
