defmodule OnticWeb.MachineStrip do
  @moduledoc """
  The machines that run the owner's agents (ontic.web.shell.req.machine_strip),
  one line each under the rail's focus strip and at the top of /threads: the
  machine's name, how many agents run, wait on the owner and are stuck there,
  and its CPU load against its cores. A zero count draws nothing, and a machine
  whose release sends no load draws none.

  A tap on a machine keeps only its rows in the list, and a second tap brings
  the rest back. Machines out of reach fold into one quiet "1 offline" that
  opens /instances.

  `machines/4` works the lines out from what the list already read, so the
  strip and the rows under it always agree and drawing it reads nothing.
  """
  use OnticWeb, :html

  alias Ontic.Agents.Presence
  alias Ontic.Fleet.Remote
  alias Ontic.Ops.HostLoad

  @type machine :: %{
          name: String.t(),
          local?: boolean(),
          load: HostLoad.t() | nil,
          running: non_neg_integer(),
          blocked: non_neg_integer(),
          stuck: non_neg_integer()
        }

  @type t :: %{online: [machine()], offline: [String.t()]}

  @doc """
  This machine, then each peer that is online, with the counts of `rows` (this
  machine's, after the domain focus) and `agents` (`Ontic.Fleet.Remote.agents/1`,
  after the focus too), and the names of the peers out of reach. `peers` are
  `OnticWeb.Rail.peer_state/2`'s and `load` is `Ontic.Ops.HostLoad.current/0`'s.
  A worker stuck for longer than the inbox keeps is not counted, as it is not
  listed there.
  """
  @spec machines([map()], [map()], [map()], HostLoad.t() | nil) :: t()
  def machines(rows, agents, peers, load) do
    {online, away} =
      peers |> Enum.filter(&(&1[:enabled] != false)) |> Enum.split_with(&(not Remote.down?(&1)))

    here = Enum.flat_map(rows, &[&1 | &1[:threads] || []])
    local = machine(Ontic.Instances.name(), true, load, here)
    by_name = Enum.group_by(agents, & &1.instance)

    %{
      online: [
        local | for(p <- online, do: machine(p.name, false, p[:host_load], by_name[p.name] || []))
      ],
      offline: Enum.map(away, & &1.name)
    }
  end

  defp machine(name, local?, load, rows) do
    now = DateTime.utc_now()
    rows = Enum.reject(rows, &(Presence.recency(&1, now: now) == :stale_stuck))
    count = fn presence -> Enum.count(rows, &(&1.presence == presence)) end

    %{
      name: name,
      local?: local?,
      load: load,
      running: count.(:working),
      blocked: count.(:waiting),
      stuck: count.(:stuck)
    }
  end

  @doc "The machine picked, or nil once it is no longer online, so a filter never hides the way out of it."
  @spec picked(String.t() | nil, t()) :: String.t() | nil
  def picked(nil, _machines), do: nil
  def picked(name, %{online: online}), do: if(Enum.any?(online, &(&1.name == name)), do: name)

  attr :id, :string, required: true
  attr :machines, :map, required: true, doc: "machines/4's"
  attr :picked, :string, default: nil
  attr :target, :any, default: nil
  attr :class, :any, default: nil

  def strip(assigns) do
    ~H"""
    <div id={@id} role="group" aria-label="Machines" class={["@container grid", @class]}>
      <.button
        :for={m <- @machines.online}
        id={"#{@id}-#{m.name}"}
        type="button"
        intent={:tertiary}
        size="xs"
        pressed={@picked == m.name}
        phx-click="pick_machine"
        phx-value-name={m.name}
        phx-target={@target}
        data-machine={m.name}
        class="group/machine w-full justify-start gap-2 px-2 font-regular!"
      >
        <.icon
          name={if(@picked == m.name, do: "hero-x-mark-micro", else: "hero-server-stack-micro")}
          class={["size-3.5 shrink-0", @picked != m.name && "text-icon"]}
        />
        <span class={[
          "min-w-0 shrink truncate font-mono text-caption",
          @picked != m.name && "text-ink"
        ]}>
          {m.name}
        </span>
        <.signals machine={m} lit?={@picked == m.name} />
        <.load :if={m.load && m.load.load1} load={m.load} lit?={@picked == m.name} />
      </.button>
      <.button
        :if={@machines.offline != []}
        id={"#{@id}-offline"}
        navigate="/instances"
        intent={:tertiary}
        size="xs"
        class="w-full justify-start gap-2 px-2 text-caption! font-regular!"
        title={Enum.join(@machines.offline, ", ")}
      >
        <.icon name="hero-signal-slash-micro" class="size-3.5 shrink-0 text-icon" />
        <span class="text-graphite">{length(@machines.offline)} offline</span>
      </.button>
    </div>
    """
  end

  attr :machine, :map, required: true
  attr :lit?, :boolean, required: true

  # Each count has a shape of its own, so none rests on its color. With all
  # three on one line the words give way to screen readers.
  defp signals(assigns) do
    m = assigns.machine
    shown = Enum.count([m.running, m.blocked, m.stuck], &(&1 > 0))
    assigns = assign(assigns, word: if(shown > 2, do: "@max-sm:sr-only"))

    ~H"""
    <span class={[
      "flex min-w-0 flex-1 items-center justify-end gap-2 overflow-hidden text-caption tabular-nums",
      !@lit? && "text-ink-2"
    ]}>
      <span :if={@machine.running > 0} class="flex shrink-0 items-center gap-1" data-running>
        <i
          aria-hidden="true"
          class={["size-1.75 rounded-round", if(@lit?, do: "bg-current", else: "bg-live")]}
        >
        </i>
        <span>{@machine.running}<span class={@word}> run</span></span>
      </span>
      <span :if={@machine.blocked > 0} class="flex shrink-0 items-center gap-1" data-blocked>
        <i
          aria-hidden="true"
          class={[
            "size-2 rotate-45 rounded-2xs border-[1.5px]",
            if(@lit?, do: "border-current", else: "border-turn-ink")
          ]}
        >
        </i>
        <span>{@machine.blocked}<span class={@word}> blocked</span></span>
      </span>
      <span :if={@machine.stuck > 0} class="flex shrink-0 items-center gap-1" data-stuck>
        <.icon
          name="hero-exclamation-circle-micro"
          class={["size-3", !@lit? && "text-stuck-ink"]}
        />
        <span>{@machine.stuck}<span class={@word}> stuck</span></span>
      </span>
    </span>
    """
  end

  attr :load, :map, required: true
  attr :lit?, :boolean, required: true

  # The load holds one width, so a new reading never moves the counts.
  defp load(assigns) do
    ~H"""
    <span
      class={[
        "min-w-13 shrink-0 text-right font-mono text-caption tabular-nums",
        !@lit? && tone(@load.band),
        @load.band in [:warm, :hot] && "font-semibold"
      ]}
      data-load={@load.band}
      title={"CPU load #{one(@load.load1)} on #{@load.cores} cores"}
    >
      <span class="sr-only">CPU load </span>{one(@load.load1)}/{@load.cores}c<span
        :if={@load.band == :hot}
        class="sr-only"
      >, over capacity</span>
    </span>
    """
  end

  defp tone(:hot), do: "text-stuck-ink"
  defp tone(:warm), do: "text-ink"
  defp tone(_calm), do: "text-graphite"

  defp one(load) when load >= 100, do: Integer.to_string(round(load))
  defp one(load), do: :erlang.float_to_binary(load / 1, decimals: 1)
end
