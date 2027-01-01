defmodule OnticWeb.LinkedTerminalLive do
  @moduledoc """
  /instances/:instance/chat/:slug/terminal/:id, a terminal of a linked machine in a window of its own
  (ontic.terminals.page_linked). It looks as `OnticWeb.TerminalLive` does, and asks that machine and
  says why it cannot as the workbench does, so it keeps the same state as a panel
  (`OnticWeb.LinkedTerminals`).
  """
  use OnticWeb, :live_view

  alias Ontic.{Fleet, Terminals}
  alias OnticWeb.{LinkedTerminals, TerminalComponents, ThreadTerminals}

  @impl Phoenix.LiveView
  def mount(%{"instance" => instance, "slug" => slug, "id" => id}, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Ontic.PubSub, Fleet.Peer.topic())
      Phoenix.PubSub.subscribe(Ontic.PubSub, Terminals.topic())
    end

    socket =
      socket
      |> assign(ThreadTerminals.none())
      |> assign(window?: true, open: true, thread: nil, away: nil, page_title: "Terminal")
      |> assign(thread_key: {instance, slug}, scope: socket.assigns.current_scope)
      |> assign(at: id, agent: agent(instance, slug), answered: [])
      |> read_held()

    {:ok,
     if(Terminals.on?(), do: LinkedTerminals.read(socket), else: assign(socket, terminals: []))}
  end

  # One that was answered here waits in the snapshot until that machine sends the next.
  defp read_held(
         %{assigns: %{thread_key: {instance, _slug}, at: id, answered: answered}} = socket
       ),
       do:
         assign(socket,
           held: instance |> LinkedTerminals.holds(id) |> Enum.reject(&(&1.id in answered))
         )

  # By the name the workbench says, or nil while this machine has read no page of the thread. One
  # that leads its project goes by its title, and any other by its agent.
  defp agent(instance, slug) do
    case Fleet.Store.page(instance, slug) do
      %{"thread" => %{"leads" => true, "name" => name}} -> name
      %{"thread" => %{} = thread} -> thread["speaker"] || thread["agent"]
      _not_read -> nil
    end
  end

  # The workbench has the list, and this window the one terminal.
  @impl Phoenix.LiveView
  def handle_event("terminal_" <> _ = event, params, socket) do
    if event in ~w(terminal_token terminal_now terminal_share terminal_try) and
         params["id"] in [nil, socket.assigns.at],
       do: LinkedTerminals.event(event, params, socket),
       else: {:noreply, socket}
  end

  def handle_event("att_remote", %{"row" => id, "decision" => decision}, socket)
      when decision in ["approve", "deny"] do
    case Enum.find(socket.assigns.held, &(&1.id == id)) do
      nil ->
        {:noreply, socket}

      row ->
        opts = [decision: decision, digest: row.data.digest]

        {:noreply,
         socket
         |> update(:answered, &[id | &1])
         |> read_held()
         |> start_async({:held, id}, fn -> Fleet.KeptAnswers.answer(row, opts) end)}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def handle_async({:held, _id}, {:ok, {:ok, _answer}}, socket), do: {:noreply, socket}

  # One that did not go there stays, and they can press again.
  def handle_async({:held, id}, _failed, socket),
    do: {:noreply, socket |> update(:answered, &List.delete(&1, id)) |> read_held()}

  def handle_async(:terminals_there, answer, socket), do: answered(answer, socket)
  def handle_async({:terminal_there, _act, _id}, answer, socket), do: answered(answer, socket)

  defp answered(answer, socket) do
    socket = LinkedTerminals.there(answer, socket)
    terminal = ThreadTerminals.one(socket, socket.assigns.at)
    title = if terminal, do: terminal.title, else: "Terminal"
    {:noreply, assign(socket, page_title: title)}
  end

  @impl Phoenix.LiveView
  def handle_info(:look_again, socket), do: {:noreply, LinkedTerminals.read(socket)}

  # The owner turned terminals off for this machine.
  def handle_info({:terminals_switched, false}, socket),
    do: {:noreply, assign(socket, terminals: [], term_way: nil)}

  # The machine is back, so the page asks at once.
  def handle_info(
        {:fleet_changed, name, _kind},
        %{assigns: %{thread_key: {name, _slug}, term_way: :offline}} = socket
      ) do
    back? = Terminals.Linked.way(name) != {:error, :offline}
    socket = read_held(socket)
    {:noreply, if(back?, do: LinkedTerminals.read(socket), else: socket)}
  end

  def handle_info({:fleet_changed, name, _kind}, %{assigns: %{thread_key: {name, _}}} = socket),
    do: {:noreply, read_held(socket)}

  def handle_info(_message, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def render(assigns) do
    far = LinkedTerminals.far(assigns)
    terminal = Enum.find(assigns.terminals || [], &(&1.id == assigns.at))
    live = LinkedTerminals.live(assigns.term_live, List.wrap(terminal), far)
    assigns = assign(assigns, far: far, terminal: terminal, live: live)

    ~H"""
    <TerminalComponents.window
      :if={@terminal}
      terminal={@terminal}
      now={TerminalComponents.now(@live, @terminal)}
      place={LinkedTerminals.place(@thread_key)}
      thread={LinkedTerminals.draft(@thread_key)}
      agent={@agent}
      far={@far}
      held={if @far.way, do: [], else: Enum.map(@held, &LinkedTerminals.held/1)}
    />
    <main
      :if={!@terminal}
      id="terminal-window"
      class="flex h-dvh flex-col bg-canvas p-4"
    >
      <TerminalComponents.no_room :if={@term_way} why={@term_way} far={@far} />
      <p
        :if={!@term_way}
        role="status"
        class="grid flex-1 place-content-center text-center text-body text-ink-2"
      >
        {if @terminals,
          do: "This terminal ended, or it was never here.",
          else: "Opening on #{@far.machine}"}
      </p>
    </main>
    """
  end
end
