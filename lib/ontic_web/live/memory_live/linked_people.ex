defmodule OnticWeb.MemoryLive.LinkedPeople do
  @moduledoc """
  The people of one linked machine on /memory (ontic.web.shell.req.linked_merge), drawn as those
  here (`OnticWeb.MemoryLive.People`). It asks that machine through `OnticWeb.MemoryThings` when it
  opens and when a filter changes.
  """
  use OnticWeb, :live_component

  import OnticWeb.MemoryLive.Linked, only: [asking: 1, away: 1]

  alias OnticWeb.MemoryLive.People
  alias OnticWeb.MemoryThings

  @impl Phoenix.LiveComponent
  def mount(socket),
    do: {:ok, assign(socket, wanted: nil, people: nil, next: nil, error: nil, busy?: false)}

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    wanted = Map.take(assigns, [:machine, :q, :domain, :writes])

    if wanted == socket.assigns.wanted,
      do: {:ok, socket},
      else:
        {:ok,
         socket
         |> assign(Map.take(assigns, [:id, :machine, :q, :domain]))
         |> assign(wanted: wanted, people: nil, next: nil)
         |> read()}
  end

  defp read(socket, from \\ nil) do
    %{machine: machine, q: q, domain: domain} = socket.assigns

    socket
    |> assign(busy?: true, error: nil)
    |> start_async(:read, fn ->
      {from, MemoryThings.people(machine, q: q, domain: domain, after: from)}
    end)
  end

  @impl Phoenix.LiveComponent
  def handle_async(:read, {:ok, {from, {:ok, page}}}, socket) do
    before = if from, do: socket.assigns.people, else: []
    people = before ++ Enum.map(page.people, &Map.put(&1, :href, href(&1, socket.assigns)))
    {:noreply, assign(socket, people: people, next: page.next, busy?: false)}
  end

  def handle_async(:read, {:ok, {_from, {:error, why}}}, socket),
    do: {:noreply, assign(socket, error: why, busy?: false)}

  def handle_async(:read, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, error: "That did not work. Try again.", busy?: false)}

  # An empty domain is all of them, also with one in focus.
  defp href(person, %{machine: machine, domain: domain}),
    do: ~p"/memory?#{%{instance: machine, subject: person.id, domain: domain}}"

  @impl Phoenix.LiveComponent
  def handle_event("more", _params, %{assigns: %{next: next}} = socket),
    do: {:noreply, if(next, do: read(socket, next), else: socket)}

  def handle_event("retry", _params, socket), do: {:noreply, read(socket)}

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={@id} class="min-w-0">
      <%= cond do %>
        <% @error -> %>
          <.away why={@error} target={@myself} />
        <% @people == nil -> %>
          <.asking machine={@machine} />
        <% true -> %>
          <People.view
            people={@people}
            empty={"#{@machine} has no people that match."}
            more?={@next != nil}
            more="more"
            target={@myself}
            busy?={@busy?}
          />
      <% end %>
    </div>
    """
  end
end
