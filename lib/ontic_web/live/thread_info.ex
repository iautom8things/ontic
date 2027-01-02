defmodule OnticWeb.ThreadInfo do
  @moduledoc """
  The workbench's Tickets, Pull requests, Changes and About: the short view of a thread, each row a
  tap from the page or the tab that has it all (ontic.web.threads.req.thread_info).

  It reads as it opens and after the sidebar said that something moved, at most every
  15 seconds, and never on a clock of its own. The changes come last and hold nothing up,
  since git can be slow in a large folder. Closed or out of sight it reads nothing.
  """
  use OnticWeb, :live_component

  alias Ontic.Usage.Spend
  alias OnticWeb.Components.{Marks, PrComponents}
  alias OnticWeb.{PullPrices, ShellComponents, TicketComponents}
  alias OnticWeb.ThreadLive.Info

  @rest to_timeout(second: 15)
  @few 3

  @impl Phoenix.LiveComponent
  def mount(socket), do: {:ok, blank(assign(socket, place: nil, open: false))}

  defp blank(socket),
    do:
      assign(socket,
        info: %{},
        prices: %{},
        changes: nil,
        all: MapSet.new(),
        read_at: nil,
        later: nil
      )

  @impl Phoenix.LiveComponent
  def update(%{again: later}, %{assigns: %{later: later, open: true}} = socket),
    do: {:ok, read(socket)}

  def update(%{again: _old}, socket), do: {:ok, socket}

  def update(assigns, %{assigns: before} = socket) do
    socket = assign(socket, assigns)
    now = socket.assigns

    cond do
      not now.open or not connected?(socket) -> {:ok, assign(socket, later: nil)}
      now.place != before.place -> {:ok, socket |> blank() |> read()}
      not before.open or now.focus != before[:focus] -> {:ok, read(socket)}
      known(now) != known(before) -> {:ok, read(socket)}
      now.threads != before[:threads] -> {:ok, soon(socket)}
      true -> {:ok, socket}
    end
  end

  # A linked page learns these a moment after it opened.
  defp known(%{thread: thread, session: session}),
    do: {Map.take(thread, [:takes, :watch, :cwd]), session && session.id}

  defp soon(%{assigns: %{later: nil, read_at: at}} = socket) do
    later = make_ref()
    left = max(@rest - (now() - (at || 0)), 0)
    send_update_after(socket.assigns.myself, [again: later], left)
    assign(socket, later: later)
  end

  defp soon(socket), do: socket

  defp read(%{assigns: %{place: place, thread: thread, session: session, focus: focus}} = socket) do
    socket
    |> assign(read_at: now(), later: nil)
    |> start_async(:info, fn -> {place, Info.read(place, thread, session, focus)} end)
    |> start_async(:changes, fn -> {place, Info.changes(place, thread, session)} end)
  end

  # They can come from another machine, so the rows stand before them. Only what shows has one.
  defp read_prices(
         %{assigns: %{info: %{pulls: [_ | _] = pulls}, place: place, all: all}} = socket
       ) do
    shown = few(pulls, "pulls" in all)
    start_async(socket, :prices, fn -> {place, PullPrices.read(shown)} end)
  end

  defp read_prices(socket), do: socket

  defp now, do: System.monotonic_time(:millisecond)

  @impl Phoenix.LiveComponent
  def handle_async(:info, {:ok, {place, found}}, %{assigns: %{place: place}} = socket),
    do: {:noreply, socket |> update(:info, &Map.merge(&1, found)) |> read_prices()}

  def handle_async(:prices, {:ok, {place, found}}, %{assigns: %{place: place}} = socket),
    do: {:noreply, update(socket, :prices, &Map.merge(&1, found))}

  def handle_async(:changes, {:ok, {place, found}}, %{assigns: %{place: place}} = socket)
      when found != :unread,
      do: {:noreply, assign(socket, :changes, found)}

  # What stands there stays until a read has an answer.
  def handle_async(_part, _late_or_failed, socket), do: {:noreply, socket}

  @impl Phoenix.LiveComponent
  def handle_event("all", %{"part" => part}, socket) do
    socket =
      update(
        socket,
        :all,
        &if(part in &1, do: MapSet.delete(&1, part), else: MapSet.put(&1, part))
      )

    {:noreply, if(part == "pulls", do: read_prices(socket), else: socket)}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns =
      assign(assigns,
        tickets: assigns.info[:tickets] || [],
        pulls: assigns.info[:pulls] || [],
        # They can be read before the page knows the folder, and a tap on them did nothing then.
        diff: if(assigns.diff?, do: assigns.changes),
        about: facts(assigns.info[:about]),
        usage: assigns.info[:about][:usage]
      )

    ~H"""
    <div
      id={@id}
      class={["peer", @alone && first()]}
      data-any={@tickets != [] or @pulls != [] or @diff != nil or @preview}
    >
      <.part
        :if={@tickets != []}
        id="workbench-tickets"
        label="Tickets"
        count={length(@tickets)}
        all={"tickets" in @all}
        target={@myself}
      >
        <.link
          :for={ticket <- few(@tickets, "tickets" in @all)}
          data-control
          data-item
          navigate={ticket.path}
          class={row()}
        >
          <span class="grid min-w-0 flex-1">
            <span class="truncate text-body-sm font-semibold text-ink">{ticket.title}</span>
            <span class="truncate font-mono text-caption text-graphite">{ticket.id}</span>
          </span>
          <span :if={ticket.status} class="shrink-0 text-meta text-graphite">
            {TicketComponents.status_word(ticket.status)}
          </span>
        </.link>
      </.part>

      <.part
        :if={@pulls != []}
        id="workbench-pulls"
        label="Pull requests"
        count={length(@pulls)}
        all={"pulls" in @all}
        target={@myself}
      >
        <button
          :for={pull <- few(@pulls, "pulls" in @all)}
          type="button"
          data-control
          data-item
          phx-click={JS.push("open_pr_details", value: %{id: pull.id})}
          class={[row(), "cursor-pointer text-left"]}
        >
          <span class="grid min-w-0 flex-1">
            <span class="truncate text-body-sm font-semibold text-ink">{pull.title}</span>
            <span class="flex min-w-0 items-center gap-2">
              <ShellComponents.lamp kind={pull.lamp.kind} variant={:text} class="shrink-0">
                {pull.lamp.words}
              </ShellComponents.lamp>
              <span class="truncate text-caption text-graphite tabular-nums">
                <span :if={pull.has_title?} class="font-mono">#{pull.pr_number}</span>
                <span :if={price = @prices[pull.id]} title="API price">
                  <span :if={pull.has_title?} aria-hidden="true">·</span>
                  {Spend.about(price.usd)}<span class="sr-only"> API price</span>
                </span>
              </span>
              <PrComponents.state_age
                id={"workbench-pull-age-" <> pull.id}
                since={pull.since}
                class="ml-auto"
              />
            </span>
          </span>
        </button>
      </.part>

      <.part
        :if={(@diff && @diff.count > 0) || @preview}
        id="workbench-changes"
        label="Changes"
        count={@diff && @diff.count > 0 && @diff.count}
        target={@myself}
      >
        <button
          :if={@diff && @diff.count > 0}
          type="button"
          data-control
          data-item
          phx-click={JS.push("toggle_diff")}
          class={[row(), "h-auto min-h-13 cursor-pointer py-1 text-left"]}
        >
          <span class="grid min-w-0 flex-1">
            <span
              :for={file <- few(@diff.files, false)}
              class="truncate font-mono text-caption text-ink-2"
            >
              {Path.basename(file.path)}
            </span>
            <span :if={@diff.count > 3} class="text-caption text-graphite">
              and {@diff.count - 3} more
            </span>
          </span>
          <span class="shrink-0 text-meta tabular-nums">
            <span class="text-diff-add-ink">+{@diff.added}</span>
            <span class="text-diff-del-ink">−{@diff.deleted}</span>
          </span>
        </button>
        <.link
          :if={@preview}
          id="workbench-preview"
          data-control
          data-item
          href={@preview}
          target="_blank"
          class={[row(), "text-body-sm font-semibold text-ink"]}
        >
          <.icon name="hero-arrow-top-right-on-square-mini" class="size-4 shrink-0 text-icon" />
          Open preview
        </.link>
      </.part>

      <.part :if={@about != [] or @usage} id="workbench-about" label="About" target={@myself}>
        <dl class="grid grid-cols-1 gap-1 pb-1">
          <div :for={{label, value} <- @about} class="flex min-w-0 items-baseline gap-3 text-meta">
            <dt class="w-18 shrink-0 text-graphite">{label}</dt>
            <dd class="flex min-w-0 flex-1 items-center gap-1.5 text-ink-2">
              <Marks.harness_mark
                :if={label == "Model" && @info.about.harness}
                harness={@info.about.harness}
                class="size-3"
              />
              <Marks.profile_tag
                :if={label == "Login"}
                profile={value}
                account={@info.about.account}
                domain={@info.about.domain}
                class="min-w-0 max-w-full shrink! *:last:truncate"
              />
              <span :if={label != "Login"} class="min-w-0 truncate" title={value}>{value}</span>
            </dd>
          </div>
        </dl>
        <div :if={@usage} class="-mx-2">
          <button
            id="about-usage"
            type="button"
            data-control
            data-item
            phx-click={JS.push("inspect_tab", value: %{tab: "usage"})}
            title={Spend.left_out(@usage)}
            class="flex min-h-7 w-full min-w-0 cursor-pointer items-center gap-3 rounded-md px-2 text-left text-meta hover:bg-hover max-desk:min-h-(--o-hit)"
          >
            <span class="w-18 shrink-0 text-graphite">Usage</span>
            <span class="min-w-0 flex-1 truncate text-ink-2">
              <span class="font-semibold text-ink tabular-nums">{Spend.dollars(@usage.usd)}</span>
              {usage_words(@usage)}
            </span>
            <.icon name="hero-chevron-right-micro" class="size-4 shrink-0 text-icon" />
          </button>
        </div>
      </.part>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :count, :integer, default: nil
  attr :all, :boolean, default: false
  attr :target, :any, required: true
  slot :inner_block, required: true

  defp part(assigns) do
    assigns =
      assign(assigns, few: @few, part: String.replace_prefix(assigns.id, "workbench-", ""))

    ~H"""
    <section id={@id} aria-labelledby={@id <> "-title"} class="mt-2 border-t border-line pt-1 pb-1">
      <div class="flex min-h-(--o-hit) items-center justify-between gap-2 desk:min-h-(--o-row)">
        <h3 id={@id <> "-title"} class="text-meta font-semibold text-ink-2">{@label}</h3>
        <span :if={@count} class="text-caption text-graphite tabular-nums">{@count}</span>
      </div>
      {render_slot(@inner_block)}
      <.button
        :if={@count && @count > @few && @part != "changes"}
        id={@id <> "-all"}
        type="button"
        intent={:tertiary}
        size="sm"
        aria-expanded={to_string(@all)}
        phx-click="all"
        phx-value-part={@part}
        phx-target={@target}
        class="-ml-2"
      >
        {if @all, do: "Show fewer", else: "Show all"}
      </.button>
    </section>
    """
  end

  # With nothing above it the first section has no line over it.
  defp first,
    do:
      "peer-not-data-any:*:first:mt-0 peer-not-data-any:*:first:border-t-0 peer-not-data-any:*:first:pt-0"

  defp row,
    do:
      "flex h-13 w-full min-w-0 items-center gap-2.5 rounded-md hover:bg-hover max-desk:h-(--o-row-lg)"

  defp few(rows, true), do: rows
  defp few(rows, false), do: Enum.take(rows, @few)

  defp facts(nil), do: []

  defp facts(about) do
    [
      {"Model", about.model},
      {"Login", about.profile},
      {"Folder", about.folder},
      {"Branch", about.branch},
      {"Began", about.began && Ontic.Stamp.stamp(about.began)},
      {"Context", about.context && context(about.context)}
    ]
    |> Enum.filter(&elem(&1, 1))
  end

  defp usage_words(usage) do
    month = if usage.month?, do: " this month"
    started = if usage.with, do: ", with #{usage.with}"
    "API price#{month}#{started}"
  end

  defp context(%{used: used, window: window}) do
    percent = min(round(used * 100 / window), 100)
    "#{percent} percent of #{Ontic.Tokens.short(window)} in use"
  end
end
