defmodule OnticWeb.HostMeters do
  @moduledoc """
  The meters of one machine in one place of a page, drawn by
  `OnticWeb.Components.HostTelemetry`. A component of its own, as `OnticWeb.MachineGauge` is,
  so a reading every 5 seconds leaves the page around it alone.

  The browser says when the meters are in sight and the page is in front, and only then is
  the machine read for them (`Ontic.Ops.HostTelemetry.watch/3`). A linked machine with an older
  Ontic draws nothing here.
  """
  use OnticWeb, :live_component

  alias Ontic.Fleet.{Remote, Store}
  alias Ontic.Ops.{HostLoad, HostTelemetry}
  alias OnticWeb.Components.HostTelemetry, as: Meters
  alias OnticWeb.DomainFocus

  @places ~w(rail-machines threads-machines instances peer-sheet)

  @doc "The component's id for the machine `name` in `place`, one of its fixed places."
  @spec id(String.t(), String.t()) :: String.t()
  def id(place, name), do: "#{place}-meters-of-#{name}"

  @doc "Hands every place on the page in `pid` a new reading of `machine`, a name or `:here`."
  @spec reload(pid(), :here | String.t(), HostTelemetry.t()) :: :ok
  def reload(pid, machine, reading) do
    name = if machine == :here, do: Ontic.Instances.name(), else: machine
    for place <- @places, do: send_update(pid, __MODULE__, id: id(place, name), reading: reading)
    :ok
  end

  @impl Phoenix.LiveComponent
  def mount(socket), do: {:ok, assign(socket, reading: nil, looks?: false)}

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

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={@dom_id} class="grid min-w-0 gap-3 empty:hidden">
      <div
        :if={@reading}
        id={@dom_id <> "-look"}
        phx-hook=".Look"
        phx-target={@myself}
        class="grid min-w-0 gap-3"
      >
        <Meters.telemetry
          id={@dom_id}
          machine={@machine}
          here?={@here?}
          reading={@reading}
          load={@load}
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
