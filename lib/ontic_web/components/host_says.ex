defmodule OnticWeb.HostSays do
  @moduledoc """
  Under the Host of an agent: what a pick of another machine does, or why its chats start here
  for now (ontic.agents.host). It asks that machine by itself, so the page does not wait.
  """
  use OnticWeb, :live_component

  alias Ontic.Threads.Host

  @impl Phoenix.LiveComponent
  # `of` is the agent with its version, so a save asks again.
  def update(%{agent: agent} = assigns, socket) do
    of = {agent.id, agent.version}

    if socket.assigns[:of] == of do
      {:ok, socket}
    else
      socket = assign(socket, id: assigns.id, of: of, host: Host.saved(agent), found: nil)

      {:ok,
       if(socket.assigns.host,
         do: start_async(socket, :find, fn -> {of, Host.find(agent, nil)} end),
         else: socket
       )}
    end
  end

  @impl Phoenix.LiveComponent
  def handle_async(:find, {:ok, {of, found}}, %{assigns: %{of: of}} = socket),
    do: {:noreply, assign(socket, found: found)}

  def handle_async(:find, _late, socket), do: {:noreply, socket}

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={@id}>
      <p
        :if={@host && @found}
        id={@id <> "-words"}
        role="status"
        class="mt-2 max-w-(--o-measure) text-meta text-pretty text-graphite"
      >
        {words(@found, @host)} Its routines and watches stay on this machine.
      </p>
    </div>
    """
  end

  defp words({:there, _host, _what}, host),
    do:
      "New chats start on #{host}. It runs there with the instructions and login it has on #{host}."

  defp words({:here, why}, _host), do: "New chats start on this machine for now. #{why}"
end
