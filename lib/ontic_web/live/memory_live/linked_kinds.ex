defmodule OnticWeb.MemoryLive.LinkedKinds do
  @moduledoc """
  The kinds and link kinds of one linked machine on /memory (ontic.web.shell.req.linked_kinds),
  drawn as those here (`OnticWeb.MemoryLive.Kinds`). It asks that machine through
  `OnticWeb.MemoryKinds` when it opens and after each tap.
  """
  use OnticWeb, :live_component

  import OnticWeb.MemoryLive.Linked, only: [asking: 1, away: 1, said: 1]

  alias OnticWeb.MemoryKinds
  alias OnticWeb.MemoryLive.Kinds

  @asks ~w(approve-kind reject-kind approve-link-kind reject-link-kind)

  @impl Phoenix.LiveComponent
  def mount(socket),
    do: {:ok, assign(socket, machine: nil, schema: nil, error: nil, busy?: false, said: nil)}

  @impl Phoenix.LiveComponent
  def update(%{machine: machine} = assigns, socket) do
    changed? = machine != socket.assigns.machine
    socket = assign(socket, Map.take(assigns, [:id, :machine, :glyphs]))
    {:ok, if(changed?, do: socket |> assign(schema: nil, said: nil) |> read(), else: socket)}
  end

  defp read(%{assigns: %{machine: machine}} = socket) do
    socket
    |> assign(busy?: true, error: nil)
    |> start_async(:read, fn -> MemoryKinds.read(machine) end)
  end

  @impl Phoenix.LiveComponent
  def handle_async(:read, {:ok, {:ok, schema}}, socket),
    do: {:noreply, assign(socket, schema: schema, busy?: false)}

  # Nothing that was read before stays.
  def handle_async(:read, {:ok, {:error, why}}, socket),
    do: {:noreply, assign(socket, schema: nil, error: why, busy?: false)}

  def handle_async(:tap, {:ok, {tap, {:ok, done}}}, socket) do
    undo = done.change && %{ask: "undo", of: tap.ask, key: tap.key, change: done.change}
    {:noreply, socket |> assign(said: %{text: done.text, undo: undo}) |> read()}
  end

  def handle_async(:tap, {:ok, {_tap, {:error, why}}}, socket),
    do: {:noreply, socket |> assign(said: %{text: why, undo: nil}) |> read()}

  def handle_async(_name, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, busy?: false, error: "That did not work. Try again.")}

  @impl Phoenix.LiveComponent
  def handle_event("retry", _params, socket), do: {:noreply, read(socket)}

  def handle_event("undo", _params, %{assigns: %{said: %{undo: %{} = undo}}} = socket),
    do: {:noreply, send_tap(socket, undo)}

  def handle_event(ask, %{"key" => key}, socket) when ask in @asks do
    case shown(socket.assigns.schema, ask, key) do
      nil -> {:noreply, socket}
      kind -> {:noreply, send_tap(socket, %{ask: ask, key: key, seen: kind.updated_at})}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp shown(nil, _ask, _key), do: nil

  defp shown(schema, ask, key) when ask in ~w(approve-kind reject-kind),
    do: Enum.find(schema.proposed_kinds ++ schema.declined_kinds, &(&1.key == key))

  defp shown(schema, _ask, key),
    do: Enum.find(schema.proposed_links ++ schema.declined_links, &(&1.key == key))

  # One tap goes out at a time, and none twice.
  defp send_tap(%{assigns: %{busy?: true}} = socket, _tap), do: socket

  defp send_tap(%{assigns: %{machine: machine}} = socket, tap) do
    socket
    |> assign(busy?: true, said: nil)
    |> start_async(:tap, fn -> {tap, MemoryKinds.act(machine, tap)} end)
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={@id} class="min-w-0">
      <.said said={@said} target={@myself} />
      <%= cond do %>
        <% @error -> %>
          <.away why={@error} target={@myself} />
        <% @schema == nil -> %>
          <.asking machine={@machine} />
        <% true -> %>
          <Kinds.view schema={@schema} glyphs={@glyphs} target={@myself} busy?={@busy?} />
      <% end %>
    </div>
    """
  end
end
