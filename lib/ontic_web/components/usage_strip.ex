defmodule OnticWeb.UsageStrip do
  @moduledoc """
  The usage rings in the toolbar and in More (ontic.web.shell.req.ring_machine).

  The shell pushes this machine's focused readings (`profiles`). In the toolbar
  the rail says whose rings to draw: `machine` is a linked machine's name, of the
  open thread or picked in the strip, with its logins in `theirs`, or nil for this
  one. An open linked thread pushes the same logins with its own first (`linked`).
  The two are kept apart, so neither undoes the other. While linked machines exist
  (`cap?`) a cap names the machine above the rings, and `away` says in its tooltip
  when one out of reach was last heard. With no rings an open linked thread's Usage icon
  opens Inspector Usage, and a picked machine has none, since /usage is this machine's. An account signed in under two profiles
  is one ring and one login in the count (`Ontic.Logins.one_reading_each/2`).

  The rings keep one order, by program and then account, whatever order the readings
  came in and whichever of an account's profiles stands for it. The open thread's login
  alone leaves its place, for the first one.
  """
  use OnticWeb, :live_component

  alias Ontic.Logins

  @impl Phoenix.LiveComponent
  def mount(socket),
    do:
      {:ok,
       assign(socket,
         profiles: [],
         active: nil,
         linked: nil,
         machine: nil,
         theirs: [],
         away: nil,
         cap?: false
       )}

  @impl Phoenix.LiveComponent
  def render(%{placement: :more} = assigns) do
    # More's rings open this machine's Usage page, so it shows none of theirs.
    rings = if assigns.linked, do: [], else: in_order(assigns.profiles, assigns.active)
    assigns = assign(assigns, :rings, rings)

    ~H"""
    <div
      id={@id}
      class={[
        "flex min-w-0 shrink-0 overflow-x-auto overscroll-contain px-2",
        @rings != [] && "pb-2"
      ]}
    >
      <OnticWeb.Inspector.rings profiles={@rings} placement={:more} />
    </div>
    """
  end

  def render(assigns) do
    {rings, opens, active} = whose(assigns)
    assigns = assign(assigns, rings: in_order(rings, active), opens: opens, lit: active)

    ~H"""
    <%!-- The box draws nothing, so the bar itself shares out a low window: the
         rings give way first, down to one, and then the places. The room left over
         goes under the rings, so one login more or less moves none above it. --%>
    <div class="contents">
      <.cap
        :if={@cap?}
        name={@machine || Ontic.Instances.name()}
        count={length(@rings)}
        away={@machine && @away}
      />
      <div
        id={@id}
        class={[
          "mb-auto flex w-full flex-col items-center",
          if(@rings == [],
            do: "shrink-0",
            else:
              "min-h-14 shrink-9999 gap-1 overflow-y-auto overscroll-contain border-line py-1.5 scrollbar-hidden *:shrink-0"
          ),
          @rings != [] && if(@cap?, do: "border-b", else: "border-y")
        ]}
      >
        <.icon_button
          :if={@rings == [] and is_nil(@machine)}
          id="toolbar-usage"
          label="Usage"
          title="Usage"
          icon={OnticWeb.Nav.place(:usage).icon}
          navigate="/usage"
          tone={if @current, do: :primary, else: :quiet}
        />
        <.icon_button
          :if={@rings == [] and @machine != nil and @opens == :thread}
          id="toolbar-usage"
          label={"Usage on #{@machine}"}
          title={"Usage on #{@machine}"}
          icon={OnticWeb.Nav.place(:usage).icon}
          phx-click="inspect_tab"
          phx-value-tab="usage"
          tone={:quiet}
        />
        <OnticWeb.Inspector.rings
          profiles={@rings}
          placement={@opens}
          active={@lit}
        />
      </div>
    </div>
    """
  end

  # Each account once, by program and then account. A login with no known account goes by
  # its own name, after the others of its program.
  defp in_order(readings, active) do
    readings
    |> Logins.one_reading_each(active)
    |> Enum.sort_by(fn reading ->
      {harness, profile} = Logins.pair(reading)
      key = reading[:key]
      {Enum.find_index(harness_keys(), &(&1 == harness)), is_nil(key), key || profile}
    end)
  end

  # The rings, what a tap on one opens, and the login the open thread runs on.
  defp whose(%{machine: nil, placement: :thread} = assigns),
    do: {assigns.profiles, :thread, assigns.active}

  defp whose(%{machine: nil} = assigns), do: {assigns.profiles, assigns.placement, nil}

  # A linked thread whose machine shares it no more: no ring, and no Usage to open.
  defp whose(%{machine: machine, linked: %{machine: machine, active: nil}}),
    do: {[], :linked, nil}

  defp whose(%{machine: machine, linked: %{machine: machine} = linked}),
    do: {linked.profiles, :thread, linked.active}

  defp whose(assigns), do: {assigns.theirs, :linked, nil}

  attr :name, :string, required: true
  attr :count, :integer, required: true
  attr :away, :string, default: nil

  # The exact name, on as many lines as it needs, and how many rings are drawn. A phone on its
  # side gives that room to the places, and each ring still names its machine to a reader.
  defp cap(assigns) do
    logins =
      case assigns.count do
        0 -> nil
        1 -> "1 login"
        count -> "#{count} logins"
      end

    words = Enum.reject([assigns.name, logins, assigns.away], &is_nil/1)

    # A line takes 7 letters of the code font. A name breaks at its hyphens, never in a word
    # that the narrower font still fits.
    longest = assigns.name |> String.split("-") |> Enum.map(&String.length/1) |> Enum.max()

    assigns =
      assign(assigns,
        logins: logins,
        title: Enum.join(words, ", "),
        font: if(longest > 7, do: "font-sans tracking-tight", else: "font-mono")
      )

    ~H"""
    <div
      id="toolbar-machine"
      role="group"
      title={@title}
      aria-label={@title}
      data-machine-cap={@name}
      class="w-full shrink-0 border-t border-line px-px pt-1.5 text-center text-caption text-ink-2 phone-side:hidden"
    >
      <span class={["block text-code leading-tight wrap-anywhere", @font]}>{@name}</span>
      <span
        :if={@logins}
        class="block text-code leading-tight whitespace-nowrap text-graphite tabular-nums"
      >
        {@logins}
      </span>
    </div>
    """
  end
end
