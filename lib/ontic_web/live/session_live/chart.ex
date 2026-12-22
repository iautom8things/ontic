defmodule OnticWeb.SessionLive.Chart do
  @moduledoc false
  use OnticWeb, :live_component

  # Keep only the chart interactive after the streamed turn leaves the reader.
  @impl Phoenix.LiveComponent
  def update(%{entry: entry}, socket) do
    {:ok,
     socket
     |> assign(:entry, entry)
     |> assign_new(:mode, fn -> entry.mode end)
     |> assign_new(:expanded, fn -> false end)}
  end

  @impl Phoenix.LiveComponent
  def handle_event("part_view", %{"mode" => mode}, socket) when mode in ["chart", "table"] do
    if mode == socket.assigns.mode,
      do: {:noreply, socket},
      else: {:noreply, assign(socket, mode: mode, expanded: false)}
  end

  def handle_event("part_expand", _, socket),
    do: {:noreply, update(socket, :expanded, &(!&1))}

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={@entry.id <> "-reader"}>
      <OnticWeb.PartComponents.part
        entry={Map.merge(@entry, %{mode: @mode, show_all: @expanded})}
        reader
        target={@myself}
      />
    </div>
    """
  end
end
