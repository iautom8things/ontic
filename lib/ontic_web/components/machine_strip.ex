defmodule OnticWeb.MachineStrip do
  @moduledoc """
  The machines that run the owner's agents (ontic.web.shell.req.machine_strip),
  one line each under the rail's focus strip and at the top of /threads. A line
  holds two controls side by side: the machine's name with how many agents
  work, wait on the owner and are stuck there, and a gauge of its load against
  its cores. A zero count draws nothing, and a machine whose release sends no
  load draws a dash.

  A tap on the name keeps only that machine's rows in the list, and a second
  tap brings the rest back. A lone machine has nothing to filter, so its name is
  plain text. A tap on the gauge opens `sheets/1`'s sheet with the load averages, how full
  the machine is and who works there (`OnticWeb.HostMeters`).
  Machines out of reach fold into one quiet line that opens /instances. One that runs
  without its database has a line of its own that says so.

  On the phone `folded/1` keeps the lines behind one, so the threads start on
  the first screen. In the rail `fold_button/1` puts them all away.

  The gauge runs from 0 to 3 times the core count with a tick at 2, on every
  machine alike, so two bars compare at a glance: past the tick the machine is
  busy, and a full bar means that work waits (`Ontic.Ops.HostLoad.band/1`). Load
  is the run queue against the cores, never a CPU percentage, so it can pass 1.

  Under a domain focus a machine that serves only the other domain leaves the
  strip, unless it needs a look: one out of reach, without its database, or with an
  agent that waits or is stuck shows under every focus.

  `machines/5` works the lines out from what the list already read, so the
  strip and the rows under it always agree and drawing it reads nothing.
  """
  use OnticWeb, :html

  alias Ontic.Fleet.Remote
  alias Ontic.Ops.HostLoad
  alias OnticWeb.{DomainFocus, HostMeters, MachineGauge}

  @type machine :: %{
          name: String.t(),
          local?: boolean(),
          load: HostLoad.t() | nil,
          running: non_neg_integer(),
          blocked: non_neg_integer(),
          stuck: non_neg_integer()
        }

  @type t :: %{
          online: [machine()],
          offline: [{String.t(), DateTime.t() | :restarting | nil}],
          database: [String.t()]
        }

  @doc """
  This machine, then each peer that is online, with the counts of `rows` (this
  machine's, after the domain focus) and `agents` (`Ontic.Fleet.Remote.agents/1`,
  after the focus too), and the peers out of reach with when each was last heard, or that it
  restarts. `peers` are
  `OnticWeb.RailPeers.peer_state/2`'s and `load` is `Ontic.Ops.HostLoad.current/0`'s.
  Each row counts, however deep it stands in the tree, and so does each helper under it. `wall` is the domain the focus keeps
  (`OnticWeb.DomainFocus.wall/1`): a machine online that serves only the other one is
  left out while nothing on it needs the owner.
  """
  @spec machines([map()], [map()], [map()], HostLoad.t() | nil, :all | :work | :personal) :: t()
  def machines(rows, agents, peers, load, wall \\ :all) do
    {online, away} =
      peers |> Enum.filter(&(&1[:enabled] != false)) |> Enum.split_with(&(not Remote.down?(&1)))

    {gone, away} = Enum.split_with(away, & &1[:database_gone])
    local = machine(Ontic.Instances.name(), true, load, rows)
    by_name = Enum.group_by(agents, & &1.instance)

    linked =
      for p <- online,
          do:
            {machine(p.name, false, p[:host_load], by_name[p.name] || []),
             Ontic.Fleet.Shown.peer(p)[:allowed_domains]}

    shown =
      for {machine, domains} <- [{local, Ontic.Instances.local_domains()} | linked],
          serves?(domains, wall) or machine.blocked + machine.stuck > 0,
          do: machine

    %{
      online: shown,
      offline:
        Enum.map(away, &{&1.name, if(&1[:restarting?], do: :restarting, else: &1[:heard_at])}),
      database: Enum.map(gone, & &1.name)
    }
  end

  # A peer that names no domain may serve either.
  defp serves?(domains, wall),
    do: domains == nil or Enum.any?(domains, &DomainFocus.matches?(&1, wall))

  defp machine(name, local?, load, rows) do
    doing = rows |> Enum.flat_map(&doing/1) |> Enum.frequencies()
    count = &Map.get(doing, &1, 0)

    %{
      name: name,
      local?: local?,
      load: load,
      running: count.(:working),
      blocked: count.(:waiting),
      stuck: count.(:stuck)
    }
  end

  # What a row does itself, and each helper that hangs under it. A helper's question makes its
  # thread's row wait too, so a row that asks nothing else is not counted for it.
  defp doing(row) do
    helpers = for helper <- row[:helpers] || [], do: helper.presence
    own = row[:own_presence] || row.presence
    asked = Enum.count(helpers, &(&1 == :waiting))

    if own == :waiting and asked > 0 and (row[:count] || row[:waiting] || 0) <= asked,
      do: helpers,
      else: [own | helpers]
  end

  @doc """
  The machine picked, or nil once it left the strip or is the only one
  online there, so a filter never hides the way out of it.
  """
  @spec picked(String.t() | nil, t()) :: String.t() | nil
  def picked(nil, _machines), do: nil
  def picked(_name, %{online: [_only]}), do: nil
  def picked(name, %{online: online}), do: if(Enum.any?(online, &(&1.name == name)), do: name)

  @doc """
  The id of one `part` of the machine `name`'s line in the strip `id`. A name
  may hold spaces, dots and colons, so every byte but a letter, a digit or a
  hyphen is written as _ and its hex: the id is safe in a selector and two names
  never share one.
  """
  @spec dom_id(String.t(), :pick | :load | :sheet | :title | :database, String.t()) :: String.t()
  def dom_id(id, part, name) do
    safe = Regex.replace(~r/[^A-Za-z0-9-]/, name, &("_" <> Base.encode16(&1)))
    "#{id}-#{part}-#{safe}"
  end

  attr :id, :string, required: true
  attr :machines, :map, required: true, doc: "machines/5's"
  attr :picked, :string, default: nil
  attr :target, :any, default: nil
  attr :class, :any, default: nil

  def strip(assigns) do
    ~H"""
    <div
      :if={any?(@machines)}
      id={@id}
      role="group"
      aria-label="Machines"
      class={["grid", @class]}
    >
      <div :for={m <- @machines.online} class="flex min-w-0" data-machine={m.name}>
        <div
          :if={length(@machines.online) == 1}
          id={dom_id(@id, :pick, m.name)}
          class="flex h-7 min-w-0 flex-1 items-center gap-2 border border-transparent px-2 max-desk:h-11"
        >
          <.identity machine={m} />
        </div>
        <.button
          :if={length(@machines.online) > 1}
          id={dom_id(@id, :pick, m.name)}
          type="button"
          intent={:tertiary}
          size="xs"
          pressed={@picked == m.name}
          phx-click="pick_machine"
          phx-value-name={m.name}
          phx-target={@target}
          class="h-7 min-w-0 flex-1 justify-start gap-2 px-2! font-regular! max-desk:h-11"
        >
          <.identity machine={m} lit?={@picked == m.name} />
        </.button>
        <.live_component
          module={MachineGauge}
          id={MachineGauge.id(@id, :button, m.name)}
          part={:button}
          strip={@id}
          machine={m}
        />
      </div>
      <.button
        :for={name <- @machines.database}
        id={dom_id(@id, :database, name)}
        data-database
        navigate="/instances"
        intent={:tertiary}
        size="xs"
        class="w-full min-w-0 justify-start gap-2 px-2! text-caption! font-regular!"
        title={"#{name}'s database is down"}
      >
        <.icon name="hero-exclamation-circle-micro" class="size-3.5 shrink-0 text-stuck-ink" />
        <span class="min-w-0 truncate text-stuck-ink">{name}'s database is down</span>
      </.button>
      <.button
        :if={@machines.offline != []}
        id={"#{@id}-offline"}
        data-offline
        navigate="/instances"
        intent={:tertiary}
        size="xs"
        class="w-full min-w-0 justify-start gap-2 px-2! text-caption! font-regular!"
        title={Enum.map_join(@machines.offline, ", ", &away([&1]))}
      >
        <.icon name="hero-signal-slash-micro" class="size-3.5 shrink-0 text-icon" />
        <span class="min-w-0 truncate text-graphite">{away(@machines.offline)}</span>
      </.button>
    </div>
    """
  end

  defp any?(machines), do: machines != %{online: [], offline: [], database: []}

  attr :strip, :string, required: true, doc: "the strip's id"
  attr :machines, :map, required: true, doc: "machines/5's"

  @doc """
  The caret that folds the rail's strip away and brings it back. The browser owns the fold:
  boot.js puts the kept one on the document root before the first paint, and app.css hides
  the lines and turns the caret by it. The picked machine's line stays.
  """
  def fold_button(assigns) do
    ~H"""
    <.button
      :if={any?(@machines)}
      id={@strip <> "-toggle"}
      type="button"
      intent={:tertiary}
      size="xs"
      aria-expanded="true"
      aria-controls={@strip}
      aria-label="Hide machines"
      title="Hide machines"
      phx-hook=".FoldLines"
      phx-mounted={JS.ignore_attributes(["aria-expanded", "aria-label", "title"])}
      class="size-8 shrink-0 px-0!"
    >
      <.icon
        name="hero-chevron-down-mini"
        class="size-4 text-icon transition-transform duration-(--o-dur-quick) in-data-[rail-machines=folded]:-rotate-90"
      />
    </.button>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".FoldLines">
      const FOLD = "ontic:rail-machines-fold"
      const root = document.documentElement
      const folded = () => root.dataset.railMachines === "folded"
      export default {
        mounted() {
          this.show()
          this.el.addEventListener("click", () => {
            const on = !folded()
            if (on) root.dataset.railMachines = "folded"
            else delete root.dataset.railMachines
            try { on ? localStorage.setItem(FOLD, "folded") : localStorage.removeItem(FOLD) } catch (_) {}
            this.show()
          })
        },
        show() {
          const label = folded() ? "Show machines" : "Hide machines"
          this.el.setAttribute("aria-expanded", String(!folded()))
          this.el.setAttribute("aria-label", label)
          this.el.title = label
        },
      }
    </script>
    """
  end

  attr :id, :string, required: true, doc: "the strip's"
  attr :machines, :map, required: true, doc: "machines/5's"
  attr :picked, :string, default: nil

  @doc """
  The strip behind one line for /threads: how many machines there are and what
  needs a look on them, agents that wait or are stuck and machines out of reach.
  It starts folded, a tap opens the strip and the browser keeps that. Folded, the
  picked machine's line stays in sight (`.o-fold-current` in app.css), so a
  filter always shows with its way out. A lone machine is one line already.
  """
  def folded(%{machines: %{online: online, offline: [], database: []}} = assigns)
      when length(online) < 2,
      do: strip(assigns)

  def folded(assigns) do
    %{online: online, offline: offline, database: database} = assigns.machines

    assigns =
      assign(assigns,
        total: length(online) + length(offline) + length(database),
        away: offline,
        needs:
          for {kind, word} <- signals(), kind != :running do
            {kind, word, online |> Enum.map(& &1[kind]) |> Enum.sum()}
          end
      )

    ~H"""
    <details
      id={@id <> "-fold"}
      phx-mounted={JS.ignore_attributes(["open"])}
      phx-hook=".Fold"
      data-remember="ontic:machines"
      data-starts="folded"
      class="group/machines o-fold-current min-w-0"
    >
      <summary class="flex min-h-(--o-hit) cursor-pointer list-none items-center gap-2 rounded-md px-2 text-caption text-ink-2 tabular-nums hover:bg-hover [&::-webkit-details-marker]:hidden">
        <.icon name="hero-server-stack-micro" class="size-3.5 shrink-0 text-icon" />
        <span class="min-w-0 flex-1 truncate text-ink">{@total} machines</span>
        <.signal
          :for={{kind, word, count} <- @needs}
          :if={count > 0}
          kind={kind}
          count={count}
          word={word}
          spell?
        />
        <span :if={@away != []} class="flex items-center gap-1" data-away>
          <.icon name="hero-signal-slash-micro" class="size-3 shrink-0 text-icon" />
          {count_away(@away)}
        </span>
        <.icon
          name="hero-chevron-down-mini"
          class="size-4 shrink-0 -rotate-90 text-icon transition-transform duration-(--o-dur-quick) group-open/machines:rotate-0"
        />
      </summary>
      <.strip id={@id} machines={@machines} picked={@picked} />
    </details>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Fold">
      export default {
        mounted() {
          const {remember: key, starts = "open"} = this.el.dataset
          try { this.el.open = (localStorage.getItem(key) || starts) !== "folded" } catch (_) {}
          this.el.addEventListener("toggle", () => {
            const now = this.el.open ? "open" : "folded"
            try {
              if (now === starts) localStorage.removeItem(key)
              else localStorage.setItem(key, now)
            } catch (_) {}
          })
        },
      }
    </script>
    """
  end

  defp away([{name, nil}]), do: "#{name} is offline"
  defp away([{name, :restarting}]), do: "#{name} is restarting"
  defp away([{name, at}]), do: "#{name} last heard #{Ontic.Stamp.stamp(at)}"
  defp away(names), do: count_away(names)

  defp count_away(names) do
    word = if Enum.all?(names, &(elem(&1, 1) == :restarting)), do: "restarting", else: "offline"
    "#{length(names)} #{word}"
  end

  attr :machine, :map, required: true
  attr :lit?, :boolean, default: false

  # Each count keeps a slot of its own, so the shapes line up down the strip
  # and a zero moves nothing.
  defp identity(assigns) do
    ~H"""
    <.icon
      name={if(@lit?, do: "hero-x-mark-micro", else: "hero-server-stack-micro")}
      class={["size-3.5 shrink-0", !@lit? && "text-icon @max-2xs:hidden"]}
    />
    <span
      class={["min-w-0 flex-1 truncate text-start font-mono text-caption", !@lit? && "text-ink"]}
      title={@machine.name}
    >
      {@machine.name}
    </span>
    <span class={["flex shrink-0 text-caption tabular-nums", !@lit? && "text-ink-2"]}>
      <span
        :for={{kind, word} <- signals()}
        class={["flex items-center", if(kind == :stuck, do: "w-7", else: "w-9")]}
      >
        <.signal :if={@machine[kind] > 0} kind={kind} count={@machine[kind]} word={word} lit?={@lit?} />
      </span>
    </span>
    """
  end

  defp signals, do: [running: "working", blocked: "waiting", stuck: "stuck"]

  attr :kind, :atom, required: true
  attr :count, :integer, required: true
  attr :word, :string, required: true
  attr :lit?, :boolean, default: false, doc: "draws the shape in the text's own color"

  attr :spell?, :boolean,
    default: false,
    doc: "shows the word, which the strip leaves to screen readers"

  # Each count has a shape of its own, so none rests on its color.
  defp signal(assigns) do
    ~H"""
    <span
      class={["flex items-center gap-1", @count == 0 && "text-graphite"]}
      title={"#{@count} #{@word}"}
      data-running={@kind == :running}
      data-blocked={@kind == :blocked}
      data-stuck={@kind == :stuck}
    >
      <i
        :if={@kind == :running}
        aria-hidden="true"
        class={["size-1.75 shrink-0 rounded-round", if(@lit?, do: "bg-current", else: "bg-live")]}
      >
      </i>
      <i
        :if={@kind == :blocked}
        aria-hidden="true"
        class={[
          "size-2 shrink-0 rotate-45 rounded-2xs border-[1.5px]",
          if(@lit?, do: "border-current", else: "border-turn-ink")
        ]}
      >
      </i>
      <.icon
        :if={@kind == :stuck}
        name="hero-exclamation-circle-micro"
        class={["size-3 shrink-0", !@lit? && "text-stuck-ink"]}
      />
      <span>{@count}<span class={!@spell? && "sr-only"}>{" " <> @word}</span></span>
    </span>
    """
  end

  attr :id, :string, required: true
  attr :machine, :map, required: true

  attr :sheet, :string, required: true, doc: "the id of the sheet it opens"

  @doc "The gauge of a machine's line, drawn by `OnticWeb.MachineGauge`."
  # One fixed width, so a new reading never moves the counts.
  def gauge_button(assigns) do
    ~H"""
    <.button
      id={@id}
      type="button"
      intent={:tertiary}
      size="xs"
      phx-click={JS.toggle_attribute({"data-state", "open", "closed"}, to: "#" <> @sheet)}
      aria-haspopup="dialog"
      aria-controls={@sheet}
      aria-expanded="false"
      aria-label={"Show #{@machine.name} load, #{spoken(@machine.load)}"}
      class="h-7 w-16 shrink-0 flex-col items-stretch justify-center gap-0.75 px-1.75! text-caption! leading-none! aria-expanded:bg-hover max-desk:h-11 max-desk:w-20 max-desk:gap-1.5"
    >
      <span class="flex items-center justify-between">
        <.figure load={@machine.load} />
        <.icon name="hero-chevron-down-micro" class="size-3 shrink-0 text-icon" />
      </span>
      <.gauge :if={known?(@machine.load)} load={@machine.load} class="h-1 w-12 max-desk:w-16" />
    </.button>
    """
  end

  attr :load, :map, required: true
  attr :class, :any, default: nil

  defp figure(assigns) do
    ~H"""
    <span
      class={[
        "tabular-nums",
        tone(@load),
        if(@load && @load.band in [:warm, :hot], do: "font-semibold", else: "font-regular"),
        @class
      ]}
      data-load={if(@load, do: @load.band, else: :unknown)}
    >
      {if(known?(@load), do: times(@load) <> "×", else: "–")}
    </span>
    """
  end

  attr :load, :map, required: true
  attr :class, :any, default: nil

  # The figure beside it says the reading, so screen readers skip the drawing.
  defp gauge(assigns) do
    ~H"""
    <span aria-hidden="true" class={["relative block rounded-full bg-line-strong", @class]} data-gauge>
      <span
        class={["absolute inset-y-0 left-0 rounded-full", fill(@load.band)]}
        style={"width: #{along(@load.ratio)}%"}
        data-fill
      >
      </span>
      <span
        class="absolute -inset-y-0.5 w-0.5 -translate-x-1/2 bg-edge"
        style={"left: #{along(elem(HostLoad.limits(), 0))}%"}
        data-tick
      >
      </span>
    </span>
    """
  end

  attr :id, :string, required: true, doc: "the strip's"
  attr :machines, :map, required: true, doc: "machines/5's"

  @doc """
  The sheet each gauge opens, held by the browser so it shows on the tap. It
  stands apart from the strip: at the end of the rail and of /threads.
  """
  def sheets(assigns) do
    ~H"""
    <.sheet
      :for={m <- @machines.online}
      id={dom_id(@id, :sheet, m.name)}
      trigger={"#" <> dom_id(@id, :load, m.name)}
      anchor={"#" <> dom_id(@id, :load, m.name)}
      follow
      align={:start}
      width={:panel}
      detents={[:medium, :large]}
      pad={false}
      role="dialog"
      aria-labelledby={dom_id(@id, :title, m.name)}
    >
      <div class="grid min-h-0 content-start gap-3 overflow-y-auto overscroll-contain px-4 pb-safe-sheet max-desk:flex-1 desk:p-3.5">
        <.live_component
          module={MachineGauge}
          id={MachineGauge.id(@id, :sheet, m.name)}
          part={:sheet}
          strip={@id}
          machine={m}
        />
      </div>
    </.sheet>
    """
  end

  attr :strip, :string, required: true, doc: "the strip's id"
  attr :machine, :map, required: true

  @doc "What stands in a gauge's sheet, drawn by `OnticWeb.MachineGauge`."
  def reading(assigns) do
    ~H"""
    <div class="flex items-baseline justify-between gap-3">
      <h2
        id={dom_id(@strip, :title, @machine.name)}
        class="min-w-0 font-mono text-body font-semibold break-words text-ink"
      >
        {@machine.name}<span class="sr-only"> load</span>
      </h2>
      <.figure load={@machine.load} class="shrink-0 text-lead" />
    </div>
    <div :if={known?(@machine.load)} aria-hidden="true" class="grid gap-1.5">
      <.gauge load={@machine.load} class="h-2" />
      <div class="relative flex justify-between text-caption text-graphite tabular-nums">
        <span>0</span>
        <span
          class="absolute -translate-x-1/2"
          style={"left: #{along(elem(HostLoad.limits(), 0))}%"}
          phx-no-format
        >{limit(0)}</span>
        <span>{limit(1)}</span>
      </div>
    </div>
    <div :if={known?(@machine.load)} class="grid gap-2">
      <div class="flex items-baseline justify-between gap-3">
        <h3 class="text-meta font-semibold text-ink">Load average</h3>
        <span class="text-meta text-graphite tabular-nums">{cores(@machine.load.cores)}</span>
      </div>
      <dl class="grid gap-1 text-meta">
        <div :for={{span, load} <- averages(@machine.load)} class="flex justify-between gap-3">
          <dt class="text-graphite">{span}</dt>
          <dd class="text-ink tabular-nums">{decimals(load)}</dd>
        </div>
      </dl>
    </div>
    <p :if={not known?(@machine.load)} class="text-meta text-graphite">
      No load reading from this machine.
    </p>
    <.live_component
      module={HostMeters}
      id={HostMeters.id(@strip, @machine.name)}
      dom_id={dom_id(@strip, :meters, @machine.name)}
      machine={@machine.name}
      load?={not known?(@machine.load)}
    />
    <div
      class="flex flex-wrap items-center gap-x-2 gap-y-1 border-t border-line pt-3 text-meta text-ink-2 tabular-nums"
      data-agents
    >
      <%= for {{kind, word}, i} <- Enum.with_index(signals()) do %>
        <span :if={i > 0} aria-hidden="true" class="text-graphite">·</span>
        <.signal kind={kind} count={@machine[kind]} word={word} lit?={@machine[kind] == 0} spell? />
      <% end %>
    </div>
    """
  end

  # An older release may leave out the longer averages.
  defp averages(load) do
    for {span, value} <- [
          {"1 minute", load.load1},
          {"5 minutes", load.load5},
          {"15 minutes", load.load15}
        ],
        value,
        do: {span, value}
  end

  defp cores(1), do: "1 logical core"
  defp cores(n), do: "#{n} logical cores"

  defp known?(load), do: load != nil and load.load1 != nil

  # How far along the bar a load stands, which is full where work waits.
  defp along(ratio) do
    {_busy, waits} = HostLoad.limits()
    min(Float.round(ratio / waits * 100, 1), 100.0)
  end

  defp limit(n), do: "#{HostLoad.limits() |> elem(n) |> round()}×"

  defp tone(%{band: :hot}), do: "text-stuck-ink"
  defp tone(%{band: :warm}), do: "text-ink"
  defp tone(_calm), do: "text-graphite"

  defp fill(:hot), do: "bg-stuck-ink"
  defp fill(:warm), do: "bg-ink"
  defp fill(_calm), do: "bg-graphite"

  # Cut, not rounded: 1.996 reads 1.99 in the calm band, never 2.00.
  defp times(%{ratio: ratio}), do: decimals(trunc(Float.round(ratio * 100, 6)) / 100)

  defp spoken(load) do
    if known?(load) do
      figure = load |> times() |> String.trim_trailing("0") |> String.trim_trailing(".")
      "#{figure} times core count"
    else
      "no reading"
    end
  end

  defp decimals(n), do: :erlang.float_to_binary(n, decimals: 2)
end
