defmodule OnticWeb.SentMessage do
  @moduledoc """
  The line of one outgoing message. Closed it says to whom, and whether it was read. A tap opens
  it: Open thread first, then when it was read, then the text, which is read from the sender's
  call only now. A linked thread sends no text, so its line says so.
  """
  use OnticWeb, :live_component

  alias Ontic.{Messages, Repo}
  alias Ontic.Stamp
  alias OnticWeb.ThreadLive.Thread

  @impl true
  def update(assigns, socket) do
    reset? =
      socket.assigns[:call] == nil ||
        socket.assigns.call[:send_source] != assigns.call[:send_source]

    socket = if reset?, do: assign(socket, open: false, full: false, body: nil), else: socket
    {:ok, assign(socket, assigns)}
  end

  @impl true
  def handle_event("toggle", _, socket) do
    a = socket.assigns
    body = if !a.open, do: read(a.call)
    {:noreply, assign(socket, open: !a.open, full: false, body: body)}
  end

  def handle_event("more", _, socket) do
    a = socket.assigns
    body = if a.open, do: read(a.call)
    {:noreply, assign(socket, body: body, full: !a.full && body != nil)}
  end

  @doc false
  def scope({:space, slug}) do
    case Ontic.Spaces.by_slug(slug) do
      nil -> :none
      space -> {:space, space.id, space.domain}
    end
  end

  def scope(domain), do: domain

  defp read(%{send_source: {sid, id}, call_id: call_id, tool: tool, recipient_id: recipient}) do
    focus = scope(OnticWeb.DomainFocus.get())

    with [%{visible: true, message_id: ^id, session_id: ^recipient, via: ^tool}] <-
           Messages.sent([sid], [id], [], focus),
         %{} = session <- Repo.get(Ontic.Sessions.Session, sid),
         %{input: %{"text" => text} = input, output: output, name: name} = raw <-
           complete_call(session, call_id),
         true <- is_binary(text) and text != "" and raw[:truncated?] != true,
         ^id <- Messages.result_id(output),
         %{tool: ^tool} <- Ontic.Activity.call(name, input) do
      {preview, rest} = String.split_at(text, 280)
      %{preview: preview, rest: rest}
    else
      _ -> nil
    end
  end

  defp read(_), do: nil

  defp complete_call(session, call_id) do
    case Ontic.Runtime.Session.call_detail(session.id, call_id) do
      %{input_truncated?: false, truncated?: false} = raw -> raw
      _ -> Thread.stored_call(session, call_id)
    end
  end

  # Nil where nobody knows, such as for an agent on another machine.
  defp read_words(%{read_at: nil}), do: "Not read yet"
  defp read_words(%{read_at: at}), do: "Read #{Stamp.stamp(at)}"
  defp read_words(_call), do: nil

  @impl true
  def render(assigns) do
    call = assigns.call
    read = read_words(call)

    assigns =
      assign(assigns,
        read: read,
        opens?: (call[:send_source] || assigns.path || read) != nil
      )

    ~H"""
    <div id={@id} class="min-w-0">
      <div :if={!@opens?} class="flex min-w-0 items-center gap-2 text-meta text-graphite">
        {render_slot(@inner_block)}
      </div>
      <button
        :if={@opens?}
        type="button"
        phx-click="toggle"
        phx-target={@myself}
        aria-expanded={to_string(@open)}
        title={@read}
        class="flex min-h-(--o-hit) w-full min-w-0 cursor-pointer items-center gap-2 rounded-md text-left text-meta text-graphite hover:bg-hover desk:min-h-(--o-control-sm)"
      >
        {render_slot(@inner_block)}
        <span :if={@read} data-read={to_string(@call.read_at != nil)} class="flex shrink-0">
          <.icon
            name={if @call.read_at, do: "hero-check-micro", else: "hero-envelope-micro"}
            class="size-3.5 text-icon"
          />
          <span class="sr-only">{@read}</span>
        </span>
        <.icon
          name="hero-chevron-right-micro"
          class={["size-4 shrink-0 text-icon", @open && "rotate-90"]}
        />
      </button>
      <div
        :if={@open}
        data-opened
        class="ml-2 grid justify-items-start gap-1 border-l border-line pl-4 text-meta text-ink"
      >
        <.button :if={@path} class="-ml-2.5" size="xs" intent={:tertiary} navigate={@path}>
          Open thread
        </.button>
        <p :if={@read} class="text-graphite">{@read}</p>
        <p :if={!@body} class="text-graphite">The text cannot be read from here.</p>
        <p :if={@body} class="whitespace-pre-wrap wrap-anywhere" phx-no-format>{@body.preview}{if @full, do: @body.rest, else: if(@body.rest != "", do: "…")}</p>
        <.button
          :if={@body && @body.rest != ""}
          size="xs"
          intent={:tertiary}
          phx-click="more"
          phx-target={@myself}
          aria-expanded={to_string(@full)}
        >
          {if @full, do: "Show less", else: "Show full message"}
        </.button>
      </div>
    </div>
    """
  end
end
