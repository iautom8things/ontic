defmodule OnticWeb.MachineGauge do
  @moduledoc """
  The load of one machine in a `OnticWeb.MachineStrip`: its gauge, or what stands in the
  gauge's sheet. A component of its own, since the browser draws a whole component again for
  any change in it. So a new reading, up to one every 10 seconds, leaves the sidebar around
  it alone.
  """
  use OnticWeb, :live_component

  alias Ontic.Ops.HostLoad
  alias OnticWeb.MachineStrip

  @doc "The component's id, for one `part` of the machine `name` in the strip `strip`."
  @spec id(String.t(), :button | :sheet, String.t()) :: String.t()
  def id(strip, part, name), do: "#{strip}-#{part}-load-of-#{name}"

  @doc "Hands both parts of the machine `name` on the page in `pid` a new reading."
  @spec reload(pid(), String.t(), String.t(), HostLoad.t()) :: :ok
  def reload(pid, strip, name, load) do
    for part <- [:button, :sheet],
        do: send_update(pid, __MODULE__, id: id(strip, part, name), load: load)

    :ok
  end

  @impl Phoenix.LiveComponent
  def update(%{load: load}, socket),
    do: {:ok, update(socket, :machine, &%{&1 | load: load})}

  # The page around it can be drawn again with a reading from before the last one.
  def update(%{machine: machine} = assigns, socket) do
    given = machine.load

    machine =
      case socket.assigns do
        %{given: ^given, machine: %{load: newer}} -> %{machine | load: newer}
        _first_or_new -> machine
      end

    {:ok, socket |> assign(assigns) |> assign(given: given, machine: machine)}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div class="contents">
      <MachineStrip.gauge_button
        :if={@part == :button}
        id={MachineStrip.dom_id(@strip, :load, @machine.name)}
        sheet={MachineStrip.dom_id(@strip, :sheet, @machine.name)}
        machine={@machine}
      />
      <MachineStrip.reading :if={@part == :sheet} strip={@strip} machine={@machine} />
    </div>
    """
  end
end
