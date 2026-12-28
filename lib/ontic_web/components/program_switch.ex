defmodule OnticWeb.ProgramSwitch do
  @moduledoc """
  The switch of one program on Settings, Profiles and models
  (ontic.platform.enabled_harnesses). It reads as `OnticWeb.OwnServersSwitch` does, and
  sends `switch-program` with the `harness` and `program` on or off.
  """
  use OnticWeb, :html

  attr :program, :map, required: true, doc: "one of Ontic.Instances.Harnesses.states/0"

  def program_switch(assigns) do
    ~H"""
    <.segmented
      id={"program-#{@program.harness}"}
      label={"Use " <> harness_text(@program.harness)}
      name="program"
      value={if @program.pick == :off, do: "off", else: "on"}
      on_pick="switch-program"
      phx-value-harness={@program.harness}
      options={[%{value: "off", label: "Off"}, %{value: "on", label: "On"}]}
      size="sm"
    />
    """
  end
end
