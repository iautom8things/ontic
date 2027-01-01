defmodule OnticWeb.UpdateButton do
  @moduledoc """
  The one Update button for all of the owner's machines (ontic.web.shell.req.update_button).

  One tap updates every machine, each once its agents pause or after 30 minutes. The button then
  says how far they are and what they wait for, with a Now that ends the wait, names the one that
  failed or is out of reach, and leaves once all run the build. The arrow beside it opens what
  is new, the machines and the changed release files.

  Each `place` is a row of the page's own layout, so it lies on nothing. `:desk` is the desk's one
  place, at the bottom right of every page: a row at the foot of the page, or the last row of what
  stands at a thread's right, whichever of its tabs is open. It is one element in both, and app.css
  alone says which, so the first paint is right and no tab moves it. On the phone `:phone` is a row
  on the tab bar and `:bench` the foot of the workbench's sheet.
  """
  use OnticWeb, :live_component

  alias Ontic.Updates.Everywhere

  @places [desk: "shell-update", bench: "bench-shell-update", phone: "phone-shell-update"]
  # What the ids inside it start with.
  @prefixes %{desk: "update", bench: "bench-update", phone: "phone-update"}
  # How long All on <version> stays once a page shows it.
  @said to_timeout(second: 6)
  @words %{
    current: "Up to date",
    behind: "Can update",
    next: "Waiting",
    updating: "Updating",
    done: "Updated",
    offline: "Offline",
    failed: "Failed",
    asks: "Needs you",
    by_hand: "By hand"
  }
  # What the button names beside its count.
  @stuck [:failed, :asks, :by_hand, :offline]
  @again [:failed, :asks]
  @owner [:by_hand | @again]

  @doc "The component's id in `place`."
  @spec id(:desk | :bench | :phone) :: String.t()
  def id(place), do: Keyword.fetch!(@places, place)

  @doc "Puts a new state in the button of the calling page. A place it does not have hears nothing."
  @spec put(Everywhere.t()) :: :ok
  def put(state) do
    for {_place, id} <- @places, do: send_update(__MODULE__, id: id, update: state)
    OnticWeb.UpdateRow.put(state)
  end

  @impl Phoenix.LiveComponent
  def mount(socket),
    do: {:ok, assign(socket, update: Everywhere.state(), refused: nil, leaves: nil)}

  @impl Phoenix.LiveComponent
  def update(%{said: version}, %{assigns: %{update: update}} = socket) do
    if update.show == :done and update.version == version,
      do: {:ok, dismissed(socket)},
      else: {:ok, socket}
  end

  def update(assigns, socket), do: {:ok, socket |> assign(assigns) |> leave_soon()}

  # All on <version> goes by itself, once for each version.
  defp leave_soon(
         %{assigns: %{update: %{show: :done, version: version}, leaves: leaves}} = socket
       )
       when version != leaves do
    if connected?(socket) do
      said = Ontic.Env.get(:update_said_ms, @said)
      send_update_after(__MODULE__, [id: socket.assigns.id, said: version], said)
      assign(socket, leaves: version)
    else
      socket
    end
  end

  defp leave_soon(%{assigns: %{update: %{show: :done}}} = socket), do: socket
  defp leave_soon(socket), do: assign(socket, leaves: nil)

  # It leaves this page at once, whatever the server of the updates says.
  defp dismissed(%{assigns: %{update: update}} = socket) do
    Everywhere.dismiss(update.version)
    update = %{update | show: nil}
    OnticWeb.UpdateRow.put(update)
    assign(socket, update: update, refused: nil)
  end

  @impl Phoenix.LiveComponent
  # The owner approves what they saw. A state that came while the tap was on its way is
  # drawn first, and waits for a tap of its own.
  def handle_event("update", %{"seen" => seen}, %{assigns: %{update: update}} = socket) do
    if seen == seen(update),
      do: {:noreply, answered(socket, Everywhere.update_all(update))},
      else: {:noreply, assign(socket, refused: "This changed just now. Tap again.")}
  end

  def handle_event("retry", params, %{assigns: %{update: update}} = socket) do
    if Enum.any?(update.machines, &(&1.stage == :asks)) do
      handle_event("update", params, socket)
    else
      {:noreply,
       for(%{stage: :failed, name: name} <- update.machines, do: name)
       |> Enum.reduce(socket, &answered(&2, Everywhere.retry(&1)))}
    end
  end

  def handle_event("now", _params, socket), do: {:noreply, answered(socket, Everywhere.now())}

  def handle_event("dismiss", %{"version" => version}, %{assigns: %{update: update}} = socket) do
    if update.version == version and update.show in [:done, :stopped],
      do: {:noreply, dismissed(socket)},
      else: {:noreply, socket}
  end

  defp answered(socket, {:ok, state}), do: assign(socket, update: state, refused: nil)
  defp answered(socket, {:error, words}), do: assign(socket, refused: words)

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns =
      assign(assigns,
        p: @prefixes[assigns.place],
        phone?: assigns.place == :phone,
        # Its words and its buttons stand on one line.
        line?: assigns.place != :bench
      )

    ~H"""
    <div id={@id} class={place(@place)}>
      <div
        :if={@update.show}
        id={@p <> "-button"}
        role="status"
        data-band={@place == :desk && "bottom"}
        data-show={@update.show}
        class={[
          "flex overflow-hidden",
          row(@place),
          "text-body-sm font-semibold [:root[data-update-tap=connecting]_&]:brightness-75",
          fill(@update)
        ]}
      >
        <span
          :if={@update.show == :going}
          data-progress
          aria-hidden="true"
          class="absolute bottom-0 left-0 h-0.5 bg-live-ink transition-all duration-(--o-dur-enter)"
          style={"width: #{percent(@update)}%"}
        >
        </span>
        <button
          :if={@update.show == :offer}
          id={@p <> "-all"}
          type="button"
          data-early-tap
          phx-click="update"
          phx-value-seen={seen(@update)}
          phx-target={@myself}
          data-drawn={drawn(@update)}
          class="relative flex min-h-(--o-hit) min-w-0 flex-1 cursor-pointer items-center gap-2 pr-3 pl-3 outline-none hover:bg-ink/15 focus-visible:bg-ink/25 desk:min-h-10"
        >
          <.icon name="hero-arrow-down-circle-mini" class="size-5 shrink-0" />
          <span class="grid min-w-0 text-left">
            <span class="truncate [:root[data-update-tap]_&]:hidden">
              Update to {@update.version}
            </span>
            <.early_tap />
            <span :if={@refused} id={@p <> "-refused"} class="text-caption font-medium">
              {@refused}
            </span>
          </span>
        </button>
        <p
          :if={@update.show != :offer}
          id={@p <> "-says"}
          class="relative flex min-h-(--o-hit) min-w-0 flex-1 items-center gap-2 pr-3 pl-3 desk:min-h-10 desk:py-1.5"
        >
          <.spinner :if={@update.show == :going} />
          <.icon
            :if={@update.show == :done}
            name="hero-check-circle-mini"
            class="size-5 shrink-0 text-live-ink"
          />
          <.icon
            :if={@update.show == :stopped}
            name="hero-exclamation-circle-mini"
            class="size-5 shrink-0"
          />
          <span class="grid min-w-0">
            <span class="truncate tabular-nums [:root[data-update-tap]_&]:hidden">
              {says(@update)}
            </span>
            <.early_tap />
            <span
              :if={names = away(@update)}
              title={names}
              class={[
                "text-caption font-medium",
                if(@line?, do: "truncate", else: "line-clamp-3 wrap-anywhere")
              ]}
            >
              {names}
            </span>
          </span>
        </p>
        <button
          :if={waits?(@update)}
          id={@p <> "-now"}
          type="button"
          title="Restart now. Running turns stop and go on after it."
          data-early-tap
          phx-click="now"
          phx-target={@myself}
          data-drawn={drawn(@update)}
          class={[
            "relative min-h-(--o-hit) shrink-0 cursor-pointer border-current/25 px-3 outline-none hover:bg-ink/15 focus-visible:bg-ink/25 desk:min-h-10",
            if(@line?, do: "border-l", else: "order-last w-full border-t")
          ]}
        >
          Now
        </button>
        <button
          :if={again?(@update)}
          id={@p <> "-retry"}
          type="button"
          data-early-tap
          phx-click="retry"
          phx-value-seen={seen(@update)}
          phx-target={@myself}
          data-drawn={drawn(@update)}
          class={[
            "relative min-h-(--o-hit) shrink-0 cursor-pointer border-current/25 px-3 outline-none hover:bg-ink/15 focus-visible:bg-ink/25 desk:min-h-10",
            if(@line?, do: "border-l", else: "order-last w-full border-t")
          ]}
        >
          {if stands?(@update, [:asks]), do: "Update", else: "Retry"}
        </button>
        <button
          id={@p <> "-more"}
          type="button"
          aria-haspopup="dialog"
          aria-expanded="false"
          aria-controls={@p <> "-sheet"}
          phx-click={open_sheet(@p <> "-sheet")}
          class="relative grid min-h-(--o-hit) w-11 shrink-0 cursor-pointer place-items-center border-l border-current/25 outline-none hover:bg-ink/15 focus-visible:bg-ink/25 desk:min-h-10 desk:w-9"
        >
          <span class="sr-only">What is new</span>
          <.icon name="hero-chevron-up-mini" class="size-5" />
        </button>
        <button
          :if={@update.show in [:done, :stopped]}
          id={@p <> "-dismiss"}
          type="button"
          title="Dismiss"
          phx-click="dismiss"
          phx-value-version={@update.version}
          phx-target={@myself}
          class="relative grid min-h-(--o-hit) w-11 shrink-0 cursor-pointer place-items-center border-l border-current/25 outline-none hover:bg-ink/15 focus-visible:bg-ink/25 desk:min-h-10 desk:w-9"
        >
          <span class="sr-only">Dismiss</span>
          <.icon name="hero-x-mark-mini" class="size-5" />
        </button>
      </div>
      <.sheet
        :if={@update.show}
        id={@p <> "-sheet"}
        trigger={"#" <> @p <> "-more"}
        anchor={"#" <> @p <> "-button"}
        align={if @place == :desk, do: :end, else: :start}
        follow
        width={:panel}
        class="max-desk:max-h-sheet max-desk:overflow-y-auto max-desk:overscroll-contain"
        role="dialog"
        aria-labelledby={@p <> "-sheet-title"}
      >
        <div class="grid gap-5">
          <section class="grid gap-1.5">
            <h2 id={@p <> "-sheet-title"} class="text-body font-semibold text-ink">
              {if @update.news != [], do: "New in", else: "Ontic"} {@update.version}
            </h2>
            <%!-- Only what this build brings stands here. What is the same at every update stands last. --%>
            <ul
              :if={@update.news != []}
              id={@p <> "-news"}
              class="grid list-disc gap-1.5 pl-5 text-body-sm wrap-anywhere text-ink marker:text-graphite"
            >
              <li :for={line <- @update.news}>{line}</li>
            </ul>
          </section>
          <section class="grid gap-1">
            <h3 class="text-meta font-semibold text-graphite">Machines</h3>
            <ul class="grid divide-y divide-line">
              <li :for={machine <- @update.machines} class="grid min-w-0 py-2 text-body-sm">
                <span class="flex min-w-0 items-center gap-3">
                  <span class="min-w-0 flex-1 truncate font-medium text-ink">{machine.name}</span>
                  <span class="text-caption text-graphite tabular-nums">{machine.runs}</span>
                  <span class={["w-20 shrink-0 text-right text-caption", tone(machine.stage)]}>
                    {word(machine.stage)}
                  </span>
                </span>
                <span :if={why = why(machine)} class="text-caption text-graphite">{why}</span>
              </li>
            </ul>
          </section>
          <section :if={@update.changes != []} class="grid gap-1">
            <h3 class="text-meta font-semibold text-graphite">Changed release files</h3>
            <p id={@p <> "-approves"} class="text-body-sm text-ink-2">
              Updating also approves these files.
            </p>
            <div :for={change <- @update.changes} class="flex items-start gap-3">
              <ul class="grid min-w-0 flex-1 gap-0.5 font-mono text-caption text-ink-2">
                <li :for={file <- change.files} class="wrap-anywhere">{file}</li>
              </ul>
              <.link
                :if={change.compare}
                href={change.compare}
                target="_blank"
                rel="noopener noreferrer"
                class="text-meta text-ink-2 underline hover:text-ink"
              >
                Compare
              </.link>
            </div>
          </section>
          <p :if={@update.show == :offer} id={@p <> "-restarts"} class="text-caption text-graphite">
            Each machine waits for its agents, at most 30 minutes.
          </p>
        </div>
      </.sheet>
    </div>
    """
  end

  defp place(:phone), do: "contents"
  defp place(:bench), do: "shrink-0"
  defp place(:desk), do: "o-update-seat shrink-0 max-desk:hidden"

  defp row(:phone),
    do: "fixed inset-x-0 bottom-on-tabbar layer-header h-(--o-update-row) desk:hidden"

  defp row(:bench), do: "relative mx-2.5 my-2 flex-wrap rounded-lg"
  defp row(:desk), do: "relative h-10 rounded-lg"

  # What the button says of a tap without a connection. The page shows them by itself, since the
  # server hears nothing then (assets/js/early_tap.js).
  defp early_tap(assigns) do
    ~H"""
    <span class="hidden truncate [:root[data-update-tap=connecting]_&]:block">Connecting</span>
    <span class="hidden desk:text-caption desk:leading-caption [:root[data-update-tap=lost]_&]:block">
      Not connected. Tap again.
    </span>
    """
  end

  # What the page showed at a tap, so one that waits for the connection counts for nothing else.
  defp drawn(%{show: show, version: version, changes: changes, machines: machines}) do
    machines = for machine <- machines, do: {machine.name, machine.runs, machine.stage}
    Integer.to_string(:erlang.phash2({show, version, changes, machines}))
  end

  # What a tap approves: the build and the release files on the page.
  defp seen(%{version: version, changes: changes}),
    do: Integer.to_string(:erlang.phash2({version, changes}))

  defp needs_you?(update), do: stands?(update, @owner)

  # Only an offer and what needs the owner are loud.
  defp fill(update) do
    cond do
      needs_you?(update) -> "bg-turn text-on-turn"
      update.show == :offer -> "bg-live-ink text-canvas"
      true -> "bg-raised text-ink inset-ring inset-ring-edge"
    end
  end

  defp again?(update), do: stands?(update, @again)

  # Whether the update is through and a machine stands in one of `stages`.
  defp stands?(%{show: show, machines: machines}, stages),
    do: show == :stopped and Enum.any?(machines, &(&1.stage in stages))

  # The machine that works now is the second of five while one is done.
  defp says(%{show: :going, done: done, total: total}),
    do: "Updating #{min(done + 1, total)} of #{total}"

  defp says(%{show: :done, version: version}), do: "All on #{version}"

  defp says(%{show: :stopped, done: done, total: total, version: version}),
    do: "#{done} of #{total} on #{version}"

  defp waits?(%{show: show, machines: machines}),
    do: show == :going and Enum.any?(machines, & &1.quiet?)

  defp away(%{machines: machines}) do
    words =
      for %{name: name, stage: stage, quiet?: quiet?} <- machines,
          quiet? or stage in @stuck,
          do:
            if(quiet?,
              do: "#{name} waits for quiet",
              else: "#{name} #{String.downcase(word(stage))}"
            )

    if words != [], do: Enum.join(words, ", ")
  end

  # A little for the one that works, so the first tap shows at once.
  defp percent(%{done: done, total: total}),
    do: round(100 * min(done + 0.4, total) / max(total, 1))

  defp why(%{stage: :offline, asked?: true, why: nil}), do: "It takes the update when it is back."
  defp why(%{why: why}), do: why

  defp word(stage), do: Map.fetch!(@words, stage)

  defp tone(stage) when stage in [:done, :current], do: "text-live-ink"
  defp tone(stage) when stage in @owner, do: "text-stuck-ink"
  defp tone(_stage), do: "text-graphite"
end
