defmodule OnticWeb.NewThread do
  @moduledoc "The shared machine and project sheet for New thread."
  use OnticWeb, :live_component

  alias Ontic.Fleet.Remote
  alias OnticWeb.DomainFocus

  @doc "Only general New thread actions offer another machine."
  def machines(%{"local" => "true"}), do: []
  def machines(%{"project_id" => id}) when is_binary(id) and id != "", do: []
  def machines(%{"agent" => slug}) when is_binary(slug) and slug != "", do: []
  def machines(_params), do: Remote.thread_machines(DomainFocus.get())

  @impl Phoenix.LiveComponent
  def update(%{machines: machines}, socket),
    do: {:ok, assign(socket, machines: machines, instance: nil, choices: [], error: nil)}

  def update(assigns, socket),
    do: {:ok, socket |> assign(assigns) |> assign_new(:machines, fn -> nil end)}

  @impl Phoenix.LiveComponent
  def handle_event("close", _, socket), do: {:noreply, assign(socket, machines: nil)}

  def handle_event("machine", %{"name" => name}, socket) do
    if name in (socket.assigns.machines || []) do
      case Remote.thread_choices(name, DomainFocus.get()) do
        {:ok, []} ->
          refused(
            socket,
            "No threads are available on #{name} in this focus. Check the allowed domains."
          )

        {:ok, choices} ->
          {:noreply, assign(socket, instance: name, choices: choices, error: nil)}

        {:error, reason} ->
          failed(socket, name, reason)
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("back", _, socket),
    do: {:noreply, assign(socket, instance: nil, choices: [], error: nil)}

  def handle_event("create", %{"index" => index}, socket) when is_binary(index) do
    with %{machines: [_ | _], instance: name, choices: choices} <- socket.assigns,
         {i, ""} when i >= 0 <- Integer.parse(index),
         %{} = choice <- Enum.at(choices, i) do
      case Remote.create_thread(name, DomainFocus.get(), choice) do
        {:ok, path} -> {:noreply, push_navigate(socket, to: path)}
        {:error, reason} -> failed(socket, name, reason)
      end
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("create", _, socket), do: {:noreply, socket}

  defp refused(socket, text), do: {:noreply, assign(socket, error: {:refused, text})}
  defp failed(socket, _name, {:refused, text}), do: refused(socket, text)

  defp failed(socket, name, :updating),
    do: refused(socket, "Update Ontic on #{name} to start threads there.")

  defp failed(socket, name, reason) do
    text =
      if reason == :timeout,
        do: "#{name} did not answer in time.",
        else: "#{name} is offline. Check its connection."

    {:noreply, assign(socket, error: {:failed, text})}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={@id} class="contents">
      <.sheet
        :if={@machines}
        id={@id <> "-sheet"}
        width={:panel}
        anchor="#rail-new-thread"
        follow
        pad={false}
        class="max-desk:max-h-11/12 gap-3 px-4 pb-safe-sheet desk:p-3.5"
        align={:start}
        aria-label="New thread"
        role="dialog"
        close={JS.push("close", target: @myself)}
      >
        <%= if @instance do %>
          <div class="flex shrink-0 items-center gap-2">
            <.button type="button" intent={:tertiary} phx-click="back" phx-target={@myself}>
              <.icon name="hero-chevron-left-mini" class="size-4" /> Machine
            </.button>
            <.instance_tag
              name={@instance}
              class="min-w-0 shrink! text-start whitespace-normal wrap-anywhere"
            />
          </div>
          <div
            id="new-thread-choices"
            phx-hook=".Opens"
            class="grid min-h-0 grid-cols-1 gap-3 overflow-y-auto"
          >
            <.button
              :for={{choice, i} <- Enum.with_index(@choices)}
              type="button"
              id={"new-thread-choice-#{i}"}
              intent={:tertiary}
              aria-label={"#{choice.name}, #{domain_word(choice.domain)}"}
              phx-click="create"
              phx-value-index={i}
              phx-target={@myself}
              phx-disable-with="Opening…"
              class="w-full justify-start gap-2 text-start"
            >
              <.domain_mark domain={choice.domain} />
              <span class="min-w-0 truncate">{choice.name}</span>
            </.button>
          </div>
          <script :type={Phoenix.LiveView.ColocatedHook} name=".Opens">
            // The other machine's thread opens empty, so the composer there
            // needs to hear that New opened it (thread_components' bring).
            export default {
              mounted() {
                this.el.addEventListener("click", event => {
                  if (event.target.closest("button")) sessionStorage.setItem("ontic:new-remote", Date.now())
                })
              }
            }
          </script>
        <% else %>
          <h2 class="px-3 py-2 text-body font-semibold">Machine</h2>
          <div class="grid min-h-0 grid-cols-1 gap-3 overflow-y-auto">
            <.button
              type="button"
              intent={:tertiary}
              id="new-thread-local"
              class="w-full justify-start gap-2"
              phx-click={
                JS.push("close", target: @myself)
                |> JS.push(OnticWeb.Live.Shell.new_thread_event(), value: %{local: "true"})
              }
            >
              <.instance_tag
                name={Ontic.Instances.name()}
                class="min-w-0 shrink! text-start whitespace-normal wrap-anywhere"
              /> This machine
            </.button>
            <.button
              :for={name <- @machines}
              type="button"
              intent={:tertiary}
              id={"new-thread-peer-#{name}"}
              class="w-full justify-start"
              phx-click="machine"
              phx-target={@myself}
              phx-value-name={name}
            >
              <.instance_tag
                name={name}
                class="min-w-0 shrink! text-start whitespace-normal wrap-anywhere"
              />
            </.button>
            <div class="border-t border-line pt-2">
              <.button
                type="button"
                intent={:tertiary}
                id="new-thread-import-cli"
                class="w-full justify-start gap-2"
                phx-click={
                  JS.push("close", target: @myself)
                  |> JS.dispatch("ontic:open-import-cli")
                }
              >
                <.icon name="hero-inbox-arrow-down-mini" class="size-4 text-icon" />
                Import CLI session
              </.button>
            </div>
          </div>
        <% end %>
        <%= case @error do %>
          <% {:refused, text} -> %>
            <.refusal id="new-thread-refused">{text}</.refusal>
          <% {:failed, text} -> %>
            <.failure
              id="new-thread-failed"
              failure={%{what: "New thread", error: text, modules: ["Ontic.Fleet.Remote"]}}
            >
              {text}
            </.failure>
          <% nil -> %>
        <% end %>
      </.sheet>
    </div>
    """
  end
end
