defmodule OnticWeb.SnoozeMenu do
  @moduledoc """
  The menu that puts questions, holds and drafts away for a while
  (ontic.web.shell.req.snooze_waiting). Every page's layout holds one, #shell-snooze.

  `snooze_button/1` opens it, on a card or in the quick answer dialog, and
  `bring_back/1` ends a snooze. Both name what they act on by `token/1`, and
  the one listener on the component hears them, so no page has to. A pick goes to
  `Ontic.Holds.snooze/3` here or to the machine that asked.
  """
  use OnticWeb, :live_component

  alias Ontic.{Holds, Stamp, Threads}
  alias Ontic.Attention.Row
  alias Ontic.Fleet.Remote
  alias Ontic.Holds.Hold
  alias OnticWeb.Live.Shell
  alias OnticWeb.QuickAct

  @id "shell-snooze"

  @picks [
    %{pick: "half_hour", icon: Ontic.Icons.of(:time, :mini), label: "In 30 minutes"},
    %{pick: "hour", icon: Ontic.Icons.of(:time, :mini), label: "In 1 hour"},
    %{pick: "tomorrow", icon: "hero-sun-mini", label: "Tomorrow at "}
  ]

  @doc "What names a hold, or a row that waits, to the menu. Nil when it cannot be snoozed."
  @spec token(Hold.t() | Row.t()) :: String.t() | nil
  def token(%Hold{ref: ref}), do: "hold:" <> ref

  def token(%Row{source: :peer, id: id, data: %{hold: %Hold{}, snoozes?: true}}),
    do: "peer:" <> id

  def token(%Row{source: :peer}), do: nil
  def token(%Row{data: %{hold: %Hold{} = hold}}), do: token(hold)
  def token(%Row{}), do: nil

  @doc "Until when a snoozed row stays away."
  @spec until(Row.t()) :: DateTime.t() | nil
  def until(%Row{data: %{hold: %Hold{snoozed_until: until}}}), do: until

  @doc "The menu's items as `Surfaces.row_context` takes them, for a row's own menu."
  @spec items([String.t()]) :: [map()]
  def items([]), do: []

  def items(tokens) do
    for {pick, index} <- Enum.with_index(@picks) do
      %{
        label: label(pick),
        icon: pick.icon,
        heading: if(index == 0, do: "Snooze until"),
        on_pick: JS.push("pick", target: "#" <> @id, value: %{pick: pick.pick, tokens: tokens})
      }
    end
  end

  attr :id, :string, required: true
  attr :tokens, :list, required: true
  attr :label, :string, default: "Snooze"
  attr :class, :any, default: nil
  slot :inner_block, doc: "words, for a button that is no icon"

  def snooze_button(assigns) do
    ~H"""
    <.icon_button
      :if={@inner_block == []}
      id={@id}
      icon={Ontic.Icons.of(:snooze, :mini)}
      label={@label}
      size="sm"
      aria-haspopup="menu"
      data-snooze={Enum.join(@tokens, " ")}
      class={@class}
    />
    <.button
      :if={@inner_block != []}
      id={@id}
      type="button"
      size="sm"
      intent={:tertiary}
      aria-haspopup="menu"
      data-snooze={Enum.join(@tokens, " ")}
      class={@class}
    >
      {render_slot(@inner_block)}
    </.button>
    """
  end

  attr :id, :string, required: true
  attr :names, :string, required: true, doc: "what `token/1` says of it"
  attr :name, :string, required: true
  attr :size, :string, default: "sm"

  def bring_back(assigns) do
    ~H"""
    <.button
      id={@id}
      type="button"
      size={@size}
      phx-click={JS.push("wake", target: "#shell-snooze", value: %{tokens: [@names]})}
      aria-label={"Bring back " <> @name}
    >
      Bring back
    </.button>
    """
  end

  @impl Phoenix.LiveComponent
  def mount(socket), do: {:ok, assign(socket, :menu, nil)}

  @doc "Undo of a snooze, from the toast on any page: brings `tokens` back."
  @spec undo(String.t()) :: :ok
  def undo(tokens), do: send_update(__MODULE__, id: @id, wake: String.split(tokens, " "))

  @impl Phoenix.LiveComponent
  def update(%{wake: tokens}, socket), do: {:ok, wake(socket, tokens)}
  def update(assigns, socket), do: {:ok, assign(socket, assigns)}

  @impl Phoenix.LiveComponent
  def handle_event("open", %{"tokens" => tokens, "x" => x, "y" => y} = params, socket)
      when is_list(tokens) and is_integer(x) and is_integer(y) do
    menu = %{tokens: tokens, x: x, y: y, up: params["up"], opener: params["opener"]}
    {:noreply, assign(socket, :menu, menu)}
  end

  def handle_event("close", _params, socket), do: {:noreply, assign(socket, :menu, nil)}

  def handle_event("pick", %{"pick" => pick} = params, socket) do
    tokens = params["tokens"] || (socket.assigns.menu && socket.assigns.menu.tokens) || []
    socket = assign(socket, :menu, nil)

    case Threads.snooze_until(pick) do
      {:ok, until} ->
        text = "Snoozed until #{Stamp.stamp(until, DateTime.utc_now())}."
        done = Shell.unsnooze_flash(text, Enum.join(tokens, " "))
        opts = [decision: "snooze", until: DateTime.to_iso8601(until)]
        {:noreply, send_all(socket, tokens, &Holds.snooze(:owner, &1, until), opts, done)}

      :error ->
        {:noreply, socket}
    end
  end

  def handle_event("wake", %{"tokens" => tokens}, socket) when is_list(tokens),
    do: {:noreply, wake(socket, tokens)}

  @impl Phoenix.LiveComponent
  def handle_async({:peer, id, name, opts, done}, result, socket) do
    case result do
      {:ok, {:ok, "already"}} -> Shell.flash(:error, "Already answered on #{name}.")
      {:ok, {:ok, _outcome}} -> said(["peer:" <> id], opts, done)
      _refused -> Shell.flash(:error, "#{name} did not take it. Try again.")
    end

    {:noreply, socket}
  end

  defp wake(socket, tokens) do
    here = &Holds.unsnooze(:owner, &1)
    send_all(socket, tokens, here, [decision: "unsnooze"], "It waits on you again.")
  end

  defp said(tokens, opts, done) do
    QuickAct.snoozed(tokens, opts[:decision] == "snooze")
    if done, do: Shell.flash(:info, done)
  end

  # What waits here answers at once. A toast for another machine's waits for its answer.
  defp send_all(socket, tokens, here, opts, done) do
    refs = for "hold:" <> ref <- tokens, do: ref
    ids = for "peer:" <> id <- tokens, do: id

    if refs != [] do
      case here.(refs) do
        {:ok, _n} -> said(tokens -- Enum.map(ids, &("peer:" <> &1)), opts, done)
        {:error, :decided} -> Shell.flash(:error, "Already answered. Nothing changed.")
      end
    end

    rows = if ids == [], do: [], else: Remote.rows() ++ Remote.snoozed()

    for %Row{id: id, kind: kind, data: data} <- rows, id in ids, reduce: socket do
      socket ->
        key = {:peer, id, data.instance, opts, if(refs == [], do: done)}

        start_async(socket, key, fn ->
          Remote.decide_approval(data.instance, {kind, data.remote_id}, opts)
        end)
    end
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns = assign(assigns, :picks, @picks)

    ~H"""
    <div id={@id} phx-hook=".Snooze" class="contents">
      <.context_menu
        :if={@menu}
        id={@id <> "-menu"}
        label="Snooze"
        x={@menu.x}
        y={@menu.y}
        up={@menu.up}
        opener={@menu.opener}
        annotate={false}
        layer={:top}
        close={JS.push("close", target: @myself)}
      >
        <:item
          :for={{pick, index} <- Enum.with_index(@picks)}
          id={"shell-snooze-" <> pick.pick}
          heading={if(index == 0, do: "Snooze until")}
          icon={pick.icon}
          on_pick={JS.push("pick", target: @myself, value: %{pick: pick.pick})}
        >
          {label(pick)}
        </:item>
      </.context_menu>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".Snooze">
        // The one listener for every Snooze button on the page.
        export default {
          mounted() {
            this.open = event => {
              const button = event.target.closest?.("[data-snooze]")
              if (!button) return
              const r = button.getBoundingClientRect()
              this.pushEventTo(this.el, "open", {
                tokens: button.dataset.snooze.split(" "), opener: button.id,
                x: Math.round(r.left), y: Math.round(r.bottom + 4), up: Math.round(r.top - 4),
              })
            }
            document.addEventListener("click", this.open)
          },
          destroyed() { document.removeEventListener("click", this.open) },
        }
      </script>
    </div>
    """
  end

  defp label(%{pick: "tomorrow", label: label}), do: label <> Stamp.wall("09:00")
  defp label(%{label: label}), do: label
end
