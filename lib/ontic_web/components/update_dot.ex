defmodule OnticWeb.UpdateDot do
  @moduledoc "Keep both Settings indicators current without re-rendering the shell."
  use OnticWeb, :live_component

  @impl Phoenix.LiveComponent
  def mount(socket),
    do: {:ok, assign(socket, available: Ontic.Updates.snapshot().phase == :available)}

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <span id={@id} class="contents">
      <span
        :if={@available}
        data-update-available
        title="Update available"
        class={[
          "block size-2 rounded-full bg-live ring-2 ring-canvas",
          @id == "rail-update" && "absolute top-1 right-1"
        ]}
      >
        <span class="sr-only">Update available</span>
      </span>
    </span>
    """
  end
end
