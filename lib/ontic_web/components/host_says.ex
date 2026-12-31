defmodule OnticWeb.HostSays do
  @moduledoc """
  Under the Host of an agent: what a pick of another machine does, or why its chats start here
  for now (ontic.agents.host). It asks that machine by itself, so the page does not wait. Under
  the Worker template's Host it says the same of workers (ontic.workers.host).
  """
  use OnticWeb, :live_component

  alias Ontic.Threads.Host
  alias Ontic.Workers

  @impl Phoenix.LiveComponent
  # `of` is the agent with its version, so a save asks again.
  def update(%{agent: agent} = assigns, socket) do
    of = {agent.id, agent.version}

    if socket.assigns[:of] == of do
      {:ok, socket}
    else
      host = Host.saved(agent)
      socket = assign(socket, id: assigns.id, of: of, host: host, found: nil)

      {:ok,
       if(host,
         do: start_async(socket, :find, fn -> {of, find(agent, host)} end),
         else: socket
       )}
    end
  end

  defp find(agent, host) do
    if Workers.Host.template?(agent),
      do: {:workers, Workers.Host.away(host)},
      else: Host.find(agent, nil)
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
        {words(@found, @host)}
      </p>
    </div>
    """
  end

  @stays "Its routines and watches stay on this machine."

  defp words({:workers, nil}, host),
    do:
      "New workers start on #{host} when it has the repository and room. They run there with the instructions it has for workers. The others start on this machine."

  defp words({:workers, why}, _host), do: "New workers start on this machine for now. #{why}"

  defp words({:there, _host, _what}, host),
    do:
      "New chats start on #{host}. It runs there with the instructions and login it has on #{host}. #{@stays}"

  defp words({:here, why}, _host),
    do: "New chats start on this machine for now. #{why} #{@stays}"
end
