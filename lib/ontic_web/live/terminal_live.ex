defmodule OnticWeb.TerminalLive do
  @moduledoc """
  /chat/:slug/terminal/:id, a terminal in a window of its own (ontic.terminals.page). It has one
  bar over the screen and stands outside the shell. While it is open the workbench shows that the
  terminal is here, and Close and bring back gives it back.
  """
  use OnticWeb, :live_view

  alias Ontic.Terminals
  alias OnticWeb.{TerminalComponents, TerminalSocket}
  alias OnticWeb.ThreadLive.Thread

  @impl Phoenix.LiveView
  def mount(%{"slug" => slug, "id" => id}, _session, socket) do
    thread = Terminals.on?() && Thread.load(slug)

    with %{record: %{id: thread_id}} <- thread,
         {:ok, id} <- Ecto.UUID.cast(id),
         %{thread_id: ^thread_id} = terminal <- Terminals.get(id) do
      {:ok,
       assign(socket,
         page_title: terminal.title,
         thread: thread,
         terminal: terminal,
         now: TerminalComponents.quiet()
       )}
    else
      _none -> {:ok, assign(socket, page_title: "Terminal", thread: nil, terminal: nil)}
    end
  end

  @impl Phoenix.LiveView
  def handle_event("terminal_token", _params, socket) do
    token =
      case TerminalSocket.token(socket.assigns.current_scope, socket.assigns.terminal) do
        {:ok, token} -> token
        :error -> nil
      end

    {:reply, %{token: token}, socket}
  end

  def handle_event("terminal_now", %{"now" => %{"closed" => _code}}, socket) do
    row = Ontic.Repo.get(Terminals.Terminal, socket.assigns.terminal.id)
    {:noreply, assign(socket, terminal: row || socket.assigns.terminal)}
  end

  def handle_event("terminal_now", %{"now" => now}, socket) when is_map(now),
    do: {:noreply, update(socket, :now, &Map.merge(&1, OnticWeb.ThreadTerminals.heard(now)))}

  @impl Phoenix.LiveView
  def render(%{terminal: nil} = assigns) do
    ~H"""
    <main id="terminal-window" class="grid h-dvh place-content-center bg-canvas p-4">
      <p class="text-body text-ink-2">This terminal ended, or it was never here.</p>
    </main>
    """
  end

  def render(assigns) do
    ~H"""
    <main id="terminal-window" class="relative flex h-dvh flex-col bg-canvas">
      <TerminalComponents.screens
        id="terminal-screens"
        open={@terminal.id}
        listed={[@terminal.id]}
        thread={@thread.slug}
        window
      />
      <header
        id="terminal-window-bar"
        class="flex h-11 shrink-0 items-center gap-2 border-b border-line bg-raised px-4"
      >
        <h1 class="min-w-0 truncate text-body-sm font-semibold text-ink">{@terminal.title}</h1>
        <span class="truncate text-meta text-graphite">{@thread.name}</span>
        <OnticWeb.Components.Marks.instance_tag name={Ontic.Instances.name()} variant={:pill} />
        <OnticWeb.Components.Marks.domain_tag domain={@terminal.domain} />
        <TerminalComponents.standing terminal={@terminal} live={@now} />
        <span class="flex-1"></span>
        <.button
          id="terminal-window-close"
          type="button"
          size="sm"
          phx-click={
            JS.dispatch("ontic:terminal",
              to: "#terminal-screens",
              detail: %{act: "close", id: @terminal.id}
            )
          }
        >
          Close and bring back
        </.button>
      </header>
      <div id="terminal-room" class="min-h-0 flex-1 bg-shelf"></div>
    </main>
    """
  end
end
