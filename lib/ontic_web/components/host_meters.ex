defmodule OnticWeb.HostMeters do
  @moduledoc """
  The meters of one machine in one place of a page, drawn by
  `OnticWeb.Components.HostTelemetry`. A component of its own, as `OnticWeb.MachineGauge` is,
  so a reading every 5 seconds leaves the page around it alone.

  The browser says when the meters are in sight and the page is in front, and only then is
  the machine read for them (`Ontic.Ops.HostTelemetry.watch/3`). A linked machine with an older
  Ontic draws nothing here.

  With `section` it is the Machine section of a thread's workbench, under a heading of its
  own. It starts as one line while something waits there (`waits?`), until they pick.
  With `away?` the machine is out of reach, and its last figures are grey and alarm nobody.
  """
  use OnticWeb, :live_component

  alias Ontic.Fleet.{Remote, Store}
  alias Ontic.Ops.{HostLoad, HostTelemetry}
  alias OnticWeb.Components.HostTelemetry, as: Meters
  alias OnticWeb.DomainFocus

  @places ~w(rail-machines threads-machines instances peer-sheet thread)

  @doc "The component's id for the machine `name` in `place`, one of its fixed places."
  @spec id(String.t(), String.t()) :: String.t()
  def id(place, name), do: "#{place}-meters-of-#{name}"

  @doc "Whether there is anything to draw for `machine`. An older linked one tells nothing."
  @spec any?(String.t()) :: boolean()
  def any?(machine),
    do: machine == Ontic.Instances.name() or HostTelemetry.linked(machine) != nil

  @doc "Hands every place on the page in `pid` a new reading of `machine`, a name or `:here`."
  @spec reload(pid(), :here | String.t(), HostTelemetry.t()) :: :ok
  def reload(pid, machine, reading) do
    name = if machine == :here, do: Ontic.Instances.name(), else: machine
    for place <- @places, do: send_update(pid, __MODULE__, id: id(place, name), reading: reading)
    :ok
  end

  @impl Phoenix.LiveComponent
  def mount(socket),
    do:
      {:ok,
       assign(socket,
         reading: nil,
         looks?: false,
         section: false,
         waits?: false,
         away?: false,
         compact?: nil,
         class: nil
       )}

  # Out of sight it keeps what it drew, and reads anew when it shows.
  @impl Phoenix.LiveComponent
  def update(%{reading: reading}, %{assigns: %{looks?: true}} = socket),
    do: {:ok, draw(socket, reading)}

  def update(%{reading: _unseen}, socket), do: {:ok, socket}

  def update(assigns, socket) do
    socket = assign(socket, assigns)
    here? = assigns.machine == Ontic.Instances.name()
    {:ok, socket |> assign(here?: here?) |> draw(last(here?, assigns.machine))}
  end

  @impl Phoenix.LiveComponent
  def handle_event("look", %{"on" => true}, socket) do
    %{here?: here?, machine: machine, id: id} = socket.assigns
    HostTelemetry.watch(if(here?, do: :here, else: machine), {self(), id})
    {:noreply, socket |> assign(looks?: true) |> draw(last(here?, machine))}
  end

  def handle_event("look", _gone, socket) do
    HostTelemetry.unwatch({self(), socket.assigns.id})
    {:noreply, assign(socket, looks?: false)}
  end

  def handle_event("compact", %{"on" => on}, socket),
    do: {:noreply, assign(socket, compact?: on == "true")}

  defp last(true, _machine), do: HostTelemetry.current()
  defp last(false, machine), do: HostTelemetry.linked(machine)

  defp draw(socket, nil), do: assign(socket, reading: nil, load: nil)

  defp draw(%{assigns: %{here?: here?, machine: machine}} = socket, reading) do
    load = if here?, do: HostLoad.current(), else: machine |> Store.get() |> Remote.host_load()
    focus = DomainFocus.get()

    working =
      reading.working && Enum.filter(reading.working, &DomainFocus.matches?(&1.domain, focus))

    assign(socket, reading: %{reading | working: working}, load: load)
  end

  # Until they pick, it makes room for what waits.
  defp compact?(%{section: false}), do: false
  defp compact?(%{compact?: nil, waits?: waits?}), do: waits?
  defp compact?(%{compact?: compact?}), do: compact?

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={@dom_id} class={["min-w-0", @class, if(@reading, do: "grid gap-3", else: "hidden")]}>
      <div
        :if={@reading}
        id={@dom_id <> "-look"}
        phx-hook=".Look"
        phx-target={@myself}
        class="grid min-w-0 gap-3"
      >
        <Meters.section_head
          :if={@section}
          id={@dom_id}
          machine={@machine}
          reading={@reading}
          load={@load}
          away?={@away?}
          compact?={compact?(assigns)}
          target={@myself}
        />
        <Meters.telemetry
          :if={!compact?(assigns)}
          id={@dom_id}
          machine={@machine}
          here?={@here?}
          reading={@reading}
          load={@load}
          away?={@away?}
        />
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".Look">
        // Says so again every 30 seconds, since the server forgets who says nothing for 75.
        export default {
          mounted() {
            this.on = false
            this.tell = () => {
              const on = this.near && !document.hidden
              if (on === this.on) return
              this.on = on
              clearInterval(this.again)
              if (on) this.again = setInterval(() => this.say(true), 30_000)
              this.say(on)
            }
            this.say = on => this.pushEventTo(this.el, "look", {on})
            this.io = new IntersectionObserver(seen => {
              this.near = seen[seen.length - 1].isIntersecting
              this.tell()
            })
            this.io.observe(this.el)
            // Agents come and go, so the sheet around it makes room again.
            let tall = 0
            this.size = new ResizeObserver(() => {
              if (this.el.offsetHeight === tall) return
              tall = this.el.offsetHeight
              this.el.closest(".o-sheet")?.dispatchEvent(new CustomEvent("overlay:layout"))
            })
            this.size.observe(this.el)
            document.addEventListener("visibilitychange", this.tell)
          },
          // The server's side is new and knows of nobody.
          reconnected() {
            this.on = false
            clearInterval(this.again)
            this.tell()
          },
          destroyed() {
            clearInterval(this.again)
            this.io.disconnect()
            this.size.disconnect()
            document.removeEventListener("visibilitychange", this.tell)
          },
        }
      </script>
    </div>
    """
  end
end
