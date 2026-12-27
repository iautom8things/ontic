defmodule OnticWeb.MachineLoad do
  @moduledoc """
  How busy a machine is, as one figure beside its name where work is given to one:
  its load against its cores, as the machine strip shows it (`OnticWeb.MachineStrip`).
  A machine whose load is unknown draws nothing.
  """
  use OnticWeb, :html

  alias Ontic.Fleet.{Remote, Store}
  alias Ontic.Ops.HostLoad

  @auto "Auto"

  @doc "The value of the choice that names no machine. No machine can have this name."
  @spec auto() :: String.t()
  def auto, do: @auto

  @doc "The load of the machine `name` as \"0.42×\", or nil."
  @spec text(String.t()) :: String.t() | nil
  def text(name) do
    case of(name) do
      # Cut, not rounded, as the strip does: 0.996 reads 0.99, never 1.00.
      %{ratio: ratio} when is_number(ratio) ->
        :erlang.float_to_binary(trunc(Float.round(ratio * 100, 6)) / 100, decimals: 2) <> "×"

      _unknown ->
        nil
    end
  end

  defp of(name) do
    if name == Ontic.Instances.name(),
      do: HostLoad.current(),
      else: name |> Store.get() |> Remote.host_load()
  end

  attr :name, :string, required: true

  def machine_load(assigns) do
    assigns = assign(assigns, text: text(assigns.name), band: (of(assigns.name) || %{})[:band])

    ~H"""
    <span
      :if={@text}
      data-load={@band}
      class={[
        "ml-auto shrink-0 pl-3 text-meta tabular-nums",
        case @band do
          :hot -> "font-semibold text-stuck-ink"
          :warm -> "font-semibold text-ink"
          _calm -> "font-regular text-graphite"
        end
      ]}
    >
      <span class="sr-only">load </span>{@text}
    </span>
    """
  end
end
